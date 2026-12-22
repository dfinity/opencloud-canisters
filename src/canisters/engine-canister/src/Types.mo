/// Type definitions for the engine-canister.
module {

	public type EngineId = Text;

	/// Chain-minted id from a monotonic counter — never a provider
	/// (Stripe) id; the adapter maps provider → SubscriptionId off-chain.
	public type SubscriptionId = Nat;

	/// Nanoseconds since the unix epoch. Fixed-width so it decodes to
	/// a plain `i64` on the Rust side (Motoko's `Time.now()` returns
	/// arbitrary-precision `Int` which encodes as candid `int`, and
	/// that doesn't fit an `i64` decoder).
	public type Timestamp = Int64;

	/// Extensible per-engine metadata. Stored in its own map keyed by
	/// `EngineId` so list/get calls that don't need it don't pay for it.
	///
	/// `slug` is a short disambiguator supplied by the caller (the
	/// backend generates it today). The canister enforces uniqueness of
	/// the pair `(name, slug)` across all live engines via a secondary
	/// index, but is otherwise opaque about its shape or meaning. It is
	/// set once at create/backfill time and never mutated.
	public type Metadata = {
		name : Text;
		slug : Text;
	};

	/// Tenant role on an engine. At most one `#Owner` per engine —
	/// additionally baked into `Engine.owner`. The full ACL doubles as
	/// the engine's subnet-admin set; platform admins are implicit
	/// subnet admins on every engine and are NOT stored here.
	public type Role = {
		#Owner;
		#Admin;
	};

	public type Engine = {
		id : EngineId;
		owner : Principal;
		/// `null` until the downstream engine-controller create call
		/// stamps the subnet id.
		subnet_id : ?Principal;
		/// Snapshot of the node principals the engine was created with,
		/// forwarded to the controller's `create_engine`. Kept on-chain
		/// to power subnet-recovery of crashed paid creates (Q2). The
		/// registry remains the live truth for current subnet
		/// membership; this is only the creation-time snapshot.
		node_ids : [Principal];
		created_at : Timestamp;
		deleted_at : ?Timestamp;
		/// The subscription owning this engine's lifecycle. `null` until
		/// linked.
		subscription_id : ?SubscriptionId;
		/// The per-engine engine-operator canister installed on this
		/// engine's subnet. `null` until this canister has installed it
		/// (`installEngineOperator`), or the off-chain backend has and
		/// recorded it via `setEngineOperator`.
		/// Once set, the operator is a mandatory subnet admin:
		/// `updateSubnetAdmins` is rejected while it is `null`, and also
		/// rejected unless this principal is in the submitted admin set.
		engine_operator_id : ?Principal;
		/// Whether this engine uses **all-in-one** nodes: nodes that run
		/// their own `ic-gateway` and terminate TLS for the engine. `null`
		/// reads the same as `?false` — the flag is opt-in, and every
		/// engine that predates it is not all-in-one.
		all_in_one : ?Bool;
	};

	/// Per-subnet state limits, in bytes. A `null` field leaves the
	/// protocol default in place.
	public type ResourceLimits = {
		maximum_state_size : ?Nat64;
		maximum_state_delta : ?Nat64;
	};

	/// What `setSubnetResourceLimits` sets: limits sized off the engine's
	/// nodes, or the ones given.
	public type SubnetResourceLimits = {
		#FromNodes;
		#Custom : ResourceLimits;
	};

	/// An `Engine` as `listVisibleEngines` returns it. `platform_domain` is
	/// built on read, never stored, and is `null` while no platform base
	/// domain is set.
	public type VisibleEngine = Engine and {
		platform_domain : ?Text;
	};

	/// An engine as `getEngineViews` answers it to anyone who names it: a
	/// `VisibleEngine`, with its name and slug, its subscription's state, and
	/// its subnet as the registry copy has it. The name, slug and
	/// `platform_domain` are blank to a caller not on the engine.
	public type EngineView = VisibleEngine and {
		name : Text;
		slug : Text;
		/// `null` for an engine with no subscription.
		subscription_state : ?SubscriptionState;
		/// `null` before the engine has a subnet, and while the registry copy
		/// can't say: catching up, or the subnet list naming no such subnet.
		subnet : ?EngineSubnet;
	};

	/// `listEngineViews`' page: from the engine `start` names (the first when
	/// `null`), at most `limit` engines (100 when `null`, and never more).
	public type ListEngineViewsArgs = {
		start : ?EngineId;
		limit : ?Nat;
	};

	public type EngineViewsPage = {
		views : [EngineView];
		/// The engine the next page starts at: pass it as `start`. `null` once
		/// the list is done.
		next : ?EngineId;
	};

	/// An engine's subnet, off the registry copy.
	public type EngineSubnet = {
		node_ids : [Principal];
		/// `""` on an engine that runs the standard engine version.
		replica_version : Text;
		halted : Bool;
		/// The subnet's state limit in bytes, the protocol default where its
		/// record sets none. Optional so a reader built before the field
		/// still decodes an older canister's answer.
		maximum_state_size : ?Nat64;
	};

	/// Data supplied at engine creation. The canister persists only
	/// what `Engine` (+ metadata + ACL) needs; the rest is forwarded
	/// downstream to the engine-controller shell's `create_engine`.
	public type CreateEngineArgs = {
		id : EngineId;
		metadata : Metadata;
		/// Forwarded to `engine-controller-canister::create_engine` and
		/// persisted on the `Engine` as a creation-time snapshot.
		node_ids : [Principal];
		/// Forwarded to `engine-controller-canister::create_engine`.
		/// Not persisted on the canister.
		replica_version : Text;
		/// Additional subnet admins to seed on top of owner + this
		/// canister's own principal. Typically the caller-supplied
		/// developer neuron principal. Duplicates are dropped.
		extra_subnet_admins : [Principal];
		/// State limits for the new subnet, derived by the backend from
		/// the engine's smallest node class. Forwarded to
		/// `engine-controller-canister::create_engine`. Not persisted.
		/// A reserved engine's limits come from its quote instead
		/// (`ResourceLimits.forNodeTypes`).
		resource_limits : ?ResourceLimits;
	};

	/// Platform-admin-only bulk write. Overwrites any existing row for
	/// `engine.id` in all three stores. `admins` become `#Admin` in the
	/// ACL; `engine.owner` is seeded as `#Owner` regardless of whether
	/// it appears in `admins`.
	public type BackfillEngineArgs = {
		engine : Engine;
		metadata : Metadata;
		admins : [Principal];
	};

	/// Argument / result for the `getEngineOperatorBySubnet` query.
	/// Single `opt`-field records so the query can grow inputs later
	/// without changing its candid type.
	public type GetEngineOperatorBySubnetArgs = {
		subnet_id : ?Principal;
	};

	public type GetEngineOperatorBySubnetResult = {
		engine_operator_id : ?Principal;
	};

	/// `reportMembers`' report: every member the engine's operator holds.
	public type ReportMembersArgs = {
		engine_id : EngineId;
		members : [Principal];
	};

	/// An engine `listMyEngines` answers, with the operator to ask the
	/// caller's role of: `null` until one is installed.
	public type MyEngine = {
		engine_id : EngineId;
		engine_operator_id : ?Principal;
	};

	/// An engine `listUnreportedEngines` answers: its operator has not
	/// reported its members, so only that operator can say who is on it.
	public type UnreportedEngine = {
		engine_id : EngineId;
		engine_operator_id : Principal;
	};

	/// Argument for `getHttpGatewayConfigBySubnet` — the DNS load balancer
	/// knows an engine only by its subnet id.
	public type GetHttpGatewayConfigBySubnetArgs = {
		subnet_id : ?Principal;
	};

	/// What the DNS load balancer needs to serve an engine's zones. Read
	/// through from that engine's engine-operator on every call and never
	/// stored here — this canister is a proxy, not a second copy of the key.
	///
	/// Both fields are `null` when there is simply nothing to serve: no
	/// `subnet_id`, no live engine on that subnet, no operator recorded yet,
	/// or no DNS API configured on the operator. A downstream *failure* is an
	/// `#err` instead, so a caller can tell "nothing here" from "I could not
	/// find out".
	public type HttpGatewayConfig = {
		base_domains : ?[Text];
		dns_api_key : ?Text;
	};

	// --- Subscriptions ---
	//
	// The engine lifecycle state machine lives on a first-class
	// `Subscription`, which stores ONLY the status (state + transition
	// log). A canister-managed row's billing lives beside it, in
	// `Billing.mo`; `Lifecycle.mo` moves it. An engine nothing bills keeps an
	// `#Active` row until it is deleted.

	/// Cause carried inside a terminal `#Terminated`. `#Cancelled` =
	/// commercial end; `#Deleted` = subnet torn down.
	public type TerminationReason = {
		#Cancelled;
		#Deleted;
	};

	/// Why a canister-managed engine is being torn down. Carried by
	/// `#Deleting` so the teardown can stamp the right terminal reason once
	/// the downstream `delete_engine` call has landed.
	public type DeletionCause = {
		/// The billing account could not pay a day-check.
		#Drained;
		/// The buyer ended the subscription: today only a reservation
		/// cancelled before its build, which terminates at once and never
		/// waits in `#Deleting`.
		#Canceled;
		/// The owner deleted the engine through the console, and the
		/// backend called `deleteEngine` for them, so the teardown runs here
		/// and stamps `#Deleted`.
		#Deleted;
		/// A platform admin forced the teardown.
		#Forced;
	};

	/// Lifecycle state. `#Deleting` is a canister-managed teardown in
	/// flight: the engine goes, and the subscription waits there until the
	/// controller has deleted the subnet, then moves to `#Terminated`.
	/// `#Terminated` collapses both terminal states and carries the cause +
	/// time.
	public type SubscriptionState = {
		#Pending;
		#ReadyToCreate;
		#Active;
		#Canceling;
		#Frozen;
		#Deleting : { cause : DeletionCause };
		#Terminated : { reason : TerminationReason; at : Timestamp };
	};

	/// Status only; `state` is cached from the log head, the full history
	/// lives in `Log.mo`.
	public type Subscription = {
		id : SubscriptionId;
		engine_id : EngineId;
		state : SubscriptionState;
		state_since : Timestamp;
		created_at : Timestamp;
	};

	public type TransitionReason = {
		#PaymentReceived;
		#RenewalFailed;
		#UserCanceled;
		#TimerExpiry;
		#FreezeDeadline;
		#AdminOverride;
		#Backfill;
		#Created;
	};

	/// One transition log entry, keyed by `(subId, seq)`.
	public type Transition = {
		/// Monotonic per subscription; 0 = genesis.
		seq : Nat64;
		at : Timestamp;
		/// `null` for the genesis entry.
		from : ?SubscriptionState;
		to : SubscriptionState;
		reason : TransitionReason;
		caller : Principal;
		note : ?Text;
	};

	// --- Marketplace ---
	//
	// Node providers set prices, in cycles **per day**, per node type,
	// optionally scoped down to a datacenter. Daily rather than monthly so
	// nothing here has to pick a month length. Every entry lives in one
	// flat map keyed by `"[provider,]type[,dc]"` (see `Marketplace.mo`).
	// Resolution walks from most to least specific:
	//   provider,type,dc  →  provider,type  →  type
	// The bare `type` entry is the global default (no provider, no dc).
	// Every price stores both the provider net payout (80%) and the
	// customer-facing gross (net + the network fee); the protocol burns
	// the fee portion of gross.

	/// Node type, mirroring the registry `node_reward_type` values the
	/// marketplace prices (`type4`, `type4.1 … type4.5`). A variant so callers
	/// pass a well-formed type instead of an unvalidated string. Plain `type4`
	/// is priced only for the engines adopted on it; the backend sells none.
	/// Sold as node classes: `type4_1` Nano, `type4_2` Standard, `type4_3`
	/// Performance, `type4_4` High-Performance, `type4_5` Dense.
	public type NodeType = {
		#type4;
		#type4_1;
		#type4_2;
		#type4_3;
		#type4_4;
		#type4_5;
	};

	/// How many nodes of one type a subnet runs: a funding position's nodes
	/// by type, for a reader of the public position (a payment processor)
	/// who may not read the billing cycle itself.
	public type NodeTypeCount = {
		node_type : NodeType;
		count : Nat;
	};

	/// Registry datacenter id (e.g. `"br-sp-001"`). A price takes one only
	/// in the registry's shape (`Marketplace.dcRefusal`), not checked
	/// against the registry copy, which can lag a datacenter just added.
	public type DatacenterId = Text;

	/// A price in cycles for **one day**.
	public type CyclesAmount = Nat;

	/// The network fee, as a fraction of the net price added on top to get
	/// gross (e.g. `0.25` = +25%). A `Float` so it reads as a plain
	/// percentage; validated to `[0.0, 1.0]` on write (at most +100%).
	public type NetworkFee = Float;

	/// The two stored sides of a price: what the provider is paid and what
	/// the customer is charged. `gross_cycles = net_cycles + the network
	/// fee`; the protocol burns the fee portion of `gross_cycles`.
	public type Price = {
		/// Provider payout for **one day** (the net share). Provider-set.
		net_cycles : CyclesAmount;
		/// Customer charge for **one day**: `net_cycles` + the network fee.
		/// Derived on write, stored so reads never recompute.
		gross_cycles : CyclesAmount;
	};

	/// One marketplace price row. `provider`/`dc` are `null` at the
	/// broader scopes: a bare-`type` default has both null; a
	/// provider-wide price for a type has `dc` null; the most specific
	/// row carries both.
	public type PriceEntry = {
		node_type : NodeType;
		dc : ?DatacenterId;
		provider : ?Principal;
		/// The **daily** rate.
		price : Price;
		updated_at : Timestamp;
	};

	/// A public marketplace read row: the composite key + the stored
	/// entry. The `key` is the flattened `"[provider,]type[,dc]"` under
	/// which the entry is stored.
	public type MarketplaceEntry = {
		key : Text;
		entry : PriceEntry;
	};

	// Request records for the marketplace price endpoints. Passing a
	// single record instead of positional args keeps the interface
	// non-breaking: a new optional field can be added without changing
	// any existing caller. `dc = null` = a provider-wide price for the
	// type; on the admin variants `provider = null` = the global default.

	/// Args for a vetted provider's `setPrice` (caller is the provider).
	public type SetPriceArgs = {
		node_type : NodeType;
		dc : ?DatacenterId;
		/// Per **day**, not per month.
		net_cycles : CyclesAmount;
	};

	/// Args for a vetted provider's `clearPrice` (caller is the provider).
	public type ClearPriceArgs = {
		node_type : NodeType;
		dc : ?DatacenterId;
	};

	/// Args for a platform admin's `adminSetPrice`. Doubles as the shape of
	/// each `initArgs.initial_prices` row, so a seeded row and an admin write
	/// can never drift apart.
	public type AdminSetPriceArgs = {
		provider : ?Principal;
		node_type : NodeType;
		dc : ?DatacenterId;
		/// Per **day**, not per month.
		net_cycles : CyclesAmount;
	};

	/// Args for a platform admin's `adminClearPrice`.
	public type AdminClearPriceArgs = {
		provider : ?Principal;
		node_type : NodeType;
		dc : ?DatacenterId;
	};

	// --- customer prices ---
	//
	// A provider's own price for one customer: the principal that owns the
	// engine its nodes join. Kept apart from the public table (see
	// `Marketplace.mo`), keyed `"customer,provider,type[,dc]"`, and only ever
	// lowers the provider's public price for that customer: the network fee
	// stays what the public price carries, so a node given away still pays it.

	/// One customer price row. `dc` is `null` for every datacenter of the
	/// provider.
	public type CustomerPriceEntry = {
		customer : Principal;
		provider : Principal;
		node_type : NodeType;
		dc : ?DatacenterId;
		/// The provider's payout for **one day**; `0` gives the node away.
		net_cycles : CyclesAmount;
		updated_at : Timestamp;
	};

	/// Args for a vetted provider's `setCustomerPrice` (caller is the
	/// provider).
	public type SetCustomerPriceArgs = {
		customer : Principal;
		node_type : NodeType;
		dc : ?DatacenterId;
		/// Per **day**, not per month.
		net_cycles : CyclesAmount;
	};

	/// Args for a vetted provider's `clearCustomerPrice`.
	public type ClearCustomerPriceArgs = {
		customer : Principal;
		node_type : NodeType;
		dc : ?DatacenterId;
	};

	/// Args for a platform admin's `adminSetCustomerPrice`, for any provider.
	public type AdminSetCustomerPriceArgs = {
		provider : Principal;
		customer : Principal;
		node_type : NodeType;
		dc : ?DatacenterId;
		/// Per **day**, not per month.
		net_cycles : CyclesAmount;
	};

	/// Args for a platform admin's `adminClearCustomerPrice`.
	public type AdminClearCustomerPriceArgs = {
		provider : Principal;
		customer : Principal;
		node_type : NodeType;
		dc : ?DatacenterId;
	};

	/// A console principal a node provider linked to itself
	/// (`linkProviderPrincipal`): it acts for the provider while the provider
	/// is vetted.
	public type ProviderLink = {
		principal : Principal;
		provider : Principal;
		linked_at : Timestamp;
	};

	/// The engine a provider's node is in (`listProviderNodes`).
	public type ProviderNodeEngine = {
		engine_id : EngineId;
		owner : Principal;
		subscription_id : ?SubscriptionId;
	};

	/// One of a provider's registry nodes and the engine it is in, if any.
	public type ProviderNode = {
		node : RegistryNodeInfo;
		/// `null` when the node is in no engine here: free, or in a subnet
		/// this canister did not build.
		engine : ?ProviderNodeEngine;
	};

	public type ProviderNodes = {
		nodes : [ProviderNode];
		/// The registry version the copy was at.
		registry_version : Nat64;
	};

	// --- canister-managed billing ---

	public type Account = {
		owner : Principal;
		subaccount : Blob;
	};

	public type QuotedNode = {
		node_id : Principal;
		provider : Principal;
		node_type : NodeType;
		dc : ?DatacenterId;
		price : Price;
	};

	/// A node as the registry records it, as far as its price goes: its type,
	/// and its operator's provider and data centre — a `QuotedNode` before
	/// the marketplace prices it. `previewFunding` reads it off the registry
	/// copy, since a query cannot call the registry; `reserveNodes`, which
	/// fixes the price a join pays, reads the registry itself.
	public type RegistryNode = {
		node_id : Principal;
		provider : Principal;
		node_type : NodeType;
		dc : ?DatacenterId;
	};

	/// A node a new engine can take (`listAvailableNodes`): in no subnet,
	/// not an API boundary node, of a type offered to new engines, and held
	/// by no engine here. Read off the canister's registry copy.
	public type AvailableNode = {
		node_id : Principal;
		node_type : NodeType;
		operator : Principal;
		provider : Principal;
		dc : ?DatacenterId;
		/// The node's address, off its registry `http` endpoint: IPv6, not
		/// bracketed.
		ip_address : Text;
		/// The node's record carries a `chip_id`.
		sev_enabled : Bool;
		/// The node's public IPv4 address, off its registry
		/// `public_ipv4_config`; `null` when it has none.
		ipv4_address : ?Text;
	};

	public type AvailableNodes = {
		nodes : [AvailableNode];
		/// The registry version the canister's copy is at.
		registry_version : Nat64;
	};

	/// Why the backend keeps a free node out of its offers
	/// (`setExcludedNodes`).
	public type ExclusionReason = {
		/// Its monitoring reads the node down.
		#Down;
		/// Its data center is being shut down.
		#Withdrawn;
	};

	public type ExcludedNode = {
		node_id : Principal;
		reason : ExclusionReason;
	};

	/// The free nodes kept out of the offers (`getExcludedNodes`).
	public type ExcludedNodes = {
		nodes : [ExcludedNode];
		/// When the backend made the report; `null` before its first one
		/// since the canister was installed or upgraded.
		reported_at : ?Timestamp;
	};

	/// A node of an engine's subnet (`getEngineNodes`), in an
	/// `AvailableNode`'s shape.
	public type EngineMember = AvailableNode and {
		/// When it joined, for a join in the last day that did not open its
		/// billing cycle; `null` otherwise.
		joined_at : ?Timestamp;
	};

	/// A node swapped out of an engine in the last day and in no subnet now
	/// (`getEngineNodes`), in an `AvailableNode`'s shape.
	public type ReplacedNode = AvailableNode and {
		/// When it left: the instant `replaced_by` joined.
		left_at : Timestamp;
		replaced_by : Principal;
	};

	/// An engine's nodes (`getEngineNodes`), off the registry copy and its
	/// billing cycles.
	public type EngineNodes = {
		/// The canister's clock as it answered, to measure `joined_at` and
		/// `left_at` against.
		now : Timestamp;
		/// The registry version the copy was at.
		registry_version : Nat64;
		members : [EngineMember];
		replaced : [ReplacedNode];
	};

	/// `listAvailableNodesPage`'s question: `listAvailableNodes`' `rejoining`,
	/// and the page — from the node `start` names (the first when `null`), at
	/// most `limit` nodes (100 when `null`, and never more).
	public type ListAvailableNodesPageArgs = {
		rejoining : ?EngineId;
		start : ?Principal;
		limit : ?Nat;
	};

	public type AvailableNodesPage = {
		nodes : [AvailableNode];
		/// The registry version the copy was at for this page.
		registry_version : Nat64;
		/// The node the next page starts at: pass it as `start`. `null` once
		/// the list is done.
		next : ?Principal;
	};

	/// How far the canister's registry copy has got (`registryCopyStatus`).
	public type RegistryCopyStatus = {
		/// Every registry change up to this version is in the copy.
		version : Nat64;
		/// The registry's latest version, as its last reply said.
		latest : Nat64;
		/// The copy holds every change `latest` had. Never before the first
		/// reply.
		caught_up : Bool;
	};

	/// A node's registry class: every one, not only the `type4` ones
	/// [NodeType] offers. `#unknown` carries a class the registry added
	/// after this canister was built.
	public type RegistryNodeRewardType = {
		#unspecified;
		#type0;
		#type1;
		#type1_1;
		#type2;
		#type3;
		#type3_1;
		#type4;
		#type4_1;
		#type4_2;
		#type4_3;
		#type4_4;
		#type4_5;
		#unknown : Nat64;
	};

	/// A subnet's registry type; `#unknown` carries one the registry added
	/// after this canister was built.
	public type RegistrySubnetType = {
		#unspecified;
		#application;
		#system_;
		#verified_application;
		#cloud_engine;
		#unknown : Nat64;
	};

	/// A node as the canister's registry copy has it (`getRegistryNodes`).
	/// Only a node with a usable `http` address is listed.
	public type RegistryNodeInfo = {
		node_id : Principal;
		/// `#unspecified` when the record names none.
		node_reward_type : RegistryNodeRewardType;
		/// `null` when the record names none.
		operator : ?Principal;
		/// The operator's provider: `null` when the operator's record is
		/// missing or names none.
		provider : ?Principal;
		/// The operator's datacenter.
		dc : ?DatacenterId;
		/// Off the record's `http` endpoint: IPv6, not bracketed.
		ip_address : Text;
		domain : ?Text;
		/// The record carries a `chip_id`.
		sev_enabled : Bool;
		api_boundary_node : Bool;
		/// The subnet it is in, of those the subnet list names.
		subnet : ?Principal;
	};

	/// `getRegistryNodes`' page: from the node `start` names (the first when
	/// `null`), at most `limit` nodes (100 when `null`, and never more than
	/// 1,000).
	public type GetRegistryNodesArgs = {
		start : ?Principal;
		limit : ?Nat;
	};

	public type RegistryNodesPage = {
		nodes : [RegistryNodeInfo];
		/// The registry version the copy was at for this page.
		registry_version : Nat64;
		/// The node the next page starts at: pass it as `start`. `null` once
		/// the list is done.
		next : ?Principal;
	};

	/// Canister ids `start` to `end`, both included.
	public type CanisterIdRange = {
		start : Principal;
		end : Principal;
	};

	public type RegistrySubnet = {
		subnet_id : Principal;
		subnet_type : RegistrySubnetType;
		/// `""` on an engine that runs the standard engine version.
		replica_version : Text;
		node_ids : [Principal];
		admins : [Principal];
		halted : Bool;
		/// The routing table's ranges on this subnet, by their start.
		canister_ranges : [CanisterIdRange];
	};

	public type RegistryDataCenter = {
		id : DatacenterId;
		region : Text;
		owner : Text;
		/// The registry holds each as a 32-bit float; this is that value.
		gps : ?{ latitude : Float; longitude : Float };
	};

	/// The subnets and datacenters as the canister's registry copy has them
	/// (`getRegistrySubnets`), all at one registry version.
	public type RegistrySubnets = {
		registry_version : Nat64;
		/// The NNS subnet (`nns_subnet_id`); `null` when the registry names
		/// none.
		nns_subnet_id : ?Principal;
		/// Every subnet the subnet list names.
		subnets : [RegistrySubnet];
		data_centers : [RegistryDataCenter];
	};

	/// The datacenters some node is in, as the canister's registry copy has
	/// them (`listDataCenters`), at one registry version.
	public type RegistryDataCenters = {
		registry_version : Nat64;
		data_centers : [RegistryDataCenter];
	};

	public type BilledNode = {
		node : QuotedNode;
		days : Nat;
		net : CyclesAmount;
		gross : CyclesAmount;
		/// When the node entered the subnet: its join, or its latest rejoin.
		joined_at : Timestamp;
		/// When the node left the subnet — removed, or torn down with the
		/// engine. A node removed inside its guarantee stays reserved for the
		/// engine (`Billing.isReserved`) until the checks have charged the rest
		/// of it; `null` again once it rejoins.
		left_at : ?Timestamp;
		/// Stamped when the line opens, at the join plus the guarantee it opens
		/// with (`GUARANTEE_DAYS`, none for an adopted node): a wall-clock
		/// marker for readers, not the promise. A removal restamps it to the
		/// start of the last day the line pays for — its last guaranteed check,
		/// or the day it left for a node past its guarantee — and a rejoin
		/// reads it, to tell whether the day it rejoins on is already paid, and
		/// keeps it, as a rollover and a teardown do. On a line a removal has
		/// touched, back in the subnet or not, it is that last paid day rather
		/// than a guarantee's end.
		guaranteed_until : Timestamp;
		/// Guaranteed day-checks not charged yet: `Billing.GUARANTEE_DAYS` when
		/// the node joins, one fewer per charged day, zero once the last
		/// guaranteed check has been charged. Reserved in full while it runs; a
		/// removal leaves it running (the node reserved and charged daily), and
		/// only a teardown pays it off at once. A rejoin carries it as it is:
		/// there is no second guarantee. This counter is the promise, in the
		/// unit it is paid in — the checks that pay it fall on the cycle's
		/// checkpoints, so for a join between two the marker and the last
		/// guaranteed check do not coincide.
		guaranteed_days_left : Nat;
	};

	public type BillingCycle = {
		subscription_id : SubscriptionId;
		cycle_number : Nat;
		started_at : Timestamp;
		ends_at : Timestamp;
		next_check_at : Timestamp;
		closed_at : ?Timestamp;
		nodes : [BilledNode];
		total_gross : CyclesAmount;
		total_net : CyclesAmount;
		fee_share : CyclesAmount;
	};

	/// Which engines `listBilledEngines` answers: by subscription id, from
	/// `start` on.
	public type ListBilledEnginesArgs = {
		/// The first subscription id to answer; `null` for the first.
		start : ?SubscriptionId;
		/// At most this many engines, and at least one; `null`, or more than
		/// the canister's page size (100), for a full page.
		limit : ?Nat;
	};

	/// A state an engine's subscription entered, when and why: an entry of
	/// its transition log without who moved it or their note.
	public type StateChange = {
		at : Timestamp;
		state : SubscriptionState;
		reason : TransitionReason;
	};

	/// An engine the canister bills or has billed: its subscription — the
	/// engine, its state, when it was created — every billing cycle it ran,
	/// the oldest first, and every state it entered, the oldest first.
	public type BilledEngine = {
		subscription : Subscription;
		cycles : [BillingCycle];
		state_changes : [StateChange];
	};

	/// A page of the billed engines, by subscription id.
	public type BilledEnginesPage = {
		engines : [BilledEngine];
		/// Where the next page starts; `null` once this one reached the last.
		next : ?SubscriptionId;
	};

	/// A reservation: the priced nodes, held from every other engine until
	/// `expires_at`, and what the billing account has to hold for them to be
	/// taken (`required`). Two kinds, told apart by the subscription's state.
	/// A `#Pending` subscription's quote reserves a whole engine before it is
	/// funded (`quoteEngine`), and carries the parameters its build needs;
	/// an `#Active` subscription's quote reserves the nodes of a pending
	/// addition (`reserveNodes`), at the prices the join will lock, with the
	/// two build fields empty. A join consumes the addition's quote; the
	/// activation consumes the engine's.
	public type Quote = {
		subscription_id : SubscriptionId;
		engine_id : EngineId;
		nodes : [QuotedNode];
		account : Account;
		required : CyclesAmount;
		expires_at : Timestamp;
		created_at : Timestamp;
		replica_version : Text;
		extra_subnet_admins : [Principal];
	};

	/// The cycles ledger's refusal of an `icrc2_transfer_from` (ICRC-2).
	public type TransferFromError = {
		#BadFee : { expected_fee : Nat };
		#BadBurn : { min_burn_amount : Nat };
		#InsufficientFunds : { balance : Nat };
		#InsufficientAllowance : { allowance : Nat };
		#TooOld;
		#CreatedInFuture : { ledger_time : Nat64 };
		#Duplicate : { duplicate_of : Nat };
		#TemporarilyUnavailable;
		#GenericError : { error_code : Nat; message : Text };
	};

	/// `buyEngine`'s arguments: the reserved engine, and the transfer that
	/// pays for it, taken from the caller's account with an allowance the
	/// caller gave this canister (`icrc2_approve`).
	public type BuyEngineArgs = {
		engine_id : EngineId;
		/// Cycles taken into the engine's billing account: at least the
		/// quote's `required`; more is runway.
		amount : CyclesAmount;
		/// The caller's subaccount they come from; `null` is the default one.
		from_subaccount : ?Blob;
		/// The subaccount of this canister the allowance names as spender;
		/// `null` is the default one.
		spender_subaccount : ?Blob;
		/// The ledger fee the caller pays on top; `null` is the ledger's.
		fee : ?Nat;
		memo : ?Blob;
		/// The transfer's deduplication time. With it, a call repeated with
		/// the same caller, engine and time answers what the first did
		/// rather than paying again.
		created_at_time : ?Nat64;
	};

	/// `buyEngine`'s answer.
	public type BuyEngineResult = {
		/// The cycles landed at `block` and the engine is built from them.
		#bought : { subscription_id : SubscriptionId; block : Nat };
		/// Some of the quote's nodes are someone else's, nothing is built and
		/// nothing kept: `returned` is the block that sent the cycles back,
		/// when another buyer took the nodes while they were being taken.
		#nodes_taken : { nodes : [Principal]; returned : ?Nat };
		/// The caller's allowance or balance is short (read before anything is
		/// claimed), or the ledger refused the transfer: nothing moved.
		#transfer_failed : TransferFromError;
		#err : EngineError;
	};

	/// What became of a `buyEngine` call that gave a deduplication time,
	/// kept so a repeat answers the same (`Purchases`).
	public type Purchase = {
		subscription_id : SubscriptionId;
		/// The transfer that brought the cycles.
		block : Nat;
		outcome : PurchaseOutcome;
		at : Timestamp;
	};

	public type PurchaseOutcome = {
		#bought;
		/// Its nodes were taken while the cycles landed: `amount` goes back to
		/// `to`, at `block` once sent, `null` while that is still owed.
		#returned : {
			nodes : [Principal];
			to : { owner : Principal; subaccount : ?Blob };
			amount : CyclesAmount;
			block : ?Nat;
		};
	};

	public type ReserveEngineArgs = {
		id : EngineId;
		metadata : Metadata;
		node_ids : [Principal];
		replica_version : Text;
		extra_subnet_admins : [Principal];
	};

	/// What one owner's own reservations may hold (`quoteEngine`), a
	/// platform admin's setting (`setReservationLimits`). A platform admin
	/// reserving for an owner is not bound.
	public type ReservationLimits = {
		/// The most nodes one reservation quotes.
		max_nodes : Nat;
		/// The most of an owner's reservations that may wait on their funding
		/// at once.
		max_open_reservations : Nat;
		/// The most nodes those reservations hold together.
		max_open_nodes : Nat;
		/// How many reservations an owner may cancel within
		/// `cancel_window_seconds` and still reserve again at once. Past that,
		/// the next reservation waits until the oldest of those cancels is
		/// `cancel_window_seconds` old; `0` makes every cancel wait that long.
		cancel_allowance : Nat;
		cancel_window_seconds : Nat;
	};

	public type ManagedMembershipArgs = {
		engine_id : EngineId;
		node_ids_add : [Principal];
		node_ids_remove : [Principal];
	};

	/// Reserve nodes for an addition to a running engine (`reserveNodes`):
	/// held for the engine and priced now, for the join to take at those
	/// prices while the reservation stands.
	public type ReserveNodesArgs = {
		engine_id : EngineId;
		node_ids : [Principal];
	};

	/// Bring an engine the backend has billed so far under canister-managed
	/// billing, or a parked one back under it. Adoption always opens a
	/// `Billing.CYCLE_DAYS` cycle, as every cycle runs, whatever the balance
	/// pays for; a caller cannot choose where it ends.
	public type AdoptEngineArgs = {
		engine_id : EngineId;
	};

	/// What a parked engine's account must hold for a deposit to bring it
	/// back, at today's prices.
	public type ReviveQuote = {
		/// What the engine's nodes cost a day.
		daily_cost : CyclesAmount;
		/// The days the account must cover: 30 past the owner's halt line.
		days : Nat;
		/// `daily_cost` times `days`.
		required : CyclesAmount;
		/// The account's free balance, as last read.
		free : CyclesAmount;
		/// What is still to deposit: `required` plus what the account still
		/// owes, less its balance; 0 once covered.
		shortfall : CyclesAmount;
	};

	/// A what-if on a canister-managed engine: nodes added, nodes removed, a
	/// deposit, or any mix of the three. A deposit alone may also be
	/// previewed on a quote waiting on its funding.
	public type FundingPreviewArgs = {
		engine_id : EngineId;
		/// The nodes to add. Only a node new to the cycle and not reserved for
		/// the engine is priced, off the canister's registry copy: a reserved
		/// node keeps its reserved quote, and a node back on a line it left
		/// keeps that line's locked one.
		node_ids_add : [Principal];
		node_ids_remove : [Principal];
		/// Cycles counted as already on the billing account; 0 for none.
		deposit : CyclesAmount;
	};

	/// A what-if's effect before anyone acts on it: the funding position now,
	/// the one it would leave — the canister's own arithmetic on a copy of
	/// the open cycle and the balance plus the deposit — and the free balance
	/// the membership change has to prove to be accepted. Both are read off
	/// the account's last balance reading, which `snapshot_at` dates, on the
	/// clock as it stands: a day-check already due is not charged first, as
	/// the funding position `getFundingPosition` answers does not charge it.
	/// For a quote waiting on its funding, against the quote.
	public type FundingPreview = {
		current : FundingPosition;
		after : FundingPosition;
		/// `Billing.GUARANTEE_DAYS` of gross for every node new to the cycle,
		/// and the rejoin day for a node back on its line when that day is
		/// unpaid; 0 for a removal or a deposit alone. The change is refused
		/// while the free balance is below it.
		required : CyclesAmount;
	};

	public type FundingPosition = {
		subscription_id : SubscriptionId;
		/// The engine the subscription bills, so a list of positions names
		/// its engines. Always set; `opt` so a reader built for this
		/// interface still decodes a position from a canister before it.
		engine_id : ?EngineId;
		/// The engine's display name (its `Metadata.name`), only for a caller
		/// on the engine. Read when answering, so a rename shows at once.
		/// `null` for anyone else and for a subscription with no engine; `opt`
		/// like `engine_id`.
		engine_name : ?Text;
		engine_balance : CyclesAmount;
		/// When `engine_balance` was last read off the cycles ledger. What the
		/// canister has paid out of the account since is already taken off
		/// it; a deposit made since is not in it yet. Always set, `opt` like
		/// `engine_id`.
		snapshot_at : ?Timestamp;
		owed : CyclesAmount;
		pending : CyclesAmount;
		guaranteed : CyclesAmount;
		free : CyclesAmount;
		daily_cost : CyclesAmount;
		unguaranteed_daily_cost : CyclesAmount;
		/// The nodes in the subnet by type, in the registry's order of types,
		/// a type with none left out; empty before a cycle runs. Always set,
		/// `opt` like `engine_id`.
		node_types : ?[NodeTypeCount];
		unpaid_backlog : CyclesAmount;
		state : SubscriptionState;
		cycle_number : Nat;
		days_charged_this_cycle : Nat;
		unsettled_cycle_numbers : [Nat];
		next_check_at : Timestamp;
		cycle_started_at : Timestamp;
		cycle_ends_at : Timestamp;
		drains_at : ?Timestamp;
		guarantees_end_at : ?Timestamp;
		/// The engine's halt line (`setHaltDays`): the days before its drain
		/// at which the canister halts it. `null` when it has none, and from a
		/// canister before lines.
		halt_days : ?Nat;
		/// When the engine reaches its halt line: `drains_at` less
		/// `halt_days`. `null` without a line, or with nothing to drain.
		halts_at : ?Timestamp;
	};

	/// What a payment processor needs to fund an engine it knows only by id:
	/// the subscription it delivers to, the one account the cycles go to, and
	/// where the row stands. A reserved engine is `#Pending` here.
	public type EngineFunding = {
		subscription_id : SubscriptionId;
		billing_account : Account;
		state : SubscriptionState;
		/// `getFundingPosition`'s answer, `null` while it has none: until the
		/// readings pass reads the account, and always for an engine the
		/// canister neither bills nor has parked.
		position : ?FundingPosition;
		/// The named principal's own role on the engine; `null` when it has
		/// none, or when no principal was named.
		role : ?Role;
		/// When a reserved engine's reservation lapses: its quote's
		/// `expires_at`, the end a processor's page closes ahead of. `null`
		/// for any engine not a standing reservation, and from a canister
		/// before this field.
		reservation_expires_at : ?Timestamp;
	};

	/// `getEngineFunding`'s question: the engine, and optionally a
	/// principal whose role on it is answered too.
	public type EngineFundingArgs = {
		engine_id : EngineId;
		principal : ?Principal;
	};

	/// `setHaltDays`'s question: the engine, and its new halt line, `null`
	/// for none.
	public type SetHaltDaysArgs = {
		engine_id : EngineId;
		halt_days : ?Nat;
	};

	/// Where a settlement goes: a node line's reward to `provider`'s default
	/// account, and a cycle's burn to nobody. The proxy kinds are the cycles an
	/// engine's proxies move on its billing account, so that every ledger call
	/// this canister makes on the account leaves a record naming its block.
	public type PaymentKind = {
		#Payout : { cycle_number : Nat; node_id : Principal; provider : Principal };
		#Burn : { cycle_number : Nat };
		/// A proxy created with the ledger's `create_canister`: `amount` is
		/// what it was created with, the subnet's creation fee included.
		/// `canister_id` is `null` when the ledger took the cycles and the
		/// creation failed; `refund_block` then names where they came back,
		/// less the ledger's fees, if anything did.
		#ProxyCreation : {
			engine_id : EngineId;
			proxy_id : Text;
			canister_id : ?Principal;
			refund_block : ?Nat;
		};
		/// A proxy topped up with the ledger's `withdraw`. `bounced` is set
		/// when the ledger took the top-up and could not deliver it: what it
		/// gave back, less its fees, came back in `refund_block` — `null` when
		/// nothing did.
		#ProxyTopUp : {
			engine_id : EngineId;
			proxy_id : Text;
			canister_id : Principal;
			bounced : ?{ refund_block : ?Nat };
		};
		/// What a proxy sent back to the billing account as it was deleted,
		/// through the ledger's `deposit`. `amount` is what was credited, `fee`
		/// what the ledger kept of what the proxy sent.
		#ProxyReclaim : { engine_id : EngineId; proxy_id : Text; canister_id : Principal };
		/// What an ended engine left unspent on its billing account, sent to
		/// the account a platform admin named for it (`returnUnspent`).
		#Return : { to : LedgerAccount };
	};

	/// An account on the cycles ledger as ICRC-1 names it: `null` is the
	/// owner's default subaccount.
	public type LedgerAccount = {
		owner : Principal;
		subaccount : ?Blob;
	};

	public type PaymentIntent = {
		id : Nat;
		subscription_id : SubscriptionId;
		kind : PaymentKind;
		amount : CyclesAmount;
		/// The ledger fee this transfer carries, fixed when the intent opened:
		/// the fee is part of the ledger's deduplication identity, so a retry
		/// must send the same one. Replaced only by the fee the ledger names
		/// in a definite `BadFee`, which rejected the transfer outright — the
		/// amount then moves by the difference, so the account is debited what
		/// the cycle fixed. A `withdraw` — a burn's or a proxy top-up's — names
		/// no fee and takes the ledger's at the time; this is the fee in force
		/// when it opened. A burn's pending debit and record use the fee in
		/// force at theirs; a top-up's keep this one, the fee in force when it
		/// was sent.
		fee : CyclesAmount;
		memo : Blob;
		created_at_time : Timestamp;
		at : Timestamp;
		attempts : Nat;
		last_error : ?Text;
		last_attempt_at : ?Timestamp;
	};

	/// One ledger operation this canister made on a billing account. `block`
	/// is where the cycles left the account — where they reached it, for a
	/// reclaim; `amount` is what the other side was sent and `fee` what the
	/// ledger took on top.
	public type PaymentRecord = {
		id : Nat;
		subscription_id : SubscriptionId;
		kind : PaymentKind;
		amount : CyclesAmount;
		fee : CyclesAmount;
		block : Nat;
		at : Timestamp;
	};

	/// Which records `listPayments` answers: by id, from `start` on.
	public type ListPaymentsArgs = {
		/// The first id to answer; `null` for the oldest.
		start : ?Nat;
		/// At most this many records, and at least one; `null`, or more than
		/// the canister's page size (500), for a full page.
		limit : ?Nat;
	};

	/// A page of every engine's payment records, the oldest first.
	public type PaymentsPage = {
		records : [PaymentRecord];
		/// Where the next page starts; `null` once this one reached the
		/// newest record.
		next : ?Nat;
		/// The payments still waiting on the ledger, the oldest first, at most
		/// the page size of them. A record takes its intent's id once it lands,
		/// so a reader that kept a cursor past the oldest reads again from
		/// there.
		pending : [PaymentIntent];
	};

	public type ProviderAccrual = {
		subscription_id : SubscriptionId;
		node_id : Principal;
		provider : Principal;
		days : Nat;
		net : CyclesAmount;
		cycle_number : Nat;
		settles_at : Timestamp;
	};

	/// A payment that keeps failing to settle.
	public type SettlementAlert = {
		subscription_id : SubscriptionId;
		/// The billing cycle it settles; `null` for one no cycle owes: a
		/// proxy's top-up.
		cycle_number : ?Nat;
		/// The payment's own id, its record's once it lands. Always set; `opt`
		/// so a reader built for this interface still decodes an alert from a
		/// canister before it.
		payment_id : ?Nat;
		failures : Nat;
		last_error : Text;
		last_attempt_at : Timestamp;
		due_at : Timestamp;
	};

	public type BilledNodeArgs = {
		subscription_id : SubscriptionId;
		node_id : Principal;
	};

	// --- rollout switches ---

	/// Platform-wide switches a platform admin flips at runtime
	/// (`setFeatureFlags`); on when the stores are minted.
	public type FeatureFlags = {
		/// The machine's own verdict — `#Drained`, an unfunded check — parks
		/// the engine instead of deleting it: the cycle closes at the check
		/// it could not pay, the engine is halted (`#Frozen`: alive,
		/// unmanaged, the billing hold on its nodes released — the engine
		/// record still holds them) and the drain is recorded
		/// (`DeferredDeletion`) for an admin to decide — `adoptEngine` brings
		/// it back under billing, `executeDeferredDeletion` ends it. Explicit
		/// teardowns — the backend's delete, the buyer's cancel, an admin's
		/// force — delete whatever the flag says. Off: a drain deletes.
		deferred_delete : Bool;
	};

	/// An engine the machine has parked: drained under
	/// `FeatureFlags.deferred_delete` — its cycle closed at the check it could
	/// not pay, the row alive and unmanaged, the subnet halted — or the
	/// build fence's orphan, a subnet built for an engine record that had
	/// gone, whose `delete_engine` was refused and is retried. Dropped when
	/// the engine is adopted again or its subnet deleted.
	public type DeferredDeletion = {
		subscription_id : SubscriptionId;
		engine_id : EngineId;
		subnet_id : Principal;
		cause : DeletionCause;
		/// The instant of the drain, or of the refused `delete_engine`.
		deferred_at : Timestamp;
	};

	// --- proxies ---

	/// A proxy canister for an engine: created on an ordinary subnet, out of
	/// the engine's billing account, so the engine's canisters can make the
	/// cycle-bearing calls a cloud-engine subnet refuses to send. It draws
	/// more from the same account, as the allowance this canister keeps it
	/// at lets it (see `createProxy`). What it is made with is this
	/// canister's (`Proxies.INITIAL_CYCLES` and the rest), not the caller's.
	public type CreateProxyArgs = {
		engine_id : EngineId;
		/// The caller's name for the proxy, unique on the engine: a call
		/// repeated with it finishes the proxy the first one started, or
		/// answers with it.
		proxy_id : Text;
	};

	/// How far `createProxy` got. Each step is recorded as it lands, so a
	/// repeated call takes up where the last one stopped.
	public type ProxyState = {
		/// The ledger was asked to create the canister.
		#Creating;
		/// Created and funded; not known to be installed yet.
		#Created : { canister_id : Principal };
		/// Installed: it asks for its top-ups.
		#Ready : { canister_id : Principal };
	};

	public type EngineProxy = {
		engine_id : EngineId;
		proxy_id : Text;
		/// The subscription whose billing account tops the proxy up.
		subscription_id : SubscriptionId;
		state : ProxyState;
		/// What the proxy was created with; 0 for one this canister took over
		/// from the backend, which came with its cycles.
		initial_cycles : CyclesAmount;
		allowance : CyclesAmount;
		low_threshold : CyclesAmount;
		top_up_amount : CyclesAmount;
		/// The subnet whose canisters may call the proxy, as the NNS registry
		/// places them: its engine's. `null` for a proxy left from an earlier
		/// engine under the id, which only its controller calls.
		caller_subnet : ?Principal;
		/// The subnet the proxy was created on; `null` when the cycles minting
		/// canister chose it.
		subnet_id : ?Principal;
		/// When the hour the proxy's `allowance` counts against began — at
		/// its first top-up in it — and what its top-ups in it took from the
		/// billing account, fees included; `null` and 0 before the first.
		hour_started_at : ?Timestamp;
		sent_this_hour : CyclesAmount;
		/// What the proxy's top-ups took from the billing account, ledger fees
		/// included, a top-up the ledger could not deliver its fees alone; each
		/// has its `#ProxyTopUp` payment record. A top-up whose outcome is not
		/// known counts once the settlement pass learns it.
		drawn : CyclesAmount;
		created_by : Principal;
		/// Also the ledger's deduplication time for the create, so a repeated
		/// call cannot create a second canister.
		created_at : Timestamp;
	};

	/// A proxy as `listEngineProxyIds` names it to anyone on the engine: no amounts.
	public type EngineProxyId = {
		proxy_id : Text;
		canister_id : Principal;
	};

	public type DeleteProxyArgs = {
		engine_id : EngineId;
		proxy_id : Text;
	};

	public type ProxyTopUpArgs = {
		engine_id : EngineId;
		proxy_id : Text;
	};

	public type UpgradeProxyArgs = {
		engine_id : EngineId;
		proxy_id : Text;
	};

	/// How `upgradeProxies` left one proxy with a canister: `error` is why it
	/// does not run the uploaded wasm — a refused upgrade, for `upgradeProxy`
	/// to repeat, or a proxy created but not known to be installed, for a
	/// repeat of `createProxy` or a `deleteProxy` — `null` once it does.
	public type ProxyUpgrade = {
		engine_id : EngineId;
		proxy_id : Text;
		canister_id : Principal;
		error : ?Text;
	};

	/// `requestProxyTopUp`'s answer, for the proxy to report: what it was
	/// sent, or why it was sent nothing.
	public type ProxyTopUpResult = {
		#ok : CyclesAmount;
		#err : Text;
	};

	/// Where a rate came from: read off the exchange-rate canister, or set by
	/// a platform admin (`setRate`).
	public type RateSource = { #xrc; #set };

	/// Cycles a dollar buys: the rate every reader prices with, when the
	/// canister read it (or an admin set it), and from where.
	public type Rate = {
		cycles_per_usd : Nat;
		read_at : Timestamp;
		source : RateSource;
	};

	public type SetRateArgs = {
		cycles_per_usd : Nat;
	};

	/// Which rates `listRates` answers: by position in the history, from
	/// `start` back.
	public type ListRatesArgs = {
		/// The position of the newest rate to answer, counted from the first
		/// ever recorded (0); `null` for the newest.
		start : ?Nat;
		/// At most this many rates, and at least one; `null`, or more than
		/// the canister's page size (500), for a full page.
		limit : ?Nat;
	};

	/// A page of the rate history, the newest first.
	public type RatesPage = {
		rates : [Rate];
		/// Where the next, older page starts; `null` once this one reached
		/// the first rate recorded.
		next : ?Nat;
	};

	public type EngineError = {
		#NotFound;
		#Unauthorized;
		/// The caller is not a vetted node provider and may not set prices.
		#NotVetted;
		#AlreadyExists;
		/// The `(name, slug)` pair is already taken by another engine.
		/// Carries the composite key for diagnostics.
		#SlugConflict : Text;
		#BadRequest : Text;
		#ControllerError : Text;
		/// Illegal subscription transition; carries "from -> to".
		#InvalidTransition : Text;
		#Internal : Text;
	};

	public type Result<T> = { #ok : T; #err : EngineError };
};
