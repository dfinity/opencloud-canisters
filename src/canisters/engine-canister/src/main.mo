/// engine-canister — actor + stable state + orchestration.
/// Storage logic lives in `Engines`/`Acl`/`Metadata`; auth in `Auth`;
/// downstream inter-canister call types in `Controller`.

import Array "mo:core/Array";
import Cycles "mo:core/Cycles";
import Error "mo:core/Error";
import HttpTypes "mo:http-types";
import IC "mo:core/InternetComputer";
import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Option "mo:core/Option";
import Prim "mo:⛔";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Set "mo:core/Set";
import Sha256 "mo:sha2/Sha256";
import Text "mo:core/Text";
import Time "mo:core/Time";
import Timer "mo:core/Timer";

import Acl "./Acl";
import ApiDoc "./ApiDoc";
import Auth "./Auth";
import Billing "./Billing";
import Claims "./Claims";
import Controller "./Controller";
import Deferrals "./Deferrals";
import EndedQuotes "./EndedQuotes";
import Engines "./Engines";
import ExcludedNodes "./ExcludedNodes";
import Halts "./Halts";
import Ingress "./Ingress";
import Ledger "./Ledger";
import Lifecycle "./Lifecycle";
import Log "./Log";
import Marketplace "./Marketplace";
import Members "./Members";
import Metadata "./Metadata";
import Metrics "./Metrics";
import NameSlugIndex "./NameSlugIndex";
import NodeChanges "./NodeChanges";
import NodeJoins "./NodeJoins";
import Operator "./Operator";
import Operators "./Operators";
import OperatorUpgrades "./OperatorUpgrades";
import Payments "./Payments";
import ProviderLinks "./ProviderLinks";
import Proxies "./Proxies";
import Purchases "./Purchases";
import Rates "./Rates";
import Registry "./Registry";
import RegistryMirror "./RegistryMirror";
import ReservationLimits "./ReservationLimits";
import ResourceLimits "./ResourceLimits";
import Slug "./Slug";
import Subaccounts "./Subaccounts";
import Subscriptions "./Subscriptions";
import Telemetry "./Telemetry";
import Types "./Types";
import Xrc "./Xrc";

// Persistence is managed by the enhanced-migration chain in
// `src/migrations/` (wired via `--enhanced-migration` + injected
// `--default-persistent-actors` in `icp.yaml`). Consequences:
//   * stable `var`s are declared WITHOUT initializers — their initial
//     values come from the migration chain (`Init` mints empty stores);
//   * there is no `schemaVersion` / `postupgrade` data-migration hook —
//     each schema change is a new dated file under `migrations/`;
//   * the actor body may still perform plain (non-async) state
//     assignment, which is how install args seed platform admins /
//     the engine controller below.
// See `README.md` (Persistence & migration) and the `migrating-motoko-actors`
// skill.
shared ({ caller = installer }) actor class EngineCanister(
	initArgs : {
		platform_admins : [Principal];
		engine_controller : ?Principal;
		/// The DNS load balancer's fixed identity. Re-applied on every
		/// install; a `null` leaves whatever is stored, so an upgrade that
		/// omits it is a no-op rather than a wipe.
		dns_lb_principal : ?Principal;
		/// Marketplace rows to write, only while the table is empty.
		initial_prices : ?[Types.AdminSetPriceArgs];
		/// The cycles ledger holding the per-subscription billing
		/// subaccounts. `null` leaves whatever is stored, so an upgrade
		/// that omits it is a no-op rather than a wipe.
		cycles_ledger : ?Principal;
		/// The rollout switches. `null` leaves whatever is stored — on when
		/// the stores are minted.
		feature_flags : ?Types.FeatureFlags;
	}
) = self {

	// Stable state — initial values supplied by the `Init` migration
	// (see `migrations/20260101_000000_Init.mo`), NOT by initializers.
	var engines : Engines.Store;
	var metadata : Metadata.Store;
	var acls : Acl.Store;
	var nameSlugIndex : NameSlugIndex.Store;
	var platformAdmins : Auth.PlatformAdmins;
	var engineController : ?Principal;

	// The DNS load balancer's principal — the only caller allowed to invoke
	// `getHttpGatewayConfigBySubnet`, which proxies an engine's base domains +
	// DNS API key out of that engine's engine-operator. Added by the
	// `AddDnsLbPrincipal` migration, minted `null`, so the read is closed
	// until a principal is recorded.
	var dnsLbPrincipal : ?Principal;

	// Subscription state — supplied by the
	// `20260714_000000_Subscriptions` migration. `nextSubscriptionId` is
	// the monotonic id counter; the migration backfills subscriptions for
	// existing engines and leaves it at the next free id.
	var subscriptions : Subscriptions.Store;
	var subscriptionsByEngine : Subscriptions.ByEngine;
	var transitionLog : Log.Store;
	var nextSubscriptionId : Types.SubscriptionId;

	// Marketplace state — supplied by the `20260901_000000_Marketplace`
	// migration. `prices` is the single flat price table (keyed by
	// `"[provider,]type[,dc]"`); `vettedProviders` the set of principals
	// allowed to set their own prices; `networkFee` the fraction added to
	// a net price to get gross, changeable by a platform admin.
	var prices : Marketplace.Prices;
	var vettedProviders : Marketplace.VettedProviders;
	var networkFee : Types.NetworkFee;

	// Canister-managed billing state — supplied by the
	// `20260918_000000_ManagedLifecycle` migration, all empty. A
	// subscription is canister-managed iff it has an open billing cycle or a
	// live quote (`Lifecycle.isManaged`); a live row with neither is an
	// engine nothing bills, `#Active` until it is deleted.
	var engineQuotes : Billing.Quotes;
	var billingCycles : Billing.Cycles;
	var openBillingCycles : Billing.OpenCycles;
	var paymentIntents : Payments.Intents;
	var paymentRecords : Payments.Records;
	var nextPaymentId : Nat;
	var cyclesLedger : ?Principal;
	// Platform-admin-managed allowlist of payment canisters that may
	// activate an engine once they have funded it; from the
	// `20261012_000000_PaymentCanisters` migration, minted empty.
	var ledgerFee : Types.CyclesAmount;

	// The rollout switches and the engines `deferred_delete` parks —
	// supplied by the same migration: the flag on, nothing parked.
	var featureFlags : Types.FeatureFlags;
	var deferredDeletions : Deferrals.Store;

	// The proxies engines make their cycle-bearing calls through, and the wasm
	// `createProxy` installs — supplied by the `20261005_000000_Proxies` migration, both
	// empty — and the subnet it creates them on, `null` from the
	// `20261008_000000_ProxyCallerSubnet` migration. `proxyWasm` and
	// `proxySubnet` are reassigned (`setProxyWasm`, `setProxySubnet`), so they
	// reach the service as accessors.
	var proxies : Proxies.Store;
	var proxyWasm : ?Blob;
	var proxySubnet : ?Principal;

	// The payments' block index — block → record — built by the
	// `20261006_000100_BillingHistory` migration from the payments there were,
	// and kept by the payment service as records land.
	var paymentRecordBlocks : Payments.RecordBlocks;

	// Each engine's halt line (`setHaltDays`) — supplied by the
	// `20261022_000000_HaltDays` migration, empty: no engine is halted by the
	// canister until a line is drawn for it.
	var haltDays : Halts.Store;

	// The engines' operators — supplied by the `20261027_000100_OperatorInstall`
	// migration: no wasm, so none is installed until one is uploaded
	// (`setOperatorWasm`), and no creation in flight. The
	// `20261111_000000_OperatorPlatformAdmin` migration split off the platform
	// admin new operators get (`setOperatorPlatformAdmin`): the uploader in
	// place, or none. Both are reassigned, so they reach the service as an
	// accessor; it installs nothing until both are set.
	var operatorWasm : ?Blob;
	var operatorPlatformAdmin : ?Principal;
	var operatorCreations : Operators.Creations;

	// The inference settings new operators are installed with, from the
	// `20261103_000000_OperatorInference` migration; the backend sets them.
	var operatorInference : Operators.Inference;

	// The roll-out of the operator wasm in place to the operators already
	// installed (`OperatorUpgrades.mo`), and what each was last found running
	// — supplied by the `20261109_000000_OperatorRollout` migration: off, so
	// no operator is upgraded until a platform admin turns it on
	// (`setOperatorRollout`). `operatorRollout` is reassigned, so it reaches
	// the service as an accessor.
	var operatorRollout : OperatorUpgrades.Rollout;
	var operatorChecks : OperatorUpgrades.Checks;

	// The operators a pass set aside after their upgrade failed, so it goes
	// on to the others (`OperatorUpgrades.SetAside`) — supplied, empty, by the
	// `20261113_153348_OperatorSetAside` migration.
	var operatorSetAsides : OperatorUpgrades.SetAsides;

	// The cycles/USD rate and its history (`Rates.mo`), and the exchange-rate
	// canister the canister reads it off — supplied by the
	// `20261026_000000_Rates` migration: no rate, and no XRC until a platform
	// admin names one (`setExchangeRateCanister`).
	var rates : Rates.Store;
	var exchangeRateCanister : ?Principal;

	// The canister's copy of the registry's node, operator, subnet, API
	// boundary node and datacenter records (`RegistryMirror.mo`) — supplied
	// by the `20261027_000000_RegistryCopy` migration, empty at version 0:
	// the registry sync fills it.
	var registryCopy : RegistryMirror.Store;

	// The zone each engine's platform domain lives under — supplied by the
	// `20261027_000200_PlatformBaseDomain` migration, `null`: no
	// `platform_domain` is reported until the backend sets it
	// (`setPlatformBaseDomain`).
	var platformBaseDomain : ?Text;

	// What one owner's own reservations may hold, and how often they may
	// cancel one and reserve again — supplied by the
	// `20261030_000100_ReservationLimits` migration; a platform admin's
	// setting (`setReservationLimits`).
	var reservationLimits : Types.ReservationLimits;

	// The most new reservations all users together make within an hour,
	// `null` for no such cap — supplied by the
	// `20261117_082429_UsersReservationCap` migration,
	// `ReservationLimits.USERS_PER_WINDOW`; a platform admin's setting
	// (`setUsersReservationCap`).
	var usersReservationCap : ?Nat;

	// The members each engine's operator last reported (`reportMembers`), and
	// who is on which engine, for `listMyEngines` — supplied by the
	// `20261030_000200_MemberCache` migration, empty: until an operator
	// reports, a principal is listed only the engines it owns.
	var memberCache : Members.Store;

	// The prices a provider sets for one customer's nodes
	// (`setCustomerPrice`) — supplied by the `20261103_000100_CustomerPrices`
	// migration, empty: until a provider sets one, every node prices off the
	// public table.
	var customerPrices : Marketplace.CustomerPrices;

	// The console principals node providers linked to themselves
	// (`linkProviderPrincipal`) — supplied by the
	// `20261222_000000_ProviderLinks` migration, empty: until a provider
	// links one, only its own principal acts for it.
	var providerLinks : ProviderLinks.Store;

	// What each `buyEngine` did with the cycles it took (`Purchases`) —
	// supplied by the `20261111_000100_EnginePurchases` migration: none.
	var purchases : Purchases.Store;

	// Where `returnUnspent` sends what an ended engine left on its billing
	// account (`setReturnAccount`) — supplied by the
	// `20261113_000000_UnspentReturns` migration, `null`: nothing is returned
	// until a platform admin names one.
	var returnAccount : ?Types.LedgerAccount;

	// Services — each binds the state slice it owns once, here, so the
	// endpoints below call `engineService.get(id)` rather than threading
	// four stores through every call. Declared AFTER the stable vars they
	// close over (moc rejects a forward reference, M0016).
	//
	// Binding a store by value is safe precisely because these stores are
	// never reassigned — they are `mo:core/Map`s mutated in place, which
	// is what the M0244 "never reassigned" warnings on the vars above are
	// telling us. The actor body re-runs after the migration chain on
	// every upgrade, so each service is rebuilt over the migrated stores.
	//
	// The two REASSIGNED scalars (`networkFee`, `nextSubscriptionId`) are
	// the exception and must NOT be captured by value — they are passed
	// as accessor closures so a service always reads the live value.
	transient let aclService = Acl.Service(acls);
	transient let metadataService = Metadata.Service(metadata);
	transient let nameSlugService = NameSlugIndex.Service(nameSlugIndex);
	transient let memberService = Members.Service(memberCache);
	transient let engineService = Engines.Service(engines, aclService, metadataService, nameSlugService, memberService);
	transient let authService = Auth.Service(platformAdmins, acls, func() : Principal = Principal.fromActor(self));
	transient let logService = Log.Service(transitionLog);
	transient let subscriptionService = Subscriptions.Service(
		subscriptions,
		subscriptionsByEngine,
		logService,
		func() : Types.SubscriptionId {
			let id = nextSubscriptionId;
			nextSubscriptionId += 1;
			id;
		}
	);
	transient let marketplaceService = Marketplace.Service(
		prices,
		customerPrices,
		vettedProviders,
		func() : Types.NetworkFee = networkFee
	);
	transient let providerLinkService = ProviderLinks.Service(providerLinks);
	transient let billingService = Billing.Service(billingCycles, openBillingCycles, engineQuotes);
	transient let paymentService = Payments.Service(
		paymentIntents,
		paymentRecords,
		paymentRecordBlocks,
		func() : Nat {
			let id = nextPaymentId;
			nextPaymentId += 1;
			id;
		}
	);
	transient let deferralService = Deferrals.Service(deferredDeletions);
	transient let haltService = Halts.Service(haltDays);
	transient let rateService = Rates.Service(rates);
	transient let registryMirror = RegistryMirror.Service(registryCopy);
	transient let excludedNodes = ExcludedNodes.Service();
	transient let writeClaims = Claims.Service(subscriptionService);
	// What `/metrics` and `/logs` serve (`http_request`); every line the
	// canister logs goes through it.
	transient let telemetry = Telemetry.Service(func() : Types.Timestamp = Int.toInt64(Time.now()));

	/// The engine controller, each call to it counted by method and outcome.
	private func requireController() : Types.Result<Controller.Shell> {
		Controller.require(engineController, func(method : Controller.Method, ok : Bool) = telemetry.controllerCall(Controller.methodName(method), ok));
	};

	/// The cycles ledger, or why there is none: the ledger accessor of both
	/// services below, declared ahead of them since moc rejects a forward use
	/// (M0016).
	private func requireLedger() : Types.Result<Ledger.Ledger> {
		switch (cyclesLedger) {
			case (?p) #ok(Ledger.at(p));
			case null #err(#BadRequest("cycles ledger not configured"));
		};
	};

	// How many purchases still owe their cycles back: counted from
	// `purchases` the first time it is asked (an upgrade forgets it), then
	// kept as returns are recorded and land. Almost always 0, so a
	// reservation's hold check — run for every pending reservation by the
	// free-node lists, queries included — reads no purchase at all.
	transient var owedReturns : ?Nat = null;

	/// [Purchases.owedReturn], read only while some return is owed.
	private func owedReturnOf(id : Types.SubscriptionId) : ?{
		nodes : [Principal];
		amount : Nat;
		returns : Nat;
	} {
		let count = switch (owedReturns) {
			case (?c) c;
			case null {
				let c = Purchases.owed(purchases).size();
				owedReturns := ?c;
				c;
			};
		};
		if (count == 0) null else Purchases.owedReturn(purchases, id);
	};

	/// One return more owed (`+1`), or one fewer once it landed (`-1`).
	private func noteOwedReturns(delta : Int) {
		switch (owedReturns) {
			case (?c) owedReturns := ?(if (delta > 0) c + 1 else if (c > 0) Nat.sub(c, 1) else 0);
			case null ();
		};
	};

	// The canister-managed lifecycle. `engineController`, `cyclesLedger`,
	// `ledgerFee` and `featureFlags` are reassigned, so they reach it as
	// accessors.
	transient let lifecycle = Lifecycle.Service(
		engineService,
		subscriptionService,
		billingService,
		paymentService,
		deferralService,
		marketplaceService,
		haltService,
		telemetry,
		{
			controller = requireController;
			ledger = requireLedger;
			ledgerFee = func() : Types.CyclesAmount = ledgerFee;
			flags = func() : Types.FeatureFlags = featureFlags;
			owedReturn = func(id : Types.SubscriptionId) : ?{
				nodes : [Principal];
				amount : Nat;
				returns : Nat;
			} = owedReturnOf(id);
			self = func() : Principal = Principal.fromActor(self);
			now = func() : Types.Timestamp = Int.toInt64(Time.now());
		}
	);
	transient let proxyService = Proxies.Service(
		proxies,
		lifecycle,
		paymentService,
		telemetry,
		{
			ledger = requireLedger;
			ledgerId = func() : ?Principal = cyclesLedger;
			ledgerFee = func() : Types.CyclesAmount = ledgerFee;
			wasm = func() : ?Blob = proxyWasm;
			subnet = func() : ?Principal = proxySubnet;
			self = func() : Principal = Principal.fromActor(self);
			now = func() : Types.Timestamp = Int.toInt64(Time.now());
		}
	);
	transient let operatorService = Operators.Service(
		operatorCreations,
		engineService,
		aclService,
		subscriptionService,
		{
			controller = requireController;
			wasm = func() : ?Operators.Wasm = switch (operatorWasm, operatorPlatformAdmin) {
				case (?wasm, ?platform_admin) ?{ wasm; platform_admin };
				case _ null;
			};
			inference = func() : Operators.Inference = operatorInference;
			self = func() : Principal = Principal.fromActor(self);
			now = func() : Int = Time.now();
		}
	);

	// The SHA-256 of `operatorWasm`, worked out once per canister version and
	// set with each upload: the roll-out holds every operator's module hash
	// against it.
	transient var operatorWasmHash : ?Blob = null;

	func operatorUpload() : ?OperatorUpgrades.Upload {
		let ?wasm = operatorWasm else return null;
		let hash = switch (operatorWasmHash) {
			case (?hash) hash;
			case null {
				let hash = Sha256.fromBlob(#sha256, wasm);
				operatorWasmHash := ?hash;
				hash;
			};
		};
		?{ wasm; hash };
	};

	transient let operatorUpgradeService = OperatorUpgrades.Service(
		operatorChecks,
		operatorSetAsides,
		operatorCreations,
		engineService,
		{
			upload = operatorUpload;
			rollout = func() : OperatorUpgrades.Rollout = operatorRollout;
			inference = func() : Operators.Inference = operatorInference;
			self = func() : Principal = Principal.fromActor(self);
			now = func() : Types.Timestamp = Int.toInt64(Time.now());
		}
	);

	// Fallback engine-controller (shell canister id) used when the
	// installer doesn't supply one via `initArgs.engine_controller`.
	// Matches the shell canister deployed alongside this canister on
	// staging; can be overridden at any time via `setEngineController`.
	transient let DEFAULT_ENGINE_CONTROLLER : Principal = Principal.fromText("si2b5-pyaaa-aaaaa-aaaja-cai");

	// Install-arg seeding. Plain (non-async) assignment is permitted in
	// the actor body under `--enhanced-migration`. Idempotent: the
	// installer + configured platform admins are (re)added over whatever
	// the migration chain produced; the engine controller falls back to
	// the default when the installer supplies none.
	//
	// NOTE: on an upgrade this overlays the *migrated* state — it never
	// wipes admins added at runtime, since `addPlatformAdmin` only
	// inserts. `engineController` is only reset from init args, so a
	// later `setEngineController` survives upgrades as long as init args
	// leave it `null` (staging/prod pass `null` on upgrade).
	authService.addPlatformAdmin(installer);
	for (p in initArgs.platform_admins.vals()) {
		authService.addPlatformAdmin(p);
	};
	engineController := switch (initArgs.engine_controller) {
		case (?p) ?p;
		case null switch (engineController) {
			case (?existing) ?existing;
			case null ?DEFAULT_ENGINE_CONTROLLER;
		};
	};
	// Same shape, minus a default: there is no sensible fallback identity for
	// the DNS load balancer, so an unset arg leaves the read closed.
	switch (initArgs.dns_lb_principal) {
		case (?p) dnsLbPrincipal := ?p;
		case null ();
	};
	switch (initArgs.cycles_ledger) {
		case (?p) {
			// A proxy creation whose outcome is unknown, and a payment still
			// waiting, are sent again to the ledger that holds their
			// deduplication history; a payment recorded names its block.
			if (cyclesLedger != ?p and (proxyService.anyCreating() or paymentService.anyWaiting() or paymentService.anyRecorded())) {
				Runtime.trap("engine-canister: the cycles ledger cannot change while a proxy's creation is unresolved or a payment is waiting, nor once a payment is recorded");
			};
			cyclesLedger := ?p;
		};
		case null ();
	};
	switch (initArgs.feature_flags) {
		case (?f) featureFlags := f;
		case null ();
	};

	// Guarded on the table being empty, not on the arg being absent: the deploy
	// re-sends these on every upgrade, and providers own their own rows.
	switch (initArgs.initial_prices) {
		case null ();
		case (?seeds) {
			if (marketplaceService.isEmpty()) {
				// Not `now()`: declared below, and moc rejects the forward use (M0016).
				let seededAt = Int.toInt64(Time.now());
				for (seed in seeds.vals()) {
					switch (
						marketplaceService.setPrice(
							seed.node_type,
							seed.dc,
							seed.provider,
							seed.net_cycles,
							seededAt
						)
					) {
						case (#ok _) ();
						case (#err e) Runtime.trap(
							"engine-canister: invalid initial_prices row "
							# marketplaceService.key(seed.node_type, seed.dc, seed.provider)
							# ": " # debug_show (e)
						);
					};
				};
			};
		};
	};

	// --- helpers ---

	private func now() : Types.Timestamp = Int.toInt64(Time.now());

	// --- subscription transition orchestration ---

	/// Platform-admin gate + load for `reactivateSubscription`.
	private func loadForTransition(caller : Principal, id : Types.SubscriptionId) : Types.Result<Types.Subscription> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		switch (subscriptionService.get(id)) {
			case null #err(#NotFound);
			case (?sub) #ok(sub);
		};
	};

	/// Halt/unhalt the subscription's engine subnet via the controller.
	/// Called controller-first by the halt and resume of a billed engine
	/// (its halt line, [holdHaltLine], and `reactivateSubscription`; persist
	/// only on `#ok`); no-op when the engine has no subnet or is gone. The
	/// one other halt is a drain's, of an engine nothing pays for
	/// (`Lifecycle.freeze`), which adoption undoes. Idempotent at the shell
	/// (`is_halted` is set-to-value).
	private func haltSubnetForSubscription(sub : Types.Subscription, halted : Bool) : async* Types.Result<()> {
		let subnetId = switch (engineService.get(sub.engine_id)) {
			case (?{ subnet_id = ?sid }) sid;
			case _ return #ok(()); // engine gone, or no subnet yet: nothing to halt
		};
		await* Controller.updateSubnet(requireController(), subnetId, null, ?halted);
	};

	/// Ensure the engine has a live `#Active` subscription, minting one if
	/// it doesn't. Keyed off whether a subscription actually exists for
	/// the engine (not the engine's `subscription_id` field), so it is
	/// correct across all callers:
	///   * fresh `createEngine` / seed → no subscription yet → mint;
	///   * resumed `createEngine` (crash retry) → subscription present →
	///     no-op;
	///   * re-`backfillEngine` after a `hardDeleteEngine` (which drops the
	///     subscription) → the engine's stale `subscription_id` points at
	///     a gone subscription → re-mint.
	/// `mint` allocates the next id and seeds a `#Created` genesis log
	/// entry; linking it onto the engine stays here, since that write
	/// crosses into the engine store.
	private func ensureSubscription(engine : Types.Engine, caller : Principal) {
		switch (subscriptionService.forEngine(engine.id)) {
			case (?_) (); // a live subscription already exists
			case null {
				let id = subscriptionService.mint(engine.id, #Active, caller, now());
				ignore engineService.linkSubscription(engine.id, id);
			};
		};
	};

	// --- lifecycle ---

	public shared ({ caller }) func createEngine(
		owner : Principal,
		args : Types.CreateEngineArgs
	) : async Types.Result<Types.Engine> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);

		// A record already under the id is a create to resume — an attempt
		// that persisted it and lost its reply, retried under the same id —
		// only while it is live and its row the untracked `#Active` this
		// method mints. Any other is not this call's to build a subnet for: a
		// deleted engine, a reservation, an engine the canister bills or has
		// parked.
		let preexisting = switch (engineService.get(args.id)) {
			case null false;
			case (?existing) {
				if (not resumableCreate(existing)) return #err(#AlreadyExists);
				true;
			};
		};

		// A fresh create holds its nodes from the free-node check until the
		// call ends, as a reserve or a join holds theirs, so no other engine
		// takes them while the controller builds; its record holds them from
		// the moment it is persisted, too. A resume holds nothing: its own
		// record already holds the nodes, and would refuse them as another
		// engine's.
		if (not preexisting) {
			switch (lifecycle.hold(args.node_ids, null)) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};
		};
		try { await* createHeld(owner, args, caller, preexisting) } finally {
			if (not preexisting) lifecycle.releaseHolds(args.node_ids);
		};
	};

	/// The rest of a create, its nodes held: persist the record and its row
	/// (idempotent by id, so an attempt that loses its reply leaves a
	/// subnet-less record a retry resumes), then build the subnet under the
	/// row's claim. The claim refuses a concurrent attempt under the same id
	/// rather than racing it, and keeps the legacy deletes off the record
	/// while the controller builds. A failed build — refused or rejected —
	/// takes a fresh create's record and row with it, so nothing holds its
	/// nodes for a subnet that does not exist; a resume keeps what an earlier
	/// attempt persisted, for the next retry.
	private func createHeld(
		owner : Principal,
		args : Types.CreateEngineArgs,
		caller : Principal,
		preexisting : Bool
	) : async* Types.Result<Types.Engine> {
		let persisted = switch (engineService.persistNew(owner, args)) {
			case (#err e) return #err(e);
			case (#ok(engine)) engine;
		};

		// Mint the engine's subscription (idempotent on a resumed create).
		ensureSubscription(persisted, caller);
		// Re-read so the returned engine carries `subscription_id`.
		let engine = switch (engineService.get(persisted.id)) {
			case (?e) e;
			case null persisted;
		};

		// Resume short-circuit: prior attempt already stamped the subnet.
		switch (engine.subnet_id) {
			case (?_) return #ok(engine);
			case null ();
		};

		let claimed = switch (writeClaims.claimEngine(engine.id)) {
			case (#err e) {
				if (not preexisting) rollbackFreshCreate(engine.id);
				return #err(e);
			};
			case (#ok c) c;
		};
		try {
			let built = await* Controller.createEngine(
				requireController(),
				{
					node_ids = args.node_ids;
					subnet_admins = engineService.subnetAdminsForController(engine.id, args.extra_subnet_admins);
					replica_version_id = args.replica_version;
					resource_limits = args.resource_limits;
				}
			);
			switch (built) {
				case (#err e) {
					if (not preexisting) rollbackFreshCreate(engine.id);
					#err(e);
				};
				case (#ok sid) engineService.stampSubnet(engine.id, sid);
			};
		} finally { writeClaims.releaseEngine(claimed) };
	};

	/// Whether `existing` is a create `createEngine` may resume: live, and its
	/// row, if it has one, the `#Active` the method mints, which the canister
	/// neither bills nor has parked (`Lifecycle.isTracked`). A drain leaves a
	/// plain `#Active` with no open cycle too, but that record is the
	/// machine's, not a create's.
	private func resumableCreate(existing : Types.Engine) : Bool {
		if (Option.isSome(existing.deleted_at)) return false;
		switch (subscriptionService.forEngine(existing.id)) {
			case null true;
			case (?{ state = #Active; id }) not lifecycle.isTracked(id);
			case (?_) false;
		};
	};

	/// Hard-remove what a fresh create persisted once its build failed:
	/// record, metadata, ACL, `(name, slug)` reservation, and the linked
	/// subscription + log. Mirrors `hardDeleteEngine`; idempotent.
	private func rollbackFreshCreate(id : Types.EngineId) {
		engineService.hardDelete(id);
		subscriptionService.dropForEngine(id);
	};

	/// Delete an engine: its owner (the record's `owner`, as the console
	/// signs for them), or a platform admin (the backend, for support). Both
	/// take the same path below. An owner deleting their own unpaid
	/// reservation has cancelled it, and it counts toward the cooldown
	/// `reservationLimits` sets as `cancelQuote` does; a platform admin's
	/// delete does not.
	public shared ({ caller }) func deleteEngine(id : Types.EngineId) : async Types.Result<Types.Engine> {
		let engine = switch (engineService.get(id)) {
			case (?e) e;
			case null return #err(#NotFound);
		};
		let admin = authService.isPlatformAdmin(caller);
		if (not admin and not Auth.isRecordOwner(caller, engine)) {
			return #err(#Unauthorized);
		};

		// Idempotent: already soft-deleted.
		switch (engine.deleted_at) {
			case (?_) return #ok(engine);
			case null ();
		};
		let claimed = switch (writeClaims.claimEngine(id)) {
			case (#err e) return #err(e);
			case (#ok c) c;
		};
		try {
			// The owner's delete, for every kind of engine, whether the owner
			// calls or the backend does as a platform admin. A row the canister
			// bills goes through the managed teardown, so the delete
			// settles its cycle: guarantees paid at once, the cycle closed
			// into intents, the nodes released, the row terminated
			// `#Deleted`. A refused `delete_engine` leaves the row in
			// `#Deleting` for the periodic pass to retry, and calling again
			// retries it. `deferred_delete` never holds it back: the subnet
			// goes. An engine nothing bills — free, voucher, or parked by a
			// drain — takes the plain path below, which also clears a parked
			// engine's record.
			switch (managedRowOf(engine.id)) {
				case (?sub) {
					switch (await* lifecycle.teardown(sub, #Deleted)) {
						case (#err e) return #err(e);
						case (#ok _) ();
					};
					// A `#Pending` row ends at once, its records left for the
					// tick pass to remove; uncounted, deleting would be a way
					// round the cooldown on the next reservation.
					switch (sub.state) {
						case (#Pending) if (not admin) ReservationLimits.noteCancel(reservationCancels, reservationLimits, caller, now());
						case _ ();
					};
					switch (engineService.get(id)) {
						case (?e) #ok(e);
						case null #err(#NotFound);
					};
				};
				case null {
					// If the subnet exists, tear it down first. Only stamp
					// `deleted_at` on controller success so a failure leaves
					// the row alive for retry — tightens vs. the current
					// backend which soft-deletes regardless.
					switch (await* Controller.deleteEngine(requireController(), ?engine)) {
						case (#err e) return #err(e);
						case (#ok()) ();
					};
					let deleted = engineService.softDelete(id);
					// Terminate the linked subscription (`#Deleted`).
					// Idempotent: a subscription already terminal is left
					// as-is. A drain's record goes with the engine.
					subscriptionService.terminateForEngine(id, caller, now());
					dropParkedRecordOf(id);
					deleted;
				};
			};
		} finally { writeClaims.releaseEngine(claimed) };
	};

	/// A parked engine's record is dropped with the engine: the plain
	/// delete ends a drained row without the machine. A hard delete never
	/// reaches one ([isTrackedEngine]).
	private func dropParkedRecordOf(engineId : Types.EngineId) {
		switch (subscriptionService.idForEngine(engineId)) {
			case (?sid) deferralService.drop(sid);
			case null ();
		};
	};

	/// The engine's subscription, if the canister manages it — on a live
	/// quote or in an open billing cycle, `Lifecycle.isManaged`. What decides
	/// whether an engine write takes the managed path or the plain one: a
	/// reservation's quote holds its nodes as a cycle does, and only the
	/// managed teardown drops it.
	private func managedRowOf(engineId : Types.EngineId) : ?Types.Subscription {
		switch (subscriptionService.forEngine(engineId)) {
			case (?sub) if (lifecycle.isManaged(sub.id)) ?sub else null;
			case null null;
		};
	};

	/// Whether the canister bills the engine's subscription — on a quote or in
	/// an open cycle — or has parked it: `Lifecycle.isTracked`. Neither a
	/// backfill nor a hard delete may touch such an engine's record.
	private func isTrackedEngine(engineId : Types.EngineId) : Bool {
		switch (subscriptionService.idForEngine(engineId)) {
			case (?subId) lifecycle.isTracked(subId);
			case null false;
		};
	};

	// --- reads ---

	/// The agent-facing API guide (service-discoverability layer 3):
	/// the semantics the candid types cannot express, as markdown.
	/// Public on purpose — an agent reads it before it can prove a role.
	public query func getApiDoc() : async Text {
		ApiDoc.text();
	};

	public shared query ({ caller }) func listAllEngines() : async Types.Result<[Types.Engine]> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok(engineService.all());
	};

	/// Every node a new engine or a join would be refused as held
	/// (`Lifecycle.heldNodeIds`), each once. With `rejoining`, as that
	/// engine's own membership change is judged: less the nodes it holds for
	/// itself — on its own reservation, or removed inside their guarantee.
	/// An engine with no subscription holds nothing for itself. Platform
	/// admin: what the backend leaves out of the nodes it offers, so it never
	/// offers one the canister would refuse.
	public shared query ({ caller }) func listHeldNodeIds(rejoining : ?Types.EngineId) : async Types.Result<[Principal]> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		let own = switch (rejoining) {
			case null null;
			case (?engineId) subscriptionService.idForEngine(engineId);
		};
		#ok(lifecycle.heldNodeIds(own));
	};

	/// The nodes a new engine can take: the registry copy's free nodes
	/// (`RegistryMirror.freeNodes`) less every node held here
	/// (`Lifecycle.heldNodeIds`) and every node the backend keeps out
	/// ([ExcludedNodes]), so never one a create or a join would refuse.
	/// With `rejoining`, as that engine's own membership change sees them,
	/// as `listHeldNodeIds`. `null` until the copy has caught up with the
	/// registry. Open to anyone, as the registry is; `rejoining` only to the
	/// engine's owner and admins. As a query only (`QUERY_ONLY`).
	public shared query ({ caller }) func listAvailableNodes(rejoining : ?Types.EngineId) : async Types.Result<?Types.AvailableNodes> {
		if (IC.isReplicated()) return #err(QUERY_ONLY);
		let unavailable = switch (unavailableTo(caller, rejoining)) {
			case (#err e) return #err(e);
			case (#ok u) u;
		};
		if (not registryMirror.caughtUp()) return #ok(null);
		switch (registryMirror.freeNodes(unavailable)) {
			case null #ok(null);
			case (?nodes) #ok(?{ nodes; registry_version = registryMirror.version() });
		};
	};

	/// `listAvailableNodes` a page at a time, in a fixed order: 100 nodes at
	/// most, then `next` to start the following page at. The whole list runs
	/// to about 200 KB on mainnet, more than some readers take in one reply.
	/// Each page is read afresh, so a node can change hands between two
	/// pages. Same gates, and the same `null` until the copy has caught up.
	public shared query ({ caller }) func listAvailableNodesPage(args : Types.ListAvailableNodesPageArgs) : async Types.Result<?Types.AvailableNodesPage> {
		if (IC.isReplicated()) return #err(QUERY_ONLY);
		let unavailable = switch (unavailableTo(caller, args.rejoining)) {
			case (#err e) return #err(e);
			case (#ok u) u;
		};
		if (not registryMirror.caughtUp()) return #ok(null);
		switch (registryMirror.freeNodesPage(unavailable, args.start, args.limit)) {
			case null #ok(null);
			case (?page) #ok(?{ page with registry_version = registryMirror.version() });
		};
	};

	/// The nodes of the types offered to new engines that are already part
	/// of an engine: the members of every live engine's subnet off the
	/// registry copy, in `listAvailableNodes`' shape. A reservation's nodes
	/// are not listed: it has no subnet, and nothing of one never built is
	/// public ([hiddenFrom]). `null` until the copy has caught up. Open to
	/// anyone, as a query only (`QUERY_ONLY`).
	public query func listTakenNodes() : async Types.Result<?Types.AvailableNodes> {
		if (IC.isReplicated()) return #err(QUERY_ONLY);
		if (not registryMirror.caughtUp()) return #ok(null);
		let subnetIds = Array.filterMap<Types.Engine, Principal>(
			engineService.all(),
			func(engine) = if (Option.isNull(engine.deleted_at)) engine.subnet_id else null
		);
		#ok(?{ nodes = registryMirror.subnetNodes(subnetIds); registry_version = registryMirror.version() });
	};

	/// Replace the backend's report of the free nodes kept out of the offers
	/// ([ExcludedNodes]). Platform-admin only.
	public shared ({ caller }) func setExcludedNodes(nodes : [Types.ExcludedNode]) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		excludedNodes.set(nodes, now());
		#ok(());
	};

	/// The free nodes kept out of the offers now, and why: left out of
	/// `listAvailableNodes` and refused to `quoteEngine` and
	/// `changeEngineNodes`. Open to anyone.
	public query func getExcludedNodes() : async Types.ExcludedNodes {
		excludedNodes.current(now());
	};

	/// How far the registry copy has got: cheap, for a reader that keeps its
	/// own view of the copy to poll before it reads the copy again. Open to
	/// anyone.
	public query func registryCopyStatus() : async Types.RegistryCopyStatus {
		registryMirror.status();
	};

	/// Every subnet the registry lists, with its members, admins, halt,
	/// replica version and routing-table ranges; every datacenter; and the
	/// NNS subnet: the backend's view of the registry, read off the copy.
	/// `null` until the copy has caught up. Open to anyone, as the registry
	/// is, as a query only (`QUERY_ONLY`).
	public query func getRegistrySubnets() : async Types.Result<?Types.RegistrySubnets> {
		if (IC.isReplicated()) return #err(QUERY_ONLY);
		if (not registryMirror.caughtUp()) return #ok(null);
		switch (registryMirror.subnets()) {
			case (#ok view) #ok(?view);
			case (#err reason) #err(#Internal(reason));
		};
	};

	/// Every registry node with a usable address, with its operator's
	/// provider and datacenter and the subnet it is in, a page at a time
	/// (`RegistryMirror.nodesPage`): 100 nodes when `limit` is `null`, 1,000
	/// at most. A reader that wants one registry version checks each page's
	/// `registry_version`. `null` until the copy has caught up. Open to
	/// anyone, as a query only (`QUERY_ONLY`).
	public query func getRegistryNodes(args : Types.GetRegistryNodesArgs) : async Types.Result<?Types.RegistryNodesPage> {
		if (IC.isReplicated()) return #err(QUERY_ONLY);
		if (not registryMirror.caughtUp()) return #ok(null);
		switch (registryMirror.nodesPage(args.start, args.limit)) {
			case (#ok page) #ok(?{ page with registry_version = registryMirror.version() });
			case (#err reason) #err(#Internal(reason));
		};
	};

	/// Every datacenter some registry node is in
	/// (`RegistryMirror.dataCenters`): the console's catalog, without the
	/// subnets and their members `getRegistrySubnets` carries. `null` until the
	/// copy has caught up. Open to anyone, as a query only (`QUERY_ONLY`).
	public query func listDataCenters() : async Types.Result<?Types.RegistryDataCenters> {
		if (IC.isReplicated()) return #err(QUERY_ONLY);
		if (not registryMirror.caughtUp()) return #ok(null);
		#ok(?{ registry_version = registryMirror.version(); data_centers = registryMirror.dataCenters() });
	};

	// The registry reads walk the whole copy. Run as an update, an ingress
	// call or one from another canister, the canister would pay for each
	// walk, so anyone could spend its cycles; as a query, nobody pays.
	transient let QUERY_ONLY : Types.EngineError = #BadRequest("call this method as a query, not as an update");

	/// Whether a free node is out of the available-nodes reader's list: held
	/// by any engine (with `rejoining`, as that engine's own membership change
	/// sees it, which only its owner and admins may ask), or kept out by the
	/// backend ([ExcludedNodes]).
	private func unavailableTo(caller : Principal, rejoining : ?Types.EngineId) : Types.Result<Principal -> Bool> {
		let own = switch (rejoining) {
			case null null;
			case (?engineId) {
				switch (authService.requireOwnerOrAdmin(caller, engineId)) {
					case (#err e) return #err(e);
					case (#ok()) ();
				};
				subscriptionService.idForEngine(engineId);
			};
		};
		let held = Set.fromIter(lifecycle.heldNodeIds(own).vals(), Principal.compare);
		let at = now();
		#ok(func(id) = Set.contains(held, Principal.compare, id) or Option.isSome(excludedNodes.reason(id, at)));
	};

	/// The engines the caller owns or administers, each with its
	/// `platform_domain` (`null` until `setPlatformBaseDomain`). The domain
	/// is built from the current name, so after a rename it names the new
	/// domain, which can still be registering.
	public shared query ({ caller }) func listVisibleEngines() : async [Types.VisibleEngine] {
		Array.map<Types.Engine, Types.VisibleEngine>(
			engineService.visible(func(id) = authService.roleFor(caller, id)),
			func(engine) = {
				engine with platform_domain = platformDomain(metadataService.get(engine.id))
			}
		);
	};

	/// The caller's own engines, each with its operator to ask the caller's
	/// role of (`myRole`): those it owns, read off the records, so an owner is
	/// listed before its operator ever reports; and those whose operator's last
	/// report names it (`reportMembers`), while that operator is still the
	/// engine's. Deleted engines are left out, and nothing is listed to the
	/// anonymous principal. Never another principal's engines: there is no
	/// read of who is on an engine. In engine id order.
	public shared query ({ caller }) func listMyEngines() : async [Types.MyEngine] {
		memberService.mine(caller, engineService.byOwner(caller), engineService.get);
	};

	/// Every live engine whose operator has not reported its members
	/// (`reportMembers`), with that operator, in engine id order: the engines
	/// [listMyEngines] cannot list a member of, whose operators alone can say
	/// (`myRole`, `getRole`). It empties as the operators report. An engine
	/// with no operator is left out: only its owner sees it, and
	/// [listMyEngines] lists the owner its engines. So is a reservation never
	/// built, as [listEngineViews] hides it ([hiddenFrom]). Open to anyone:
	/// [listEngineViews] answers every engine's id and operator already. As a
	/// query only: it walks every engine, so as an update anyone could spend
	/// the canister's cycles on the walk; the reply has no error case, so it
	/// traps.
	public shared query ({ caller }) func listUnreportedEngines() : async [Types.UnreportedEngine] {
		if (IC.isReplicated()) Runtime.trap("call listUnreportedEngines as a query, not as an update");
		memberService.unreported(Array.filter<Types.Engine>(engineService.all(), func(engine) = not hiddenFrom(caller, engine)));
	};

	/// The engine's members, from its registered operator
	/// (`engine_operator_id`), which keeps the team: they replace whatever it
	/// reported before, whole, so a report lost or sent twice costs nothing the
	/// next one does not repair. No roles are kept, the operator answers those;
	/// the members only let `listMyEngines` answer each its own engines. At
	/// most `Members.MAX_MEMBERS`, the operator's own caps; a longer report is
	/// refused. `#NotFound` for an unknown engine; `#Unauthorized` for anyone
	/// but its operator, its owner and the platform admins included;
	/// `#BadRequest` for a deleted engine, whose members went with it.
	public shared ({ caller }) func reportMembers(args : Types.ReportMembersArgs) : async Types.Result<()> {
		memberService.report(caller, engineService.get(args.engine_id), args.members);
	};

	/// The platform domain an engine's metadata names: `null` while no base
	/// domain is set (`setPlatformBaseDomain`).
	private func platformDomain(meta : ?Types.Metadata) : ?Text {
		switch (platformBaseDomain, meta) {
			case (?base, ?m) ?Slug.platformDomain(m.name, m.slug, base);
			case _ null;
		};
	};

	/// The most ids one `getEngineViews` takes, and the most engines one
	/// `listEngineViews` page answers, to bound the reply: about 1 KB an
	/// engine of a dozen nodes.
	transient let MAX_ENGINE_VIEWS = 100;

	/// The most characters of a name one engine view carries. Names are
	/// held to `Engines.MAX_NAME_CHARS` when written, but one written before
	/// can be any size, and would fail every batch it lands in. The cut sits
	/// well above the longest real names, since the console checks a domain
	/// against the name it reads.
	transient let VIEW_NAME_CHARS = 256;

	/// Engines by id, to anyone who names them: each as `listVisibleEngines`
	/// has it, with its name and slug, its subscription's state, and its
	/// subnet off the registry copy (`null` while the copy can't say). Almost
	/// all of it is public already: the funding positions list every billed
	/// engine, the billed engines list every cycle's nodes, and the registry
	/// has the subnet and its admins. The name, slug and `platform_domain` are
	/// only for a caller on the engine ([onEngine]): anyone else reads `""`,
	/// `""` and `null`. Unknown ids are dropped, as is a reservation never
	/// built for a caller with no role on it ([hiddenFrom]). More than
	/// `MAX_ENGINE_VIEWS` ids is refused (a trap).
	public shared query ({ caller }) func getEngineViews(ids : [Types.EngineId]) : async [Types.EngineView] {
		if (ids.size() > MAX_ENGINE_VIEWS) {
			Runtime.trap("getEngineViews takes at most " # Nat.toText(MAX_ENGINE_VIEWS) # " ids");
		};
		let out = List.empty<Types.EngineView>();
		for (id in ids.vals()) {
			switch (engineService.get(id)) {
				case (?engine) if (not hiddenFrom(caller, engine)) List.add(out, engineView(caller, engine));
				case null ();
			};
		};
		List.toArray(out);
	};

	/// Every live engine as [getEngineViews] answers it, a page at a time in
	/// id order: from the engine `start` names (the first when `null`), at
	/// most `limit` engines (`MAX_ENGINE_VIEWS` when `null`, and never more),
	/// and `next`, the id the following page starts at while any is left.
	/// Deleted engines are left out, and a reservation never built is hidden
	/// as [getEngineViews] hides it ([hiddenFrom]). Each page is read afresh,
	/// so an engine can be created or deleted between two pages. Open to
	/// anyone: the console enumerates engines here and asks each one's
	/// operator for the caller's role. As a query only: a page walks past
	/// every deleted or hidden engine, so as an update anyone could spend the
	/// canister's cycles on the walk; the reply has no error case, so it traps.
	public shared query ({ caller }) func listEngineViews(args : Types.ListEngineViewsArgs) : async Types.EngineViewsPage {
		if (IC.isReplicated()) Runtime.trap("call listEngineViews as a query, not as an update");
		let size = switch (args.limit) {
			case (?n) Nat.max(1, Nat.min(n, MAX_ENGINE_VIEWS));
			case null MAX_ENGINE_VIEWS;
		};
		let page = engineService.page(args.start, size, func(engine) = not hiddenFrom(caller, engine));
		{
			views = Array.map<Types.Engine, Types.EngineView>(page.engines, func(engine) = engineView(caller, engine));
			next = page.next;
		};
	};

	private func engineView(caller : Principal, engine : Types.Engine) : Types.EngineView {
		let meta = if (onEngine(caller, engine)) metadataService.get(engine.id) else null;
		{
			engine with
			platform_domain = platformDomain(meta);
			name = switch (meta) {
				case (?m) Engines.truncateName(m.name, VIEW_NAME_CHARS);
				case null "";
			};
			slug = switch (meta) { case (?m) m.slug; case null "" };
			subscription_state = switch (subscriptionService.forEngine(engine.id)) {
				case (?sub) ?sub.state;
				case null null;
			};
			subnet = registrySubnet(engine);
		};
	};

	/// The engine's subnet off the registry copy: `null` before it has one,
	/// and while the copy can't say.
	private func registrySubnet(engine : Types.Engine) : ?Types.EngineSubnet {
		let ?subnetId = engine.subnet_id else return null;
		if (not registryMirror.caughtUp()) return null;
		registryMirror.subnet(subnetId);
	};

	/// Whether the engine reads by id ([getEngineViews], [getEngineNodes])
	/// and the funding reads by subscription ([fundingHiddenFrom]) keep it
	/// from `caller`: a reservation never built — waiting on its funding
	/// (`#Pending`), or ended before its build (`#Terminated` with no
	/// subnet) — is answered only to a caller with a role on it, platform
	/// admins included. Nothing of an unpaid reservation is public anywhere
	/// else but to whoever names its engine id (`getEngineFunding`). Every
	/// other engine is answered to anyone.
	private func hiddenFrom(caller : Principal, engine : Types.Engine) : Bool {
		if (Option.isSome(authService.roleFor(caller, engine.id))) return false;
		switch (subscriptionService.forEngine(engine.id)) {
			case (?{ state = #Pending }) true;
			case (?{ state = #Terminated _ }) Option.isNull(engine.subnet_id);
			case _ false;
		};
	};

	/// Whether `caller` is on `engine`: its record owner, a role on it
	/// (platform admins included), or a member its operator reported. Never
	/// the anonymous principal, even as an installer.
	private func onEngine(caller : Principal, engine : Types.Engine) : Bool {
		if (Principal.isAnonymous(caller)) return false;
		Auth.isRecordOwner(caller, engine) or Option.isSome(authService.roleFor(caller, engine.id)) or memberService.isMember(caller, engine);
	};

	/// An engine's nodes, to anyone who names it, hidden as [getEngineViews]
	/// hides it (`NotFound`, as for an unknown id). The members are its
	/// subnet's off the registry copy — its creation-time `node_ids` before
	/// the copy has the subnet, as the backend reads them — each with
	/// `joined_at` for a join in the last day ([NodeJoins]); `replaced` the
	/// nodes swapped out of it in the last day that are in no subnet now. Both
	/// are read off its billing cycles, so only an engine the canister bills
	/// has them. A node the copy can't describe is left out, and each list
	/// stops at `NodeJoins.MAX_LISTED`. `null` until the copy has caught up.
	/// Open to anyone, as a query only (`QUERY_ONLY`).
	public shared query ({ caller }) func getEngineNodes(id : Types.EngineId) : async Types.Result<?Types.EngineNodes> {
		if (IC.isReplicated()) return #err(QUERY_ONLY);
		let ?engine = engineService.get(id) else return #err(#NotFound);
		if (hiddenFrom(caller, engine)) return #err(#NotFound);
		if (not registryMirror.caughtUp()) return #ok(null);
		let at = now();
		let memberIds = switch (registrySubnet(engine)) {
			case (?subnet) subnet.node_ids;
			case null engine.node_ids;
		};
		let cycles = switch (subscriptionService.idForEngine(id)) {
			case (?subId) billingService.listCycles(subId);
			case null [];
		};
		let changes = NodeJoins.recent(NodeJoins.joins(cycles, at - NodeJoins.WINDOW), memberIds, at);

		let members = List.empty<Types.EngineMember>();
		label listing for (nodeId in memberIds.vals()) {
			if (List.size(members) == NodeJoins.MAX_LISTED) break listing;
			let ?node = registryMirror.node(nodeId) else continue listing;
			let joinedAt = switch (Array.find<(Principal, Types.Timestamp)>(changes.joined, func((joiner, _)) = Principal.equal(joiner, nodeId))) {
				case (?(_, joined)) ?joined;
				case null null;
			};
			List.add(members, { node with joined_at = joinedAt });
		};

		let replaced = List.empty<Types.ReplacedNode>();
		if (changes.replaced.size() > 0) {
			// The copy can't tell which nodes are in a subnet: list none
			// rather than one that is in another engine.
			switch (registryMirror.assignedNodes()) {
				case null ();
				case (?assigned) {
					label listing for (r in changes.replaced.vals()) {
						if (List.size(replaced) == NodeJoins.MAX_LISTED) break listing;
						if (Set.contains(assigned, Principal.compare, r.node_id)) continue listing;
						let ?node = registryMirror.node(r.node_id) else continue listing;
						List.add(replaced, { node with left_at = r.left_at; replaced_by = r.replaced_by });
					};
				};
			};
		};

		#ok(
			?{
				now = at;
				registry_version = registryMirror.version();
				members = List.toArray(members);
				replaced = List.toArray(replaced);
			}
		);
	};

	/// Batched read for the backend collection endpoints. Filters out
	/// engines the caller has no role on (mirroring `listVisibleEngines`)
	/// so a leaked id list can't be used to enumerate other tenants'
	/// engines. Unknown ids are dropped, not errored — the caller is
	/// expected to be a Postgres-driven id list where drift with the
	/// canister store is tolerated during migration.
	public shared query ({ caller }) func getEnginesByIds(ids : [Types.EngineId]) : async [Types.Engine] {
		let out = List.empty<Types.Engine>();
		for (id in ids.vals()) {
			switch (engineService.get(id)) {
				case null ();
				case (?e) {
					switch (authService.roleFor(caller, id)) {
						case null ();
						case (?_) List.add(out, e);
					};
				};
			};
		};
		List.toArray(out);
	};

	public shared query ({ caller }) func getEngine(id : Types.EngineId) : async Types.Result<Types.Engine> {
		switch (engineService.get(id)) {
			case null #err(#NotFound);
			case (?e) {
				switch (authService.roleFor(caller, id)) {
					case (?_) #ok(e);
					case null #err(#Unauthorized);
				};
			};
		};
	};

	public shared query ({ caller }) func getEngineMetadata(id : Types.EngineId) : async Types.Result<Types.Metadata> {
		switch (authService.roleFor(caller, id)) {
			case null return #err(#Unauthorized);
			case _ ();
		};
		switch (metadataService.get(id)) {
			case null #err(#NotFound);
			case (?m) #ok(m);
		};
	};

	/// Look up the live engine bound to `subnetId`. Authorized like
	/// `getEngine`: the caller must hold a role on the matched engine
	/// (platform admins pass via the implicit `#Owner` synthesis).
	/// `#NotFound` covers both "no such subnet" and "caller may not see
	/// it" is reported as `#Unauthorized` to mirror `getEngine`.
	public shared query ({ caller }) func getEngineBySubnet(subnetId : Principal) : async Types.Result<Types.Engine> {
		switch (engineService.bySubnet(subnetId)) {
			case null #err(#NotFound);
			case (?e) {
				switch (authService.roleFor(caller, e.id)) {
					case (?_) #ok(e);
					case null #err(#Unauthorized);
				};
			};
		};
	};

	/// Resolve the per-engine **engine-operator** canister bound to
	/// `args.subnet_id`, for callers (e.g. the icp-cli) provisioning on a
	/// cloud-engine subnet. `engine_operator_id` is `null` whenever there
	/// is nothing to point at — a `null` `subnet_id`, no live engine bound
	/// to the subnet, or a matched engine with no operator recorded yet.
	public query func getEngineOperatorBySubnet(
		args : Types.GetEngineOperatorBySubnetArgs
	) : async Types.GetEngineOperatorBySubnetResult {
		let engineOperatorId = switch (args.subnet_id) {
			case null null;
			case (?sid) switch (engineService.bySubnet(sid)) {
				case null null;
				case (?engine) engine.engine_operator_id;
			};
		};
		{ engine_operator_id = engineOperatorId };
	};

	/// Resolve `args.subnet_id` to its engine and read that engine's base
	/// domains + DNS API key out of its engine-operator, for the DNS load
	/// balancer — which knows an engine only by its subnet id.
	///
	/// Restricted to the recorded `dnsLbPrincipal`. Unlike the deliberately
	/// public `getEngineOperatorBySubnet` above, this one returns a
	/// credential.
	///
	/// Finding a live engine on the subnet *is* the "is this a cloud engine?"
	/// check: this canister only ever creates `cloud_engine` subnets, so a
	/// match implies the type. No registry lookup needed.
	///
	/// An UPDATE, not a query, because it makes an inter-canister call. A
	/// composite query would avoid the consensus round but cannot cross
	/// subnets, and the operator lives on the engine's own subnet.
	///
	/// Nothing is cached: the key is read through on every call, so this
	/// canister never becomes a second copy of it and a rotation on the
	/// operator takes effect immediately.
	public shared ({ caller }) func getHttpGatewayConfigBySubnet(
		args : Types.GetHttpGatewayConfigBySubnetArgs
	) : async Types.Result<Types.HttpGatewayConfig> {
		let allowed = switch (dnsLbPrincipal) {
			case null false;
			case (?id) id == caller;
		};
		if (not allowed) return #err(#Unauthorized);

		// Nothing to serve is `#ok` with empty fields, not an error — see the
		// `HttpGatewayConfig` doc comment.
		let empty = { base_domains = null; dns_api_key = null };
		let operatorId = switch (args.subnet_id) {
			case null null;
			case (?sid) switch (engineService.bySubnet(sid)) {
				case null null;
				case (?engine) engine.engine_operator_id;
			};
		};
		switch (operatorId) {
			case null #ok(empty);
			case (?id) {
				// `with timeout` makes this bounded-wait, which is REQUIRED,
				// not merely polite: the operator sits on the engine's
				// CloudEngine subnet, and those subnets reject unbounded-wait
				// inbound calls ("Unbounded-wait calls and calls with cycles
				// are not allowed to CloudEngine subnets").
				//
				// The try/catch matters just as much: a rejected call — a
				// torn-down operator, an unroutable id, a timeout — traps the
				// caller by default, which would take this whole message down
				// instead of reporting. The DNS LB gets an `#err` it can act
				// on.
				try {
					switch (await (with timeout = Operator.CALL_TIMEOUT_SECONDS) Operator.at(id).getHttpGatewayConfig()) {
						case (#err e) #err(#ControllerError("engine-operator getHttpGatewayConfig: " # Operator.errorText(e)));
						case (#ok config) #ok({
							base_domains = config.base_domains;
							dns_api_key = config.dns_api_key;
						});
					};
				} catch (e) {
					#err(#ControllerError("engine-operator getHttpGatewayConfig call failed: " # Error.message(e)));
				};
			};
		};
	};

	/// Live engines owned by `owner`. Restricted to the owner themselves
	/// or a platform admin so it can't be used to enumerate another
	/// tenant's engines.
	public shared query ({ caller }) func listEnginesByOwner(owner : Principal) : async Types.Result<[Types.Engine]> {
		if (not Principal.equal(caller, owner) and not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok(engineService.byOwner(owner));
	};

	// --- subnet admins (ACL) ---

	/// Replace the engine's ACL with the full desired subnet-admin set
	/// `admins`. The caller (the backend) computes this set — current
	/// admins minus removals plus additions, with the platform-mandatory
	/// principals folded in — so the canister just adopts it: the owner
	/// is force-kept as `#Owner`, every other principal becomes `#Admin`,
	/// and anyone absent is dropped. The returned list is the engine's
	/// new subnet-admin set (owner + admins). Platform admins are
	/// implicit subnet admins and are not part of this set.
	///
	/// The downstream controller is called with the engine's ACL
	/// (owner + admins); the ACL is only persisted on controller
	/// success.
	///
	/// The engine-operator canister must be installed and recorded on the
	/// engine (`engine_operator_id != null`) before its subnet admins can
	/// be changed: the operator is a mandatory subnet admin, so a set
	/// computed without it would be wrong. While `engine_operator_id` is
	/// `null` the call is rejected with `#BadRequest`.
	///
	/// The canister adopts `admins` **verbatim** — it does NOT force-keep
	/// anything. The two mandatory principals (the engine `owner` and the
	/// `engine_operator_id` canister) must both appear in `admins`, or the
	/// call is rejected with `#BadRequest`. Computing what the caller
	/// "really wanted" is the backend's job; the canister only validates
	/// and adopts.
	///
	/// Refused while an install of the engine's operator runs: the install
	/// writes the subnet admins from the registry's, so a change landing in
	/// between would be lost (see `subnetAdminWriters`).
	///
	/// Platform-admin only for now — engine owners and admins cannot
	/// change the subnet-admin set themselves yet.
	public shared ({ caller }) func updateSubnetAdmins(
		id : Types.EngineId,
		admins : [Principal]
	) : async Types.Result<[Principal]> {
		let engine = switch (engineService.get(id)) {
			case (?e) e;
			case null return #err(#NotFound);
		};
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		if (Map.containsKey(subnetAdminWriters, Text.compare, id)) return #err(SUBNET_ADMINS_BUSY);
		Map.add(subnetAdminWriters, Text.compare, id, ());
		try { await* setSubnetAdmins(engine, admins) } finally {
			Map.remove(subnetAdminWriters, Text.compare, id);
		};
	};

	// Engines whose subnet admins are being written, by `updateSubnetAdmins`
	// or by an operator install (`installEngineOperator`), which reads the
	// registry's admins before it writes them. One writer at a time, so
	// neither writes over a change the other made after its read; the other
	// is refused and retried. A hard delete or a backfill of the engine waits
	// for an install too.
	transient let subnetAdminWriters = Map.empty<Types.EngineId, ()>();

	transient let SUBNET_ADMINS_BUSY : Types.EngineError = #BadRequest("an install of this engine's operator or a change of its subnet admins is in flight");

	func setSubnetAdmins(engine : Types.Engine, admins : [Principal]) : async* Types.Result<[Principal]> {
		let id = engine.id;

		// The engine-operator is a mandatory subnet admin — refuse to
		// touch the admin set before it is installed and recorded.
		let operator = switch (engine.engine_operator_id) {
			case (?p) p;
			case null return #err(#BadRequest("engine-operator not set for engine"));
		};

		// Compute the proposed ACL without persisting yet. `setAdmins`
		// adopts `admins` verbatim and rejects the set unless every
		// mandatory principal (owner + engine-operator) is present.
		let (proposedAcl, aclAdmins) = switch (
			aclService.setAdmins(
				id,
				engine.owner,
				admins,
				[(engine.owner, "owner"), (operator, "engine-operator")]
			)
		) {
			case (#err e) return #err(e);
			case (#ok(r)) r;
		};

		// If the subnet exists, tell the controller before persisting.
		// A controller failure leaves the stored ACL untouched.
		switch (engine.subnet_id) {
			case null ();
			case (?sid) {
				switch (await* Controller.updateSubnet(requireController(), sid, ?aclAdmins, null)) {
					case (#err e) return #err(e);
					case (#ok()) ();
				};
			};
		};

		aclService.commit(id, proposedAcl);
		#ok(aclAdmins);
	};

	/// Set the state limits of the engine's subnet through the controller
	/// shell. `#FromNodes` sizes them off the engine's smallest node, read
	/// from the registry copy; dense nodes only put them back to the protocol
	/// defaults. `#Custom` sets the ones given: a `null` limit is kept, a `0`
	/// one is the protocol default. Platform-admin only. Returns what was set.
	public shared ({ caller }) func setSubnetResourceLimits(
		id : Types.EngineId,
		limits : Types.SubnetResourceLimits
	) : async Types.Result<Types.ResourceLimits> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		let ?engine = engineService.get(id) else return #err(#NotFound);
		if (Option.isSome(engine.deleted_at)) return #err(#BadRequest("engine is deleted"));
		let ?subnetId = engine.subnet_id else return #err(#BadRequest("engine has no subnet"));
		let sent = switch (limits) {
			case (#Custom { maximum_state_size = null; maximum_state_delta = null }) return #err(#BadRequest("no limit to set"));
			case (#Custom given) given;
			case (#FromNodes) {
				let nodeTypes = List.empty<Types.NodeType>();
				for (nodeId in engine.node_ids.vals()) {
					switch (registryMirror.registryNode(nodeId)) {
						case (#err e) return #err(#BadRequest(e));
						case (#ok node) List.add(nodeTypes, node.node_type);
					};
				};
				ResourceLimits.forSubnet(List.toArray(nodeTypes));
			};
		};
		switch (await* Controller.updateResourceLimits(requireController(), subnetId, sent)) {
			case (#err e) #err(e);
			case (#ok()) #ok(sent);
		};
	};

	/// Change the node membership of an engine's subnet through the
	/// controller shell, then update the engine's on-chain `node_ids`
	/// snapshot to match.
	///
	/// Platform-admin only — like halting, membership changes are a
	/// system operation, not user-driven. Keyed by `subnet_id` (mirrors
	/// the shell's `change_subnet_membership` payload); the engine that
	/// owns that subnet is looked up so its snapshot can be updated.
	///
	/// Controller-call-before-persist: the snapshot is only updated
	/// after the shell accepts the change, so a controller failure
	/// leaves the stored `node_ids` untouched. An addition another engine
	/// holds is refused before the shell is asked
	/// (`Lifecycle.refuseHeldNodes`). Returns the updated engine on
	/// success.
	public shared ({ caller }) func changeSubnetMembership(
		args : Controller.ChangeSubnetMembershipPayload
	) : async Types.Result<Types.Engine> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);

		// Resolve the engine bound to this subnet so we know whose
		// snapshot to update.
		let engine = switch (engineService.bySubnet(args.subnet_id)) {
			case (?e) e;
			case null return #err(#NotFound);
		};

		// On a managed row this is the managed membership change: joiners
		// priced, guaranteed and billed, leavers paid off and released —
		// what a membership change from the backend has to mean once the
		// canister bills the engine. Today's backend scales every engine the
		// canister bills through `reserveNodes` + `changeSubnetMembershipManaged`;
		// this entry is the compatibility path a backend from before that
		// took for an engine it had not sold (one bought through a payment
		// canister), kept working while an older backend runs against a newer
		// canister. It reserves nothing first, so the additions are reserved
		// here, as `reserveNodes` reserves them, and the change joins them
		// from that reservation.
		switch (managedRowOf(engine.id)) {
			case (?sub) {
				let managed : Types.ManagedMembershipArgs = {
					engine_id = engine.id;
					node_ids_add = args.node_ids_add;
					node_ids_remove = args.node_ids_remove;
				};
				// The whole change is validated before anything is reserved: a
				// change that would be refused must not leave a reservation of
				// its additions standing for the engine on its way to the
				// refusal (the backend made none, so nothing cancels it). The
				// change validates again after the reservation's awaits.
				switch (validateManagedMembership(sub, managed)) {
					case (#err e) return #err(e);
					case (#ok()) ();
				};
				if (args.node_ids_add.size() > 0) {
					switch (await* reserveForChange(sub, managed)) {
						case (#err e) return #err(e);
						case (#ok _) ();
					};
				};
				switch (await* changeManagedMembership(sub, managed)) {
					case (#err e) return #err(e);
					case (#ok _) ();
				};
				return switch (engineService.get(engine.id)) {
					case (?e) #ok(e);
					case null #err(#NotFound);
				};
			};
			case null ();
		};
		// Not managed — and nothing bills the additions, so a node another
		// engine holds is refused here or nowhere: one reserved for a paying
		// engine, or still inside the guarantee its engine pays for. They are
		// held until the call ends, as a managed join holds its own, so no
		// other call takes them while the controller adds them.
		switch (lifecycle.hold(args.node_ids_add, null)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		// An adoption may come to price this very node set while the
		// controller call is in flight, so the row's claim is held across it:
		// the adoption then waits, and prices the set as changed. For a
		// backend-managed row nothing else ever takes the claim.
		let claimed = switch (writeClaims.claimEngine(engine.id)) {
			case (#err e) {
				lifecycle.releaseHolds(args.node_ids_add);
				return #err(e);
			};
			case (#ok c) c;
		};
		try {
			switch (await* Controller.changeMembership(requireController(), args)) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};
			engineService.updateNodeIds(engine.id, args.node_ids_add, args.node_ids_remove);
		} finally {
			lifecycle.releaseHolds(args.node_ids_add);
			writeClaims.releaseEngine(claimed);
		};
	};

	/// Upgrade `args.subnet_id` by deploying GuestOS
	/// `args.replica_version_id` to every one of its nodes through the
	/// controller shell.
	///
	/// Platform-admin only — like halting and membership changes, a
	/// version rollout is a system operation, not user-driven. Keyed by
	/// `subnet_id` (mirrors the shell's payload, same as
	/// `changeSubnetMembership`); the engine owning the subnet is looked
	/// up purely as a guard, so a subnet this canister doesn't manage —
	/// or one whose engine is soft-deleted — is `#NotFound` rather than
	/// a rollout.
	///
	/// Nothing is persisted: the registry's subnet record is the truth
	/// for the version an engine runs, so this is a pure pass-through
	/// and the shell's `#Err` is the only other failure signal (an
	/// unelected version or a non-`CloudEngine` subnet is rejected
	/// there, not here).
	public shared ({ caller }) func upgradeSubnet(
		args : Controller.DeployGuestosToAllSubnetNodesPayload
	) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		switch (engineService.bySubnet(args.subnet_id)) {
			case (?_) ();
			case null return #err(#NotFound);
		};
		let controller = switch (requireController()) {
			case (#err e) return #err(e);
			case (#ok c) c.controller;
		};
		let result = await controller.deploy_guestos_to_all_subnet_nodes({
			subnet_id = args.subnet_id;
			replica_version_id = args.replica_version_id;
		});
		switch (result) {
			case (#Err msg) #err(#ControllerError(msg));
			case (#Ok) #ok(());
		};
	};

	/// Record the per-engine **engine-operator** canister id for `id`.
	/// The off-chain backend calls this once it has installed the
	/// operator on the engine's subnet; it gates `updateSubnetAdmins`
	/// (which refuses to run until the operator is set) and makes the
	/// operator a mandatory subnet admin from then on. It wins over an
	/// operator this canister is installing (`installEngineOperator`).
	/// Idempotent — a re-set overwrites the pointer. Platform-admin only, so only the
	/// backend can set it. Returns the updated engine.
	public shared ({ caller }) func setEngineOperator(
		id : Types.EngineId,
		operatorId : Principal
	) : async Types.Result<Types.Engine> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		let result = engineService.setEngineOperator(id, operatorId);
		operatorService.recorded(id, operatorId);
		result;
	};

	/// Flag `id` as running **all-in-one nodes**.
	///
	/// The flag exists for the off-chain backend: it is what tells the
	/// backend to populate the engine-operator's node config (base domains,
	/// DNS API, ACME account) for this engine, work that costs an external
	/// CA registration and so is not done for engines that will never serve
	/// their own TLS. Platform-admin only for the same reason
	/// `setEngineOperator` is: it describes platform-side infrastructure,
	/// not something an owner may claim for themselves. Idempotent —
	/// re-setting the same value is a no-op write. Returns the updated
	/// engine.
	public shared ({ caller }) func setAllInOne(
		id : Types.EngineId,
		enabled : Bool
	) : async Types.Result<Types.Engine> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		engineService.setAllInOne(id, enabled);
	};

	/// Change `id`'s display name.
	///
	/// Its owner (the record's `owner`) and a platform admin (the backend,
	/// for support) may, and so may anyone the engine's operator answers
	/// `getRole` with `#EngineOwner` or `#EngineAdmin` for: the team the
	/// console means, which the operator keeps. This canister's ACL is not
	/// asked: it doubles as the engine's subnet-admin set, a different
	/// population. With no operator, or one that fails or does not answer in
	/// time, only the owner (and a platform admin) may.
	///
	/// The canister owns what a *valid* name is — non-empty once trimmed,
	/// a slug that fits the label budget, and with the engine's slug one DNS
	/// label — because it owns the label
	/// the name produces (`Engines.rename`). A `#BadRequest` says which
	/// rule a name broke. A deleted engine is `#NotFound`.
	///
	/// Returns the updated metadata, which carries the slur this engine
	/// ended up with: a rename onto a taken label moves it.
	public shared ({ caller }) func renameEngine(
		id : Types.EngineId,
		name : Text
	) : async Types.Result<Types.Metadata> {
		let ?engine = engineService.get(id) else return #err(#NotFound);
		if (Option.isSome(engine.deleted_at)) return #err(#NotFound);
		if (not authService.isPlatformAdmin(caller) and not Auth.isRecordOwner(caller, engine)) {
			if (not (await* operatorMayRename(caller, engine))) return #err(#Unauthorized);
		};
		engineService.rename(id, name);
	};

	/// Whether `engine`'s operator answers `caller` its owner or one of its
	/// admins (`Operator.mayRename`). The operator is on the engine's
	/// CloudEngine subnet, which takes only bounded-wait calls with no
	/// cycles, so a call that fails or times out is a no. The engine must
	/// still name the operator that answered once it has: an operator
	/// recorded since speaks for the engine now, not the one asked.
	private func operatorMayRename(caller : Principal, engine : Types.Engine) : async* Bool {
		if (Principal.isAnonymous(caller)) return false;
		let ?operatorId = engine.engine_operator_id else return false;
		let answer = try {
			await (with timeout = Operator.CALL_TIMEOUT_SECONDS) Operator.at(operatorId).getRole({
				principal_id = ?caller;
			});
		} catch (_) {
			return false;
		};
		switch (engineService.get(engine.id)) {
			case (?{ engine_operator_id }) if (engine_operator_id != ?operatorId) return false;
			case null ();
		};
		Operator.mayRename(answer.role);
	};

	/// Enroll `principal_id` as an `#EngineDeveloper` on `engine_id`'s operator,
	/// on the engine owner's authority. An ICP MCP agent signs every call as the
	/// principal for the target canister's derivation origin, so it is never the
	/// owner on the operator: only here can it act as the owner and enroll its
	/// operator-side principal (`get_app_principal`). The operator bounds what
	/// the relay may grant (see its `enrollDeveloperFromRegistry`). Idempotent.
	public shared ({ caller }) func enrollEngineDeveloper(
		engine_id : Types.EngineId,
		principal_id : Principal
	) : async Types.Result<()> {
		let ?engine = engineService.get(engine_id) else return #err(#NotFound);
		if (Option.isSome(engine.deleted_at)) return #err(#NotFound);
		if (not Auth.isRecordOwner(caller, engine)) return #err(#Unauthorized);
		// The anonymous principal would give every unsigned caller `CreateCanister`.
		if (Principal.isAnonymous(principal_id)) return #err(#BadRequest("principal_id must not be anonymous"));
		let ?operatorId = engine.engine_operator_id else return #err(#BadRequest("operator not installed yet; retry shortly"));
		// Bounded wait, like every call into a CloudEngine subnet (see `getHttpGatewayConfigBySubnet`).
		try {
			switch (
				await (with timeout = Operator.CALL_TIMEOUT_SECONDS) Operator.at(operatorId).enrollDeveloperFromRegistry({
					owner = ?engine.owner;
					principal_id = ?principal_id;
				})
			) {
				case (#err e) #err(#ControllerError("engine-operator enrollDeveloperFromRegistry: " # Operator.errorText(e)));
				case (#ok()) #ok(());
			};
		} catch (e) {
			#err(#ControllerError("engine-operator enrollDeveloperFromRegistry call failed: " # Error.message(e)));
		};
	};

	// --- backfill / hard delete (platform admin) ---

	/// Overwrite an engine's row + metadata + ACL verbatim. Intended
	/// for migrating pre-existing engines into the canister and for
	/// resetting state during tests. Owner-only teardown remains
	/// `deleteEngine`; this bypasses lifecycle rules. A non-deleted
	/// engine is guaranteed a live `#Active` subscription: kept if one
	/// already exists, (re-)minted otherwise — so a re-backfill after a
	/// `hardDeleteEngine` restores the subscription too, keeping the
	/// "every live engine has a subscription" invariant.
	public shared ({ caller }) func backfillEngine(args : Types.BackfillEngineArgs) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		// A row the canister bills — its quote or cycle holding nodes, its
		// deletion perhaps owed — is the machine's: the engine record names
		// the subnet it will delete and whether it has. A backfill rewriting
		// that record under the machine would have it delete the wrong
		// subnet, or none. A parked row waits on an admin's decision that
		// reads the same record: `adoptEngine` prices its nodes, and
		// `executeDeferredDeletion` ends it with the subnet the drain
		// recorded. Delete the engine first, as for a hard delete.
		if (isTrackedEngine(args.engine.id)) {
			return #err(#BadRequest("engine is canister-managed or parked: delete it first, then backfill"));
		};
		// As for a hard delete: an install of the engine's operator finishes
		// first, and a canister created for the record this one replaces is
		// forgotten unless the engine is the same, on the same subnet.
		if (Map.containsKey(subnetAdminWriters, Text.compare, args.engine.id)) return #err(SUBNET_ADMINS_BUSY);
		let before = engineService.get(args.engine.id);
		switch (engineService.backfill(args)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		switch (before) {
			case (?{ created_at; subnet_id }) if (created_at != args.engine.created_at or subnet_id != args.engine.subnet_id) operatorService.forget(args.engine.id);
			case null operatorService.forget(args.engine.id);
		};
		if (Option.isNull(args.engine.deleted_at)) {
			switch (engineService.get(args.engine.id)) {
				case (?engine) ensureSubscription(engine, caller);
				case null ();
			};
		};
		#ok(());
	};

	/// Remove an engine from every store — record, metadata, ACL, name/
	/// slug index, and its subscription + transition log. Idempotent.
	/// Intended for prod cleanup and tests; does NOT call the downstream
	/// engine-controller. A subsequent `backfillEngine` re-mints a fresh
	/// subscription (see `ensureSubscription`).
	public shared ({ caller }) func hardDeleteEngine(id : Types.EngineId) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		// A managed row holds nodes on its quote or in its open cycle;
		// dropping it would hold them forever. A parked row's record — a
		// drain's, or the build fence's orphan's — is the only one naming a
		// subnet still standing, and this would drop it without a controller
		// call. Delete it first.
		if (isTrackedEngine(id)) {
			return #err(#BadRequest("engine is canister-managed or parked: delete it first, then hard-delete"));
		};
		// No await here, so the claim is only checked, never held.
		switch (writeClaims.claimEngine(id)) {
			case (#err e) return #err(e);
			case (#ok claimed) writeClaims.releaseEngine(claimed);
		};
		// An install of the engine's operator awaits with its record in hand:
		// it finishes first, and the canister it created goes with the
		// engine, so no engine backfilled under this id installs onto it.
		if (Map.containsKey(subnetAdminWriters, Text.compare, id)) return #err(SUBNET_ADMINS_BUSY);
		engineService.hardDelete(id);
		operatorService.forget(id);
		subscriptionService.dropForEngine(id);
		haltService.drop(id);
		#ok(());
	};

	// --- admin ---

	public shared ({ caller }) func addPlatformAdmin(p : Principal) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		authService.addPlatformAdmin(p);
		#ok(());
	};

	public shared ({ caller }) func removePlatformAdmin(p : Principal) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		if (authService.platformAdminCount() <= 1) {
			return #err(#BadRequest("cannot remove the last platform admin"));
		};
		authService.removePlatformAdmin(p);
		#ok(());
	};

	public shared ({ caller }) func setEngineController(id : ?Principal) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		engineController := id;
		#ok(());
	};

	public query func getEngineController() : async ?Principal {
		engineController;
	};

	/// Record the DNS load balancer's principal — the only caller allowed to
	/// invoke `getHttpGatewayConfigBySubnet`. Platform admin only. Rotating
	/// the LB identity therefore needs no canister upgrade.
	public shared ({ caller }) func setDnsLbPrincipal(id : ?Principal) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		dnsLbPrincipal := id;
		#ok(());
	};

	/// The recorded DNS-LB principal. Platform admin only: not secret, but no
	/// reason to publish which identity holds the read.
	public shared query ({ caller }) func getDnsLbPrincipal() : async Types.Result<?Principal> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok(dnsLbPrincipal);
	};

	// --- subscription transitions ---
	//
	// A subscription is born with its engine (`#Active` in `createEngine`,
	// `#Pending` in `quoteEngine`) and ends with it (`deleteEngine`, the
	// managed teardowns); the machine moves a managed row between. The halt
	// for non-payment is the tick's, not the machine's: it holds a billed
	// engine to the halt line its owner drew ([holdHaltLine], `setHaltDays`).
	// The one other halt is a drain's: an engine parked under
	// `deferred_delete` is parked halted, or halted by `freezeParkedEngine`
	// if a drain parked it running. A platform admin can resume a billed
	// engine by hand, and that refuses any row the canister does not bill.

	/// Resume an engine the canister bills once it is paid for again:
	/// `{#Canceling, #Frozen} → #Active`. Unhalts the subnet only when
	/// coming from `#Frozen` (the only state that halted it) — a
	/// `#Canceling` row, left by a delete from before the managed teardown,
	/// never halted, so it skips the controller entirely. Refused with
	/// `#InvalidTransition` on a row with no open cycle — a free engine, or
	/// one a drain parked: nothing bills it. An engine a drain parked is
	/// `#Frozen` and stays halted until an admin decides —
	/// `adoptEngine` brings it back under billing, after which its tick
	/// resumes it once its balance is past its halt line, and
	/// `executeDeferredDeletion` ends it. Platform-admin only.
	public shared ({ caller }) func reactivateSubscription(
		id : Types.SubscriptionId
	) : async Types.Result<Types.Subscription> {
		let sub = switch (loadForTransition(caller, id)) {
			case (#err e) return #err(e);
			case (#ok s) s;
		};
		if (not billingService.hasOpenCycle(id)) {
			return #err(#InvalidTransition("subscription is not canister-managed"));
		};
		switch (subscriptionService.check(sub, #Active, now())) {
			case (#err e) return #err(e);
			case (#ok _) ();
		};
		if (not writeClaims.claim(id)) return #err(Claims.BUSY);
		try { await* resume(sub, caller) } finally { writeClaims.release(id) };
	};

	/// `#Active → #Frozen` for non-payment, halting the subnet controller-first,
	/// then moving the row — which guards again against the row as stored,
	/// since a managed billing step can have ended the engine while the
	/// controller was halting it. The caller holds the row's write claim.
	private func halt(sub : Types.Subscription, by : Principal) : async* Types.Result<Types.Subscription> {
		switch (await* haltSubnetForSubscription(sub, true)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		subscriptionService.move(sub, #Frozen, #RenewalFailed, by, now());
	};

	/// `{#Canceling, #Frozen} → #Active`, unhalting the subnet first when
	/// coming from `#Frozen`, the only state that halted it. The caller holds
	/// the row's write claim.
	private func resume(sub : Types.Subscription, by : Principal) : async* Types.Result<Types.Subscription> {
		switch (sub.state) {
			case (#Frozen) {
				switch (await* haltSubnetForSubscription(sub, false)) {
					case (#err e) return #err(e);
					case (#ok()) ();
				};
			};
			case _ (); // never halted, nothing to unhalt
		};
		subscriptionService.move(sub, #Active, #PaymentReceived, by, now());
	};

	/// Hold a billed engine to its halt line ([Halts.step]) off the reading
	/// its tick just took — never an older one: halted once its balance runs
	/// out within the line, running again once it reaches past it. Answers the row as it stands
	/// after. A controller call that fails leaves the row where it was, for
	/// the next tick to try again. The caller holds the row's write claim.
	private func holdHaltLine(sub : Types.Subscription) : async* Types.Subscription {
		if (not billingService.hasOpenCycle(sub.id)) return sub;
		let ?position = lifecycle.snapshotPosition(sub) else return sub;
		// A proxy's top-up whose answer was lost may be in the balance and
		// still taken off it again: the halt waits for it, as a drain does.
		let unresolved = paymentService.topUpUnresolvedFor(sub.id, now());
		let moved = switch (Halts.step(sub.state, position.halt_days, position.drains_at, now(), unresolved)) {
			case null return sub;
			case (?#halt) await* halt(sub, Principal.fromActor(self));
			case (?#resume) await* resume(sub, Principal.fromActor(self));
		};
		switch (moved) {
			case (#ok next) next;
			case (#err e) {
				telemetry.log(#halt_line, "engine-canister: halt line of subscription " # Nat.toText(sub.id) # " not held: " # debug_show (e));
				sub;
			};
		};
	};

	// --- subscription reads (platform-admin only) ---

	public shared query ({ caller }) func getSubscription(
		id : Types.SubscriptionId
	) : async Types.Result<Types.Subscription> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		switch (subscriptionService.get(id)) {
			case null #err(#NotFound);
			case (?s) #ok(s);
		};
	};

	/// The subscription linked to `engineId`.
	public shared query ({ caller }) func getSubscriptionByEngine(
		engineId : Types.EngineId
	) : async Types.Result<Types.Subscription> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		switch (subscriptionService.forEngine(engineId)) {
			case null #err(#NotFound);
			case (?s) #ok(s);
		};
	};

	public shared query ({ caller }) func listAllSubscriptions() : async Types.Result<[Types.Subscription]> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok(subscriptionService.all());
	};

	/// Paginated transition history, ascending by `seq` from `fromSeq`.
	public shared query ({ caller }) func getSubscriptionTransitions(
		id : Types.SubscriptionId,
		fromSeq : Nat64,
		limit : Nat
	) : async Types.Result<[Types.Transition]> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		switch (subscriptionService.get(id)) {
			case null #err(#NotFound);
			case (?_) #ok(subscriptionService.transitions(id, fromSeq, limit));
		};
	};

	/// Ids whose cached `state` disagrees with their log head (empty =
	/// healthy).
	public shared query ({ caller }) func checkSubscriptionLogConsistency() : async Types.Result<[Types.SubscriptionId]> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok(subscriptionService.inconsistentIds());
	};

	// --- node marketplace ---
	//
	// Node providers set prices (cycles per day) per node type, optionally
	// scoped to a datacenter, in one flat table keyed by
	// `"[provider,]type[,dc]"`. A vetted provider self-serves via
	// `setPrice`/`clearPrice` (always keyed to the caller); a platform
	// admin uses `adminSetPrice`/`adminClearPrice`, which additionally can
	// target any provider (or the global default with `provider = null`)
	// and bypass the vetting requirement; `adminClearProviderPrices` drops
	// all of one provider's rows. Every write is
	// bounded (`Marketplace` "row bounds"), so the public reads, which
	// answer whole tables, stay within the reply limit. Every
	// stored price carries the provider net payout and the customer-facing
	// gross (net + `networkFee`; the protocol burns the fee portion).
	//
	// The price mutators take a single request record (`Types.*Args`) so
	// the interface can grow a field without breaking existing callers.

	/// Add `p` to the vetted-provider set. Platform-admin only.
	public shared ({ caller }) func vetProvider(p : Principal) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		marketplaceService.vet(p);
		#ok(());
	};

	/// Remove `p` from the vetted-provider set. Their already-set prices
	/// are left in place, as an admin also prices providers it never
	/// vetted; `adminClearProviderPrices` removes them. Idempotent;
	/// platform-admin only.
	public shared ({ caller }) func unvetProvider(p : Principal) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		marketplaceService.unvet(p);
		#ok(());
	};

	/// Remove every public and customer price `provider` owns, without
	/// naming each row; its vetting stands. Idempotent; platform-admin only.
	public shared ({ caller }) func adminClearProviderPrices(provider : Principal) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		ignore marketplaceService.clearProvider(provider);
		#ok(());
	};

	/// Set the current network fee (a fraction, e.g. `0.25` = +25%) added
	/// to a net price to derive gross. Applies to prices set from now on;
	/// already-stored gross values are not recomputed. Rejects a fee
	/// outside `[0.0, 1.0]`. Platform-admin only.
	public shared ({ caller }) func setNetworkFee(fee : Types.NetworkFee) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		if (not Marketplace.validFee(fee)) {
			return #err(#BadRequest("network fee must be within [0.0, 1.0]"));
		};
		networkFee := fee;
		#ok(());
	};

	/// The current network fee, as a fraction (0.25 = +25%). Public.
	public query func getNetworkFee() : async Types.NetworkFee {
		networkFee;
	};

	/// Set the calling provider's price. The caller is a vetted provider or
	/// a principal linked to one (`actingProvider`); the row is always keyed
	/// to that provider (`args.dc = null` applies to any datacenter).
	public shared ({ caller }) func setPrice(args : Types.SetPriceArgs) : async Types.Result<Types.PriceEntry> {
		let ?provider = actingProvider(caller) else return #err(#NotVetted);
		marketplaceService.setPrice(args.node_type, args.dc, ?provider, args.net_cycles, now());
	};

	/// Remove the calling provider's price. The caller is a vetted provider
	/// or a principal linked to one; idempotent.
	public shared ({ caller }) func clearPrice(args : Types.ClearPriceArgs) : async Types.Result<()> {
		let ?provider = actingProvider(caller) else return #err(#NotVetted);
		marketplaceService.clearPrice(args.node_type, args.dc, ?provider);
		#ok(());
	};

	/// Platform-admin variant of `setPrice`: set the price for any
	/// `args.provider` (or the global default when `provider = null`),
	/// regardless of whether that provider is vetted.
	public shared ({ caller }) func adminSetPrice(args : Types.AdminSetPriceArgs) : async Types.Result<Types.PriceEntry> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		marketplaceService.setPrice(args.node_type, args.dc, args.provider, args.net_cycles, now());
	};

	/// Platform-admin variant of `clearPrice`: remove the price for any
	/// `args.provider` (or the global default when `provider = null`).
	/// Idempotent.
	public shared ({ caller }) func adminClearPrice(args : Types.AdminClearPriceArgs) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		marketplaceService.clearPrice(args.node_type, args.dc, args.provider);
		#ok(());
	};

	// --- marketplace reads (public) ---

	public query func isVettedProvider(p : Principal) : async Bool {
		marketplaceService.isVetted(p);
	};

	public query func listVettedProviders() : async [Principal] {
		marketplaceService.vettedProviders();
	};

	/// A provider's own price rows (excludes the global defaults).
	public query func listProviderPrices(provider : Principal) : async [Types.PriceEntry] {
		marketplaceService.listByProvider(provider);
	};

	/// The whole marketplace: every price row (defaults + provider rows).
	public query func listMarketplacePrices() : async [Types.MarketplaceEntry] {
		marketplaceService.listAll();
	};

	// --- customer prices ---
	//
	// A provider's price for one customer, the owner of the engine its nodes
	// join, kept apart from the table above (`Marketplace.mo`). A node is
	// quoted at it only where it is below the provider's public price, with
	// that public price's network fee on top: a provider gives away its own
	// share, down to nothing, and the customer still pays the fee.

	/// Set the calling provider's price for `args.customer`. The caller is a
	/// vetted provider or a principal linked to one; `args.net_cycles = 0`
	/// gives the nodes away.
	public shared ({ caller }) func setCustomerPrice(args : Types.SetCustomerPriceArgs) : async Types.Result<Types.CustomerPriceEntry> {
		let ?provider = actingProvider(caller) else return #err(#NotVetted);
		marketplaceService.setCustomerPrice(args.customer, provider, args.node_type, args.dc, args.net_cycles, now());
	};

	/// Remove the calling provider's price for `args.customer`. The caller
	/// is a vetted provider or a principal linked to one; idempotent.
	public shared ({ caller }) func clearCustomerPrice(args : Types.ClearCustomerPriceArgs) : async Types.Result<()> {
		let ?provider = actingProvider(caller) else return #err(#NotVetted);
		marketplaceService.clearCustomerPrice(args.customer, provider, args.node_type, args.dc);
		#ok(());
	};

	/// Platform-admin variant of `setCustomerPrice`, for any `args.provider`,
	/// vetted or not.
	public shared ({ caller }) func adminSetCustomerPrice(args : Types.AdminSetCustomerPriceArgs) : async Types.Result<Types.CustomerPriceEntry> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		marketplaceService.setCustomerPrice(args.customer, args.provider, args.node_type, args.dc, args.net_cycles, now());
	};

	/// Platform-admin variant of `clearCustomerPrice`. Idempotent.
	public shared ({ caller }) func adminClearCustomerPrice(args : Types.AdminClearCustomerPriceArgs) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		marketplaceService.clearCustomerPrice(args.customer, args.provider, args.node_type, args.dc);
		#ok(());
	};

	/// Every customer price. Public, like the marketplace.
	public query func listCustomerPrices() : async [Types.CustomerPriceEntry] {
		marketplaceService.listCustomerPrices();
	};

	// --- provider console ---
	//
	// A node provider's key can sign a command but not sign in to the
	// console, so the provider links the Internet Identity principal it
	// signs in with to itself (`ProviderLinks.mo`). A linked principal sets
	// the provider's prices and reads its nodes, accruals and payments, but
	// links no one: only the provider's own key does.

	/// The provider `caller` acts for: itself when vetted, else the vetted
	/// provider it is linked to. `null` for anyone else.
	func actingProvider(caller : Principal) : ?Principal {
		if (marketplaceService.isVetted(caller)) return ?caller;
		let ?link = providerLinkService.get(caller) else return null;
		if (marketplaceService.isVetted(link.provider)) ?link.provider else null;
	};

	/// Whether `caller` may read what `provider` earns and runs: the provider
	/// itself, a principal acting for it, or a platform admin.
	func readsProvider(caller : Principal, provider : Principal) : Bool {
		if (Principal.equal(caller, provider) or authService.isPlatformAdmin(caller)) return true;
		switch (actingProvider(caller)) {
			case (?p) Principal.equal(p, provider);
			case null false;
		};
	};

	/// Link `principal` to the calling provider, so it acts for the provider
	/// in the console. The caller must be a vetted provider, calling with its
	/// own key; `principal` must not be a vetted provider, nor linked to
	/// another (`#AlreadyExists`). Linking it again answers the link it has.
	public shared ({ caller }) func linkProviderPrincipal(principal : Principal) : async Types.Result<Types.ProviderLink> {
		if (not marketplaceService.isVetted(caller)) return #err(#NotVetted);
		if (marketplaceService.isVetted(principal)) {
			return #err(#BadRequest("a vetted provider can't act for another"));
		};
		providerLinkService.link(caller, principal, now());
	};

	/// Remove `principal`'s link. The provider it acts for, the principal
	/// itself or a platform admin may; idempotent.
	public shared ({ caller }) func unlinkProviderPrincipal(principal : Principal) : async Types.Result<()> {
		let ?link = providerLinkService.get(principal) else return #ok(());
		let allowed = Principal.equal(caller, link.provider) or Principal.equal(caller, principal) or authService.isPlatformAdmin(caller);
		if (not allowed) return #err(#Unauthorized);
		providerLinkService.unlink(principal);
		#ok(());
	};

	/// The principals linked to `provider`. The provider, a principal acting
	/// for it or a platform admin may read them.
	public shared query ({ caller }) func listProviderLinks(provider : Principal) : async Types.Result<[Types.ProviderLink]> {
		if (not readsProvider(caller, provider)) return #err(#Unauthorized);
		#ok(providerLinkService.forProvider(provider));
	};

	/// The provider the caller acts for (`actingProvider`), and the link
	/// that makes it so when the caller is not the provider itself. `null`
	/// when the caller acts for none, though a link it has may wait on its
	/// provider's vetting: `getProviderLink` reads it.
	public shared query ({ caller }) func getMyProvider() : async ?Principal {
		actingProvider(caller);
	};

	/// The link `principal` has, whether or not its provider is vetted.
	/// Open to anyone: a link only says which provider a principal acts for.
	public query func getProviderLink(principal : Principal) : async ?Types.ProviderLink {
		providerLinkService.get(principal);
	};

	/// Every registry node of `provider`, and the engine each one is in.
	/// The provider, a principal acting for it or a platform admin may read
	/// them: unlike `getRegistryNodes`, this names each engine's owner, the
	/// customer a provider prices with `setCustomerPrice`. `null` until the
	/// copy has caught up. A query only (`QUERY_ONLY`).
	public shared query ({ caller }) func listProviderNodes(provider : Principal) : async Types.Result<?Types.ProviderNodes> {
		if (IC.isReplicated()) return #err(QUERY_ONLY);
		if (not readsProvider(caller, provider)) return #err(#Unauthorized);
		if (not registryMirror.caughtUp()) return #ok(null);
		// One pass over the engines, not one a node: many nodes share a subnet.
		let liveBySubnet = Map.empty<Principal, Types.Engine>();
		for (e in engineService.all().vals()) {
			switch (e.subnet_id, e.deleted_at) {
				case (?subnetId, null) Map.add(liveBySubnet, Principal.compare, subnetId, e);
				case _ ();
			};
		};
		let out = List.empty<Types.ProviderNode>();
		var start : ?Principal = null;
		label pages loop {
			let page = switch (registryMirror.nodesPage(start, ?RegistryMirror.MAX_NODES_PAGE)) {
				case (#ok p) p;
				case (#err reason) return #err(#Internal(reason));
			};
			for (node in page.nodes.vals()) {
				if (node.provider == ?provider) {
					let engine = switch (node.subnet) {
						case null null;
						case (?subnetId) switch (Map.get(liveBySubnet, Principal.compare, subnetId)) {
							case (?e) ?{
								engine_id = e.id;
								owner = e.owner;
								subscription_id = e.subscription_id;
							};
							case null null;
						};
					};
					List.add(out, { node; engine });
				};
			};
			switch (page.next) {
				case null break pages;
				case (?next) start := ?next;
			};
		};
		#ok(?{ nodes = List.toArray(out); registry_version = registryMirror.version() });
	};

	// --- funding subaccounts (derived) ---

	public query func billingSubaccount(id : Types.SubscriptionId) : async Blob {
		Subaccounts.billing(id);
	};

	public query func freezeSubaccount(id : Types.SubscriptionId) : async Blob {
		Subaccounts.freeze(id);
	};

	public query func billingAccount(id : Types.SubscriptionId) : async Subaccounts.Account {
		Subaccounts.account(Principal.fromActor(self), id, #billing);
	};

	public query func freezeAccount(id : Types.SubscriptionId) : async Subaccounts.Account {
		Subaccounts.account(Principal.fromActor(self), id, #freeze);
	};

	// --- canister-managed billing ---
	//
	// The lifecycle itself lives in `Lifecycle.mo`: one function per state and
	// a driver that runs them; the per-engine write claim the endpoints take
	// lives in `Claims.mo`. This section is the endpoints and the two passes:
	// the tick pass (each engine's balance, deposits and billing) and the
	// drain (the payments billing queued).

	transient let TICK_PERIOD_NS : Nat = 300_000_000_000;
	transient let DRAIN_PERIOD_NS : Nat = 300_000_000_000;
	transient let REGISTRY_SYNC_PERIOD_NS : Nat = 60_000_000_000;
	/// Ticks the pass has in flight at once, each with a ledger and an index
	/// read of its own: enough that a pass over the estate takes seconds, few
	/// enough that a large estate never fills the canister's queues.
	transient let TICKS_IN_FLIGHT : Nat = 16;
	transient let STALE_INTENT : Text = "ledger deduplication window elapsed; retried under a fresh timestamp";

	private func selfPrincipal() : Principal = Principal.fromActor(self);

	private func containsPrincipal(xs : [Principal], p : Principal) : Bool {
		for (x in xs.vals()) { if (Principal.equal(x, p)) return true };
		false;
	};

	// Set while a tick pass runs: a pass the timer finds still running is
	// left to finish rather than doubled.
	transient var tickPassRunning = false;

	/// The pass: tick every engine the canister bills or has parked
	/// (`tickSubscription`), `TICKS_IN_FLIGHT` at a time. Answers how many
	/// ticks went through.
	private func tickAll() : async Nat {
		if (tickPassRunning) return 0;
		tickPassRunning := true;
		let begun = now();
		try {
			lifecycle.retainReadings();
			await* sendOwedReturns();
			let ids = lifecycle.trackedIds();
			var ticked = 0;
			var failed = 0;
			var notSent = 0;
			var from = 0;
			while (from < ids.size()) {
				let to = Nat.min(from + TICKS_IN_FLIGHT, ids.size());
				let ticks = List.empty<(Types.SubscriptionId, async Types.Result<Types.Subscription>)>();
				var i = from;
				while (i < to) {
					let id = ids[i];
					// Checked again: an earlier batch awaited, and this row may
					// have stopped being tracked meanwhile.
					if (lifecycle.isTracked(id)) {
						// Self-calls, so one subscription's trap rolls back its
						// own message rather than the whole pass.
						try {
							List.add(ticks, (id, self.tickSubscription(id)));
						} catch (err) {
							notSent += 1;
							telemetry.tick(#not_sent);
							telemetry.log(#tick, "engine-canister: tick not sent for subscription " # Nat.toText(id) # ": " # Error.message(err));
						};
					};
					i += 1;
				};
				for ((id, tick) in List.values(ticks)) {
					let stepped = try { await tick } catch (err) {
						#err(#Internal(Error.message(err)));
					};
					switch (stepped) {
						case (#err e) {
							// A reservation its buyer has not paid for yet: the tick
							// read the account and found the quote uncovered, which
							// is what the tick is for. Or one paid for whose nodes
							// were taken meanwhile, which waits for its buyer to
							// reserve other nodes. A direct caller is told so.
							if (Lifecycle.isShortOfQuote(e) or Lifecycle.isNodesTaken(e)) {
								ticked += 1;
								telemetry.tick(#ok);
							} else {
								failed += 1;
								telemetry.tick(#failed);
								telemetry.log(
									#tick,
									"engine-canister: tick failed for subscription "
									# Nat.toText(id) # ": " # debug_show (e)
								);
							};
						};
						case (#ok _) {
							ticked += 1;
							telemetry.tick(#ok);
						};
					};
				};
				from := to;
			};
			telemetry.tickPassCompleted(begun);
			telemetry.log(
				#tick_pass,
				"engine-canister: tick pass: " # Nat.toText(ticked) # " ticked, " # Nat.toText(failed)
				# " failed, " # Nat.toText(notSent) # " not sent in " # Telemetry.secondsText(telemetry.tickPassDuration())
			);
			let removed = await* pruneEndedQuotes();
			if (removed > 0) telemetry.log(#tick_pass, "engine-canister: removed " # Nat.toText(removed) # " quotes that ended unpaid");
			ticked;
		} finally {
			tickPassRunning := false;
		};
	};

	/// Where the next pass's walk for ended quotes starts
	/// ([pruneEndedQuotes]): past the last row the previous walk looked at,
	/// and back at the first once a walk reached the end, so a record kept
	/// for its balance never holds the others back. Transient: an upgrade
	/// starts the walk over.
	transient var endedQuotesFrom : Types.SubscriptionId = 0;

	/// Every subscription a payment has named, waiting or recorded, as far as
	/// the records were read ([notePayments]). Transient: an upgrade reads
	/// them again before anything is removed.
	transient let paidSubscriptions = Set.empty<Types.SubscriptionId>();

	/// The payment id the next read of the records starts at.
	transient var paymentRecordsFrom : Nat = 0;

	/// Note in [paidSubscriptions] the subscription of every payment waiting,
	/// and of the records from where the last read stopped, at most
	/// [EndedQuotes.RECORDS_PER_PASS] of them; whether it reached the last
	/// record. A record keeps its payment's id, allocated in order, and its
	/// payment waited first: one recorded below where the read stopped was
	/// waiting, so noted, when the read went past it.
	private func notePayments() : Bool {
		for (intent in paymentService.all().vals()) Set.add(paidSubscriptions, Nat.compare, intent.subscription_id);
		var read = 0;
		for ((id, record) in paymentService.recordsFrom(paymentRecordsFrom)) {
			if (read == EndedQuotes.RECORDS_PER_PASS) return false;
			Set.add(paidSubscriptions, Nat.compare, record.subscription_id);
			paymentRecordsFrom := id + 1;
			read += 1;
		};
		true;
	};

	/// Remove what quotes that ended unpaid left behind ([EndedQuotes]), as
	/// `hardDeleteEngine` removes an engine, once kept [EndedQuotes.KEEP_NS]:
	/// at most [EndedQuotes.PER_PASS] a pass, among
	/// [EndedQuotes.SCAN_PER_PASS] rows. Only a record nothing of money names:
	/// no payment waiting or recorded for its row ([notePayments], read to
	/// the end first), no purchase kept, no proxy, and an account the ledger
	/// reads empty. Each row's write claim is held from before its read to its
	/// removal, so no return or payout lands on it in between. Cycles that
	/// reached the account keep the row, for `returnUnspent`, and a failed
	/// read keeps it for the next pass. Answers how many went.
	private func pruneEndedQuotes() : async* Nat {
		let at = now();
		let found = List.empty<Types.Subscription>();
		let rows = subscriptionService.from(endedQuotesFrom);
		var scanned = 0;
		var reachedEnd = false;
		label walk while (scanned < EndedQuotes.SCAN_PER_PASS and List.size(found) < EndedQuotes.PER_PASS) {
			switch (rows.next()) {
				case null {
					reachedEnd := true;
					break walk;
				};
				case (?sub) {
					scanned += 1;
					endedQuotesFrom := sub.id + 1;
					if (endedUnpaidQuote(sub, at)) List.add(found, sub);
				};
			};
		};
		if (reachedEnd) endedQuotesFrom := 0;
		if (List.isEmpty(found)) return 0;
		// With no cycles ledger to read, no account is known empty: a ledger
		// named before may hold cycles on it.
		let ?ledger = cyclesLedger else return 0;
		if (not notePayments()) return 0;
		let bought = Purchases.subscriptionIds(purchases);
		let claimed = List.toArray(
			List.filter<Types.Subscription>(
				found,
				func(sub) = not Set.contains(paidSubscriptions, Nat.compare, sub.id) and not Set.contains(bought, Nat.compare, sub.id) and writeClaims.claim(sub.id)
			)
		);
		try {
			let empty = await* emptyAccounts(Ledger.at(ledger), claimed);
			// Checked again: the reads awaited.
			let gone = List.empty<Types.Subscription>();
			for (read in empty.vals()) {
				switch (subscriptionService.get(read.id)) {
					case (?sub) if (endedUnpaidQuote(sub, now()) and paymentService.pendingFor(sub.id).size() == 0) List.add(gone, sub);
					case _ ();
				};
			};
			engineService.hardDeleteEvery(List.toArray(List.map<Types.Subscription, Types.EngineId>(gone, func(sub) = sub.engine_id)));
			for (sub in List.values(gone)) {
				operatorService.forget(sub.engine_id);
				subscriptionService.dropForEngine(sub.engine_id);
				haltService.drop(sub.engine_id);
				lifecycle.forgetReading(sub.id);
			};
			List.size(gone);
		} finally {
			for (sub in claimed.vals()) writeClaims.release(sub.id);
		};
	};

	/// Whether `sub` is a quote that ended unpaid ([EndedQuotes.endedUnpaid])
	/// long enough ago at `at`, its engine's current row, and nothing else at
	/// work on it: not billed or parked, no operator install in flight, no
	/// proxy. The row's write claim is the caller's to check.
	private func endedUnpaidQuote(sub : Types.Subscription, at : Types.Timestamp) : Bool {
		// Most rows walked are live: their log is never read.
		switch (sub.state) {
			case (#Terminated _) ();
			case _ return false;
		};
		let ?engine = engineService.get(sub.engine_id) else return false;
		if (subscriptionService.idForEngine(engine.id) != ?sub.id) return false;
		let ?endedAt = EndedQuotes.endedUnpaid(engine, sub, subscriptionService.transitions(sub.id, 0, 3)) else return false;
		EndedQuotes.due(endedAt, at) and billingService.listCycles(sub.id).size() == 0 and not lifecycle.isTracked(sub.id) and proxyService.forEngine(engine.id).size() == 0 and not Map.containsKey(subnetAdminWriters, Text.compare, engine.id);
	};

	/// The rows of `subs` whose billing account the ledger reads empty,
	/// `TICKS_IN_FLIGHT` reads at a time. A read that fails leaves its row
	/// out.
	private func emptyAccounts(ledger : Ledger.Ledger, subs : [Types.Subscription]) : async* [Types.Subscription] {
		let out = List.empty<Types.Subscription>();
		var from = 0;
		while (from < subs.size()) {
			let to = Nat.min(from + TICKS_IN_FLIGHT, subs.size());
			let reads = List.empty<(Types.Subscription, async Nat)>();
			var i = from;
			while (i < to) {
				try {
					List.add(reads, (subs[i], ledger.icrc1_balance_of(lifecycle.billingLedgerAccount(subs[i].id))));
				} catch (_) {};
				i += 1;
			};
			for ((sub, read) in List.values(reads)) {
				try { if ((await read) == 0) List.add(out, sub) } catch (_) {};
			};
			from := to;
		};
		List.toArray(out);
	};

	private func transferIntent(
		ledger : Ledger.Ledger,
		intent : Types.PaymentIntent,
		to : Ledger.Account,
		from : ?Blob,
		createdAt : Nat64
	) : async { #done : Nat; #duplicate : Nat; #retry : Text; #stale; #badFee : Nat } {
		try {
			switch (
				await ledger.icrc1_transfer({
					from_subaccount = from;
					to;
					amount = intent.amount;
					// The intent's own fee, not the actor's: the fee is part of
					// the ledger's deduplication identity, and a retry has to be
					// the same transfer.
					fee = ?intent.fee;
					memo = ?intent.memo;
					created_at_time = ?createdAt;
				})
			) {
				case (#Ok block) #done(block);
				case (#Err(#BadFee { expected_fee })) #badFee(expected_fee);
				case (#Err e) {
					switch (Ledger.duplicateOf(e)) {
						case (?block) #duplicate(block);
						case null { if (Ledger.isTooOld(e)) #stale else #retry(Ledger.transferErrorText(e)) };
					};
				};
			};
		} catch (err) {
			#retry(Error.message(err));
		};
	};

	private func burnIntent(
		ledger : Ledger.Ledger,
		intent : Types.PaymentIntent,
		from : ?Blob,
		createdAt : Nat64
	) : async { #done : Nat; #duplicate : Nat; #retry : Text; #stale } {
		try {
			switch (
				await ledger.withdraw({
					amount = intent.amount;
					from_subaccount = from;
					to = selfPrincipal();
					created_at_time = ?createdAt;
				})
			) {
				case (#Ok block) {
					ignore Cycles.burn<system>(intent.amount);
					#done(block);
				};
				case (#Err e) {
					switch (Ledger.withdrawDuplicateOf(e)) {
						// The withdraw landed on an earlier attempt whose
						// continuation never settled this intent — the intent is
						// still here — so the credit is on this canister and
						// unburnt: burn it now, or the protocol share stays
						// spendable.
						case (?block) {
							ignore Cycles.burn<system>(intent.amount);
							#duplicate(block);
						};
						case null {
							if (Ledger.withdrawTooOld(e)) #stale else #retry(Ledger.withdrawErrorText(e));
						};
					};
				};
			};
		} catch (err) {
			#retry(Error.message(err));
		};
	};

	private func drainOnce() : async Nat {
		let begun = now();
		let ledger = switch (requireLedger()) {
			case (#err _) {
				drainPassCompleted(begun, 0);
				return 0;
			};
			case (#ok l) l;
		};
		var settled = 0;
		label drain for (snapshot in paymentService.all().vals()) {
			let intent = switch (paymentService.get(snapshot.id)) {
				case (?i) i;
				case null continue drain;
			};
			// A transfer debits the ledger before this canister sees its reply
			// and drops the intent, so a billing read landing in between would
			// count the money twice — as gone from the balance and as still
			// pending — and read a solvent engine as short. The subscription's
			// write claim keeps the two apart: a step that holds it skips this
			// intent until the next drain, and no step starts while it is held.
			if (not writeClaims.claim(intent.subscription_id)) continue drain;
			try {
				let createdAt = Nat64.fromIntWrap(Int64.toInt(intent.created_at_time));
				let from = ?Subaccounts.billing(intent.subscription_id);
				let outcome = switch (intent.kind) {
					case (#Burn _) await burnIntent(ledger, intent, from, createdAt);
					case (#Payout { provider }) await transferIntent(ledger, intent, { owner = provider; subaccount = null }, from, createdAt);
					case (#Return { to }) await transferIntent(ledger, intent, to, from, createdAt);
					// A proxy's top-up whose answer never came back, or that the
					// ledger could not deliver: the proxy service asks again and
					// settles it, its proxy's counters with it.
					case (#ProxyTopUp _) #proxy(await* proxyService.settleTopUp(ledger, intent));
					// Recorded as they land; never waiting here.
					case (#ProxyCreation _ or #ProxyReclaim _) #proxy(false);
				};
				switch (outcome) {
					case (#proxy recorded) if (recorded) settled += 1;
					case (#done block) {
						ignore lifecycle.recordSettlement(intent, block, now(), false);
						settled += 1;
					};
					// Taken on an earlier attempt whose answer never came back, so a
					// reading made since may already have it: the balance is read
					// again, under the claim still held, rather than moved.
					case (#duplicate block) {
						ignore lifecycle.recordSettlement(intent, block, now(), true);
						ignore await* lifecycle.balanceOf(intent.subscription_id);
						settled += 1;
					};
					case (#retry msg) paymentService.fail(intent, msg, now());
					// A definite rejection for the fee, naming the one the ledger
					// wants: nothing moved, so the next attempt carries it, the
					// amount rebased so the account is debited what the cycle
					// fixed. Only a BadFee ever changes an intent — an ambiguous
					// outcome retries the same transfer, fee included.
					case (#badFee expected) {
						paymentService.fail(intent, "BadFee: expected " # Nat.toText(expected), now());
						switch (paymentService.get(intent.id)) {
							case (?fresh) {
								if (Option.isNull(paymentService.refee(fresh, expected))) {
									telemetry.log(
										#payment_intent,
										"engine-canister: payment intent " # Nat.toText(intent.id)
										# " dropped: the ledger fee " # Nat.toText(expected)
										# " would take all of it"
									);
								};
							};
							case null ();
						};
					};
					case (#stale) {
						paymentService.fail(intent, STALE_INTENT, now());
						switch (paymentService.get(intent.id)) {
							case (?fresh) paymentService.renew(fresh, now());
							case null ();
						};
					};
				};
			} finally { writeClaims.release(intent.subscription_id) };
		};
		drainPassCompleted(begun, settled);
		settled;
	};

	/// The drain pass begun at `begun` ran through, settling `settled`
	/// payments: its heartbeat.
	private func drainPassCompleted(begun : Types.Timestamp, settled : Nat) {
		telemetry.drainPassCompleted();
		telemetry.log(
			#drain_pass,
			"engine-canister: drain pass: " # Nat.toText(settled) # " settled, "
			# Nat.toText(paymentService.all().size()) # " waiting in "
			# Telemetry.secondsText(Int64.toInt(telemetry.drainPassCompletedAt()) - Int64.toInt(begun))
		);
	};

	// Set while a readings pass runs: one asked while another runs is left
	// to it rather than doubled.
	transient var readingPassRunning = false;

	/// Read every engine's billing account into the readings
	/// `getFundingPosition` answers from (`Lifecycle.refreshReadings`), all
	/// at once and with no tick: after an install or an upgrade, whose
	/// readings start empty, and when a platform admin asks
	/// (`runReadingPass`). The tick pass reads them otherwise. Without the
	/// write claim: an engine a write holds is skipped, and that write reads
	/// the balance itself if it needs it.
	private func refreshReadings() : async Nat {
		if (readingPassRunning) return 0;
		readingPassRunning := true;
		try { await* lifecycle.refreshReadings(writeClaims.inFlight) } finally {
			readingPassRunning := false;
		};
	};

	/// [pendingReservationOf] for `owner`: the standing reservation when the
	/// engine is theirs, `#Unauthorized` when it is another user's — never
	/// their quote — and nothing when none stands.
	private func standingReservationFor(engineId : Types.EngineId, owner : Principal) : Types.Result<?Types.Quote> {
		switch (pendingReservationOf(engineId)) {
			case null #ok(null);
			case (?q) switch (engineService.get(engineId)) {
				case (?engine) if (Principal.equal(engine.owner, owner)) #ok(?q) else #err(#Unauthorized);
				case null #ok(?q);
			};
		};
	};

	/// A `#Pending` engine's reservation while it stands: what a repeated
	/// `quoteEngine` answers with. Never a running engine's addition, whose
	/// quote reserves other nodes and carries no build, nor a funded engine's:
	/// either engine exists, and reserving it again is `#AlreadyExists`.
	private func pendingReservationOf(engineId : Types.EngineId) : ?Types.Quote {
		switch (subscriptionService.forEngine(engineId)) {
			case (?{ state = #Pending; id }) {
				switch (billingService.quote(id)) {
					case (?q) if (Billing.isLive(q, now())) ?q else null;
					case null null;
				};
			};
			case _ null;
		};
	};

	/// Decide a `#Pending` reservation whose hour is over and that no tick
	/// has decided yet: the money first ([Lifecycle.drive]). A failed
	/// balance read is the caller's to retry; a row a managed step holds is
	/// `Claims.BUSY`.
	private func decideEndedHour(id : Types.EngineId) : async* Types.Result<()> {
		let ?sub = subscriptionService.forEngine(id) else return #ok(());
		let ended = switch (sub.state, billingService.quote(sub.id)) {
			case (#Pending, ?q) not Billing.isLive(q, now());
			case _ false;
		};
		if (not ended) return #ok(());
		if (not writeClaims.claim(sub.id)) return #err(Claims.BUSY);
		let driven = try { await* lifecycle.drive(sub) } finally { writeClaims.release(sub.id) };
		switch (driven) {
			case (#err e) #err(e);
			case (#ok _) #ok(());
		};
	};

	/// Whether `id` holds what a lapsed or cancelled reservation left
	/// behind, which [purgeLapsedReservation] clears so its owner can reserve
	/// the id again: a payment that lands after its reservation lapsed
	/// re-reserves under the order's own id. That is a record never built —
	/// no subnet — whose row the lapse or the cancel has terminated
	/// `#Cancelled` with no billing cycle, or one still `#Pending` on a quote
	/// past its deadline, which the pass has not swept yet. Anything else
	/// stays: a live record, one with a subnet, a row still moving, a cycle's
	/// history, a reservation an admin ended `#Deleted`, a record with no row
	/// at all (a backfilled tombstone keeps its id and its labels) — and a row
	/// a managed step holds, which is left for the retry.
	private func lapsedReservation(id : Types.EngineId) : ?Types.SubscriptionId {
		let ?engine = engineService.get(id) else return null;
		if (Option.isSome(engine.subnet_id)) return null;
		let ?sub = subscriptionService.forEngine(id) else return null;
		let lapsed = switch (sub.state) {
			case (#Terminated { reason = #Cancelled }) {
				Option.isSome(engine.deleted_at) and billingService.listCycles(sub.id).size() == 0;
			};
			case (#Pending) {
				switch (billingService.quote(sub.id)) {
					case (?q) not Billing.isLive(q, now());
					case null false;
				};
			};
			case _ false;
		};
		if (not lapsed or writeClaims.inFlight(sub.id) or Option.isSome(deferralService.get(sub.id))) return null;
		?sub.id;
	};

	/// Clear what a lapsed or cancelled reservation left behind under `id`
	/// ([lapsedReservation]). Idempotent.
	private func purgeLapsedReservation(id : Types.EngineId) {
		let ?subId = lapsedReservation(id) else return;
		billingService.dropQuote(subId);
		rollbackFreshCreate(id);
	};

	/// An id another owner's record holds is theirs, whatever became of it:
	/// a reservation that lapsed or was cancelled is reserved again only by
	/// the owner it was made for, so nobody else can wipe it and take the id
	/// over. Refused as taken, as a running engine's id always was, for as
	/// long as the record is kept ([pruneEndedQuotes]).
	private func takenByAnother(id : Types.EngineId, owner : Principal) : Bool {
		switch (engineService.get(id)) {
			case (?engine) not Principal.equal(engine.owner, owner);
			case null false;
		};
	};

	/// The engine's own reservation, for the backend's fulfilment, which reads
	/// its presence as "not funded yet": a `#Pending` row's quote while it
	/// stands, and a `#ReadyToCreate` row's however old — its funds are
	/// proven and its build owed, and its nodes stay held until it lands. An
	/// addition's reservation on a running engine is not this: a payment for
	/// the engine has nothing to do with it.
	private func engineReservationOf(engineId : Types.EngineId) : ?Types.Quote {
		switch (subscriptionService.forEngine(engineId)) {
			case (?{ state = #ReadyToCreate; id }) billingService.quote(id);
			case _ pendingReservationOf(engineId);
		};
	};

	private func requireSubscriptionRead(caller : Principal, id : Types.SubscriptionId) : Types.Result<Types.Subscription> {
		let sub = switch (subscriptionService.get(id)) {
			case (?s) s;
			case null return #err(#NotFound);
		};
		switch (authService.roleFor(caller, sub.engine_id)) {
			case (?_) #ok(sub);
			case null #err(#Unauthorized);
		};
	};

	// --- canister-managed endpoints ---

	/// What the owner's reservations waiting on their funding count: the
	/// `#Pending` rows of their engines with a quote, until a tick decides
	/// it, past its hour included; and the owner's reserves still in flight.
	/// The
	/// record under `renewing` is left out, as is the reserve holding
	/// `ticket`: the reservation being made is counted by the caller. Walks
	/// the quotes rather than every row: a quote is dropped once its
	/// reservation ends, so the walk follows what is live, not every row the
	/// canister still keeps.
	func openReservationsOf(owner : Principal, renewing : Types.EngineId, ticket : ?Nat) : ReservationLimits.Open {
		var reservations = 0;
		var nodes = 0;
		for (subId in billingService.quotedIds().vals()) {
			switch (subscriptionService.get(subId), billingService.quote(subId)) {
				case (?{ state = #Pending; engine_id }, ?quote) {
					switch (engineService.get(engine_id)) {
						case (?engine) if (Principal.equal(engine.owner, owner) and engine.id != renewing) {
							reservations += 1;
							nodes += quote.nodes.size();
						};
						case null ();
					};
				};
				case _ ();
			};
		};
		for ((t, (who, n)) in Map.entries(reservesInFlight)) {
			if (Principal.equal(who, owner) and ?t != ticket) {
				reservations += 1;
				nodes += n;
			};
		};
		{ reservations; nodes };
	};

	/// A user's reserves in flight, by ticket: their owner and the nodes they
	/// hold across their awaits, counted against the owner's limits until
	/// the reservation is persisted or refused. Transient: no call in flight
	/// survives an upgrade.
	transient let reservesInFlight = Map.empty<Nat, (Principal, Nat)>();
	transient var nextReserveTicket = 0;

	/// The owners' cancels and moves of their own reservations, for the cooldown
	/// `reservationLimits` sets (`ReservationLimits.mo`). Transient, like the
	/// tick cooldowns.
	transient let reservationCancels = ReservationLimits.emptyCancels();

	/// When users made their latest new reservations, oldest first, for
	/// `usersReservationCap` ([ReservationLimits.USERS_PER_WINDOW]).
	/// Transient: an upgrade lets at most one more window's worth through.
	transient var usersReservations : [Types.Timestamp] = [];

	/// Why users together may not make another new reservation for `owner`
	/// now ([ReservationLimits.usersRefusal]); `null` when they may. An owner
	/// the canister built an engine for is not held to it, nor counted
	/// ([noteUsersReservation]): they paid before.
	private func usersReservationRefusal(owner : Principal) : ?Types.EngineError {
		if (engineService.hasBuilt(owner)) return null;
		usersReservations := ReservationLimits.recentReservations(usersReservations, now());
		ReservationLimits.usersRefusal(usersReservations, usersReservationCap, now());
	};

	/// Count `owner`'s new reservation at `at` against what users make
	/// together, unless [usersReservationRefusal] does not hold them to it.
	private func noteUsersReservation(owner : Principal, at : Types.Timestamp) {
		if (engineService.hasBuilt(owner)) return;
		usersReservations := ReservationLimits.noteReservation(usersReservations, usersReservationCap, at);
	};

	/// Why `reservationLimits` refuse `owner` a reservation of `nodes` nodes
	/// under `id` now, besides the reserve holding `ticket`; `null` when they
	/// do not. `covered`: the reservation is a move of one whose account
	/// covers it, which no cancel or move of the owner's holds back
	/// ([movableReservation]).
	private func reservationRefusal(owner : Principal, id : Types.EngineId, nodes : Nat, ticket : ?Nat, covered : Bool) : ?Types.EngineError {
		ReservationLimits.refusal(
			reservationLimits,
			openReservationsOf(owner, id, ticket),
			nodes,
			if (not covered) ReservationLimits.recentCancels(reservationCancels, reservationLimits, owner, now()) else [],
			now()
		);
	};

	/// Whether `sub`'s reservation is one its account covers at its last
	/// reading ([Lifecycle.covered]): paid, and waiting only on its nodes.
	private func coveredReservation(sub : Types.Subscription) : Bool {
		switch (billingService.quote(sub.id)) {
			case (?quote) lifecycle.covered(quote);
			case null false;
		};
	};

	/// Reserve an engine: price its nodes for an hour while the owner funds
	/// the billing account. The quote holds no node until its account covers
	/// it: the first buyer to pay gets them. Anyone signed in may reserve one
	/// for themselves — the owner is then the caller, whatever `owner` says,
	/// the id must be one the console mints (`engine-<uuid v4>`), and their
	/// reservations are bound by `reservationLimits`: the nodes one quotes,
	/// how many wait on their funding at once and the nodes those hold, and
	/// how soon they reserve again after cancelling many. A platform admin
	/// reserves for the owner it names, unbounded by those, as the backend's
	/// checkout does; the subnet admins and replica version a reservation
	/// names are bounded for everyone (`ReservationLimits.argsRefusal`). An
	/// id another owner's record holds is refused, whatever became
	/// of that record. The owner's own pending reservation asked for on other
	/// nodes moves onto them when [movableReservation] says it may, keeping
	/// its subscription and so its account.
	public shared ({ caller }) func quoteEngine(
		owner : Principal,
		args : Types.ReserveEngineArgs
	) : async Types.Result<Types.Quote> {
		await* quoteFor(caller, owner, args);
	};

	/// [quoteEngine]'s former name, kept for one release so a console,
	/// processor or backend built before the rename keeps working while they
	/// are upgraded after this canister. Deprecated.
	public shared ({ caller }) func reserveEngine(
		owner : Principal,
		args : Types.ReserveEngineArgs
	) : async Types.Result<Types.Quote> {
		await* quoteFor(caller, owner, args);
	};

	/// [quoteEngine] for `caller`.
	private func quoteFor(
		caller : Principal,
		owner : Principal,
		args : Types.ReserveEngineArgs
	) : async* Types.Result<Types.Quote> {
		if (Principal.isAnonymous(caller)) return #err(#Unauthorized);
		switch (ReservationLimits.argsRefusal(args)) {
			case (?e) return #err(e);
			case null ();
		};
		let admin = authService.isPlatformAdmin(caller);
		let effectiveOwner = if (admin) owner else caller;
		if (not admin and not Engines.isUserMintedId(args.id)) return #err(#BadRequest("an engine id is engine-<uuid v4>"));
		if (args.node_ids.size() < Billing.MIN_NODES) {
			return #err(#BadRequest("an engine needs at least " # Nat.toText(Billing.MIN_NODES) # " nodes"));
		};
		let moving = movableReservation(args.id, effectiveOwner, args.node_ids);
		if (Option.isNull(moving)) {
			// A standing reservation is its owner's: answered to them (a retry
			// keeps its price and its hold), never to anyone else, who would
			// read another user's quote off an id they guessed.
			switch (standingReservationFor(args.id, effectiveOwner)) {
				case (#err e) return #err(e);
				case (#ok(?q)) return #ok(q);
				case (#ok null) ();
			};
			if (takenByAnother(args.id, effectiveOwner)) return #err(#AlreadyExists);
			// Before anything under the id is cleared: a refusal after that
			// would leave the id free for anyone.
			switch (engineService.checkNew(args.id, args.metadata)) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};
		};
		// Below the standing reservation, so a quote made before its node was
		// kept out still stands. Rechecked where the quote is persisted.
		switch (excludedNodes.refusal(args.node_ids, now())) {
			case (?e) return #err(e);
			case null ();
		};
		// A standing reservation was answered above; a new one — or one
		// moved, counted in place of the one it replaces — counts against the
		// user's limits, with their other reserves in flight, and joins those
		// until it ends. Checked again where it is persisted.
		let covered = switch (moving) {
			case (?sub) coveredReservation(sub);
			case null false;
		};
		let ticket = if (admin) null else switch (reservationRefusal(caller, args.id, args.node_ids.size(), null, covered)) {
			case (?e) return #err(e);
			case null {
				let t = nextReserveTicket;
				nextReserveTicket += 1;
				Map.add(reservesInFlight, Nat.compare, t, (caller, args.node_ids.size()));
				?t;
			};
		};
		try {
			switch (moving) {
				case (?sub) await* moveReservation(sub, effectiveOwner, args, ticket);
				case null await* reserveChecked(effectiveOwner, args, caller, ticket);
			};
		} finally {
			switch (ticket) {
				case (?t) Map.remove(reservesInFlight, Nat.compare, t);
				case null ();
			};
		};
	};

	/// `owner`'s reservation under `engineId` that a request for `nodeIds`
	/// moves onto those nodes ([moveReservation]) rather than answering it
	/// unchanged or deciding it: `#Pending`, its quote standing or ended and
	/// not decided yet, on another node set. Unpaid, it holds nothing, so
	/// moving it takes nothing from anyone. A reservation paid for with
	/// cycles whose nodes were taken waits on exactly this: it is not built,
	/// and its account covering it, it is not cancelled either. A user's move
	/// counts as a cancel against their own allowance and is refused once the
	/// reservation is a day old ([ReservationLimits.moveRefusal]), unless its
	/// account covers it; it never counts against what all users make
	/// together, so nobody's moves refuse anyone else's reservation.
	private func movableReservation(engineId : Types.EngineId, owner : Principal, nodeIds : [Principal]) : ?Types.Subscription {
		let ?engine = engineService.get(engineId) else return null;
		if (not Principal.equal(engine.owner, owner) or Option.isSome(engine.deleted_at)) return null;
		let ?sub = subscriptionService.forEngine(engineId) else return null;
		switch (sub.state) {
			case (#Pending) ();
			case _ return null;
		};
		let ?quote = billingService.quote(sub.id) else return null;
		if (lifecycle.sameNodeSet(quote.nodes, nodeIds)) return null;
		?sub;
	};

	/// Move `sub`'s pending reservation onto `args.node_ids`: priced now and
	/// held from every other engine as a new reservation's are, its quote
	/// standing `Billing.RESERVATION_VALIDITY_NS` from now. The subscription
	/// stays, and with it the billing account and whatever it holds; so do
	/// the engine record, its name, and the quote's replica version and
	/// subnet admins. The row is claimed until the new quote stands. The new
	/// quote holds no node until its account covers it, so neither does the
	/// move: its nodes need only be free now.
	private func moveReservation(
		sub : Types.Subscription,
		owner : Principal,
		args : Types.ReserveEngineArgs,
		ticket : ?Nat
	) : async* Types.Result<Types.Quote> {
		// A move stands its quote another hour: bounded per reservation, so
		// what nobody paid for is not kept alive past what the users' cap
		// sizes the canister's records for.
		if (Option.isSome(ticket) and not coveredReservation(sub)) switch (ReservationLimits.moveRefusal(sub.created_at, now())) {
			case (?e) return #err(e);
			case null ();
		};
		switch (lifecycle.refuseToMove(sub, args.node_ids)) {
			case (#err e) return #err(e);
			case _ ();
		};
		if (not writeClaims.claim(sub.id)) return #err(Claims.BUSY);
		try { await* moveHeld(sub, owner, args, ticket) } finally {
			writeClaims.release(sub.id);
		};
	};

	/// The rest of a move, its row claimed.
	private func moveHeld(
		sub : Types.Subscription,
		owner : Principal,
		args : Types.ReserveEngineArgs,
		ticket : ?Nat
	) : async* Types.Result<Types.Quote> {
		let quoted = switch (await* priceQuote(args.node_ids, owner)) {
			case (#err e) return #err(e);
			case (#ok q) q;
		};
		// Re-checked: the registry reads above are commit points. The claim
		// kept every tick, cancel and purchase off the row.
		let old = switch (subscriptionService.get(sub.id), billingService.quote(sub.id)) {
			case (?{ state = #Pending }, ?q) q;
			case _ return #err(#BadRequest("the reservation ended meanwhile; reserve the engine again"));
		};
		switch (excludedNodes.refusal(args.node_ids, now())) {
			case (?e) return #err(e);
			case null ();
		};
		let covered = lifecycle.covered(old);
		if (Option.isSome(ticket)) switch (reservationRefusal(owner, args.id, args.node_ids.size(), ticket, covered)) {
			case (?e) return #err(e);
			case null ();
		};
		// Again after the reads: a move begun just inside the day must not
		// stand a new hour once it is over.
		if (Option.isSome(ticket) and not covered) switch (ReservationLimits.moveRefusal(sub.created_at, now())) {
			case (?e) return #err(e);
			case null ();
		};
		let at = now();
		let quote : Types.Quote = {
			old with
			nodes = quoted;
			required = lifecycle.daysCost(quoted, Billing.GUARANTEE_DAYS);
			expires_at = at + Billing.RESERVATION_VALIDITY_NS;
			created_at = at;
		};
		billingService.putQuote(quote);
		let leaving = Array.filter<Principal>(lifecycle.nodeIdsOf(old), func(n) = not Array.any<Principal>(args.node_ids, func(m) = Principal.equal(m, n)));
		ignore engineService.updateNodeIds(sub.engine_id, args.node_ids, leaving);
		// It ends the quote it replaces, as a cancel does: the owner's own
		// allowance bounds how often they move, not what others reserve.
		if (Option.isSome(ticket) and not covered) ReservationLimits.noteCancel(reservationCancels, reservationLimits, owner, at);
		#ok(quote);
	};

	/// The rest of a reserve, its limits checked and its ticket held while it
	/// awaits.
	private func reserveChecked(
		owner : Principal,
		args : Types.ReserveEngineArgs,
		caller : Principal,
		ticket : ?Nat
	) : async* Types.Result<Types.Quote> {
		// Before any read: every new reservation leaves records behind for
		// the tick pass to remove, so it is held to what all users make
		// together. A standing quote answered again leaves none.
		if (Option.isSome(ticket)) switch (usersReservationRefusal(owner)) {
			case (?e) return #err(e);
			case null ();
		};
		// An id whose hour is over is decided first, as a tick decides it:
		// an account that covers it starts the engine, which then exists;
		// one still short lapses. An id whose reservation lapsed or was
		// cancelled is then free for its owner to take again, cleared where
		// the new one is persisted; any other existing record is not.
		switch (await* decideEndedHour(args.id)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		if (Option.isSome(engineService.get(args.id)) and Option.isNull(lapsedReservation(args.id))) return #err(#AlreadyExists);
		// An unpaid quote holds nothing, so neither does the reserve: two
		// buyers may be quoted the same nodes, and the first to pay for them
		// (`buyEngine`) gets them.
		switch (lifecycle.refuseHeldNodes(args.node_ids, null)) {
			case (#err e) return #err(e);
			case _ ();
		};
		await* reserveHeld(owner, args, caller, ticket);
	};

	/// The rest of a reserve, its nodes found free: price them, then persist
	/// the engine, the row and the quote — the reservation of the whole
	/// engine, standing for `Billing.RESERVATION_VALIDITY_NS` — in one
	/// message, the owner's limits checked in it for a user's (`ticket`).
	private func reserveHeld(
		owner : Principal,
		args : Types.ReserveEngineArgs,
		caller : Principal,
		ticket : ?Nat
	) : async* Types.Result<Types.Quote> {
		let replicaVersion = switch (await* reservedReplicaVersion(args.replica_version)) {
			case (#err e) return #err(e);
			case (#ok v) v;
		};
		let quoted = switch (await* priceQuote(args.node_ids, owner)) {
			case (#err e) return #err(e);
			case (#ok q) q;
		};

		// Re-checked: the registry reads above are commit points.
		switch (standingReservationFor(args.id, owner)) {
			case (#err e) return #err(e);
			case (#ok(?q)) return #ok(q);
			case (#ok null) ();
		};
		if (takenByAnother(args.id, owner)) return #err(#AlreadyExists);
		switch (excludedNodes.refusal(args.node_ids, now())) {
			case (?e) return #err(e);
			case null ();
		};
		if (Option.isSome(ticket)) switch (reservationRefusal(owner, args.id, args.node_ids.size(), ticket, false)) {
			case (?e) return #err(e);
			case null ();
		};
		if (Option.isSome(ticket)) switch (usersReservationRefusal(owner)) {
			case (?e) return #err(e);
			case null ();
		};
		// Cleared in the message that persists the new reservation, so the
		// id is never free for another owner in between.
		purgeLapsedReservation(args.id);
		if (Option.isSome(engineService.get(args.id))) return #err(#AlreadyExists);

		let engine = switch (
			engineService.persistNew(
				owner,
				{
					id = args.id;
					metadata = args.metadata;
					node_ids = args.node_ids;
					replica_version = replicaVersion;
					extra_subnet_admins = args.extra_subnet_admins;
					resource_limits = null;
				}
			)
		) {
			case (#err e) return #err(e);
			case (#ok e) e;
		};

		let at = now();
		let subId = subscriptionService.mint(engine.id, #Pending, caller, at);
		ignore engineService.linkSubscription(engine.id, subId);
		let quote : Types.Quote = {
			subscription_id = subId;
			engine_id = engine.id;
			nodes = quoted;
			account = lifecycle.billingAccountOf(subId);
			// The guarantee the activation takes on, exactly what a later join
			// has to prove; the runway above it is the buyer's choice.
			required = lifecycle.daysCost(quoted, Billing.GUARANTEE_DAYS);
			expires_at = at + Billing.RESERVATION_VALIDITY_NS;
			created_at = at;
			replica_version = replicaVersion;
			extra_subnet_admins = args.extra_subnet_admins;
		};
		billingService.putQuote(quote);
		if (Option.isSome(ticket)) noteUsersReservation(owner, at);
		#ok(quote);
	};

	/// A quote's nodes priced off the canister's registry copy, as
	/// `previewFunding` prices them: the registry sits on another subnet,
	/// and its reads were most of a checkout's wait. Off the registry itself
	/// while the copy catches up, or when it has no priceable record of a
	/// node (one registered since its last sync), so the refusal is the
	/// registry's.
	private func priceQuote(nodeIds : [Principal], owner : Principal) : async* Types.Result<[Types.QuotedNode]> {
		if (registryMirror.caughtUp()) {
			let fromCopy = lifecycle.priceRecords(
				nodeIds,
				owner,
				func(nodeId) {
					switch (registryMirror.registryNode(nodeId)) {
						case (#ok node) ?node;
						case (#err _) null;
					};
				}
			);
			switch (fromCopy) {
				case (?priced) return priced;
				case null ();
			};
		};
		await* lifecycle.priceNodes(nodeIds, owner);
	};

	/// The replica version a reservation builds with. One the registry
	/// would refuse fails the build only once the reservation is funded,
	/// and the build is retried until the engine is deleted, so it is
	/// refused here instead. A blank one runs the standard engine version;
	/// on a network without one (the dev testnet, a local stack) it runs the
	/// NNS subnet's, so whoever reserves sends `""` on every network. A read
	/// that fails for any other reason lets the reservation stand, since the
	/// build still checks — but not a failed read of the NNS subnet's
	/// version: the blank one is known to fail there.
	private func reservedReplicaVersion(requested : Text) : async* Types.Result<Text> {
		// The copy answers as the registry would, with no cross-subnet read:
		// a version it holds, or for a blank one on a network without the
		// standard version, the NNS subnet's. A copy that is behind, or lacks
		// a named version (elected since its last sync), asks the registry.
		if (registryMirror.caughtUp()) {
			if (registryMirror.holdsReplicaVersion(requested)) return #ok(requested);
			if (requested == "") switch (registryMirror.nnsReplicaVersion()) {
				case (?version) return #ok(version);
				case null ();
			};
		};
		switch (await Registry.fetchReplicaVersion(requested)) {
			case (#err(#NotFound)) ();
			case _ return #ok(requested);
		};
		if (requested != "") return #err(#BadRequest("replica version " # requested # " is not elected: pass \"\" to run the standard engine version"));
		switch (await* Registry.fetchNnsReplicaVersion()) {
			case (#ok version) #ok(version);
			case (#err e) #err(#Internal("this network has no standard engine replica version, and the NNS subnet's could not be read: " # Registry.failureText(e)));
		};
	};

	/// Reserve nodes for an addition to a running engine, as `quoteEngine`
	/// reserves an engine's: priced now and held from every other engine for
	/// `Billing.RESERVATION_VALIDITY_NS`, for `changeSubnetMembershipManaged`
	/// to take at those prices. Validated as the change is validated
	/// (`validateManagedMembership`: an active subscription with an open
	/// cycle, no node already in the subnet); the nodes are held from the
	/// free-node check until the quote holds them, and the row is claimed
	/// across the registry reads, as a membership change holds and claims.
	public shared ({ caller }) func reserveNodes(args : Types.ReserveNodesArgs) : async Types.Result<Types.Quote> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		let sub = switch (subscriptionService.forEngine(args.engine_id)) {
			case (?s) s;
			case null return #err(#NotFound);
		};
		if (args.node_ids.size() == 0) return #err(#BadRequest("no nodes to reserve"));
		let asChange : Types.ManagedMembershipArgs = {
			engine_id = args.engine_id;
			node_ids_add = args.node_ids;
			node_ids_remove = [];
		};
		switch (validateManagedMembership(sub, asChange)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		switch (lifecycle.hold(args.node_ids, ?sub.id)) {
			case (#err e) return #err(e);
			case _ ();
		};
		if (not writeClaims.claim(sub.id)) {
			lifecycle.releaseHolds(args.node_ids);
			return #err(Claims.BUSY);
		};
		try { await* lifecycle.reserveAdditions(sub, args.node_ids) } finally {
			lifecycle.releaseHolds(args.node_ids);
			writeClaims.release(sub.id);
		};
	};

	/// Reserve a change's additions for the managed change that follows, as
	/// `reserveNodes` reserves them — validated as the change is validated,
	/// the nodes held from the free-node check until the quote holds them,
	/// the row claimed across the registry reads — for a caller that made no
	/// reservation of its own (`changeSubnetMembership` on a managed row).
	/// A reservation of another set standing for the engine is refused, as
	/// `reserveNodes` refuses it: it may be a managed change's, made moments
	/// ago and about to be joined (the row's claim is released between the
	/// two calls), and nothing here can tell it from one abandoned; it is
	/// cancelled, or lapses within its hour.
	private func reserveForChange(
		sub : Types.Subscription,
		args : Types.ManagedMembershipArgs
	) : async* Types.Result<Types.Quote> {
		let asReserve : Types.ManagedMembershipArgs = {
			engine_id = args.engine_id;
			node_ids_add = args.node_ids_add;
			node_ids_remove = [];
		};
		switch (validateManagedMembership(sub, asReserve)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		switch (lifecycle.hold(args.node_ids_add, ?sub.id)) {
			case (#err e) return #err(e);
			case _ ();
		};
		if (not writeClaims.claim(sub.id)) {
			lifecycle.releaseHolds(args.node_ids_add);
			return #err(Claims.BUSY);
		};
		try { await* lifecycle.reserveAdditions(sub, args.node_ids_add) } finally {
			lifecycle.releaseHolds(args.node_ids_add);
			writeClaims.release(sub.id);
		};
	};

	/// End the engine's reservation — a pending engine's, or a running
	/// engine's addition — and answer with it (`Lifecycle.cancelQuote`).
	/// A platform admin ends any; the engine's owner (whom `quoteEngine`
	/// recorded) ends their own engine's while it is `#Pending` — reserved,
	/// not funded, nothing built — so a buyer who backs out of the payment
	/// frees the nodes at once rather than at the hour; never a funded
	/// engine's, nor a running engine's addition, which the backend's scaling
	/// owns. A reservation whose account covers it is funded, unless another
	/// engine took some of its nodes: never built, it ends like an unpaid one,
	/// what landed staying on its account. The anonymous principal is nobody. Refused while a managed step
	/// holds the row: a pending engine's cancel moves the row, and must not
	/// land inside a drive's await. An owner's own cancel counts toward the
	/// cooldown `reservationLimits` sets; a platform admin's does not.
	public shared ({ caller }) func cancelQuote(engineId : Types.EngineId) : async Types.Result<Types.Quote> {
		await* cancelFor(caller, engineId);
	};

	/// [cancelQuote]'s former name, kept for one release for callers built
	/// before the rename. Deprecated.
	public shared ({ caller }) func cancelReservation(engineId : Types.EngineId) : async Types.Result<Types.Quote> {
		await* cancelFor(caller, engineId);
	};

	/// [cancelQuote] for `caller`.
	private func cancelFor(caller : Principal, engineId : Types.EngineId) : async* Types.Result<Types.Quote> {
		if (Principal.isAnonymous(caller)) return #err(#Unauthorized);
		let sub = switch (subscriptionService.forEngine(engineId)) {
			case (?s) s;
			case null return #err(#NotFound);
		};
		let admin = authService.isPlatformAdmin(caller);
		if (not admin) {
			let ownPending = switch (sub.state, engineService.get(engineId)) {
				case (#Pending, ?engine) Principal.equal(engine.owner, caller);
				case _ false;
			};
			if (not ownPending) return #err(#Unauthorized);
		};
		let ended = await* endReservation(sub);
		switch (ended) {
			case (#ok _) if (not admin) ReservationLimits.noteCancel(reservationCancels, reservationLimits, caller, now());
			case (#err _) ();
		};
		ended;
	};

	/// The rest of `cancelQuote`, its caller allowed to end `sub`'s
	/// reservation.
	private func endReservation(sub : Types.Subscription) : async* Types.Result<Types.Quote> {
		if (writeClaims.inFlight(sub.id)) return #err(Claims.BUSY);
		let ?quote = billingService.quote(sub.id) else return lifecycle.cancelQuote(sub);
		switch (sub.state) {
			case (#Pending) {};
			case _ return lifecycle.cancelQuote(sub);
		};
		// With no cycles ledger nothing can have landed on the account.
		if (not lifecycle.ledgerConfigured()) return lifecycle.cancelQuote(sub);
		// The money decides here too: an account that already covers the
		// reservation is not cancelled, and a tick starts the engine — unless
		// another engine took some of its nodes, so no tick ever will. Under
		// the row's claim, so nothing lands a write between the read and the
		// cancel.
		if (not writeClaims.claim(sub.id)) return #err(Claims.BUSY);
		let read = try { await* lifecycle.balanceOf(sub.id) } catch (e) {
			writeClaims.release(sub.id);
			throw e;
		};
		let answer = switch (read, subscriptionService.get(sub.id)) {
			case (#err e, _) #err(e);
			case (#ok _, null) #err(#NotFound);
			case (#ok balance, ?current) {
				if (balance >= quote.required and lifecycle.unbuildable(current, lifecycle.nodeIdsOf(quote)).size() == 0) {
					#err(#BadRequest("the account already covers the reservation; the engine starts at its next tick"));
				} else lifecycle.cancelQuote(current);
			};
		};
		writeClaims.release(sub.id);
		answer;
	};

	/// One tick per subscription at most every ten seconds for a manager of
	/// its engine: a tick reads the ledger.
	transient let ACTIVATION_COOLDOWN_NS : Int64 = 10_000_000_000;

	/// And at most once a minute for anyone else, a payment processor ticking
	/// after a delivery among them: what a stranger can make the canister
	/// spend is one ledger read an engine a minute.
	transient let OPEN_TICK_COOLDOWN_NS : Int64 = 60_000_000_000;

	private func reservationEnded() : Types.EngineError = #BadRequest("the reservation ended unfunded (it lapsed, or was cancelled); reserve the engine again");

	/// Platform-admin teardown: the same as `deleteEngine` (the owner's
	/// delete, from the console), stamped `#Deleted` with
	/// `#AdminOverride` on the log. Every guarantee is paid at once and the
	/// nodes are quotable again straight away, as on any exit. A parked
	/// engine is ended the same way, its record dropped.
	///
	/// Idempotent, and it settles a row already terminated while its cycle
	/// still held its nodes, should one ever exist.
	public shared ({ caller }) func forceTerminateManagedSubscription(
		id : Types.SubscriptionId
	) : async Types.Result<Types.Subscription> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		let sub = switch (subscriptionService.get(id)) {
			case (?s) s;
			case null return #err(#NotFound);
		};
		// Deliberately wider than `deleteEngine`'s managed path, which wants
		// a live cycle or quote: re-running this is allowed, and by then both
		// are gone — a closed cycle is what proves the row was
		// canister-managed at all.
		let everManaged = lifecycle.isManaged(id) or billingService.listCycles(id).size() > 0;
		if (not everManaged) {
			return #err(#BadRequest("subscription is not canister-managed"));
		};
		if (not writeClaims.claim(id)) return #err(Claims.BUSY);
		try { await* lifecycle.teardown(sub, #Forced) } finally { writeClaims.release(id) };
	};

	public shared ({ caller }) func changeSubnetMembershipManaged(
		args : Types.ManagedMembershipArgs
	) : async Types.Result<Types.BillingCycle> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		let sub = switch (subscriptionService.forEngine(args.engine_id)) {
			case (?s) s;
			case null return #err(#NotFound);
		};
		await* changeManagedMembership(sub, args);
	};

	/// An owner's node change on an engine the canister bills: add one node,
	/// remove one, or swap one for one. The managed change as
	/// `changeSubnetMembership` makes it on a managed row — validated, the
	/// addition reserved at today's price, then joined — behind the rules the
	/// backend applied before only it could change nodes
	/// ([validateOwnerNodeChange]). The engine's `#Owner` only, as only an
	/// owner changes nodes in the console; a platform admin is one by
	/// synthesis, though the backend keeps to `changeSubnetMembershipManaged`.
	///
	/// What the console checks on top protects the owner's own engine, so it
	/// stays there for now: waiting for a node that just joined to catch up
	/// (read off the nodes' metrics, which a canister cannot read), a class
	/// migration the owner started, and the nodes an on-demand template
	/// claimed, which `quoteEngine` does not know either.
	///
	/// A refusal after the addition was reserved releases the reservation, so
	/// the owner can pick another node at once rather than wait out its hour;
	/// a controller failure keeps it, since the registry change may have run.
	public shared ({ caller }) func changeEngineNodes(
		args : Types.ManagedMembershipArgs
	) : async Types.Result<Types.BillingCycle> {
		if (Principal.isAnonymous(caller)) return #err(#Unauthorized);
		switch (authService.requireOwner(caller, args.engine_id)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		// First, before anything scans the lists: `validateManagedMembership`
		// compares every addition with every removal, so two long lists would
		// cost the shared canister quadratic work before the limit refused them.
		switch (NodeChanges.shape(args.node_ids_add.size(), args.node_ids_remove.size())) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		let ?sub = managedRowOf(args.engine_id) else return #err(#BadRequest("engine is not canister-managed"));
		switch (validateManagedMembership(sub, args)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		switch (validateOwnerNodeChange(sub, args)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		let changed = if (args.node_ids_add.size() == 0) {
			await* changeManagedMembership(sub, args);
		} else {
			switch (await* reserveForChange(sub, args)) {
				case (#err e) return #err(e);
				case (#ok _) ();
			};
			// Judged again: the reservation's registry reads are commit points,
			// and another change may have landed on the engine meanwhile.
			let joined = switch (validateOwnerNodeChange(sub, args)) {
				case (#err e) #err(e);
				case (#ok()) await* changeManagedMembership(sub, args);
			};
			switch (joined) {
				case (#err(#ControllerError _)) ();
				case (#err _) releaseAddition(sub.id);
				case (#ok _) ();
			};
			joined;
		};
		switch (changed) {
			case (#ok _) await* syncRegistryAfterChange();
			case (#err _) ();
		};
		changed;
	};

	/// Read the change back into the registry copy before answering, as the
	/// backend has `runRegistrySync` do after its own changes: every reader
	/// of an engine's nodes reads the copy, so without it the owner's console
	/// would show the old node set until the timer's next sync. A failed read
	/// is not a failed change — the change is on-chain, and the timer catches
	/// the copy up.
	private func syncRegistryAfterChange() : async* () {
		try {
			ignore (if (registrySyncRunning and not registrySyncReplays) await* catchUpRegistry() else await* syncRegistry());
		} catch (e) {
			telemetry.log(#registry_sync, "engine-canister: registry sync after an owner's node change failed: " # Error.message(e));
		};
	};

	/// The rules [changeEngineNodes] adds to `validateManagedMembership`
	/// (`NodeChanges`) for a change already in one of the offered shapes: a
	/// removal of a node in the subnet, the replicas left, a joining node
	/// `listAvailableNodes` would offer this engine (free in the registry
	/// copy, of an offered type, not held by another engine, not kept out by
	/// the backend: what the backend offered owners), and its class against
	/// the node it replaces or, for a plain add, the engine's slowest node.
	/// Members and their classes are read off the open cycle, the joining
	/// node off the registry copy, which refuses while it catches up, as
	/// `previewFunding` does.
	private func validateOwnerNodeChange(
		sub : Types.Subscription,
		args : Types.ManagedMembershipArgs
	) : Types.Result<()> {
		let ?cycle = billingService.openCycle(sub.id) else return #err(#BadRequest("engine is not canister-managed"));
		let members = List.empty<Types.NodeType>();
		for (line in cycle.nodes.vals()) {
			if (Billing.isInSubnet(line)) List.add(members, line.node.node_type);
		};
		var replaced : ?Types.NodeType = null;
		for (n in args.node_ids_remove.vals()) {
			switch (billingService.billedNode(cycle, n)) {
				case (?line) if (Billing.isInSubnet(line)) replaced := ?line.node.node_type else return #err(notInSubnet(n));
				case null return #err(notInSubnet(n));
			};
		};
		switch (NodeChanges.limits(List.size(members), args.node_ids_remove.size(), args.node_ids_add.size())) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		switch (excludedNodes.refusal(args.node_ids_add, now())) {
			case (?e) return #err(e);
			case null ();
		};
		// As `listAvailableNodes` answers this engine: its own holds — the
		// addition's reservation, a node it removed inside its guarantee —
		// count as free.
		let held = Set.fromIter(lifecycle.heldNodeIds(?sub.id).vals(), Principal.compare);
		for (n in args.node_ids_add.vals()) {
			if (not registryMirror.caughtUp()) return #err(#Internal("the canister's registry copy is still catching up"));
			let joining = switch (registryMirror.freeNodeById(n, func(id) = Set.contains(held, Principal.compare, id))) {
				case (?node) node.node_type;
				case null return #err(#BadRequest("node " # Principal.toText(n) # " is not available to this engine: it is in a subnet, held by another engine, or not offered to engines"));
			};
			let reference = switch (replaced, NodeChanges.slowest(List.toArray(members))) {
				case (?outgoing, _) outgoing;
				case (null, ?slowest) slowest;
				case (null, null) return #err(#BadRequest("engine has no nodes to match a joining node against"));
			};
			switch (NodeChanges.joiningClass(joining, reference, Option.isSome(replaced))) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};
		};
		#ok(());
	};

	private func notInSubnet(node : Principal) : Types.EngineError = #BadRequest("node " # Principal.toText(node) # " is not in this engine's subnet");

	/// Drop the reservation of a running engine's addition after the change
	/// it was made for was refused. Best effort: skipped while another write
	/// holds the row, and a reservation left standing lapses within its hour.
	private func releaseAddition(id : Types.SubscriptionId) {
		if (writeClaims.inFlight(id)) return;
		switch (subscriptionService.get(id)) {
			case (?({ state = #Active } and current)) ignore lifecycle.cancelQuote(current);
			case _ ();
		};
	};

	/// The most nodes `previewFunding` takes on either side: more than any
	/// subnet holds, so no change it is asked about comes near it, while no
	/// caller can make the open query scan an arbitrarily long list.
	transient let MAX_PREVIEW_NODES : Nat = 100;

	/// What a membership change and a deposit would leave — the drain date an
	/// add, a removal or an "Add funds" would give, from the canister's own
	/// arithmetic. A membership change is validated and checked against the
	/// held nodes as `changeSubnetMembershipManaged` checks it; a deposit
	/// alone only needs the engine to be canister-managed (an open cycle, or a
	/// quote waiting on its funding). Then `Lifecycle.previewFunding` quotes
	/// and projects off the account's last reading, on the clock as it
	/// stands, with the nodes new to the cycle priced off the registry copy
	/// (`RegistryMirror.registryNode`): a query can call neither the ledger
	/// nor the registry. `#Internal` while the copy catches up, so a caller
	/// can tell a node it lacks from a copy not yet read whole. Nothing is
	/// written, so nothing is claimed. Open to
	/// anyone, like the funding position it projects from
	/// (`getFundingPosition`) and the marketplace prices it quotes at: what
	/// a caller tells only shapes the answer that caller gets. Being open, it
	/// refuses longer node lists than any change has ([MAX_PREVIEW_NODES])
	/// before it scans them.
	public shared query ({ caller }) func previewFunding(
		args : Types.FundingPreviewArgs
	) : async Types.Result<Types.FundingPreview> {
		if (args.node_ids_add.size() > MAX_PREVIEW_NODES or args.node_ids_remove.size() > MAX_PREVIEW_NODES) {
			return #err(#BadRequest("a preview names at most " # Nat.toText(MAX_PREVIEW_NODES) # " nodes added and as many removed"));
		};
		let sub = switch (subscriptionService.forEngine(args.engine_id)) {
			case (?s) s;
			case null return #err(#NotFound);
		};
		let nodeIdsAdd = args.node_ids_add;
		let changesNodes = nodeIdsAdd.size() > 0 or args.node_ids_remove.size() > 0;
		if (not changesNodes and args.deposit == 0) {
			return #err(#BadRequest("nothing to preview"));
		};
		if (changesNodes) {
			let membership : Types.ManagedMembershipArgs = {
				engine_id = args.engine_id;
				node_ids_add = nodeIdsAdd;
				node_ids_remove = args.node_ids_remove;
			};
			switch (validateManagedMembership(sub, membership)) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};
			switch (lifecycle.refuseHeldNodes(nodeIdsAdd, ?sub.id)) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};
		} else if (not lifecycle.isManaged(sub.id)) {
			return #err(#BadRequest("engine is not canister-managed"));
		};
		let preview = lifecycle.previewFunding(
			sub,
			args,
			func(nodeId) {
				if (not registryMirror.caughtUp()) return #err(#Internal("the canister's registry copy is still catching up"));
				switch (registryMirror.registryNode(nodeId)) {
					case (#ok node) #ok(node);
					case (#err reason) #err(#BadRequest(reason));
				};
			}
		);
		switch (preview) {
			case (#ok p) #ok({
				p with current = positionFor(caller, p.current);
				after = positionFor(caller, p.after);
			});
			case (#err e) #err(e);
		};
	};

	/// The managed membership change, after the caller resolved the row:
	/// validated, the additions held, the row claimed, then
	/// `Lifecycle.changeMembership`. Shared by the managed endpoint and by
	/// the legacy one when it finds a managed row.
	private func changeManagedMembership(
		sub : Types.Subscription,
		args : Types.ManagedMembershipArgs
	) : async* Types.Result<Types.BillingCycle> {
		switch (validateManagedMembership(sub, args)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		// The additions are held from here until the cycle holds them, so no
		// reserve or other join can take them while this call awaits. A node
		// this engine removed earlier in the cycle, still reserved for it,
		// is not held against it: it rejoins on its own line.
		switch (lifecycle.hold(args.node_ids_add, ?sub.id)) {
			case (#err e) return #err(e);
			case _ ();
		};
		if (not writeClaims.claim(sub.id)) {
			lifecycle.releaseHolds(args.node_ids_add);
			return #err(Claims.BUSY);
		};
		try { await* lifecycle.changeMembership(sub, args) } finally {
			lifecycle.releaseHolds(args.node_ids_add);
			writeClaims.release(sub.id);
		};
	};

	/// A managed membership change that can go ahead: an active subscription
	/// with an open cycle, something to change, no node both added and
	/// removed, no addition already in the subnet, and at least
	/// `Billing.MIN_NODES` left. A node that has a line in this cycle it left
	/// may be added: it rejoins on that line. Shared by the change and its
	/// preview, so the preview refuses what the change would refuse.
	private func validateManagedMembership(
		sub : Types.Subscription,
		args : Types.ManagedMembershipArgs
	) : Types.Result<()> {
		let cycle = switch (billingService.openCycle(sub.id)) {
			case (?c) c;
			case null return #err(#BadRequest("engine is not canister-managed"));
		};
		switch (sub.state) {
			case (#Active) ();
			case _ return #err(#InvalidTransition("membership changes need an active subscription"));
		};
		if (args.node_ids_add.size() == 0 and args.node_ids_remove.size() == 0) {
			return #err(#BadRequest("no membership change requested"));
		};
		for (n in args.node_ids_add.vals()) {
			if (containsPrincipal(args.node_ids_remove, n)) {
				return #err(#BadRequest("node " # Principal.toText(n) # " is both added and removed"));
			};
			switch (billingService.billedNode(cycle, n)) {
				case (?line) {
					if (Billing.isInSubnet(line)) {
						return #err(#BadRequest("node " # Principal.toText(n) # " is already in this engine's subnet"));
					};
				};
				case null ();
			};
		};
		if (billingService.subnetSize(cycle, args.node_ids_remove) + args.node_ids_add.size() < Billing.MIN_NODES) {
			return #err(#BadRequest("an engine needs at least " # Nat.toText(Billing.MIN_NODES) # " nodes"));
		};
		#ok(());
	};

	/// Bring an engine the backend has been billing under canister-managed
	/// billing — the migration's mid state — or a parked one back under it.
	/// Its nodes are priced at today's marketplace and locked, a cycle of
	/// `Billing.CYCLE_DAYS` opens with the first day prepaid — cycle 0 for an
	/// engine new to the canister, the next number for a parked one — and
	/// from then on the machine bills the row like any other, from its
	/// balance, however far that reaches; the row keeps its state. No
	/// balance is asked for: fund the billing account for the days it should
	/// run, before or after. Adopted nodes start past any guarantee,
	/// their floor being the old model's, so a teardown owes nothing beyond
	/// the days served. Idempotent: an engine already managed answers with its
	/// open cycle. Platform-admin only.
	public shared ({ caller }) func adoptEngine(args : Types.AdoptEngineArgs) : async Types.Result<Types.BillingCycle> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		let engine = switch (engineService.get(args.engine_id)) {
			case (?e) e;
			case null return #err(#NotFound);
		};
		if (Option.isSome(engine.deleted_at)) return #err(#BadRequest("engine is deleted"));
		if (Option.isNull(engine.subnet_id)) return #err(#BadRequest("engine has no subnet to bill"));
		let sub = switch (subscriptionService.forEngine(engine.id)) {
			case (?s) s;
			case null return #err(#BadRequest("engine has no subscription"));
		};
		if (not Lifecycle.billsDaily(sub.state)) return #err(#InvalidTransition("only a live subscription can be adopted"));
		switch (billingService.openCycle(sub.id)) {
			case (?cycle) return #ok(cycle);
			case null ();
		};
		if (Option.isSome(billingService.quote(sub.id))) {
			return #err(#BadRequest("engine is already reserved under canister-managed billing"));
		};
		if (engine.node_ids.size() < Billing.MIN_NODES) {
			return #err(#BadRequest("an engine needs at least " # Nat.toText(Billing.MIN_NODES) # " nodes"));
		};
		if (not writeClaims.claim(sub.id)) return #err(Claims.BUSY);
		try { await* lifecycle.adopt(sub, engine) } finally {
			writeClaims.release(sub.id);
		};
	};

	/// The parked engine `engineId` names, as a deposit brings it back: the
	/// deferral a drain wrote, on a row still alive, with a subnet and enough
	/// nodes to bill. `null` for any other engine.
	private func parkedEngine(engineId : Types.EngineId) : ?(Types.Subscription, Types.Engine) {
		let ?engine = engineService.get(engineId) else return null;
		if (Option.isSome(engine.deleted_at) or Option.isNull(engine.subnet_id) or engine.node_ids.size() < Billing.MIN_NODES) return null;
		let ?sub = subscriptionService.forEngine(engine.id) else return null;
		switch (deferralService.get(sub.id)) {
			case (?{ cause = #Drained }) ();
			case _ return null;
		};
		if (not Lifecycle.billsDaily(sub.state)) return null;
		?(sub, engine);
	};

	/// A parked engine's tick, off the balance it just read: revived, as
	/// `adoptEngine` takes it back, once the account's free balance covers
	/// [Lifecycle.REVIVE_MIN_DAYS] past the owner's halt line at today's
	/// prices (`getReviveQuote`); the tick then holds it to its halt line,
	/// which runs it. Its owner pays through a payment processor's add-funds,
	/// whose tick after delivery revives it at once; the pass revives one paid
	/// any other way. Short of that it stays parked. The caller holds the
	/// row's write claim.
	private func reviveIfCovered(id : Types.SubscriptionId, balance : Types.CyclesAmount) : async* () {
		let ?sub = subscriptionService.get(id) else return;
		let ?(_, engine) = parkedEngine(sub.engine_id) else return;
		let quoted = switch (await* priceQuote(engine.node_ids, engine.owner)) {
			case (#err e) {
				telemetry.log(#tick, "engine-canister: revival of subscription " # Nat.toText(id) # " not priced: " # debug_show (e));
				return;
			};
			case (#ok q) q;
		};
		switch (lifecycle.revive(sub, engine, quoted, balance)) {
			case (#ok _) telemetry.log(#tick, "engine-canister: subscription " # Nat.toText(id) # " revived by its balance");
			case (#err _) ();
		};
	};

	/// What a parked engine's account must hold for a deposit to revive it
	/// ([reviveIfCovered]), off the registry copy and the account's last
	/// reading: a query can call neither the registry nor the ledger. For the
	/// engine's owner or an admin of it, or a platform admin. `#BadRequest`
	/// for an engine not parked, and while no balance has been read
	/// (`refreshFundingPosition` reads it); `#Internal` while the copy catches
	/// up or lacks one of the engine's nodes.
	public shared query ({ caller }) func getReviveQuote(engineId : Types.EngineId) : async Types.Result<Types.ReviveQuote> {
		switch (authService.roleFor(caller, engineId)) {
			case null return #err(#Unauthorized);
			case _ ();
		};
		let ?(sub, engine) = parkedEngine(engineId) else return #err(#BadRequest("engine is not parked"));
		if (not registryMirror.caughtUp()) return #err(#Internal("the canister's registry copy is still catching up"));
		let priced = lifecycle.priceRecords(
			engine.node_ids,
			engine.owner,
			func(nodeId) {
				switch (registryMirror.registryNode(nodeId)) {
					case (#ok node) ?node;
					case (#err _) null;
				};
			}
		);
		let quoted = switch (priced) {
			case (?#ok q) q;
			case (?#err e) return #err(e);
			case null return #err(#Internal("the canister's registry copy lacks one of the engine's nodes"));
		};
		let days = lifecycle.reviveDays(sub);
		let required = lifecycle.reviveRequired(sub, quoted);
		// No reading is an unknown balance, not an empty one: a quote off
		// it would ask a funded account for the whole week again.
		let position = switch (lifecycle.snapshotPosition(sub)) {
			case (?p) p;
			case null return #err(#BadRequest("no balance has been read for this subscription yet; refreshFundingPosition reads it"));
		};
		// What the account still owes is paid out of a deposit first, so the
		// shortfall counts it: off the free balance, which stops at zero, an
		// account owing more than it holds would be asked too little.
		let needed = required + position.pending;
		#ok({
			daily_cost = required / days;
			days;
			required;
			free = position.free;
			shortfall = if (position.engine_balance >= needed) 0 else needed - position.engine_balance;
		});
	};

	public shared ({ caller }) func runBillingPass() : async Types.Result<Nat> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok(await tickAll());
	};

	/// One subscription's turn: read its billing account's balance off the
	/// ledger (the reading `getFundingPosition` answers from), then step its
	/// billing until neither its state nor its billing clock moves, and hold
	/// it to its halt line ([holdHaltLine]). The pass's unit of work, every
	/// `TICK_PERIOD_NS` for every engine the canister bills or has parked; a
	/// parked engine is read and not billed. A reserved engine's tick starts
	/// it once its account covers the quote ([Lifecycle.drive]). Asked from
	/// outside — the buyer's console after a purchase, the console once a
	/// payment processor says it sent the cycles, the backend once its own
	/// checkout funded the account — it starts an engine and makes a deposit
	/// show at once rather than at the next pass. A reservation that ended unfunded is answered
	/// as such, so a buyer's console knows to reserve again.
	///
	/// Anyone: a payment processor ticks the engine it just delivered to, so
	/// the deposit shows at once and the backend can read the canister by
	/// query alone. A tick moves nothing the pass would not move at that
	/// moment, so what a caller can cost the canister is a ledger read: one
	/// tick per subscription every `ACTIVATION_COOLDOWN_NS` for a manager of
	/// its engine (its `#Owner`, a reservation's buyer included, or an
	/// `#Admin`), every `OPEN_TICK_COOLDOWN_NS` for anyone else, as often as
	/// it likes for a platform admin.
	public shared ({ caller }) func tickSubscription(
		id : Types.SubscriptionId
	) : async Types.Result<Types.Subscription> {
		let admin = authService.isPlatformAdmin(caller);
		let sub = switch (subscriptionService.get(id)) {
			case (?s) s;
			case null return #err(#NotFound);
		};
		// Managers and everyone else wait apart: a stranger's ticks never
		// hold off an owner's.
		let (ticks, cooldown) = if (authService.managesPayments(caller, sub.engine_id)) (managerTicks, ACTIVATION_COOLDOWN_NS) else (openTicks, OPEN_TICK_COOLDOWN_NS);
		// A reservation that ended — never built, nothing billed — is told
		// so, whoever swept it: the buyer's console reads it as "reserve
		// again".
		switch (sub.state) {
			case (#Terminated _) {
				if (billingService.listCycles(sub.id).size() == 0) return #err(reservationEnded());
			};
			case _ ();
		};
		if (not lifecycle.isTracked(id)) {
			return #err(#BadRequest("subscription is not canister-managed"));
		};
		let startedAt = Int.toInt64(Time.now());
		if (not admin) {
			switch (Map.get(ticks, Nat.compare, id)) {
				case (?last) if (startedAt - last < cooldown) {
					return #err(#BadRequest("the account was read moments ago; try again shortly"));
				};
				case _ ();
			};
		};
		if (not writeClaims.claim(id)) return #err(Claims.BUSY);
		if (not admin) Map.add(ticks, Nat.compare, id, startedAt);
		try {
			// This tick holds the account's claim, so no write is in flight on
			// it: the balance read matches the payments still waiting.
			// The halt line is held only off a balance this tick read: an older
			// reading may predate a payment that took the engine past it.
			let read = switch (await* lifecycle.balanceOf(id)) {
				case (#err e) {
					telemetry.log(#balance_read, "engine-canister: balance of subscription " # Nat.toText(id) # " not read: " # debug_show (e));
					false;
				};
				case (#ok balance) {
					// A parked engine paid for comes back here, then runs below.
					if (lifecycle.isParked(id)) await* reviveIfCovered(id, balance);
					true;
				};
			};
			// Read again: the reads awaited.
			switch (subscriptionService.get(id)) {
				case null #err(#NotFound);
				case (?current) {
					if (not lifecycle.isManaged(id)) return #ok(current);
					switch (await* lifecycle.drive(current)) {
						// The tick lapsed the reservation: answered as ended, so an
						// `ok` on a reservation always means it started.
						case (#ok({ state = #Terminated _ })) #err(reservationEnded());
						case (#ok driven) #ok(if (read) await* holdHaltLine(driven) else driven);
						case other other;
					};
				};
			};
		} finally { writeClaims.release(id) };
	};

	/// When each subscription's last tick asked by a manager of its engine
	/// started.
	transient let managerTicks = Map.empty<Types.SubscriptionId, Types.Timestamp>();

	/// When each subscription's last tick asked by anyone else started.
	transient let openTicks = Map.empty<Types.SubscriptionId, Types.Timestamp>();

	public shared ({ caller }) func runSettlementPass() : async Types.Result<Nat> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok(await drainOnce());
	};

	/// The readings pass now: answers how many readings it recorded, 0 while
	/// another pass is still running.
	public shared ({ caller }) func runReadingPass() : async Types.Result<Nat> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok(await refreshReadings());
	};

	// Set while the timer's registry sync runs: one the timer finds still
	// running is left to it rather than doubled.
	transient var registrySyncRunning = false;

	// Set while that sync replays history into a copy that had not caught up
	// when it began (after the copy was emptied). Not the copy's own
	// `caughtUp`, which an ordinary sync also clears between its replies.
	transient var registrySyncReplays = false;

	/// The timer's registry sync ([catchUpRegistry]), unless one is running.
	/// `async*`, so the check and the flag are taken in the caller's message:
	/// as a self-call, a second caller could see no sync running between the
	/// first's call and its body, and answer the version the copy was at.
	private func syncRegistry() : async* Nat64 {
		if (registrySyncRunning) return registryMirror.version();
		registrySyncRunning := true;
		registrySyncReplays := not registryMirror.caughtUp();
		try { await* catchUpRegistry() } finally {
			registrySyncRunning := false;
			registrySyncReplays := false;
		};
	};

	/// Bring the registry copy up to the registry's latest version, a reply
	/// at a time (`RegistryMirror`). A failed read, or a reply the copy can't
	/// take, stops the sync where it got to, and the next one starts from
	/// there. Answers the version the copy is at.
	func catchUpRegistry() : async* Nat64 {
		label replies loop {
			let since = registryMirror.version();
			switch (await* Registry.fetchChangesSince(since, RegistryMirror.keeps)) {
				case (#err e) {
					telemetry.registrySyncFailed();
					telemetry.log(#registry_sync, "engine-canister: registry sync stopped at version " # Nat64.toText(registryMirror.version()) # ": " # debug_show (e));
					break replies;
				};
				case (#ok reply) switch (registryMirror.apply(since, reply)) {
					case (#err reason) {
						telemetry.registrySyncFailed();
						telemetry.log(#registry_sync, "engine-canister: registry sync stopped at version " # Nat64.toText(registryMirror.version()) # ": " # reason);
						break replies;
					};
					case (#ok more) if (not more) {
						telemetry.registrySynced();
						break replies;
					};
				};
			};
		};
		registryMirror.version();
	};

	/// The registry sync now, as the timer runs it every
	/// `REGISTRY_SYNC_PERIOD_NS`: answers the registry version the copy is
	/// at, which holds every change the registry had when the call began
	/// unless a read failed. So a caller that has just changed the registry
	/// (a membership change, a halt) reads the change back from the copy
	/// next. It runs beside a sync the timer has running, whose last read
	/// may predate the change — but not while that sync replays the history
	/// into a copy that has not caught up: the copy answers nothing until it
	/// has, and a second replay would only double the reads. Platform admin.
	public shared ({ caller }) func runRegistrySync() : async Types.Result<Nat> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		let version = if (registrySyncRunning and not registrySyncReplays) {
			await* catchUpRegistry();
		} else { await* syncRegistry() };
		#ok(Nat64.toNat(version));
	};

	/// Point the canister at a cycles ledger. Refused while the ledger would
	/// change under a write in flight — it took the ledger it started with, and
	/// reads the account's balance off whichever one is set by then — under a
	/// proxy creation whose outcome is unknown, or while a payment waits: those
	/// are sent again with their ledger deduplication time, which only the
	/// ledger they were sent to can answer; another would send them afresh.
	/// Nor once a payment is recorded: the records name this ledger's blocks.
	public shared ({ caller }) func setCyclesLedger(id : ?Principal) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		if (id != cyclesLedger and (writeClaims.anyInFlight() or proxyService.anyCreating() or paymentService.anyWaiting() or paymentService.anyRecorded())) {
			return #err(#BadRequest("the cycles ledger cannot change while a write is in flight, a proxy's creation is unresolved or a payment is waiting, nor once a payment is recorded"));
		};
		cyclesLedger := id;
		#ok(());
	};

	public query func getCyclesLedger() : async ?Principal {
		cyclesLedger;
	};

	/// The fee the canister counts the ledger as charging. Refused while a
	/// write is in flight — a proxy's top-up or reclaim counts with the fee it
	/// read as it started — while a proxy's creation is unresolved, or while a
	/// proxy's top-up is waiting: neither call names its fee, so a repeat is
	/// counted at the fee in force, which must be the one the call was first
	/// sent with.
	public shared ({ caller }) func setLedgerFee(fee : Types.CyclesAmount) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		if (fee != ledgerFee and (writeClaims.anyInFlight() or proxyService.anyCreating() or paymentService.anyTopUpWaiting())) {
			return #err(#BadRequest("the ledger fee cannot change while a write is in flight, a proxy's creation is unresolved or a proxy's top-up is waiting"));
		};
		ledgerFee := fee;
		#ok(());
	};

	public query func getLedgerFee() : async Types.CyclesAmount {
		ledgerFee;
	};

	// --- unspent returns ---

	/// Name the account `returnUnspent` sends an ended engine's unspent cycles
	/// to — the payment processor's that funded them — or `null` to stop
	/// returns. Refuses an account of this canister's own: the cycles would
	/// land on one of its billing accounts. Refuses a subaccount that is not 32
	/// bytes: the ledger would reject every transfer, and the return it left
	/// waiting would block the next one. Platform-admin only.
	public shared ({ caller }) func setReturnAccount(account : ?Types.LedgerAccount) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		switch (account) {
			case (?{ owner; subaccount }) {
				if (Principal.equal(owner, selfPrincipal())) {
					return #err(#BadRequest("the return account cannot be one of this canister's own"));
				};
				switch (subaccount) {
					case (?sub) if (sub.size() != 32) {
						return #err(#BadRequest("a subaccount must be 32 bytes, not " # Nat.toText(sub.size())));
					};
					case null ();
				};
			};
			case null ();
		};
		returnAccount := account;
		#ok(());
	};

	public query func getReturnAccount() : async ?Types.LedgerAccount {
		returnAccount;
	};

	/// Send what subscription `id`'s engine left on its billing account to the
	/// return account (`setReturnAccount`): the whole balance less the ledger
	/// fee, as a `#Return` payment the settlement pass sends and records like a
	/// payout. Only for a row that ended (`#Terminated`) and owes nothing more
	/// from the account: no payment waiting — its last cycle's payouts and burn
	/// go first — and no `buyEngine` return. Answers the payment it opened; a
	/// balance the fee would swallow opens none. Cycles that reach the account
	/// later, a proxy's reclaim, are returned by calling again. A row no longer
	/// kept — a quote that ended unpaid, removed by the tick pass
	/// ([pruneEndedQuotes]), or a hard delete's — ended too: cycles sent to
	/// its account since are returned the same way. Platform-admin only.
	public shared ({ caller }) func returnUnspent(id : Types.SubscriptionId) : async Types.Result<Types.PaymentIntent> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		let ?to = returnAccount else return #err(#BadRequest("no return account is set (setReturnAccount)"));
		switch (subscriptionService.get(id)) {
			case (?{ state = #Terminated _ }) ();
			case (?_) return #err(#BadRequest("subscription " # Nat.toText(id) # " has not ended"));
			case null if (id >= nextSubscriptionId) return #err(#NotFound);
		};
		// The settlement pass skips a claimed subscription, so nothing leaves the
		// account between the balance read and the payment it opens.
		if (not writeClaims.claim(id)) return #err(Claims.BUSY);
		try {
			if (paymentService.pendingFor(id).size() > 0) {
				return #err(#BadRequest("subscription " # Nat.toText(id) # " still has payments waiting; run the settlement pass first"));
			};
			if (Option.isSome(Purchases.owedReturn(purchases, id))) {
				return #err(#BadRequest("subscription " # Nat.toText(id) # " still owes a buyEngine return"));
			};
			let balance = switch (await* lifecycle.balanceOf(id)) {
				case (#ok b) b;
				case (#err e) return #err(e);
			};
			if (balance <= ledgerFee) return #err(#BadRequest("nothing to return: the balance does not cover the ledger fee"));
			#ok(paymentService.open(id, #Return({ to }), Nat.sub(balance, ledgerFee), ledgerFee, now()));
		} finally { writeClaims.release(id) };
	};

	// --- reservation limits ---

	/// Set what one owner's own reservations may hold and how often they may
	/// cancel one and reserve again (`Types.ReservationLimits`). Applies to
	/// the next reservation; one standing is not ended by a lower limit.
	/// Refused when a node limit is below an engine's smallest size.
	/// Platform-admin only.
	public shared ({ caller }) func setReservationLimits(limits : Types.ReservationLimits) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		switch (ReservationLimits.validate(limits)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		reservationLimits := limits;
		#ok(());
	};

	/// The limits `quoteEngine` holds a user's own reservations to. Open
	/// to anyone, like the prices.
	public query func getReservationLimits() : async Types.ReservationLimits {
		reservationLimits;
	};

	/// Set the most new reservations all users together make within an
	/// hour (`ReservationLimits.USERS_PER_WINDOW` until set), or lift that cap
	/// with `null`. Owners the canister built an engine for and a platform
	/// admin's reservations are never counted. Applies to the next
	/// reservation. Refused for 0: `max_open_reservations = 0` stops users
	/// reserving. Platform-admin only.
	public shared ({ caller }) func setUsersReservationCap(cap : ?Nat) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		switch (ReservationLimits.validateUsersCap(cap)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		usersReservationCap := cap;
		#ok(());
	};

	/// The cap `quoteEngine` holds what all users reserve together in an
	/// hour to, `null` for none. Open to anyone, like the limits.
	public query func getUsersReservationCap() : async ?Nat {
		usersReservationCap;
	};

	// --- reservations and purchases ---

	transient let QUOTE_EXPIRED = "quote_expired: the reservation's quote has ended; reserve the engine again";

	/// Buy a reserved engine: take `amount` cycles from the caller's account
	/// into the engine's billing account, out of an allowance the caller gave
	/// this canister (`icrc2_approve` on the cycles ledger, spender this
	/// canister and `spender_subaccount`), and start the engine on them. The
	/// quote has to stand and `amount` cover its `required`. In order:
	/// - its nodes checked: someone else's is `nodes_taken`, one another
	///   purchase is collecting for right now `Claims.BUSY` (ask again);
	/// - the transfer checked against what the ledger is sure to refuse — a
	///   fee other than its own, a memo past its 32 bytes, a time past its
	///   window or ahead of its clock — answered as the ledger would answer
	///   it, nothing read; and a caller whose purchases moved nothing
	///   `Purchases.MAX_REFUSALS` times within the hour is `Claims.BUSY`
	///   until the oldest of them is an hour old, nothing read; so is a
	///   caller that never bought an engine asking for nodes that such
	///   callers' purchases held and moved nothing
	///   `Purchases.MAX_NODE_REFUSALS` times within the hour, however many
	///   principals they asked from (a platform admin apart, both; the
	///   payment processor named by `setReturnAccount` apart, the second). So no one
	///   holds a reservation from its buyers with transfers that cannot land;
	/// - the caller's money read on the ledger: an allowance or a balance
	///   short of `amount` and its fee is `transfer_failed`, and nothing is
	///   held — so no one claims a node without the cycles to pay for it;
	/// - the nodes checked again and claimed for this call alone, so a second
	///   purchase of any of them in these seconds is `Claims.BUSY` before it
	///   takes anything;
	/// - the cycles taken: the engine starts (`#ReadyToCreate`) in the
	///   message they land in, and the claim ends with the call. A refused
	///   transfer is `transfer_failed`, nothing moved.
	/// So two buyers never both pay for a node. Should the nodes be found
	/// taken once the cycles landed all the same, they go straight back, the
	/// ledger's fee less (`nodes_taken` with the block). Anyone may pay for a
	/// reservation; the engine is its owner's. With `created_at_time`, a call
	/// repeated with the same caller, engine and time answers what the first
	/// did (`Purchases`), one made while the first is still running is
	/// `Claims.BUSY`, and the ledger deduplicates the transfer on it: a caller
	/// that lost an answer asks again with the same arguments.
	public shared ({ caller }) func buyEngine(args : Types.BuyEngineArgs) : async Types.BuyEngineResult {
		if (Principal.isAnonymous(caller)) return #err(#Unauthorized);
		switch (args.created_at_time) {
			case (?t) {
				let k = Purchases.key(caller, args.engine_id, t);
				switch (Map.get(purchases, Text.compare, k)) {
					case (?p) return await* answerPurchase(k, p, false);
					case null ();
				};
				// A repeat that arrives while the first is still running — its
				// caller's wait timed out and it asked again — is busy, asked
				// again: never refused off a state the first is about to
				// change (its reservation started, the caller's allowance or
				// balance spent), which its caller would read as nothing bought.
				if (Map.containsKey(buysInFlight, Text.compare, k)) return #err(Claims.BUSY);
				Map.add(buysInFlight, Text.compare, k, ());
				try { await* buyChecked<system>(caller, args, ?k) } finally {
					Map.remove(buysInFlight, Text.compare, k);
				};
			};
			case null await* buyChecked<system>(caller, args, null);
		};
	};

	/// The purchases `buyEngine` is making now, by their key (caller, engine
	/// and time), so that a repeat never runs beside the first.
	transient let buysInFlight = Map.empty<Text, ()>();

	/// Each caller's purchases that read the ledger and moved nothing,
	/// within the hour ([Purchases.refusedUntil]).
	transient let buyRefusals = Purchases.emptyRefusals();

	/// Each node's purchases by callers that never bought an engine that held
	/// it and moved nothing, within the hour ([Purchases.nodesRefusedUntil]).
	transient let nodeBuyRefusals = Purchases.emptyRefusals();

	/// The callers that bought an engine with `buyEngine` before
	/// ([Purchases.buyers]).
	transient let buyers = Purchases.buyers(purchases);

	/// Whether `caller` is held to its own count of purchases that moved
	/// nothing alone, never to a node's: one that bought an engine before,
	/// or the payment processor — the owner of the account a platform admin
	/// named for its returns (`setReturnAccount`), which buys for its card
	/// buyers whether or not it bought before.
	private func countedPerCallerOnly(caller : Principal) : Bool {
		if (Purchases.isBuyer(buyers, caller)) return true;
		switch (returnAccount) {
			case (?{ owner }) Principal.equal(owner, caller);
			case null false;
		};
	};

	/// The answer to a purchase of `nodes` by `caller` while its purchases
	/// that moved nothing fill the hour, or, for a caller that never bought
	/// an engine and is not the payment processor, while such callers'
	/// purchases of any of those nodes that
	/// held them and moved nothing do: busy, asked again once the oldest of
	/// them is an hour old, so a payment processor waits rather than giving
	/// up. `null` when it may buy, as a platform admin always may.
	private func buysRefused(caller : Principal, nodes : [Principal]) : ?Types.BuyEngineResult {
		if (authService.isPlatformAdmin(caller)) return null;
		let at = now();
		switch (Purchases.refusedUntil(buyRefusals, caller, at)) {
			case (?until) return ?#err(#BadRequest(Claims.BUSY_TEXT # " for this caller: its last " # Nat.toText(Purchases.MAX_REFUSALS) # " purchases within the hour moved nothing; ask again in " # Int.toText(waitSeconds(until, at)) # " seconds"));
			case null ();
		};
		if (countedPerCallerOnly(caller)) return null;
		let ?until = Purchases.nodesRefusedUntil(nodeBuyRefusals, nodes, at) else return null;
		?#err(#BadRequest(Claims.BUSY_TEXT # " for these nodes: " # Nat.toText(Purchases.MAX_NODE_REFUSALS) # " purchases of them within the hour by callers that never bought an engine moved nothing; ask again in " # Int.toText(waitSeconds(until, at)) # " seconds, or pay with a plain transfer to the reservation's account"));
	};

	private func waitSeconds(until : Types.Timestamp, at : Types.Timestamp) : Int = Int.max(1, (Int64.toInt(until - at) + 999_999_999) / 1_000_000_000);

	/// `buyEngine` past its repeat checks: the purchase under `key` (none
	/// without a time) is this call's alone.
	private func buyChecked<system>(caller : Principal, args : Types.BuyEngineArgs, key : ?Text) : async* Types.BuyEngineResult {
		let quoted = switch (buyable(args)) {
			case (#ok((_, n))) n;
			case (#refused r) return r;
		};
		switch (Purchases.foreseenRefusal(args, ledgerFee, now())) {
			case (?r) return r;
			case null ();
		};
		switch (buysRefused(caller, quoted)) {
			case (?r) return r;
			case null ();
		};
		let ledger = switch (requireLedger()) {
			case (#ok l) l;
			case (#err e) return #err(e);
		};
		// The money first: no one claims a node without the cycles to pay
		// for it.
		let need = args.amount + (switch (args.fee) { case (?f) f; case null ledgerFee });
		let from = { owner = caller; subaccount = args.from_subaccount };
		let spender = { owner = Principal.fromActor(self); subaccount = args.spender_subaccount };
		let (allowance, balance) = try {
			let allowed = ledger.icrc2_allowance({ account = from; spender });
			let held = ledger.icrc1_balance_of(from);
			(await allowed, await held);
		} catch (e) {
			return #err(#Internal("the cycles ledger could not be read: " # Error.message(e)));
		};
		let usable = switch (allowance.expires_at) {
			case (?at) if (Nat64.toNat(at) <= Int.abs(Time.now())) 0 else allowance.allowance;
			case null allowance.allowance;
		};
		if (usable < need) {
			Purchases.noteRefusal(buyRefusals, caller, now(), false);
			return #transfer_failed(#InsufficientAllowance({ allowance = usable }));
		};
		if (balance < need) {
			Purchases.noteRefusal(buyRefusals, caller, now(), false);
			return #transfer_failed(#InsufficientFunds({ balance }));
		};
		// Checked again: the reads awaited. Then the row and the nodes are
		// claimed in this same message, so nothing slips in between.
		let (sub, nodes) = switch (buyable(args)) {
			case (#ok c) c;
			case (#refused r) return r;
		};
		switch (buysRefused(caller, nodes)) {
			case (?r) return r;
			case null ();
		};
		if (not writeClaims.claim(sub.id)) return #err(Claims.BUSY);
		switch (lifecycle.holdToBuy(sub, nodes)) {
			case (#err _) {
				writeClaims.release(sub.id);
				return #err(Claims.BUSY);
			};
			case (#ok _) ();
		};
		let answer = try { await* buyClaimed(caller, args, key, sub, nodes, ledger) } finally {
			lifecycle.releaseHolds(nodes);
			writeClaims.release(sub.id);
		};
		switch (answer) {
			case (#bought { subscription_id }) startSoon<system>(subscription_id);
			case _ ();
		};
		answer;
	};

	/// Whether `args` may buy its engine now, before and after the reads of
	/// `buyEngine`: the reservation `#Pending`, no cycles of a beaten purchase
	/// still owed back from its account, its quote standing and covered by
	/// `amount`, and its nodes neither someone else's (`nodes_taken`) nor
	/// claimed by another purchase collecting right now (`Claims.BUSY`). The
	/// reservation and its quote's nodes, or the answer that refuses it.
	private func buyable(args : Types.BuyEngineArgs) : {
		#ok : (Types.Subscription, [Principal]);
		#refused : Types.BuyEngineResult;
	} {
		let ?sub = subscriptionService.forEngine(args.engine_id) else return #refused(#err(#NotFound));
		switch (sub.state) {
			case (#Pending) ();
			case _ return #refused(#err(#BadRequest("the engine is not a reservation waiting for its payment")));
		};
		// Cycles a beaten purchase left on the account are owed back before
		// anyone buys the reservation, so nothing it builds can spend them:
		// asked again shortly, like a write in flight. A repeat of that
		// purchase is answered from its record before this.
		if (owedReturnOf(sub.id) != null) return #refused(#err(Claims.BUSY));
		let ?quote = billingService.quote(sub.id) else return #refused(#err(#BadRequest(QUOTE_EXPIRED)));
		if (not Billing.isLive(quote, now())) return #refused(#err(#BadRequest(QUOTE_EXPIRED)));
		if (args.amount < quote.required) {
			return #refused(#err(#BadRequest("the amount is below the quote's required " # Nat.toText(quote.required) # " cycles")));
		};
		let nodes = lifecycle.nodeIdsOf(quote);
		let taken = lifecycle.takenToBuy(sub, nodes);
		if (taken.size() > 0) return #refused(#nodes_taken({ nodes = taken; returned = null }));
		if (lifecycle.claimedInFlight(nodes) or writeClaims.inFlight(sub.id)) return #refused(#err(Claims.BUSY));
		#ok((sub, nodes));
	};

	/// The rest of `buyEngine`, its checks passed and its row claimed, so no
	/// tick, cancel or other purchase moves the reservation meanwhile.
	private func buyClaimed(
		caller : Principal,
		args : Types.BuyEngineArgs,
		key : ?Text,
		sub : Types.Subscription,
		held : [Principal],
		ledger : Ledger.Ledger
	) : async* Types.BuyEngineResult {
		let from = { owner = caller; subaccount = args.from_subaccount };
		let answer = try {
			await ledger.icrc2_transfer_from({
				spender_subaccount = args.spender_subaccount;
				from;
				to = lifecycle.billingLedgerAccount(sub.id);
				amount = args.amount;
				fee = args.fee;
				memo = args.memo;
				created_at_time = args.created_at_time;
			});
		} catch (e) {
			return #err(#Internal("cycles ledger icrc2_transfer_from failed: " # Error.message(e)));
		};
		let block = switch (answer) {
			case (#Ok b) b;
			// The same transfer landed before, under a record no longer kept:
			// the cycles are on the account, and are decided now.
			case (#Err(#Duplicate { duplicate_of })) duplicate_of;
			case (#Err e) {
				Purchases.noteRefusal(buyRefusals, caller, now(), true);
				if (not countedPerCallerOnly(caller)) Purchases.noteNodeRefusal(nodeBuyRefusals, held, now());
				return #transfer_failed(e);
			};
		};
		// Nothing awaited since the transfer's answer: the nodes checked here
		// are the ones the engine starts on, in this same message.
		lifecycle.forgetReading(sub.id);
		let purchaseKey = switch (key) {
			case (?k) k;
			case null Purchases.blockKey(caller, args.engine_id, block);
		};
		let at = now();
		let taken = switch (subscriptionService.get(sub.id), billingService.quote(sub.id)) {
			case (?current, ?quote) {
				let nodes = lifecycle.takenToBuy(current, lifecycle.nodeIdsOf(quote));
				let pending = switch (current.state) {
					case (#Pending) true;
					case _ false;
				};
				if (pending and nodes.size() == 0) switch (lifecycle.startBought(current)) {
					case (#ok _) {
						Map.add(purchases, Text.compare, purchaseKey, { subscription_id = sub.id; block; outcome = #bought; at });
						Purchases.noteBuyer(buyers, caller);
						return #bought({ subscription_id = sub.id; block });
					};
					case (#err _) nodes;
				} else nodes;
			};
			case _ [];
		};
		let back = if (args.amount > ledgerFee) Nat.sub(args.amount, ledgerFee) else 0;
		let purchase : Types.Purchase = {
			subscription_id = sub.id;
			block;
			outcome = #returned({ nodes = taken; to = from; amount = back; block = null });
			at;
		};
		Map.add(purchases, Text.compare, purchaseKey, purchase);
		noteOwedReturns(+1);
		await* answerPurchase(purchaseKey, purchase, true);
	};

	/// What a recorded purchase answers: bought, or its nodes taken, with the
	/// block that sent its cycles back — sending them first if that is
	/// still owed. `claimed`: the caller holds the reservation's write claim
	/// already (`buyClaimed`); otherwise the send takes it.
	private func answerPurchase(key : Text, p : Types.Purchase, claimed : Bool) : async* Types.BuyEngineResult {
		switch (p.outcome) {
			case (#bought) #bought({ subscription_id = p.subscription_id; block = p.block });
			case (#returned r) {
				switch (r.block) {
					case (?b) #nodes_taken({ nodes = r.nodes; returned = ?b });
					case null {
						let sent = if (claimed) await* sendBackClaimed(key) else await* sendBack(key, p.subscription_id);
						switch (sent) {
							case (#ok b) #nodes_taken({ nodes = r.nodes; returned = ?b });
							case (#err e) #err(e);
						};
					};
				};
			};
		};
	};

	/// [sendBackClaimed] under the reservation's write claim: one send of a
	/// return at a time, whoever asks — a repeat of the purchase, the tick
	/// pass — so two can never both send it.
	private func sendBack(key : Text, subscriptionId : Types.SubscriptionId) : async* Types.Result<Nat> {
		if (not writeClaims.claim(subscriptionId)) return #err(Claims.BUSY);
		try { await* sendBackClaimed(key) } finally {
			writeClaims.release(subscriptionId);
		};
	};

	/// The ledger keeps a transfer's deduplication time for a day: a return
	/// still owed past most of that starts a new window ([sendBackClaimed]).
	transient let RETURN_WINDOW_NS : Int64 = 82_800_000_000_000;

	/// Send a purchase's cycles back from the engine's billing account, its
	/// record read again under the claim. Sent with the same deduplication
	/// time every time, so a send that landed is not sent twice. Every send's
	/// answer is recorded in the message it lands in (the call waits for
	/// one), and only one send runs at a time, so a return still owed has
	/// never landed: one owed past most of the ledger's window has its time
	/// moved to now, written before the send, and every retry deduplicates on
	/// that one. Recorded once it lands.
	private func sendBackClaimed(key : Text) : async* Types.Result<Nat> {
		let ?stored = Map.get(purchases, Text.compare, key) else return #err(#NotFound);
		let #returned r = stored.outcome else return #err(#BadRequest("nothing to send back"));
		switch (r.block) {
			case (?b) return #ok(b);
			case null ();
		};
		if (r.amount == 0) {
			Map.add(purchases, Text.compare, key, { stored with outcome = #returned({ r with block = ?stored.block }) });
			noteOwedReturns(-1);
			return #ok(stored.block);
		};
		let ledger = switch (requireLedger()) {
			case (#ok l) l;
			case (#err e) return #err(e);
		};
		let p = if (now() - stored.at > RETURN_WINDOW_NS) {
			let renewed = { stored with at = now() };
			Map.add(purchases, Text.compare, key, renewed);
			renewed;
		} else stored;
		let answer = try {
			await ledger.icrc1_transfer({
				from_subaccount = ?Subaccounts.billing(p.subscription_id);
				to = r.to;
				amount = r.amount;
				// The ledger's own fee, never one named: a fee that moved would
				// otherwise refuse the return on every retry.
				fee = null;
				memo = ?Text.encodeUtf8("buyEngine return");
				created_at_time = ?Purchases.returnTime(p);
			});
		} catch (e) {
			return #err(#Internal("the cycles could not be sent back yet (" # Error.message(e) # "); ask again"));
		};
		let block = switch (answer) {
			case (#Ok b) b;
			case (#Err(#Duplicate { duplicate_of })) duplicate_of;
			case (#Err e) return #err(#Internal("the cycles could not be sent back yet (" # Ledger.transferErrorText(e) # "); ask again"));
		};
		lifecycle.forgetReading(p.subscription_id);
		switch (Map.get(purchases, Text.compare, key)) {
			case (?current) {
				Map.add(purchases, Text.compare, key, { current with outcome = #returned({ r with block = ?block }) });
				noteOwedReturns(-1);
			};
			case null ();
		};
		#ok(block);
	};

	/// Send the cycles every purchase still owes back, and forget the
	/// purchases past their keeping and the callers past their refusals:
	/// the tick pass, first thing.
	private func sendOwedReturns() : async* () {
		Purchases.prune(purchases, now());
		Purchases.pruneRefusals(buyRefusals, now());
		Purchases.pruneRefusals(nodeBuyRefusals, now());
		for ((key, p) in Purchases.owed(purchases).vals()) {
			switch (await* sendBack(key, p.subscription_id)) {
				case (#ok _) ();
				case (#err e) telemetry.log(#tick, "engine-canister: a purchase's cycles are still owed back (" # key # "): " # debug_show (e));
			};
		};
	};

	/// Build a bought engine now rather than at the next pass: its row is
	/// `#ReadyToCreate`, and the step that builds it is the tick's.
	private func startSoon<system>(id : Types.SubscriptionId) {
		ignore Timer.setTimer<system>(
			#seconds 0,
			func() : async () {
				let ?sub = subscriptionService.get(id) else return;
				if (not writeClaims.claim(id)) return;
				try { ignore await* lifecycle.drive(sub) } finally {
					writeClaims.release(id);
				};
			}
		);
	};

	// --- rollout switches ---

	/// Flip the platform-wide switches (see `Types.FeatureFlags`).
	/// `deferred_delete` is read at an unfunded day-check: on, the engine is
	/// parked for `adoptEngine` or `executeDeferredDeletion`; off, it is
	/// deleted. Engines already parked stay parked either way.
	/// Platform-admin only; also settable via `InitArgs.feature_flags`.
	public shared ({ caller }) func setFeatureFlags(flags : Types.FeatureFlags) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		featureFlags := flags;
		#ok(());
	};

	public query func getFeatureFlags() : async Types.FeatureFlags {
		featureFlags;
	};

	/// Every parked engine — drained under `deferred_delete`, or a build
	/// fence's orphan the controller refused: which subnet, why, and since
	/// when. Platform-admin only.
	public shared query ({ caller }) func listDeferredDeletions() : async Types.Result<[Types.DeferredDeletion]> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok(deferralService.all());
	};

	/// End one parked engine — drained under `deferred_delete`, or a build
	/// fence's orphan the controller refused — whatever the switch says: the
	/// admin's decision after reviewing it (the other one being `adoptEngine`,
	/// which takes a drained engine back under billing). The subnet is
	/// deleted, the engine soft-deleted, the row terminated, the record
	/// dropped; a drained row has nothing left to pay, an orphan's row settles
	/// as its teardown would have. Answers with the record carried out;
	/// `#NotFound` when nothing is recorded for the subscription. A refused
	/// `delete_engine` leaves everything as it was, for another call.
	/// Platform-admin only.
	public shared ({ caller }) func executeDeferredDeletion(id : Types.SubscriptionId) : async Types.Result<Types.DeferredDeletion> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		if (not writeClaims.claim(id)) return #err(Claims.BUSY);
		try { await* lifecycle.executeDeferredDeletion(id) } finally { writeClaims.release(id) };
	};

	/// Halt one engine a drain parked running, before drains halted the
	/// engines they park: `#Active → #Frozen`, the subnet halted
	/// controller-first, its data kept. Answers the row as it stands after;
	/// a `#Frozen` row is answered as it is. `#NotFound` when nothing is
	/// parked for the subscription; refused for a build fence's orphan. A
	/// refused halt leaves everything as it was, for another call. Adopted
	/// again (`adoptEngine`), the engine runs from its next tick, or once
	/// its balance is past its halt line. Platform-admin only.
	public shared ({ caller }) func freezeParkedEngine(id : Types.SubscriptionId) : async Types.Result<Types.Subscription> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		if (not writeClaims.claim(id)) return #err(Claims.BUSY);
		try { await* lifecycle.freezeParked(id, caller) } finally { writeClaims.release(id) };
	};

	// --- proxies ---
	//
	// The proxy canisters an engine's canisters make their cycle-bearing calls
	// through, created out of the engine's billing account and topped up from
	// it when they ask (`Proxies.mo`).

	/// Create a proxy for an engine, or finish the one a call under the same
	/// `proxy_id` started: the cycles ledger creates it with
	/// `Proxies.INITIAL_CYCLES` from the engine's billing account, on the
	/// subnet `setProxySubnet` names, and it is installed with the uploaded
	/// proxy wasm, told to relay for the canisters on the engine's subnet and
	/// to ask this canister for a top-up when it runs low
	/// (`requestProxyTopUp`). The engine's owner, or a platform admin. A new
	/// proxy is refused unless the engine has its subnet, this canister bills
	/// it and it is serving, and the engine's free cycles cover
	/// `Proxies.INITIAL_CYCLES` and the ledger's fee — once a billing check
	/// due on it has been run, as the tick pass would, so a creation does
	/// not wait for that pass. This canister is the
	/// proxy's only controller. A repeat with a `proxy_id` already started
	/// takes it up as first asked, off the account its record names, whatever
	/// became of the engine since — learning the outcome of a creation never
	/// answered for, and installing it only while that engine still serves.
	public shared ({ caller }) func createProxy(args : Types.CreateProxyArgs) : async Types.Result<Types.EngineProxy> {
		switch (authService.requireOwner(caller, args.engine_id)) {
			case (#err e) return #err(e);
			case _ ();
		};
		// A creation already started under this id is taken up off the account
		// its record names, as first asked, whatever became of the engine — or
		// the fee — since: only a repeat can find a canister the ledger made but
		// never answered for. Nothing below applies to it.
		switch (proxyService.get(args.engine_id, args.proxy_id)) {
			case (?started) {
				if (not reachesProxy(caller, started)) return #err(#Unauthorized);
				let subId = started.subscription_id;
				if (not writeClaims.claim(subId)) return #err(Claims.BUSY);
				return try { await* proxyService.resume(started, subscriptionService.get(subId)) } finally {
					writeClaims.release(subId);
				};
			};
			case null ();
		};
		switch (Proxies.validateProxyId(args.proxy_id)) {
			case (#err e) return #err(e);
			case _ ();
		};
		let engine = switch (engineService.get(args.engine_id)) {
			case (?e) e;
			case null return #err(#NotFound);
		};
		if (Option.isSome(engine.deleted_at)) return #err(#BadRequest("engine is deleted"));
		// The proxy relays for the canisters on it.
		let ?engineSubnet = engine.subnet_id else return #err(#BadRequest("engine has no subnet yet"));
		let sub = switch (subscriptionService.forEngine(engine.id)) {
			case (?s) s;
			case null return #err(#BadRequest("engine has no subscription"));
		};
		if (Option.isNull(billingService.openCycle(sub.id))) {
			return #err(#BadRequest("this canister does not bill the engine, so it has no billing account to fund a proxy from"));
		};
		if (not Proxies.serving(sub.state)) return #err(#BadRequest("the engine is not serving"));
		if (not writeClaims.claim(sub.id)) return #err(Claims.BUSY);
		try { await* proxyService.create(args, engineSubnet, sub, caller) } finally {
			writeClaims.release(sub.id);
		};
	};

	/// Delete one of an engine's proxies: what it holds sent back to the
	/// engine's billing account, the canister deleted. A
	/// refusal leaves the proxy listed, for a repeat. The engine's owner, or a
	/// platform admin.
	public shared ({ caller }) func deleteProxy(args : Types.DeleteProxyArgs) : async Types.Result<()> {
		switch (authService.requireOwner(caller, args.engine_id)) {
			case (#err e) return #err(e);
			case _ ();
		};
		let ?proxy = proxyService.get(args.engine_id, args.proxy_id) else return #err(#NotFound);
		if (not reachesProxy(caller, proxy)) return #err(#Unauthorized);
		// Keyed by the account that funds it, which outlives a subscription a
		// hard delete dropped: such a proxy can still be deleted.
		let subId = proxy.subscription_id;
		if (not writeClaims.claim(subId)) return #err(Claims.BUSY);
		try { await* proxyService.delete(proxy) } finally { writeClaims.release(subId) };
	};

	/// An engine's proxies. Its owner or admins, or a platform admin — who
	/// alone also sees those left from an earlier engine under the id.
	public shared query ({ caller }) func listProxies(engineId : Types.EngineId) : async Types.Result<[Types.EngineProxy]> {
		switch (authService.requireOwnerOrAdmin(caller, engineId)) {
			case (#err e) #err(e);
			case _ #ok(Array.filter<Types.EngineProxy>(proxyService.forEngine(engineId), func(p) = reachesProxy(caller, p)));
		};
	};

	/// The proxies the engine's canisters can call, to anyone on the engine
	/// (`onEngine`): developers too, whom `listProxies` refuses.
	public shared query ({ caller }) func listEngineProxyIds(engineId : Types.EngineId) : async Types.Result<[Types.EngineProxyId]> {
		let ?engine = engineService.get(engineId) else return #err(#NotFound);
		if (hiddenFrom(caller, engine)) return #err(#NotFound);
		if (not onEngine(caller, engine)) return #err(#Unauthorized);
		#ok(Proxies.callable(proxyService.forEngine(engineId), subscriptionService.idForEngine(engineId)));
	};

	/// Whether `caller`, its engine's owner or admin, may act on `proxy`: a
	/// platform admin always; anyone else only while the proxy is funded from
	/// the subscription its engine id has now. A hard delete drops an engine's
	/// ACL but keeps its proxies, and the id can be backfilled again for
	/// someone else, whose role says nothing about them.
	func reachesProxy(caller : Principal, proxy : Types.EngineProxy) : Bool {
		authService.isPlatformAdmin(caller) or subscriptionService.idForEngine(proxy.engine_id) == ?proxy.subscription_id;
	};

	/// A top-up for the proxy asking: its `top_up_amount`, sent out of its
	/// engine's billing account, when the engine serves, the proxy is below its
	/// `low_threshold`, its top-ups within the hour leave room for it in its
	/// `allowance`, and the engine's free cycles cover it and the ledger's fee,
	/// a billing check due on the engine run first (`Proxies.Service.topUp`).
	/// This canister decides every top-up; the proxy
	/// holds no right to the account. Only the proxy itself may ask. The answer
	/// is plain text, for the proxy to report.
	public shared ({ caller }) func requestProxyTopUp(args : Types.ProxyTopUpArgs) : async Types.ProxyTopUpResult {
		let (asked, canisterId, _) = switch (topUpTarget(args, caller)) {
			case (#err reason) return #err(reason);
			case (#ok target) target;
		};
		switch (await* proxyService.readyForTopUp(asked, canisterId)) {
			case (#err e) return #err(Proxies.reasonOf(e));
			case (#ok) ();
		};
		// Everything again after that read: the proxy, its engine and its hour
		// may have moved meanwhile. A top-up that landed since — counted in
		// the hour, or a waiting one the settlement pass delivered, counted as
		// drawn — makes the balance read stale: the proxy asks again, and is
		// read again.
		let (proxy, _, sub) = switch (topUpTarget(args, caller)) {
			case (#err reason) return #err(reason);
			case (#ok target) target;
		};
		if (proxy.hour_started_at != asked.hour_started_at or proxy.sent_this_hour != asked.sent_this_hour or proxy.drawn != asked.drawn) {
			return #err("a top-up of proxy " # args.proxy_id # " landed while this one was checked; ask again");
		};
		if (not writeClaims.claim(sub.id)) return #err("another write is in flight for this engine; ask again later");
		let sent = try { await* proxyService.topUp(proxy, canisterId, sub) } finally {
			writeClaims.release(sub.id);
		};
		switch (sent) {
			case (#ok amount) #ok(amount);
			case (#err e) #err(Proxies.reasonOf(e));
		};
	};

	/// The ready proxy `args` names, its canister and the subscription that
	/// funds it, when `caller` is that canister and the subscription serves
	/// and is billed here; otherwise why not.
	func topUpTarget(args : Types.ProxyTopUpArgs, caller : Principal) : {
		#ok : (Types.EngineProxy, Principal, Types.Subscription);
		#err : Text;
	} {
		let ?proxy = proxyService.get(args.engine_id, args.proxy_id) else return #err("no proxy " # args.proxy_id # " for engine " # args.engine_id);
		let canisterId = switch (proxy.state) {
			case (#Ready { canister_id }) canister_id;
			case _ return #err("proxy " # args.proxy_id # " is not ready");
		};
		if (caller != canisterId) return #err("only the proxy itself may ask for its top-up");
		let ?sub = subscriptionService.get(proxy.subscription_id) else return #err("the engine's subscription is gone");
		if (not Proxies.serving(sub.state)) return #err("the engine is not serving");
		if (Option.isNull(billingService.openCycle(sub.id))) return #err("this canister does not bill the engine");
		#ok((proxy, canisterId, sub));
	};

	/// Upload the proxy canister's wasm (`src/canisters/proxy-canister`,
	/// gzipped or not), which `createProxy` installs from then on. Proxies
	/// already created keep the code they have until `upgradeProxy` or
	/// `upgradeProxies` runs it on them. Platform-admin only.
	public shared ({ caller }) func setProxyWasm(wasm : Blob) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		proxyWasm := ?wasm;
		#ok(());
	};

	/// The SHA-256 of the proxy wasm `createProxy` installs; `null` before one
	/// is uploaded.
	public query func getProxyWasmHash() : async ?Blob {
		Option.map<Blob, Blob>(proxyWasm, func(w) = Sha256.fromBlob(#sha256, w));
	};

	/// Upload the engine-operator wasm (`src/canisters/engine-operator`), which
	/// this canister installs from then on on every `#Active` engine that has
	/// no operator (`installEngineOperator`), with the platform admin
	/// `setOperatorPlatformAdmin` names. Operators already installed keep their
	/// code until the roll-out upgrades them (`setOperatorRollout`): operators
	/// running the wasm this one replaces may be upgraded from then on, and a
	/// pass starts on them at once rather than at the next minute. Platform
	/// admin or controller: a release's deploy uploads it, and who uploads
	/// does not change who drives the operators.
	public shared ({ caller }) func setOperatorWasm(wasm : Blob) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller) and not Principal.isController(caller)) return #err(#Unauthorized);
		let hash = Sha256.fromBlob(#sha256, wasm);
		let replaced = switch (operatorUpload()) {
			case (?previous) previous.hash != hash;
			case null false;
		};
		switch (operatorUpload()) {
			case (?previous) if (replaced) operatorRollout := OperatorUpgrades.replaced(operatorRollout, previous.hash);
			case null ();
		};
		operatorWasm := ?wasm;
		operatorWasmHash := ?hash;
		if (replaced and operatorRollout.settings.enabled and operatorRollout.halted == null) ignore rollOutOperators();
		#ok(());
	};

	/// The SHA-256 of the engine-operator wasm new operators get; `null` before
	/// one is uploaded.
	public query func getOperatorWasmHash() : async ?Blob {
		Option.map<Blob, Blob>(operatorWasm, func(w) = Sha256.fromBlob(#sha256, w));
	};

	/// Name the platform admin of the operators this canister installs from
	/// now on: their `#PlatformAdmin`, the backend, which drives them through
	/// their methods. This canister stays their only controller. Operators already installed keep theirs.
	/// Platform-admin only.
	public shared ({ caller }) func setOperatorPlatformAdmin(admin : Principal) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		if (Principal.isAnonymous(admin)) return #err(#BadRequest("the anonymous principal cannot drive operators"));
		operatorPlatformAdmin := ?admin;
		#ok(());
	};

	/// The platform admin new operators get; `null` until one is named.
	public query func getOperatorPlatformAdmin() : async ?Principal {
		operatorPlatformAdmin;
	};

	/// `getOperatorPlatformAdmin` under its name from when the uploader was
	/// that admin, which a backend from then reads before it uploads.
	public query func getOperatorWasmUploader() : async ?Principal {
		operatorPlatformAdmin;
	};

	/// The inference settings every new operator is installed with; operators
	/// already installed keep theirs. Platform-admin only. Settings the
	/// operator would trap its install on are refused.
	public shared ({ caller }) func setOperatorInference(inference : Operators.Inference) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		switch (Operators.inferenceError(inference)) {
			case (?message) return #err(#BadRequest(message));
			case null ();
		};
		operatorInference := inference;
		#ok(());
	};

	public query func getOperatorInference() : async Operators.Inference {
		operatorInference;
	};

	/// Install `id`'s engine-operator, or finish an install a failure stopped
	/// (see `Operators.mo`), and answer its canister id. The operator pass does
	/// this every minute for every engine due one. Platform admin, or this
	/// canister.
	public shared ({ caller }) func installEngineOperator(id : Types.EngineId) : async Types.Result<Principal> {
		if (caller != selfPrincipal() and not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		// A second install is refused rather than creating another canister,
		// and so is one that would race an `updateSubnetAdmins`.
		if (Map.containsKey(subnetAdminWriters, Text.compare, id)) return #err(SUBNET_ADMINS_BUSY);
		Map.add(subnetAdminWriters, Text.compare, id, ());
		try { await* operatorService.install(id) } finally {
			Map.remove(subnetAdminWriters, Text.compare, id);
		};
	};

	/// Turn the operator roll-out on or off, and name the engines it upgrades
	/// first (see `OperatorUpgrades.mo`). Turning it on lifts a halt, tries
	/// at once every operator a try left in an error or set aside, and
	/// excuses those set aside so far: they no longer count toward a halt. A
	/// canary must be an engine this canister holds. Platform-admin only.
	public shared ({ caller }) func setOperatorRollout(settings : OperatorUpgrades.Settings) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		for (id in settings.canaries.vals()) {
			if (engineService.get(id) == null) return #err(#BadRequest("no engine " # id));
		};
		if (settings.enabled) {
			operatorRollout := { operatorRollout with settings; halted = null };
			operatorUpgradeService.retryNow();
		} else {
			operatorRollout := { operatorRollout with settings };
		};
		#ok(());
	};

	/// Where the operator roll-out stands: its settings, why it halted, the
	/// wasm in place and the ones it upgrades from, the live engines whose
	/// operator is not known to run it, what each operator was last found
	/// running, and the operators set aside. Platform-admin only.
	public shared query ({ caller }) func getOperatorRollout() : async Types.Result<OperatorUpgrades.Report> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok({
			settings = operatorRollout.settings;
			halted = operatorRollout.halted;
			upgrade_from = operatorRollout.upgrade_from;
			target = Option.map<OperatorUpgrades.Upload, Blob>(operatorUpload(), func(upload) = upload.hash);
			left = operatorUpgradeService.left();
			operators = operatorUpgradeService.list();
			set_aside = operatorUpgradeService.listSetAside();
		});
	};

	/// Bring `id`'s operator to the wasm in place now, as the roll-out's pass
	/// does, whether the roll-out is on, halted or waiting on its canaries,
	/// and answer what it runs. A failure neither halts the roll-out nor sets
	/// the operator aside. Also starts an operator a failed try left stopped.
	/// Platform-admin only.
	public shared ({ caller }) func upgradeEngineOperator(id : Types.EngineId) : async Types.Result<OperatorUpgrades.Check> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		switch (await* operatorUpgradeService.upgrade(id)) {
			case (#ok check) #ok(check);
			case (#retry message) #err(#ControllerError(message));
			case (#failed { error }) #err(#ControllerError(error));
			case (#refused e) #err(e);
		};
	};

	/// The subnet `createProxy` creates new proxies on, an ordinary one; `null`
	/// lets the cycles minting canister choose. Proxies already made stay
	/// where they are. Platform-admin only.
	public shared ({ caller }) func setProxySubnet(subnet : ?Principal) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		proxySubnet := subnet;
		#ok(());
	};

	public query func getProxySubnet() : async ?Principal {
		proxySubnet;
	};

	/// The zone engine platform domains live under, e.g. `opencloud.org`.
	/// `null` reports no `platform_domain`. The backend keeps it in sync,
	/// from the base domain it registers the domains under. Platform-admin
	/// only.
	public shared ({ caller }) func setPlatformBaseDomain(domain : ?Text) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		if (domain == ?"") return #err(#BadRequest("domain must not be empty"));
		platformBaseDomain := domain;
		#ok(());
	};

	public query func getPlatformBaseDomain() : async ?Text {
		platformBaseDomain;
	};

	/// Run the uploaded proxy wasm (`setProxyWasm`) on one installed proxy
	/// this canister holds — its only controller, so nothing else can — in
	/// place: an upgrade, so its canister, cycles and the keys derived through
	/// it stay, installed again with its engine's subnet and its funding,
	/// since the proxy keeps no configuration across an upgrade.
	/// Stopped for the install and started again after. Whatever its
	/// engine's state: a proxy past its engine's service still holds cycles.
	/// A repeat lands the same code again. One created but not known to be
	/// installed is refused (`Proxies.notInstalled`). Platform-admin only.
	public shared ({ caller }) func upgradeProxy(args : Types.UpgradeProxyArgs) : async Types.Result<Types.EngineProxy> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		let ?proxy = proxyService.get(args.engine_id, args.proxy_id) else return #err(#NotFound);
		await* upgradeOneProxy(proxy);
	};

	/// `upgradeProxy` on every installed proxy, one after the other, and a row
	/// for every proxy with a canister: why it does not run the uploaded wasm,
	/// `null` once it does; a refusal does not stop the others. One created
	/// but not known to be installed is not upgraded — it may run older code,
	/// which an upgrade would keep — and is reported for a repeat of
	/// `createProxy`, which reinstalls it, or a `deleteProxy`, so a roll-out
	/// that reads every row as `null` has left no proxy on older code.
	/// Platform-admin only.
	public shared ({ caller }) func upgradeProxies() : async Types.Result<[Types.ProxyUpgrade]> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		let out = List.empty<Types.ProxyUpgrade>();
		for (listed in proxyService.withCanisters().vals()) {
			// Read again: the upgrades before it awaited, and a delete or a
			// repeat may have moved it meanwhile.
			switch (proxyService.get(listed.engine_id, listed.proxy_id)) {
				case (?proxy) {
					switch (proxy.state) {
						case (#Ready { canister_id }) {
							let error = switch (await* upgradeOneProxy(proxy)) {
								case (#ok _) null;
								case (#err e) ?Proxies.reasonOf(e);
							};
							List.add(out, { engine_id = proxy.engine_id; proxy_id = proxy.proxy_id; canister_id; error });
						};
						case (#Created { canister_id }) {
							List.add(out, { engine_id = proxy.engine_id; proxy_id = proxy.proxy_id; canister_id; error = ?Proxies.notInstalled(proxy) });
						};
						case (#Creating) ();
					};
				};
				case null ();
			};
		};
		#ok(List.toArray(out));
	};

	/// One proxy's upgrade under its subscription's write claim: no creation
	/// finishing, top-up or delete moves it meanwhile.
	func upgradeOneProxy(proxy : Types.EngineProxy) : async* Types.Result<Types.EngineProxy> {
		let subId = proxy.subscription_id;
		if (not writeClaims.claim(subId)) return #err(#BadRequest("another write is in flight for this engine; repeat the upgrade"));
		try { await* proxyService.upgrade(proxy) } finally { writeClaims.release(subId) };
	};

	// --- canister-managed reads ---

	/// An engine's funding position off its billing account's last balance
	/// reading, which `snapshot_at` dates — a query cannot read the ledger.
	/// The tick pass reads every engine the canister bills or has parked
	/// every `TICK_PERIOD_NS`, a call that reads the balance to change
	/// something records its reading, and a payout takes what it paid off the
	/// reading: the balance trails a deposit by a period at most, and never
	/// trails the canister's own payments. Open to anyone, like the billing
	/// account it reads (`billingAccount`) and the marketplace prices it pays.
	/// Money decisions read `refreshFundingPosition`. `#BadRequest` for a
	/// row the canister neither bills nor has parked — the pass does not
	/// track it, so a reading left from before would only grow stale — and
	/// while nothing has read the account: just after an upgrade, until the
	/// first pass lands. A reservation never built is `#NotFound` to a
	/// caller with no role on it ([fundingHiddenFrom]).
	public shared query ({ caller }) func getFundingPosition(
		id : Types.SubscriptionId
	) : async Types.Result<Types.FundingPosition> {
		let ?sub = subscriptionService.get(id) else return #err(#NotFound);
		if (fundingHiddenFrom(caller, sub.engine_id)) return #err(#NotFound);
		// A row that ended — its reservation cancelled or lapsed, its engine
		// deleted — has no position: not found, as a row never made. A payment
		// processor reads that as gone and refunds a payment that lands late,
		// where a pending reservation (known, not billed yet) is refused below
		// and funded.
		switch (sub.state) {
			case (#Terminated _) return #err(#NotFound);
			case _ {};
		};
		if (not lifecycle.isTracked(id)) {
			return #err(#BadRequest("the canister neither bills nor has parked this subscription; refreshFundingPosition reads its account"));
		};
		switch (lifecycle.snapshotPosition(sub)) {
			case (?position) #ok(positionFor(caller, position));
			case null #err(#BadRequest("no balance has been read for this subscription yet; refreshFundingPosition reads it"));
		};
	};

	/// `getFundingPosition` of every engine the canister bills or has parked,
	/// in one call; one the readings pass has not read yet is left out until
	/// it has, as is a reservation never built the caller has no role on.
	/// Open to anyone, like `getFundingPosition`.
	public shared query ({ caller }) func listFundingPositions() : async [Types.FundingPosition] {
		Array.filterMap<Types.FundingPosition, Types.FundingPosition>(
			lifecycle.trackedSnapshots(),
			func(p) = switch (p.engine_id) {
				case (?engineId) if (fundingHiddenFrom(caller, engineId)) null else ?positionFor(caller, p);
				case null ?p;
			}
		);
	};

	/// `position` as `caller` reads it: its engine's name only for a caller
	/// on the engine ([onEngine]).
	private func positionFor(caller : Principal, position : Types.FundingPosition) : Types.FundingPosition {
		let named = switch (position.engine_id) {
			case (?id) switch (engineService.get(id)) {
				case (?engine) onEngine(caller, engine);
				case null false;
			};
			case null false;
		};
		if (named) position else ({ position with engine_name = null });
	};

	/// Whether the subscription-keyed funding reads keep `engineId`'s row
	/// from `caller`, as the engine reads keep the engine ([hiddenFrom]): a
	/// subscription id is sequential, where an engine id is a random
	/// string. `getEngineFunding`, keyed by the engine id, still
	/// answers a reservation: a payment processor funds it knowing only that.
	private func fundingHiddenFrom(caller : Principal, engineId : Types.EngineId) : Bool {
		let ?engine = engineService.get(engineId) else return false;
		hiddenFrom(caller, engine);
	};

	/// Whether `who` manages the subscription's engine — its `#Owner` or an
	/// `#Admin` — as a payment processor asks before it lets a signed-in
	/// user change the engine's top-ups or card. Open to anyone: the answer
	/// is one bit about a (subscription, principal) pair, a principal is an
	/// unguessable hash, and the bit is what every member of the engine
	/// already sees. `false` for a subscription the canister does not know,
	/// for the anonymous principal, and for a platform admin with no role of
	/// its own on the engine.
	public query func canManagePayments(id : Types.SubscriptionId, who : Principal) : async Bool {
		let ?sub = subscriptionService.get(id) else return false;
		authService.managesPayments(who, sub.engine_id);
	};

	/// The engine a subscription is for, as a payment processor checks the
	/// engine it was asked to fund against the subscription it delivers to.
	/// Open to anyone: a billed engine's id is on `listFundingPositions`
	/// already. A reservation never built is `null` to a caller with no role
	/// on it ([fundingHiddenFrom]): its engine id is the random string that
	/// keeps it private.
	public shared query ({ caller }) func engineOfSubscription(id : Types.SubscriptionId) : async ?Types.EngineId {
		switch (subscriptionService.get(id)) {
			case (?sub) if (fundingHiddenFrom(caller, sub.engine_id)) null else ?sub.engine_id;
			case null null;
		};
	};

	/// Where a payment processor sends the cycles for an engine it knows
	/// only by id, and whether it still should: the subscription, its billing
	/// account (`billingAccount`), its state, and the funding position
	/// `getFundingPosition` would answer, `null` where that one refuses. A
	/// reserved engine is answered too, `#Pending` — it is what a purchase
	/// funds — with the end of its reservation, so a processor never takes
	/// that end from its buyer. `#NotFound` for an engine id never seen and
	/// for a subscription that ended (its reservation lapsed or was
	/// cancelled, its engine deleted), as `getFundingPosition` answers it:
	/// what a processor reads as gone, refunding a payment it can no longer
	/// deliver. Open to anyone, like the reads it gathers: an engine id is a
	/// random string, and a billed engine's is on `listFundingPositions`
	/// already.
	///
	/// With a principal named, it also answers that principal's own role on
	/// the engine (`Auth.aclRole`): what a processor checks before it adds
	/// funds to a running engine or sets its automatic top-up for the
	/// caller. It answers only about a principal the caller names and never
	/// lists the members.
	public shared query ({ caller }) func getEngineFunding(args : Types.EngineFundingArgs) : async Types.Result<Types.EngineFunding> {
		let ?sub = subscriptionService.forEngine(args.engine_id) else return #err(#NotFound);
		switch (sub.state) {
			case (#Terminated _) return #err(#NotFound);
			case _ {};
		};
		#ok({
			subscription_id = sub.id;
			billing_account = Subaccounts.account(Principal.fromActor(self), sub.id, #billing);
			state = sub.state;
			position = if (lifecycle.isTracked(sub.id)) Option.map<Types.FundingPosition, Types.FundingPosition>(lifecycle.snapshotPosition(sub), func(p) = positionFor(caller, p)) else null;
			role = switch (args.principal) {
				case (?p) authService.aclRole(p, args.engine_id);
				case null null;
			};
			reservation_expires_at = switch (pendingReservationOf(args.engine_id)) {
				case (?quote) ?quote.expires_at;
				case null null;
			};
		});
	};

	/// Draw the engine's halt line: from its next tick (every
	/// `TICK_PERIOD_NS`, and whenever a payment processor delivers), the
	/// canister halts the engine once its balance runs out within `halt_days`
	/// days, and runs it again once a payment takes the drain past them —
	/// `halts_at` on its funding position says when. `null` rubs the line
	/// out: the engine is never halted for non-payment, and runs again if it
	/// was. A halted engine is billed like a running one, so the line moves
	/// no drain date; it only stops the subnet ahead of it. Owner/admin of
	/// the engine, or a platform admin.
	public shared ({ caller }) func setHaltDays(args : Types.SetHaltDaysArgs) : async Types.Result<()> {
		switch (authService.requireOwnerOrAdmin(caller, args.engine_id)) {
			case (#err e) return #err(e);
			case (#ok()) ();
		};
		switch (engineService.get(args.engine_id)) {
			case null return #err(#NotFound);
			case (?{ deleted_at = ?_ }) return #err(#BadRequest("engine is deleted"));
			case _ ();
		};
		haltService.set(args.engine_id, args.halt_days);
	};

	/// `getFundingPosition` off a balance read now, which it records as the
	/// reading the query answers from next. Under the row's claim, so the
	/// balance and the obligations the position subtracts from it are one
	/// snapshot: no settlement can debit the ledger, or drop its intent,
	/// between the read and the arithmetic. What a caller deciding on money
	/// reads. Owner/admin of the engine, or a platform admin.
	public shared ({ caller }) func refreshFundingPosition(
		id : Types.SubscriptionId
	) : async Types.Result<Types.FundingPosition> {
		let sub = switch (requireSubscriptionRead(caller, id)) {
			case (#err e) return #err(e);
			case (#ok s) s;
		};
		if (not writeClaims.claim(id)) return #err(Claims.BUSY);
		try {
			switch (await* lifecycle.balanceOf(id)) {
				case (#err e) #err(e);
				case (#ok balance) #ok(lifecycle.position(sub, balance));
			};
		} finally { writeClaims.release(id) };
	};

	/// The engine's own reservation ([engineReservationOf]): its quote while
	/// it waits on its funding, or on its build once funded. `#NotFound` once
	/// it lapsed, was cancelled or was consumed — and always for an addition's
	/// reservation on a running engine, which `reserveNodes` answers with
	/// itself: the backend reads a quote here as a purchase not yet funded.
	public shared query ({ caller }) func getEngineQuote(engineId : Types.EngineId) : async Types.Result<Types.Quote> {
		switch (authService.roleFor(caller, engineId)) {
			case null return #err(#Unauthorized);
			case _ ();
		};
		switch (engineReservationOf(engineId)) {
			case null #err(#NotFound);
			case (?q) #ok(q);
		};
	};

	public shared query ({ caller }) func getBillingCycle(
		id : Types.SubscriptionId,
		cycleNumber : Nat
	) : async Types.Result<Types.BillingCycle> {
		switch (requireSubscriptionRead(caller, id)) {
			case (#err e) return #err(e);
			case (#ok _) ();
		};
		switch (billingService.cycleAt(id, cycleNumber)) {
			case null #err(#NotFound);
			case (?cycle) #ok(cycle);
		};
	};

	public shared query ({ caller }) func listBillingCycles(
		id : Types.SubscriptionId
	) : async Types.Result<[Types.BillingCycle]> {
		switch (requireSubscriptionRead(caller, id)) {
			case (#err e) return #err(e);
			case (#ok _) ();
		};
		#ok(billingService.listCycles(id));
	};

	public shared query ({ caller }) func getBilledNode(
		args : Types.BilledNodeArgs
	) : async Types.Result<Types.BilledNode> {
		switch (requireSubscriptionRead(caller, args.subscription_id)) {
			case (#err e) return #err(e);
			case (#ok _) ();
		};
		switch (billingService.openCycle(args.subscription_id)) {
			case null #err(#NotFound);
			case (?cycle) {
				switch (billingService.billedNode(cycle, args.node_id)) {
					case null #err(#NotFound);
					case (?n) #ok(n);
				};
			};
		};
	};

	public shared query ({ caller }) func listProviderAccruals(
		provider : Principal
	) : async Types.Result<[Types.ProviderAccrual]> {
		if (not readsProvider(caller, provider)) return #err(#Unauthorized);
		let out = List.empty<Types.ProviderAccrual>();
		for (id in billingService.openCycleIds().vals()) {
			switch (billingService.openCycle(id)) {
				case null ();
				case (?cycle) {
					for (accrual in billingService.accruals(cycle, cycle.ends_at).vals()) {
						if (Principal.equal(accrual.provider, provider)) { List.add(out, accrual) };
					};
				};
			};
		};
		for (intent in paymentService.intentsForProvider(provider).vals()) {
			switch (intent.kind) {
				case (#Payout { cycle_number; node_id }) {
					switch (billingService.cycleAt(intent.subscription_id, cycle_number)) {
						case null ();
						case (?cycle) {
							switch (billingService.billedNode(cycle, node_id)) {
								case null ();
								case (?n) List.add(
									out,
									{
										subscription_id = intent.subscription_id;
										node_id;
										provider;
										days = n.days;
										net = intent.amount;
										cycle_number;
										settles_at = intent.at;
									}
								);
							};
						};
					};
				};
				case _ ();
			};
		};
		#ok(List.toArray(out));
	};

	public shared query ({ caller }) func listProviderPayments(
		provider : Principal
	) : async Types.Result<[Types.PaymentRecord]> {
		if (not readsProvider(caller, provider)) return #err(#Unauthorized);
		#ok(paymentService.recordsForProvider(provider));
	};

	public shared query ({ caller }) func listSubscriptionPayments(
		id : Types.SubscriptionId
	) : async Types.Result<[Types.PaymentRecord]> {
		switch (requireSubscriptionRead(caller, id)) {
			case (#err e) return #err(e);
			case (#ok _) ();
		};
		#ok(paymentService.recordsFor(id));
	};

	/// Every engine's payment records, the oldest first, a page at a time,
	/// and the payments still waiting: what reconciles each billing account's
	/// ledger history, block by block. Open to anyone, like the funding
	/// positions and the billing accounts they read: the ledger shows anyone
	/// the blocks, and the records say what each one paid for.
	public query func listPayments(args : Types.ListPaymentsArgs) : async Types.PaymentsPage {
		paymentService.page(args.start, args.limit);
	};

	/// Every engine the canister bills or has billed, ended ones included,
	/// with its subscription, every billing cycle it ran and every state it
	/// entered, a page at a time by subscription id (`Billing.billedEngines`).
	/// Open to anyone, like `listPayments` and `listFundingPositions`: the
	/// registry already shows a subnet's nodes, and the payment records each
	/// payout's node, cycle and amount. The states leave out who moved the
	/// engine and their note, as `getSubscriptionTransitions` is a platform
	/// admin's.
	public query func listBilledEngines(args : Types.ListBilledEnginesArgs) : async Types.BilledEnginesPage {
		let page = billingService.billedEngines(args.start, args.limit, subscriptionService.stateChangeCount);
		let engines = List.empty<Types.BilledEngine>();
		for ((id, cycles) in page.engines.vals()) {
			// `hardDeleteEngine` drops the subscription of an engine the
			// canister no longer bills and leaves its cycles: with nothing to
			// name the engine, they are left out.
			switch (subscriptionService.get(id)) {
				case (?subscription) List.add(engines, { subscription; cycles; state_changes = subscriptionService.stateChanges(id) });
				case null ();
			};
		};
		{ engines = List.toArray(engines); next = page.next };
	};

	public shared query ({ caller }) func listSettlementAlerts() : async Types.Result<[Types.SettlementAlert]> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok(paymentService.alerts());
	};

	public shared query ({ caller }) func listUnobservedTransfers() : async Types.Result<[Types.PaymentIntent]> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		#ok(paymentService.unobserved());
	};

	transient let OPERATOR_PERIOD_NS : Nat = 60_000_000_000;

	// Set while an operator pass runs: a pass the timer finds still running
	// is left to finish rather than doubled.
	transient var operatorPassRunning = false;

	/// The operator pass: `installEngineOperator` for every engine due one, one
	/// at a time. Answers how many went through.
	private func installOperators() : async Nat {
		if (operatorPassRunning) return 0;
		operatorPassRunning := true;
		try {
			operatorService.forgetGone();
			var installed = 0;
			for (id in operatorService.due().vals()) {
				// A self-call, so one engine's trap rolls back its own message
				// rather than the whole pass.
				let result = try { await self.installEngineOperator(id) } catch (err) {
					#err(#Internal(Error.message(err)));
				};
				switch (result) {
					case (#err e) telemetry.log(#operator_install, "engine-canister: operator install failed for engine " # id # ": " # debug_show (e));
					case (#ok _) installed += 1;
				};
			};
			installed;
		} finally {
			operatorPassRunning := false;
		};
	};

	transient let OPERATOR_ROLLOUT_PERIOD_NS : Nat = 60_000_000_000;

	// Set while a roll-out pass runs: a pass the timer finds still running is
	// left to finish rather than doubled.
	transient var operatorRolloutRunning = false;

	/// The operator roll-out's pass: the operators due an upgrade
	/// (`OperatorUpgrades.select`), one at a time, setting aside those whose
	/// upgrade fails, until a failure halts the roll-out
	/// (`OperatorUpgrades.Service.failed`). Answers how many it upgraded or
	/// found on the wasm in place.
	private func rollOutOperators() : async Nat {
		if (operatorRolloutRunning) return 0;
		operatorRolloutRunning := true;
		try {
			operatorUpgradeService.forgetGone();
			var done = 0;
			label pass for (id in operatorUpgradeService.due().vals()) {
				// Still due: a new wasm, other canaries or a canary just
				// upgraded may have changed what goes while the upgrade before
				// it awaited, and a new wasm goes to its canaries first.
				if (not Array.contains(operatorUpgradeService.due(), Text.equal, id)) continue pass;
				let before = Option.chain<OperatorUpgrades.Check, Text>(operatorUpgradeService.get(id), func(check) = check.error);
				switch (await* operatorUpgradeService.upgrade(id)) {
					case (#ok _) done += 1;
					// Logged when the reason changes, not each hour it stays.
					case (#retry message) if (before != ?message) telemetry.log(#operator_upgrade, "engine-canister: operator not upgraded for engine " # id # ": " # message);
					case (#failed { operator; target; error }) {
						switch (operatorUpgradeService.failed(id, operator, target, error)) {
							case (?reason) {
								operatorRollout := {
									operatorRollout with halted = ?("engine " # id # ": " # reason)
								};
								telemetry.log(#operator_rollout, "engine-canister: operator roll-out halted at engine " # id # ": " # reason);
							};
							case null telemetry.log(#operator_upgrade, "engine-canister: operator upgrade failed for engine " # id # "; the others go on: " # error);
						};
					};
					// The engine moved while the pass awaited.
					case (#refused _) ();
				};
				// Halted, or turned off while the upgrade awaited.
				if (not operatorRollout.settings.enabled or operatorRollout.halted != null) break pass;
			};
			done;
		} finally {
			operatorRolloutRunning := false;
		};
	};

	// --- the cycles/USD rate ---
	//
	// One rate for every reader — the console's prices, each processor's
	// quotes and top-ups, the protocol dashboard's dollars — read off the
	// exchange-rate canister hourly and kept, every reading, in an append-only
	// history (`Rates.mo`).

	/// The rate in force: the last one recorded, `null` until the first. Open
	/// to anyone. A reading is not refreshed while the exchange-rate canister
	/// fails, so a reader judges its age by `read_at`; a set rate holds until
	/// a platform admin clears it.
	public query func rate() : async ?Types.Rate {
		rateService.current();
	};

	/// The rate history, the newest first, a page at a time: every reading
	/// and every rate set, so the dollars any amount of cycles was worth at a
	/// past moment are reproduced from the rate recorded last before it. Open
	/// to anyone.
	public query func listRates(args : Types.ListRatesArgs) : async Types.RatesPage {
		rateService.page(args.start, args.limit);
	};

	/// Put a rate of the platform admin's own in force, for when the
	/// exchange-rate canister cannot be read or answers wrong. The hourly
	/// read records nothing while it holds, until `clearRate`. Held to the
	/// bounds a reading is held to: more than 0.4 T and less than 1 T a dollar.
	public shared ({ caller }) func setRate(args : Types.SetRateArgs) : async Types.Result<Types.Rate> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		if (not Xrc.plausibleCyclesPerUsd(args.cycles_per_usd)) {
			return #err(#BadRequest("cycles_per_usd must be more than 0.4 T and less than 1 T"));
		};
		#ok(rateService.recordSet({ cycles_per_usd = args.cycles_per_usd; read_at = now(); source = #set }));
	};

	/// Read the exchange-rate canister now and put its rate in force, ending
	/// a rate set by hand: the hourly read records again from here. A failed
	/// read changes nothing, a set rate included. Platform-admin only.
	public shared ({ caller }) func clearRate() : async Types.Result<Types.Rate> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		await* readRate({ clearing = true });
	};

	/// Name the exchange-rate canister the rate is read off — mainnet's
	/// (`Xrc.MAINNET`) on prod, the mock on dev and the local stack — and read
	/// it at once; `null` stops the reads, leaving the last rate in force.
	/// Platform-admin only.
	public shared ({ caller }) func setExchangeRateCanister(id : ?Principal) : async Types.Result<()> {
		if (not authService.isPlatformAdmin(caller)) return #err(#Unauthorized);
		switch (id) {
			case (?p) if (Principal.isAnonymous(p)) return #err(#BadRequest("the anonymous principal is no exchange-rate canister"));
			case null ();
		};
		let changed = id != exchangeRateCanister;
		exchangeRateCanister := id;
		if (changed and id != null) ignore await* readRate({ clearing = false });
		#ok(());
	};

	public query func getExchangeRateCanister() : async ?Principal {
		exchangeRateCanister;
	};

	/// Read the rate off the exchange-rate canister and record it. A failed
	/// or implausible read records nothing, so the last rate stays in force
	/// and ages. Unless `clearing`, nothing is read while a set rate holds.
	/// Either way an answer is dropped when another canister was named while
	/// it was out, or when it is older than the rate in force: one set since it
	/// went out — the admin's word is newer — or a later read's
	/// (`Rates.recordReading`).
	private func readRate({ clearing : Bool }) : async* Types.Result<Types.Rate> {
		let ?xrc = exchangeRateCanister else return #err(#BadRequest("no exchange-rate canister named"));
		if (not clearing and rateService.isSet()) return #err(#BadRequest("a rate set by hand is in force"));
		let read = rateService.begin(xrc);
		try {
			let answer = try {
				await (with cycles = Xrc.CALL_CYCLES; timeout = Xrc.CALL_TIMEOUT_SECONDS) Xrc.at(xrc).get_exchange_rate(Xrc.REQUEST);
			} catch (e) {
				telemetry.rateReadFailed();
				telemetry.log(#rate_read, "engine-canister: exchange rate not read: " # Error.message(e));
				return #err(#Internal("the exchange-rate canister did not answer: " # Error.message(e)));
			};
			if (exchangeRateCanister != ?xrc) return #err(#BadRequest("another exchange-rate canister was named while the rate was read"));
			switch (answer) {
				case (#Ok r) switch (Xrc.reading(r)) {
					case (?cycles_per_usd) switch (rateService.recordReading(read, { cycles_per_usd; read_at = now(); source = #xrc })) {
						case (?recorded) #ok(recorded);
						case null #err(#BadRequest("a newer rate was recorded while the rate was read"));
					};
					case null {
						telemetry.rateReadFailed();
						telemetry.log(#rate_read, "engine-canister: implausible XDR rate " # debug_show (r.rate) # " at 1e" # debug_show (r.metadata.decimals) # "; kept the last rate");
						#err(#Internal("the exchange-rate canister answered an implausible rate"));
					};
				};
				case (#Err e) {
					telemetry.rateReadFailed();
					telemetry.log(#rate_read, "engine-canister: the exchange-rate canister refused the rate: " # debug_show (e));
					#err(#Internal("the exchange-rate canister refused the rate"));
				};
			};
		} finally rateService.finish(read);
	};

	// --- metrics and logs, for the IC monitoring stack ---
	//
	// `GET /metrics` (Prometheus text) and `GET /logs` (the JSON DRE's
	// `canister-log-fetcher` reads), uncertified: the scrapers read them off
	// the raw gateway (`<id>.raw.icp0.io`). No principal, engine or
	// subscription is ever a metric label; the log lines are the canister's
	// own, as public as served. See README, Metrics and logs.

	public query func http_request(req : HttpTypes.Request) : async HttpTypes.Response {
		if (req.method != "GET") return httpText(404, "text/plain; charset=utf-8", "Not Found");
		switch (Telemetry.path(req.url)) {
			case ("/metrics") httpText(200, Metrics.CONTENT_TYPE, metricsText());
			case ("/logs") switch (Telemetry.requestedTime(req.url)) {
				case (#ok from) httpText(200, "application/json", Telemetry.logsJson(telemetry.logs(from)));
				case (#err) httpText(400, "text/plain; charset=utf-8", "time must be a whole number of nanoseconds since the epoch");
			};
			case _ httpText(404, "text/plain; charset=utf-8", "Not Found");
		};
	};

	private func httpText(status : Nat16, contentType : Text, body : Text) : HttpTypes.Response = {
		status_code = status;
		headers = [("content-type", contentType), ("cache-control", "no-store")];
		body = Text.encodeUtf8(body);
		streaming_strategy = null;
		upgrade = null;
	};

	/// The subscription states `subscriptions{state}` counts, in its order.
	transient let SUBSCRIPTION_STATES : [Text] = ["pending", "ready_to_create", "active", "canceling", "frozen", "deleting", "terminated"];

	private func stateName(state : Types.SubscriptionState) : Text {
		switch (state) {
			case (#Pending) "pending";
			case (#ReadyToCreate) "ready_to_create";
			case (#Active) "active";
			case (#Canceling) "canceling";
			case (#Frozen) "frozen";
			case (#Deleting _) "deleting";
			case (#Terminated _) "terminated";
		};
	};

	private func seconds(at : Types.Timestamp) : Metrics.Value = #int(Int64.toInt(at) / 1_000_000_000);

	/// Whole seconds from `since` to `at`, 0 when there is no `since`.
	private func ageSeconds(at : Types.Timestamp, since : ?Types.Timestamp) : Metrics.Value {
		switch (since) {
			case (?s) #int(Int.max(0, Int64.toInt(at) - Int64.toInt(s)) / 1_000_000_000);
			case null #int(0);
		};
	};

	private func earliest(a : ?Types.Timestamp, b : Types.Timestamp) : ?Types.Timestamp {
		switch (a) {
			case (?x) if (x <= b) ?x else ?b;
			case null ?b;
		};
	};

	/// `/metrics`: every family of the contract the IC alert rules are written
	/// against, on every scrape, a labelled counter with every label value it
	/// can take.
	private func metricsText() : Text {
		let at = now();
		let m = Metrics.Exposition("opencloud_engine_canister_");
		m.gauge("cycles_balance", "Cycles the canister holds.", #int(Cycles.balance()));
		m.gauge("memory_bytes", "Wasm memory the canister uses.", #int(Prim.rts_memory_size()));
		m.gauge("heap_bytes", "Heap the canister uses.", #int(Prim.rts_heap_size()));
		m.gauge("upgraded_at_timestamp_seconds", "When the canister was installed or last upgraded.", seconds(telemetry.upgradedAt()));

		m.gauge("tick_pass_last_completed_timestamp_seconds", "When the last tick pass that ran through ended.", seconds(telemetry.tickPassCompletedAt()));
		m.gauge("tick_pass_duration_seconds", "How long that tick pass took.", #float(Int.toFloat(telemetry.tickPassDuration()) / 1e9));
		let ticks = telemetry.ticks();
		m.family(
			"ticks_total",
			#counter,
			"Engine ticks the tick pass made, by outcome.",
			[
				{ labels = [("result", "ok")]; value = #int(ticks.ok) },
				{ labels = [("result", "failed")]; value = #int(ticks.failed) },
				{ labels = [("result", "not_sent")]; value = #int(ticks.not_sent) }
			]
		);
		m.gauge("drain_pass_last_completed_timestamp_seconds", "When the last drain pass ended.", seconds(telemetry.drainPassCompletedAt()));
		m.counter("balance_reads_failed_total", "Billing-account balance reads that failed or were not sent.", #int(telemetry.balanceReadsFailed()));
		m.gauge("balance_reading_oldest_age_seconds", "Age of the oldest balance reading of the engines the canister bills or has parked; 0 when none.", ageSeconds(at, lifecycle.oldestReadingAt()));

		let rate = rateService.current();
		m.gauge(
			"rate_read_at_timestamp_seconds",
			"When the rate in force was read or set; 0 when there is none.",
			switch (rate) { case (?r) seconds(r.read_at); case null #int(0) }
		);
		m.family(
			"rate_cycles_per_usd",
			#gauge,
			"Cycles a US dollar buys at the rate in force; absent when there is none.",
			switch (rate) {
				case (?r) [{ labels = []; value = #int(r.cycles_per_usd) }];
				case null [];
			}
		);
		let source = switch (rate) { case (?r) ?r.source; case null null };
		m.family(
			"rate_source",
			#gauge,
			"1 for the source of the rate in force, 0 for the other.",
			[
				{ labels = [("source", "xrc")]; value = #int(if (source == ?#xrc) 1 else 0) },
				{ labels = [("source", "set")]; value = #int(if (source == ?#set) 1 else 0) }
			]
		);
		m.counter("rate_read_failures_total", "Exchange-rate reads that got no answer, a refusal or an implausible rate.", #int(telemetry.rateReadFailures()));

		m.gauge("registry_copy_version", "The registry version the canister's copy is at.", #int(Nat64.toNat(registryMirror.version())));
		m.gauge("registry_sync_last_completed_timestamp_seconds", "When the last registry sync that stopped on no error ended.", seconds(telemetry.registrySyncedAt()));
		m.counter("registry_sync_failures_total", "Registry syncs that stopped on an error.", #int(telemetry.registrySyncFailures()));

		let calls = List.empty<Metrics.Sample>();
		for (method in Controller.METHODS.vals()) {
			let name = Controller.methodName(method);
			let c = telemetry.controllerCalls(name);
			List.add(calls, { labels = [("method", name), ("result", "ok")]; value = #int(c.ok) });
			List.add(calls, { labels = [("method", name), ("result", "err")]; value = #int(c.err) });
		};
		m.family("controller_calls_total", #counter, "Calls to the engine controller, by method and outcome.", List.toArray(calls));

		let rows = Map.empty<Text, Nat>();
		var readyToCreateSince : ?Types.Timestamp = null;
		var deletingSince : ?Types.Timestamp = null;
		for (sub in subscriptionService.all().vals()) {
			let name = stateName(sub.state);
			Map.add(rows, Text.compare, name, Option.get(Map.get(rows, Text.compare, name), 0) + 1);
			switch (sub.state) {
				case (#ReadyToCreate) readyToCreateSince := earliest(readyToCreateSince, sub.state_since);
				case (#Deleting _) deletingSince := earliest(deletingSince, sub.state_since);
				case _ ();
			};
		};
		m.family(
			"subscriptions",
			#gauge,
			"Subscription rows, by state.",
			Array.map<Text, Metrics.Sample>(SUBSCRIPTION_STATES, func(state) = { labels = [("state", state)]; value = #int(Option.get(Map.get(rows, Text.compare, state), 0)) })
		);
		m.gauge("ready_to_create_oldest_age_seconds", "How long the oldest row waiting for its engine to be built has waited; 0 when none.", ageSeconds(at, readyToCreateSince));
		m.gauge("deleting_oldest_age_seconds", "How long the oldest row waiting for its subnet to be deleted has waited; 0 when none.", ageSeconds(at, deletingSince));

		m.gauge("settlement_alerts", "Payments the settlement pass has failed on three times or more.", #int(paymentService.alerts().size()));
		m.gauge("unobserved_transfers", "Payments tried and not settled: their ledger outcome is not known.", #int(paymentService.unobserved().size()));
		m.gauge("deferred_deletions", "Engines a drain parked, and subnets a refused delete left, waiting on an admin.", #int(deferralService.all().size()));
		m.gauge("proxy_topups_unresolved", "Proxies with a top-up whose outcome is not known.", #int(paymentService.proxiesWithTopUpUnresolved()));
		m.gauge("member_reports", "Engines whose current operator has reported its members.", #int(memberService.size()));

		m.family(
			"log_lines_total",
			#counter,
			"Lines the canister logged, by kind and its priority.",
			Array.map<Telemetry.Kind, Metrics.Sample>(
				Telemetry.KINDS,
				func(kind) = {
					labels = [("kind", Telemetry.kindText(kind)), ("priority", Telemetry.priorityText(Telemetry.priorityOf(kind)))];
					value = #int(telemetry.logLines(kind));
				}
			)
		);
		m.gauge("log_buffer_entries", "Lines held for /logs.", #int(telemetry.logEntries()));
		m.text();
	};

	transient let _tickTimer = Timer.recurringTimer<system>(
		#nanoseconds(TICK_PERIOD_NS),
		func() : async () { ignore await tickAll() }
	);
	transient let _drainTimer = Timer.recurringTimer<system>(
		#nanoseconds(DRAIN_PERIOD_NS),
		func() : async () { ignore await drainOnce() }
	);
	transient let _operatorTimer = Timer.recurringTimer<system>(
		#nanoseconds(OPERATOR_PERIOD_NS),
		func() : async () { ignore await installOperators() }
	);
	transient let _operatorRolloutTimer = Timer.recurringTimer<system>(
		#nanoseconds(OPERATOR_ROLLOUT_PERIOD_NS),
		func() : async () {
			// No message to itself while the roll-out is off or halted.
			if (operatorRollout.settings.enabled and operatorRollout.halted == null) ignore await rollOutOperators();
		}
	);
	transient let _registryTimer = Timer.recurringTimer<system>(
		#nanoseconds(REGISTRY_SYNC_PERIOD_NS),
		func() : async () { ignore await* syncRegistry() }
	);
	// The readings are transient: an install or an upgrade reads every
	// account at once, not a period later.
	transient let _firstReadings = Timer.setTimer<system>(
		#nanoseconds(0),
		func() : async () { ignore await refreshReadings() }
	);
	transient let _rateTimer = Timer.recurringTimer<system>(
		#seconds(Rates.REFRESH_SECONDS),
		func() : async () {
			// One read of the named canister at a time: a slow one is not
			// doubled an hour later.
			switch (exchangeRateCanister) {
				case (?xrc) if (not rateService.reading(xrc)) ignore await* readRate({ clearing = false });
				case null ();
			};
		}
	);
	// An install or an upgrade reads the rate at once too: the last reading
	// may be most of an hour old by then.
	transient let _firstRate = Timer.setTimer<system>(
		#nanoseconds(0),
		func() : async () { ignore await* readRate({ clearing = false }) }
	);

	// --- ingress inspection ---------------------------------------------------------------

	/// Drops ingress that could never succeed before its execution costs the
	/// canister anything: an argument past what any caller of the method
	/// sends, the anonymous principal on an update that refuses it, and a
	/// wasm upload from anyone but a platform admin or a controller
	/// (`Ingress`). Not the access check: every method checks its caller
	/// again. The payloads are `Any` since no rule reads an argument, so none
	/// is decoded here.
	system func inspect({
		caller : Principal;
		arg : Blob;
		msg : {
			#createEngine : Any;
			#deleteEngine : Any;
			#getApiDoc : Any;
			#listAllEngines : Any;
			#listHeldNodeIds : Any;
			#listAvailableNodes : Any;
			#listAvailableNodesPage : Any;
			#listTakenNodes : Any;
			#setExcludedNodes : Any;
			#getExcludedNodes : Any;
			#registryCopyStatus : Any;
			#getRegistrySubnets : Any;
			#getRegistryNodes : Any;
			#listDataCenters : Any;
			#listVisibleEngines : Any;
			#listMyEngines : Any;
			#listUnreportedEngines : Any;
			#reportMembers : Any;
			#getEngineViews : Any;
			#listEngineViews : Any;
			#getEngineNodes : Any;
			#getEnginesByIds : Any;
			#getEngine : Any;
			#getEngineMetadata : Any;
			#getEngineBySubnet : Any;
			#getEngineOperatorBySubnet : Any;
			#getHttpGatewayConfigBySubnet : Any;
			#listEnginesByOwner : Any;
			#updateSubnetAdmins : Any;
			#setSubnetResourceLimits : Any;
			#changeSubnetMembership : Any;
			#upgradeSubnet : Any;
			#setEngineOperator : Any;
			#setAllInOne : Any;
			#renameEngine : Any;
			#enrollEngineDeveloper : Any;
			#backfillEngine : Any;
			#hardDeleteEngine : Any;
			#addPlatformAdmin : Any;
			#removePlatformAdmin : Any;
			#setEngineController : Any;
			#getEngineController : Any;
			#setDnsLbPrincipal : Any;
			#getDnsLbPrincipal : Any;
			#reactivateSubscription : Any;
			#getSubscription : Any;
			#getSubscriptionByEngine : Any;
			#listAllSubscriptions : Any;
			#getSubscriptionTransitions : Any;
			#checkSubscriptionLogConsistency : Any;
			#vetProvider : Any;
			#unvetProvider : Any;
			#setNetworkFee : Any;
			#getNetworkFee : Any;
			#setPrice : Any;
			#clearPrice : Any;
			#adminSetPrice : Any;
			#adminClearPrice : Any;
			#adminClearProviderPrices : Any;
			#isVettedProvider : Any;
			#listVettedProviders : Any;
			#listProviderPrices : Any;
			#listMarketplacePrices : Any;
			#setCustomerPrice : Any;
			#clearCustomerPrice : Any;
			#adminSetCustomerPrice : Any;
			#adminClearCustomerPrice : Any;
			#listCustomerPrices : Any;
			#billingSubaccount : Any;
			#freezeSubaccount : Any;
			#billingAccount : Any;
			#freezeAccount : Any;
			#quoteEngine : Any;
			#reserveEngine : Any;
			#reserveNodes : Any;
			#cancelQuote : Any;
			#cancelReservation : Any;
			#forceTerminateManagedSubscription : Any;
			#changeSubnetMembershipManaged : Any;
			#changeEngineNodes : Any;
			#previewFunding : Any;
			#adoptEngine : Any;
			#getReviveQuote : Any;
			#runBillingPass : Any;
			#tickSubscription : Any;
			#runSettlementPass : Any;
			#runReadingPass : Any;
			#runRegistrySync : Any;
			#setCyclesLedger : Any;
			#getCyclesLedger : Any;
			#setLedgerFee : Any;
			#getLedgerFee : Any;
			#setReturnAccount : Any;
			#getReturnAccount : Any;
			#returnUnspent : Any;
			#setReservationLimits : Any;
			#getReservationLimits : Any;
			#setUsersReservationCap : Any;
			#getUsersReservationCap : Any;
			#buyEngine : Any;
			#setFeatureFlags : Any;
			#getFeatureFlags : Any;
			#listDeferredDeletions : Any;
			#executeDeferredDeletion : Any;
			#freezeParkedEngine : Any;
			#createProxy : Any;
			#deleteProxy : Any;
			#listProxies : Any;
			#listEngineProxyIds : Any;
			#requestProxyTopUp : Any;
			#setProxyWasm : Any;
			#getProxyWasmHash : Any;
			#setOperatorWasm : Any;
			#getOperatorWasmHash : Any;
			#setOperatorPlatformAdmin : Any;
			#getOperatorPlatformAdmin : Any;
			#getOperatorWasmUploader : Any;
			#setOperatorInference : Any;
			#getOperatorInference : Any;
			#installEngineOperator : Any;
			#setOperatorRollout : Any;
			#getOperatorRollout : Any;
			#upgradeEngineOperator : Any;
			#setProxySubnet : Any;
			#getProxySubnet : Any;
			#setPlatformBaseDomain : Any;
			#getPlatformBaseDomain : Any;
			#upgradeProxy : Any;
			#upgradeProxies : Any;
			#getFundingPosition : Any;
			#listFundingPositions : Any;
			#canManagePayments : Any;
			#engineOfSubscription : Any;
			#getEngineFunding : Any;
			#setHaltDays : Any;
			#refreshFundingPosition : Any;
			#getEngineQuote : Any;
			#getBillingCycle : Any;
			#listBillingCycles : Any;
			#getBilledNode : Any;
			#listProviderAccruals : Any;
			#listProviderLinks : Any;
			#getMyProvider : Any;
			#getProviderLink : Any;
			#listProviderNodes : Any;
			#linkProviderPrincipal : Any;
			#unlinkProviderPrincipal : Any;
			#listProviderPayments : Any;
			#listSubscriptionPayments : Any;
			#listPayments : Any;
			#listBilledEngines : Any;
			#listSettlementAlerts : Any;
			#listUnobservedTransfers : Any;
			#rate : Any;
			#listRates : Any;
			#setRate : Any;
			#clearRate : Any;
			#setExchangeRateCanister : Any;
			#getExchangeRateCanister : Any;
			#http_request : Any;
		};
	}) : Bool {
		let rule : Ingress.Rule = switch (msg) {
			// The release's deploy uploads the operator wasm as a controller, the
			// backend both wasms as a platform admin.
			case (#setOperatorWasm _ or #setProxyWasm _) #privileged;
			// It steps a subscription for whoever asks.
			case (#tickSubscription _) #anyone;
			// A query sent as an update, as a deploy script or a certified read
			// sends it: each answers anyone, or refuses as it would the query.
			case (
				#getApiDoc _ or
				#listAllEngines _ or
				#listHeldNodeIds _ or
				#listAvailableNodes _ or
				#listAvailableNodesPage _ or
				#listTakenNodes _ or
				#getExcludedNodes _ or
				#registryCopyStatus _ or
				#getRegistrySubnets _ or
				#getRegistryNodes _ or
				#listDataCenters _ or
				#listVisibleEngines _ or
				#listMyEngines _ or
				#listUnreportedEngines _ or
				#getEngineViews _ or
				#listEngineViews _ or
				#getEngineNodes _ or
				#getEnginesByIds _ or
				#getEngine _ or
				#getEngineMetadata _ or
				#getEngineBySubnet _ or
				#getEngineOperatorBySubnet _ or
				#listEnginesByOwner _ or
				#getEngineController _ or
				#getDnsLbPrincipal _ or
				#getSubscription _ or
				#getSubscriptionByEngine _ or
				#listAllSubscriptions _ or
				#getSubscriptionTransitions _ or
				#checkSubscriptionLogConsistency _ or
				#getNetworkFee _ or
				#isVettedProvider _ or
				#listVettedProviders _ or
				#listProviderPrices _ or
				#listMarketplacePrices _ or
				#listCustomerPrices _ or
				#billingSubaccount _ or
				#freezeSubaccount _ or
				#billingAccount _ or
				#freezeAccount _ or
				#previewFunding _ or
				#getCyclesLedger _ or
				#getLedgerFee _ or
				#getReturnAccount _ or
				#getReservationLimits _ or
				#getUsersReservationCap _ or
				#getFeatureFlags _ or
				#listDeferredDeletions _ or
				#listProxies _ or
				#listEngineProxyIds _ or
				#getProxyWasmHash _ or
				#getOperatorWasmHash _ or
				#getOperatorPlatformAdmin _ or
				#getOperatorWasmUploader _ or
				#getOperatorInference _ or
				#getOperatorRollout _ or
				#getProxySubnet _ or
				#getPlatformBaseDomain _ or
				#getFundingPosition _ or
				#listFundingPositions _ or
				#canManagePayments _ or
				#engineOfSubscription _ or
				#getEngineFunding _ or
				#getEngineQuote _ or
				#getReviveQuote _ or
				#getBillingCycle _ or
				#listBillingCycles _ or
				#getBilledNode _ or
				#listProviderAccruals _ or
				#listProviderPayments _ or
				#listProviderLinks _ or
				#getMyProvider _ or
				#getProviderLink _ or
				#listProviderNodes _ or
				#listSubscriptionPayments _ or
				#listPayments _ or
				#listBilledEngines _ or
				#listSettlementAlerts _ or
				#listUnobservedTransfers _ or
				#rate _ or
				#listRates _ or
				#getExchangeRateCanister _ or
				#http_request _
			) #anyone;
			case (
				#createEngine _ or
				#deleteEngine _ or
				#reportMembers _ or
				#getHttpGatewayConfigBySubnet _ or
				#updateSubnetAdmins _ or
				#setSubnetResourceLimits _ or
				#changeSubnetMembership _ or
				#upgradeSubnet _ or
				#setEngineOperator _ or
				#setAllInOne _ or
				#renameEngine _ or
				#enrollEngineDeveloper _ or
				#backfillEngine _ or
				#hardDeleteEngine _ or
				#addPlatformAdmin _ or
				#removePlatformAdmin _ or
				#setEngineController _ or
				#setDnsLbPrincipal _ or
				#reactivateSubscription _ or
				#vetProvider _ or
				#unvetProvider _ or
				#setNetworkFee _ or
				#setPrice _ or
				#clearPrice _ or
				#adminSetPrice _ or
				#adminClearPrice _ or
				#adminClearProviderPrices _ or
				#setCustomerPrice _ or
				#clearCustomerPrice _ or
				#adminSetCustomerPrice _ or
				#adminClearCustomerPrice _ or
				#linkProviderPrincipal _ or
				#unlinkProviderPrincipal _ or
				#quoteEngine _ or
				#reserveEngine _ or
				#reserveNodes _ or
				#cancelQuote _ or
				#cancelReservation _ or
				#forceTerminateManagedSubscription _ or
				#changeSubnetMembershipManaged _ or
				#changeEngineNodes _ or
				#adoptEngine _ or
				#runBillingPass _ or
				#runSettlementPass _ or
				#runReadingPass _ or
				#runRegistrySync _ or
				#setCyclesLedger _ or
				#setLedgerFee _ or
				#setReturnAccount _ or
				#returnUnspent _ or
				#setReservationLimits _ or
				#setUsersReservationCap _ or
				#buyEngine _ or
				#setFeatureFlags _ or
				#executeDeferredDeletion _ or
				#freezeParkedEngine _ or
				#createProxy _ or
				#deleteProxy _ or
				#requestProxyTopUp _ or
				#setOperatorPlatformAdmin _ or
				#setOperatorInference _ or
				#installEngineOperator _ or
				#setOperatorRollout _ or
				#upgradeEngineOperator _ or
				#setProxySubnet _ or
				#setPlatformBaseDomain _ or
				#setExcludedNodes _ or
				#upgradeProxy _ or
				#upgradeProxies _ or
				#setHaltDays _ or
				#refreshFundingPosition _ or
				#setRate _ or
				#clearRate _ or
				#setExchangeRateCanister _
			) #signedIn;
		};
		Ingress.accepts(rule, caller, authService.isPlatformAdmin(caller) or Principal.isController(caller), arg.size());
	};

};
