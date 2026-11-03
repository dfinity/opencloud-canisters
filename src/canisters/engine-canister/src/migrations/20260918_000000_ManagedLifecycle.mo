/// Migration 6 — the canister-managed lifecycle.
///
/// One step from the state production runs (the chain up to `AllInOne`) to
/// the managed lifecycle's. The billing stores were first drafted in a
/// `20260910_000000_CanisterBilling` step that never reached production and
/// is folded in here; the environments that had applied it were reinstalled.
///
///   * `SubscriptionState` gains `#Deleting { cause }`. moc refuses the
///     widening as an implicit upgrade (M0170: the element type of a mutable
///     `Map` is invariant), so every subscription row and transition-log
///     entry is re-emitted at the widened type, its state unchanged.
///   * The billing stores are minted empty: `engineQuotes`, `billingCycles`
///     + `openBillingCycles` (the canister-managed discriminator),
///     `paymentIntents` / `paymentRecords` + their id counter, the cycles
///     ledger pointer (`null`, so nothing bills until it is configured) and
///     the ledger fee at the default. Every existing subscription stays
///     backend-managed.
///   * The rollout switch is minted **on** (`featureFlags.deferred_delete`:
///     the machine's own `#Drained` verdicts stop short of the subnet;
///     explicit teardowns — the backend's delete, the buyer's cancel, an
///     admin's force — are made) with nothing recorded (`deferredDeletions`,
///     empty). Folded in here like the billing stores: this step had reached
///     no environment that was kept.
///
/// The MVP money rule this step first minted — `featureFlags.mvp`, the
/// `treasury` it paid to, and the `subaccount` its payouts carried — was
/// dropped again before the step reached production, and is folded out of it
/// the same way it was folded in. Production has none of this state to lose:
/// its stable baseline is still the pre-`ManagedLifecycle` chain, with no
/// payment store at all, so the maps are minted empty here at the narrower
/// `PaymentKind` and no payout the rule raised can exist. An environment that
/// *did* apply the wider shape (dev) is reinstalled rather than upgraded:
/// moc refuses the drop outright — M0170 on `paymentIntents` /
/// `paymentRecords` (the element type of a mutable `Map` is invariant, so a
/// narrowed `#Payout` is no more implicit than the widened
/// `SubscriptionState` above), M0169 on `treasury`, M0216 on `featureFlags`
/// — so such a deploy fails loudly at the compatibility check. It cannot
/// silently reroute a payout the rule had already opened to the treasury.
///
/// Reads the frozen `Subscriptions.V1SubscriptionStore` / `V1LogStore`
/// shapes and re-emits them at the current ones. Built with raw
/// `mo:core/Map` ops.
///
/// The payment stores are minted at the frozen `V1Payment*` shapes. They were
/// the live `Types` shapes until `20261006_000000_ProxyPayments` widened
/// `PaymentKind`, and had not changed since this step was applied: pinned
/// then, so that step reads what this one wrote. The quotes and billing
/// cycles are minted at the frozen `V1Quote` / `V1BillingCycle` the same way,
/// pinned when `20261009_000000_NodeTypeType4` widened `NodeType`.

import Map "mo:core/Map";
import Nat "mo:core/Nat";

import MarketplaceMigration "20260901_000000_Marketplace";
import SubscriptionsMigration "20260714_000000_Subscriptions";
import Billing "../Billing";
import Deferrals "../Deferrals";
import Ledger "../Ledger";
import Log "../Log";
import Subscriptions "../Subscriptions";
import Types "../Types";

module {

	public type V1QuotedNode = {
		node_id : Principal;
		provider : Principal;
		node_type : MarketplaceMigration.V1NodeType;
		dc : ?Text;
		price : MarketplaceMigration.V1Price;
	};

	public type V1Quote = {
		subscription_id : Nat;
		engine_id : Text;
		nodes : [V1QuotedNode];
		account : { owner : Principal; subaccount : Blob };
		required : Nat;
		expires_at : Int64;
		created_at : Int64;
		replica_version : Text;
		extra_subnet_admins : [Principal];
	};

	public type V1BilledNode = {
		node : V1QuotedNode;
		days : Nat;
		net : Nat;
		gross : Nat;
		joined_at : Int64;
		left_at : ?Int64;
		guaranteed_until : Int64;
		guaranteed_days_left : Nat;
	};

	public type V1BillingCycle = {
		subscription_id : Nat;
		cycle_number : Nat;
		started_at : Int64;
		ends_at : Int64;
		next_check_at : Int64;
		closed_at : ?Int64;
		nodes : [V1BilledNode];
		total_gross : Nat;
		total_net : Nat;
		fee_share : Nat;
	};

	public type V1PaymentKind = {
		#Payout : { cycle_number : Nat; node_id : Principal; provider : Principal };
		#Burn : { cycle_number : Nat };
		#Refund : { to : Principal };
	};

	public type V1PaymentIntent = {
		id : Nat;
		subscription_id : Nat;
		kind : V1PaymentKind;
		amount : Nat;
		fee : Nat;
		memo : Blob;
		created_at_time : Int64;
		at : Int64;
		attempts : Nat;
		last_error : ?Text;
		last_attempt_at : ?Int64;
	};

	public type V1PaymentRecord = {
		id : Nat;
		subscription_id : Nat;
		kind : V1PaymentKind;
		amount : Nat;
		fee : Nat;
		block : Nat;
		at : Int64;
	};

	public func migration(
		old : {
			var subscriptions : SubscriptionsMigration.V1SubscriptionStore;
			var transitionLog : SubscriptionsMigration.V1LogStore;
		}
	) : {
		var subscriptions : Subscriptions.Store;
		var transitionLog : Log.Store;
		var engineQuotes : Map.Map<Nat, V1Quote>;
		var billingCycles : Map.Map<Billing.Key, V1BillingCycle>;
		var openBillingCycles : Billing.OpenCycles;
		var paymentIntents : Map.Map<Nat, V1PaymentIntent>;
		var paymentRecords : Map.Map<Nat, V1PaymentRecord>;
		var nextPaymentId : Nat;
		var cyclesLedger : ?Principal;
		var ledgerFee : Types.CyclesAmount;
		var featureFlags : Types.FeatureFlags;
		var deferredDeletions : Deferrals.Store;
	} {
		let subscriptions = Map.empty<Types.SubscriptionId, Types.Subscription>();
		for ((id, sub) in Map.entries(old.subscriptions)) {
			Map.add(
				subscriptions,
				Nat.compare,
				id,
				{
					id = sub.id;
					engine_id = sub.engine_id;
					state = stateOf(sub.state);
					state_since = sub.state_since;
					created_at = sub.created_at;
				}
			);
		};

		let entries = Map.empty<Log.Key, Types.Transition>();
		for ((key, t) in Map.entries(old.transitionLog.entries)) {
			Map.add(
				entries,
				Log.compareKey,
				key,
				{
					seq = t.seq;
					at = t.at;
					from = switch (t.from) {
						case null null;
						case (?s) ?stateOf(s);
					};
					to = stateOf(t.to);
					reason = reasonOf(t.reason);
					caller = t.caller;
					note = t.note;
				}
			);
		};

		{
			var subscriptions = subscriptions;
			var transitionLog = {
				entries;
				nextSeq = old.transitionLog.nextSeq;
				archivedBefore = old.transitionLog.archivedBefore;
			};
			var engineQuotes = Map.empty<Nat, V1Quote>();
			var billingCycles = Map.empty<Billing.Key, V1BillingCycle>();
			var openBillingCycles = Map.empty<Types.SubscriptionId, Nat>();
			var paymentIntents = Map.empty<Nat, V1PaymentIntent>();
			var paymentRecords = Map.empty<Nat, V1PaymentRecord>();
			var nextPaymentId = 0;
			var cyclesLedger = null;
			var ledgerFee = Ledger.DEFAULT_FEE;
			var featureFlags = { deferred_delete = true };
			var deferredDeletions = Map.empty<Types.SubscriptionId, Types.DeferredDeletion>();
		};
	};

	func stateOf(s : SubscriptionsMigration.V1SubscriptionState) : Types.SubscriptionState {
		switch (s) {
			case (#Pending) #Pending;
			case (#ReadyToCreate) #ReadyToCreate;
			case (#Active) #Active;
			case (#Canceling) #Canceling;
			case (#Frozen) #Frozen;
			case (#Terminated { reason; at }) #Terminated({ reason = terminationOf(reason); at });
		};
	};

	func terminationOf(r : SubscriptionsMigration.V1TerminationReason) : Types.TerminationReason {
		switch (r) {
			case (#Cancelled) #Cancelled;
			case (#Deleted) #Deleted;
		};
	};

	func reasonOf(r : SubscriptionsMigration.V1TransitionReason) : Types.TransitionReason {
		switch (r) {
			case (#PaymentReceived) #PaymentReceived;
			case (#RenewalFailed) #RenewalFailed;
			case (#UserCanceled) #UserCanceled;
			case (#TimerExpiry) #TimerExpiry;
			case (#FreezeDeadline) #FreezeDeadline;
			case (#AdminOverride) #AdminOverride;
			case (#Backfill) #Backfill;
			case (#Created) #Created;
		};
	};
};
