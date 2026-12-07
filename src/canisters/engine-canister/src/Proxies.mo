/// The proxy canisters engines make their cycle-bearing calls through.
///
/// A cloud-engine subnet refuses to send a call that carries cycles, so an
/// engine's canisters reach the exchange-rate canister, threshold signing or
/// vetKD through a proxy on an ordinary subnet, which attaches the cycles for
/// them (`src/canisters/proxy-canister`). This canister creates that proxy
/// out of the engine's billing account and tops it up from there:
///
///   1. the cycles ledger's `create_canister`, from the billing account —
///      this canister holds it — with this canister its only controller;
///   2. `install_code` with the proxy wasm a platform admin uploaded, told to
///      ask this canister for a top-up when it runs low.
///
/// The proxy holds no right to the account. When its balance falls below its
/// `low_threshold` it asks (`requestProxyTopUp`), and this canister decides
/// ([Service.topUp]): it sends `top_up_amount` with the ledger's `withdraw`
/// only while the engine serves, the proxy is below its threshold — read off
/// its status, not taken from its word — its top-ups within the hour leave
/// room in its `allowance`, and the engine's free cycles, what nothing else
/// has a claim on, cover it. What the engine owes its node providers is never
/// sent.
///
/// Each creation step is recorded as it lands ([Types.ProxyState]), so a call
/// that stops half-way is finished by repeating it ([Service.resume]), off the
/// account its record names, whatever became of the engine since. A creation
/// the ledger refused leaves nothing behind, for a repeat to start afresh; one
/// whose outcome is unknown — the call rejected, or no answer — keeps its
/// ledger deduplication time, so a repeat finds the canister it made rather
/// than making a second. Every function here that awaits expects its caller
/// to hold the write claim of the subscription the proxy is funded from: the
/// creation and the top-ups debit the billing account, and the account's
/// reading has to move with them.
///
/// Every cycle a proxy moves on the billing account leaves a payment record
/// naming its ledger block ([Types.PaymentKind]'s proxy kinds): the creation
/// as the ledger answers it, each top-up — a payment intent first, so one
/// whose answer never came back is asked again by the settlement pass
/// ([Service.settleTopUp]) — and what a deleted proxy sends back.
///
/// What a proxy so funded relays for the engine's canisters is the proxy's
/// own rule: only the system canisters and the management canister's key
/// methods, never cycles out to a canister of their choosing — else the
/// billing account's free cycles, refilling it, would leave through it. The
/// engine's canisters are those on its subnet (`caller_subnet`), which the
/// proxy checks each caller against with the NNS registry. Every proxy is
/// made with the same amounts ([INITIAL_CYCLES] and the rest), so whoever
/// creates one names nothing but the engine and the proxy's id. A proxy keeps
/// no configuration across an upgrade: [Service.upgrade] installs the
/// uploaded wasm on one with the argument it was installed with, which is how
/// a fix to the proxy reaches the proxies already made.

import Array "mo:core/Array";
import Error "mo:core/Error";
import Int64 "mo:core/Int64";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Option "mo:core/Option";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Ledger "./Ledger";
import Lifecycle "./Lifecycle";
import Management "./Management";
import Payments "./Payments";
import Subaccounts "./Subaccounts";
import Telemetry "./Telemetry";
import Types "./Types";

module {

	/// Left below a proxy's liquid balance when its cycles are sent home
	/// before a delete: the relay call's own execution. What stays is burned
	/// by the delete. The backend's `RECLAIM_KEEP_BACK_CYCLES`.
	let RECLAIM_KEEP_BACK : Nat = 100_000_000_000;

	/// Below this, sending the rest home costs more than it brings back.
	let RECLAIM_MIN : Nat = 50_000_000_000;

	/// How long a proxy's `allowance` counts its top-ups for.
	let HOUR_NS : Int64 = 3_600_000_000_000;

	/// Sent with a proxy's creation, out of its engine's billing account, which
	/// pays the ledger's fee on top: the subnet's canister-creation fee comes
	/// out of it, the rest is the proxy's first balance.
	public let INITIAL_CYCLES : Nat = 3_000_000_000_000;

	/// A proxy asks for a top-up while its balance is below this, a few dozen
	/// threshold signatures' worth.
	public let LOW_THRESHOLD : Nat = 1_000_000_000_000;

	/// What a proxy is sent each time it asks.
	public let TOP_UP_AMOUNT : Nat = 2_000_000_000_000;

	/// The most a proxy is sent within an hour, the ledger's fees included:
	/// three top-ups and the ledger's fee (0.1B) on each. It checks its balance
	/// every five minutes and asks at most once a check.
	public let ALLOWANCE : Nat = 6_000_300_000_000;

	public let MAX_PROXY_ID_BYTES : Nat = 64;

	/// A billing decision still due once the step that takes it ran: the
	/// caller is to ask again, as the backend's API tells it.
	let BILLING_CHECK_DUE : Types.EngineError = #BadRequest("a billing check of the engine is due; ask again once the billing pass has run");

	/// Engine → proxy id → proxy.
	public type Store = Map.Map<Types.EngineId, Map.Map<Text, Types.EngineProxy>>;

	/// The proxy's install argument: `proxy-canister.did`'s `InitArgs`. Its
	/// callers are its engine's subnet; `allowed_ranges` goes empty, as the
	/// proxy still decodes it.
	public type ProxyInitArgs = {
		allowed_ranges : [{ start : Principal; end : Principal }];
		allowed_subnet : ?Principal;
		funding : ?{
			engine_canister : Principal;
			engine_id : Text;
			proxy_id : Text;
			low_threshold : Nat;
		};
	};

	type RelayArgs = {
		canister_id : Principal;
		method : Text;
		args : Blob;
		cycles : Nat;
	};

	type RelayResult = {
		#Ok : { result : Blob };
		#Err : {
			#InsufficientCycles : { available : Nat; required : Nat };
			#CallFailed : { reason : Text };
			#UnauthorizedUser;
		};
	};

	type ProxyCanister = actor { proxy : RelayArgs -> async RelayResult };

	public type Env = {
		ledger : () -> Types.Result<Ledger.Ledger>;
		ledgerId : () -> ?Principal;
		ledgerFee : () -> Types.CyclesAmount;
		wasm : () -> ?Blob;
		/// The subnet a new proxy is created on; `null` lets the cycles
		/// minting canister choose.
		subnet : () -> ?Principal;
		self : () -> Principal;
		now : () -> Types.Timestamp;
	};

	/// Whether the engine in `state` still pays for its proxies.
	public func serving(state : Types.SubscriptionState) : Bool {
		switch (state) {
			case (#Active or #Canceling) true;
			case _ false;
		};
	};

	/// What to send home from a proxy whose status is `status`, or `null`
	/// when it is not worth the relay: its liquid balance — what it can
	/// attach to a call, the freezing reserve and the reserved cycles kept
	/// out — less [RECLAIM_KEEP_BACK].
	public func reclaimable(status : Management.CanisterStatus) : ?Nat {
		let freezingReserve = status.idle_cycles_burned_per_day * status.settings.freezing_threshold / 86_400;
		let locked = status.reserved_cycles + freezingReserve + RECLAIM_KEEP_BACK;
		if (status.cycles <= locked) return null;
		let amount = status.cycles - locked : Nat;
		if (amount < RECLAIM_MIN) null else ?amount;
	};

	/// What `proxy`'s top-ups have taken within the hour its `allowance`
	/// counts at `now`: nothing once that hour is over.
	public func sentWithinHour(proxy : Types.EngineProxy, now : Types.Timestamp) : Types.CyclesAmount {
		switch (proxy.hour_started_at) {
			case (?start) if (now - start < HOUR_NS) proxy.sent_this_hour else 0;
			case null 0;
		};
	};

	/// `proxy` with a top-up that took `cost` at `now` counted against its
	/// `allowance`: in the hour under way, or opening the next one.
	public func countInHour(proxy : Types.EngineProxy, now : Types.Timestamp, cost : Types.CyclesAmount) : Types.EngineProxy {
		let open = switch (proxy.hour_started_at) {
			case (?start) now - start < HOUR_NS;
			case null false;
		};
		{
			proxy with hour_started_at = if (open) proxy.hour_started_at else ?now;
			sent_this_hour = (if (open) proxy.sent_this_hour else 0) + cost;
		};
	};

	/// What the ledger answered a top-up's `withdraw`.
	public type WithdrawAnswer = {
		/// Delivered, in `block`; `earlier` when an earlier attempt delivered
		/// it and this one was answered as its duplicate.
		#sent : { block : Nat; earlier : Bool };
		/// Taken, and given back less the ledger's fees when the proxy could
		/// not be paid (`FailedToWithdraw`). The ledger names only the refund,
		/// in its `fee_block`: `null` when nothing came back.
		#bounced : { refund : ?Nat };
		/// Refused outright: nothing moved — and nothing on an earlier attempt
		/// either, which the ledger would have answered with — but past its
		/// deduplication day (`TooOld`), when an earlier attempt can no longer
		/// be asked about.
		#refused : Ledger.WithdrawError;
		/// No answer: the call failed.
		#unknown : Text;
	};

	/// What a top-up of `amount` the ledger could not deliver cost the account:
	/// the fee it took with it, and the fee of the refund that brought the rest
	/// back — or all of it, when nothing came back.
	public func bounceCost(amount : Types.CyclesAmount, refund : ?Nat, fee : Types.CyclesAmount) : Types.CyclesAmount {
		switch (refund) {
			case (?_) 2 * fee;
			case null amount + fee;
		};
	};

	/// `proxy` with `cost`, counted against its `allowance` when a top-up was
	/// asked at `askedAt`, taken back from the hour — while that hour is still
	/// the one under way at `now`; a later hour never counted it.
	public func uncountInHour(proxy : Types.EngineProxy, askedAt : Types.Timestamp, now : Types.Timestamp, cost : Types.CyclesAmount) : Types.EngineProxy {
		switch (proxy.hour_started_at) {
			case (?start) {
				if (askedAt < start or now - start >= HOUR_NS) return proxy;
				let left : Nat = if (proxy.sent_this_hour > cost) proxy.sent_this_hour - cost else 0;
				{ proxy with sent_this_hour = left };
			};
			case null proxy;
		};
	};

	/// What a top-up's withdrawal of `amount`, asked at `askedAt`, leaves on
	/// `proxy`'s record, the ledger having answered `answer` at `now`: one
	/// that went through is counted against the hour and as drawn, `cost` —
	/// the amount and its fee; one that bounced, what it cost; one whose
	/// outcome is unknown against the hour it was asked in only, as its
	/// reservation was, so that the settlement pass can take it back
	/// ([uncountInHour]) once it learns it; a refusal not at all.
	public func afterWithdrawal(
		proxy : Types.EngineProxy,
		answer : WithdrawAnswer,
		askedAt : Types.Timestamp,
		now : Types.Timestamp,
		amount : Types.CyclesAmount,
		fee : Types.CyclesAmount
	) : Types.EngineProxy {
		let cost = amount + fee;
		switch (answer) {
			case (#sent _) {
				let counted = countInHour(proxy, now, cost);
				{ counted with drawn = proxy.drawn + cost };
			};
			case (#bounced { refund }) {
				let charged = bounceCost(amount, refund, fee);
				let counted = countInHour(proxy, now, charged);
				{ counted with drawn = proxy.drawn + charged };
			};
			case (#unknown _) countInHour(proxy, askedAt, cost);
			case (#refused _) proxy;
		};
	};

	/// What a waiting top-up the settlement pass found sent leaves on
	/// `proxy`'s record: counted as drawn, `cost`; and when this pass sent it
	/// itself (`fresh`) while the reservation it was asked under, at
	/// `askedAt`, is no longer the hour under way at `now`, counted against
	/// the hour under way too. One that landed earlier spent the hour it was
	/// asked in, and one still in its hour is counted there already.
	public func afterSettlement(
		proxy : Types.EngineProxy,
		askedAt : Types.Timestamp,
		now : Types.Timestamp,
		cost : Types.CyclesAmount,
		fresh : Bool
	) : Types.EngineProxy {
		let reserved = switch (proxy.hour_started_at) {
			case (?start) askedAt >= start and now - start < HOUR_NS;
			case null false;
		};
		let counted = if (fresh and not reserved) countInHour(proxy, now, cost) else proxy;
		{ counted with drawn = proxy.drawn + cost };
	};

	/// A proxy top-up's payment kind, before the ledger has answered it.
	public func topUpKind(proxy : Types.EngineProxy, canisterId : Principal) : Types.PaymentKind = #ProxyTopUp({
		engine_id = proxy.engine_id;
		proxy_id = proxy.proxy_id;
		canister_id = canisterId;
		bounced = null;
	});

	/// Why `proxy`, recorded `#Created`, is not upgraded: it is not known to
	/// be installed — an install whose reply never came — so it may still run
	/// older code, and an upgrade would keep it. Only the repeat that
	/// finishes it reinstalls the uploaded wasm; a proxy whose engine no
	/// longer serves is left for `deleteProxy`.
	public func notInstalled(proxy : Types.EngineProxy) : Text {
		"proxy " # proxy.proxy_id # " of engine " # proxy.engine_id # " is created but not known to be installed, so it may still run older code: repeat createProxy for it, which reinstalls the uploaded wasm while its engine serves, or deleteProxy it";
	};

	/// What `e` says, for a proxy to report.
	public func reasonOf(e : Types.EngineError) : Text {
		switch (e) {
			case (#BadRequest m or #Internal m or #ControllerError m or #InvalidTransition m or #SlugConflict m) m;
			case _ debug_show (e);
		};
	};

	/// Refuse a name no proxy can go by: 1 to [MAX_PROXY_ID_BYTES] bytes.
	public func validateProxyId(proxyId : Text) : Types.Result<()> {
		if (proxyId.size() == 0 or Text.encodeUtf8(proxyId).size() > MAX_PROXY_ID_BYTES) {
			return #err(#BadRequest("proxy_id must be 1 to " # Nat.toText(MAX_PROXY_ID_BYTES) # " bytes"));
		};
		#ok(());
	};

	/// The proxies an engine's canisters can call: installed, and funded by
	/// `subscription`, the engine's current one (not left from an earlier engine).
	public func callable(proxies : [Types.EngineProxy], subscription : ?Types.SubscriptionId) : [Types.EngineProxyId] {
		let ?subscriptionId = subscription else return [];
		Array.filterMap<Types.EngineProxy, Types.EngineProxyId>(
			proxies,
			func(proxy) {
				if (proxy.subscription_id != subscriptionId) return null;
				switch (proxy.state) {
					case (#Ready { canister_id }) ?{ proxy_id = proxy.proxy_id; canister_id };
					case _ null;
				};
			}
		);
	};

	public class Service(store : Store, lifecycle : Lifecycle.Service, payments : Payments.Service, telemetry : Telemetry.Service, env : Env) {

		public func get(engineId : Types.EngineId, proxyId : Text) : ?Types.EngineProxy {
			switch (Map.get(store, Text.compare, engineId)) {
				case null null;
				case (?proxies) Map.get(proxies, Text.compare, proxyId);
			};
		};

		/// Whether any creation's outcome is still unknown: a repeat must reach
		/// the ledger that holds its deduplication history.
		public func anyCreating() : Bool {
			for (proxies in Map.values(store)) {
				for (proxy in Map.values(proxies)) {
					switch (proxy.state) {
						case (#Creating) return true;
						case _ ();
					};
				};
			};
			false;
		};

		public func forEngine(engineId : Types.EngineId) : [Types.EngineProxy] {
			switch (Map.get(store, Text.compare, engineId)) {
				case null [];
				case (?proxies) {
					let out = List.empty<Types.EngineProxy>();
					for (p in Map.values(proxies)) List.add(out, p);
					List.toArray(out);
				};
			};
		};

		func put(proxy : Types.EngineProxy) {
			let proxies = switch (Map.get(store, Text.compare, proxy.engine_id)) {
				case (?m) m;
				case null {
					let m = Map.empty<Text, Types.EngineProxy>();
					Map.add(store, Text.compare, proxy.engine_id, m);
					m;
				};
			};
			Map.add(proxies, Text.compare, proxy.proxy_id, proxy);
		};

		func remove(engineId : Types.EngineId, proxyId : Text) {
			switch (Map.get(store, Text.compare, engineId)) {
				case null ();
				case (?proxies) {
					Map.remove(proxies, Text.compare, proxyId);
					if (Map.isEmpty(proxies)) Map.remove(store, Text.compare, engineId);
				};
			};
		};

		func billingAccount(id : Types.SubscriptionId) : Ledger.Account = {
			owner = env.self();
			subaccount = ?Subaccounts.billing(id);
		};

		/// Create a new proxy for `sub`'s engine — `args.proxy_id` names none
		/// yet ([resume] takes up one that does) — for the canisters on
		/// `engineSubnet` to call: create it, install it. Refused unless the
		/// engine's free cycles cover [INITIAL_CYCLES] and the ledger's fee,
		/// once a billing check due has been run ([freeOf]).
		/// This canister is its only controller: no other identity can change
		/// the code that asks for the engine's cycles, and every attempt asks
		/// the ledger for the same creation, which its deduplication needs.
		public func create(
			args : Types.CreateProxyArgs,
			engineSubnet : Principal,
			sub : Types.Subscription,
			caller : Principal
		) : async* Types.Result<Types.EngineProxy> {
			let ledger = switch (env.ledger()) {
				case (#err e) return #err(e);
				case (#ok l) l;
			};
			let ?wasm = env.wasm() else return #err(#BadRequest("no proxy wasm has been uploaded; setProxyWasm"));
			let started : Types.EngineProxy = {
				engine_id = args.engine_id;
				proxy_id = args.proxy_id;
				subscription_id = sub.id;
				state = #Creating;
				initial_cycles = INITIAL_CYCLES;
				allowance = ALLOWANCE;
				low_threshold = LOW_THRESHOLD;
				top_up_amount = TOP_UP_AMOUNT;
				caller_subnet = ?engineSubnet;
				subnet_id = env.subnet();
				hour_started_at = null;
				sent_this_hour = 0;
				drawn = 0;
				created_by = caller;
				created_at = env.now();
			};
			switch (await* freeOf(sub)) {
				case (#err e) return #err(e);
				case (#ok free) {
					// The ledger takes its fee on top of what the creation sends.
					let needed = started.initial_cycles + env.ledgerFee();
					if (free < needed) {
						return #err(#BadRequest("the engine's free cycles (" # Nat.toText(free) # ") do not cover the proxy's " # Nat.toText(needed)));
					};
				};
			};
			// Never over a record started meanwhile: its `created_at_time` is
			// the only key to the canister its creation may have made.
			if (Option.isSome(get(args.engine_id, args.proxy_id))) {
				return #err(#BadRequest("proxy " # args.proxy_id # " was started meanwhile; repeat createProxy to take it up"));
			};
			// Recorded before the call, so a repeat after an outcome never
			// learned sends the same `created_at_time` and the ledger answers
			// with the canister it already made.
			put(started);
			switch (await* createCanister(ledger, started)) {
				case (#err e) #err(e);
				case (#ok canisterId) await* finish({ started with state = #Created({ canister_id = canisterId }) }, canisterId, wasm);
			};
		};

		/// Take up a proxy whose creation was started, off the account its
		/// record names — `sub` is that subscription, `null` once it is gone —
		/// whatever became of the engine since: resend the creation if its
		/// outcome is not known, which is the only way to find a canister the
		/// ledger made but never answered for, then, while that subscription
		/// still serves, install it. One whose engine no longer
		/// serves is refused there, left `Created` with its canister known, for
		/// `deleteProxy`. A ready one is answered as it is. The free cycles are
		/// not checked again before the creation is resent: a creation the
		/// ledger did make has spent them already, and a check would refuse
		/// the very repeat that finds its canister.
		public func resume(proxy : Types.EngineProxy, sub : ?Types.Subscription) : async* Types.Result<Types.EngineProxy> {
			let ledger = switch (env.ledger()) {
				case (#err e) return #err(e);
				case (#ok l) l;
			};
			let ?wasm = env.wasm() else return #err(#BadRequest("no proxy wasm has been uploaded; setProxyWasm"));
			var current = proxy;
			switch (current.state) {
				case (#Creating) {
					switch (await* createCanister(ledger, current)) {
						case (#err e) return #err(e);
						case (#ok canisterId) current := {
							current with state = #Created({ canister_id = canisterId })
						};
					};
				};
				case _ ();
			};
			switch (current.state, sub) {
				case (#Ready _, _) #ok(current);
				case (#Created { canister_id }, ?s) {
					if (s.id == current.subscription_id and serving(s.state)) {
						await* finish(current, canister_id, wasm);
					} else #err(#BadRequest("the engine is not serving: proxy " # current.proxy_id # " is left created, for deleteProxy"));
				};
				case (#Created _, null) #err(#BadRequest("the engine's subscription is gone: proxy " # current.proxy_id # " is left created, for deleteProxy"));
				// createCanister answers with a canister or an error.
				case (#Creating, _) #err(#Internal("proxy " # current.proxy_id # " has no canister yet"));
			};
		};

		/// A proxy with a canister made ready: installed with `wasm`, told to
		/// ask this canister for its top-ups and whose calls to relay. This
		/// canister is its only controller from its creation, so no other
		/// identity changes the code that asks for the engine's cycles.
		func finish(proxy : Types.EngineProxy, canisterId : Principal, wasm : Blob) : async* Types.Result<Types.EngineProxy> {
			try {
				// `#reinstall`, not `#install`: a repeat after an install whose
				// answer was lost lands the same code again — a proxy keeps no
				// state but its setup.
				await Management.ic().install_code({
					mode = #reinstall;
					canister_id = canisterId;
					wasm_module = wasm;
					arg = initArg(proxy);
					sender_canister_version = null;
				});
			} catch (e) {
				return #err(#Internal("install_code on proxy " # Principal.toText(canisterId) # " failed: " # Error.message(e)));
			};
			let ready = { proxy with state = #Ready({ canister_id = canisterId }) };
			put(ready);
			#ok(ready);
		};

		/// What `proxy` is installed with: its engine's subnet, whose canisters
		/// it relays for, and this canister to ask for its top-ups. On every
		/// install and upgrade alike: the proxy keeps no configuration across
		/// an upgrade.
		func initArg(proxy : Types.EngineProxy) : Blob {
			to_candid (
				{
					allowed_ranges = [];
					allowed_subnet = proxy.caller_subnet;
					funding = ?{
						engine_canister = env.self();
						engine_id = proxy.engine_id;
						proxy_id = proxy.proxy_id;
						low_threshold = proxy.low_threshold;
					};
				} : ProxyInitArgs
			);
		};

		/// Every proxy with a canister, under whichever engine: installed, or
		/// created and not known to be ([notInstalled]). One still `#Creating`
		/// has no code this canister installed.
		public func withCanisters() : [Types.EngineProxy] {
			let out = List.empty<Types.EngineProxy>();
			for (proxies in Map.values(store)) {
				for (proxy in Map.values(proxies)) {
					switch (proxy.state) {
						case (#Created _ or #Ready _) List.add(out, proxy);
						case (#Creating) ();
					};
				};
			};
			List.toArray(out);
		};

		/// Run the uploaded wasm on `proxy`, an installed one, in place: an
		/// upgrade, so its canister, its cycles and the keys derived through
		/// it stay, and told again what [finish] told it. Stopped for the
		/// install, so nothing it relays is in flight while its code changes,
		/// and started again however the install went. A repeat lands the
		/// same code again. Expects the caller to hold the write claim of its
		/// subscription, so no creation, top-up or delete moves it meanwhile.
		public func upgrade(proxy : Types.EngineProxy) : async* Types.Result<Types.EngineProxy> {
			let canisterId = switch (proxy.state) {
				case (#Ready { canister_id }) canister_id;
				case (#Created _) return #err(#BadRequest(notInstalled(proxy)));
				case (#Creating) return #err(#BadRequest("proxy " # proxy.proxy_id # " has no canister yet: repeat createProxy to learn its creation's outcome"));
			};
			let ?wasm = env.wasm() else return #err(#BadRequest("no proxy wasm has been uploaded; setProxyWasm"));
			let ic = Management.ic();
			try {
				await ic.stop_canister({ canister_id = canisterId });
			} catch (e) {
				// A stop that timed out leaves it stopping: started again.
				ignore await* start(canisterId);
				return #err(#Internal("stopping proxy " # Principal.toText(canisterId) # " failed: " # Error.message(e)));
			};
			let installed : Types.Result<()> = try {
				await ic.install_code({
					mode = #upgrade(null);
					canister_id = canisterId;
					wasm_module = wasm;
					arg = initArg(proxy);
					sender_canister_version = null;
				});
				#ok(());
			} catch (e) {
				#err(#Internal("upgrading proxy " # Principal.toText(canisterId) # " failed: " # Error.message(e)));
			};
			switch (await* start(canisterId), installed) {
				case (#err e, _) #err(e);
				case (#ok _, #err e) #err(e);
				case (#ok _, #ok _) #ok(proxy);
			};
		};

		func start(canisterId : Principal) : async* Types.Result<()> {
			try {
				await Management.ic().start_canister({ canister_id = canisterId });
				#ok(());
			} catch (e) {
				#err(#Internal("starting proxy " # Principal.toText(canisterId) # " again failed, it is left stopped: repeat the upgrade: " # Error.message(e)));
			};
		};

		func createCanister(ledger : Ledger.Ledger, proxy : Types.EngineProxy) : async* Types.Result<Principal> {
			// The fee in force as the creation is sent, which the ledger takes.
			let fee = env.ledgerFee();
			let created = try {
				await ledger.create_canister({
					from_subaccount = ?Subaccounts.billing(proxy.subscription_id);
					created_at_time = ?Nat64.fromIntWrap(Int64.toInt(proxy.created_at));
					amount = proxy.initial_cycles;
					creation_args = ?{
						settings = ?{
							controllers = ?[env.self()];
							compute_allocation = null;
							memory_allocation = null;
							freezing_threshold = null;
							reserved_cycles_limit = null;
						};
						subnet_selection = Option.map<Principal, Ledger.SubnetSelection>(proxy.subnet_id, func(subnet) = #Subnet({ subnet }));
					};
				});
			} catch (e) {
				// A rejection does not say the ledger made nothing — it may have
				// created the canister before failing — so the record and its
				// key stay, for a repeat to learn the outcome.
				await* reread(proxy.subscription_id);
				return #err(#Internal("cycles ledger create_canister failed, outcome unknown; repeat to learn it: " # Error.message(e)));
			};
			// Recorded only here, where the state leaves `#Creating`: a creation
			// is learned once, whether its own answer or a repeat's tells it.
			let outcome : Types.Result<Principal> = switch (created) {
				case (#Ok { block_id; canister_id }) {
					recordCreation(proxy, ?canister_id, block_id, null, fee);
					#ok(canister_id);
				};
				case (#Err(#Duplicate { duplicate_of; canister_id = ?id })) {
					recordCreation(proxy, ?id, duplicate_of, null, fee);
					#ok(id);
				};
				// The ledger has the creation but no canister for it yet: its
				// outcome is not known, so the record and its key stay for a
				// repeat to learn it.
				case (#Err(#Duplicate { canister_id = null })) #err(#Internal("the creation of proxy " # proxy.proxy_id # " is known to the ledger but has no canister yet; repeat to learn its outcome"));
				// Too late to ask the ledger whether an earlier attempt made a
				// canister: the record stays, for a person to settle
				// (`deleteProxy` drops it).
				case (#Err(#TooOld)) #err(#Internal("the creation of proxy " # proxy.proxy_id # " was started over a day ago and its outcome is unknown; deleteProxy drops it once the ledger's window has passed"));
				case (#Err e) {
					// Taken before the creation failed, and given back less the
					// ledger's fees, if anything was: recorded all the same.
					switch (e) {
						case (#FailedToCreate { fee_block = ?block; refund_block }) recordCreation(proxy, null, block, refund_block, fee);
						case _ ();
					};
					remove(proxy.engine_id, proxy.proxy_id);
					#err(#Internal("cycles ledger create_canister refused: " # Ledger.createCanisterErrorText(e)));
				};
			};
			switch (outcome) {
				case (#ok canisterId) put({ proxy with state = #Created({ canister_id = canisterId }) });
				case (#err _) ();
			};
			// Read again whatever the answer: a creation debits the account,
			// and a failed one may still have charged its fee.
			await* reread(proxy.subscription_id);
			outcome;
		};

		/// `proxy`'s creation, as the ledger answered it: `block` took
		/// `initial_cycles` and the ledger's `fee` from the billing account.
		func recordCreation(proxy : Types.EngineProxy, canisterId : ?Principal, block : Nat, refund : ?Nat, fee : Types.CyclesAmount) {
			// A creation is learned once — its state leaves `#Creating` as it is
			// recorded — and no block is recorded twice besides.
			if (Option.isSome(payments.recordOf(block))) return;
			ignore payments.record(
				payments.allocate(),
				proxy.subscription_id,
				#ProxyCreation({
					engine_id = proxy.engine_id;
					proxy_id = proxy.proxy_id;
					canister_id = canisterId;
					refund_block = refund;
				}),
				proxy.initial_cycles,
				fee,
				block,
				env.now()
			);
		};

		/// Read the account's balance again after this canister moved it, so
		/// its reading follows; a read that fails forgets the reading rather
		/// than leave it overstating the balance.
		func reread(subscriptionId : Types.SubscriptionId) : async* () {
			switch (await* lifecycle.balanceOf(subscriptionId)) {
				case (#ok _) ();
				case (#err _) lifecycle.forgetReading(subscriptionId);
			};
		};

		/// `sub`'s free cycles, off its balance read now. A billing decision
		/// due — a day-check, or the cycle's end — is taken first, the step the
		/// hourly billing pass would take ([Lifecycle.Service.drive]), under
		/// the write claim the caller holds as the pass does: `free` does not
		/// count what it will charge, so nothing is spent before it, and nothing
		/// waits up to an hour for the pass. Refused once the engine no longer
		/// serves or is billed here after it, and while the decision is still
		/// due — the step could not take it, a ledger call failing say — for
		/// the caller to ask again.
		func freeOf(sub : Types.Subscription) : async* Types.Result<Types.CyclesAmount> {
			let position = switch (await* positionOf(sub)) {
				case (#err e) return #err(e);
				case (#ok p) p;
			};
			if (not decisionDue(position)) return #ok(position.free);
			let driven = switch (await* lifecycle.drive(sub)) {
				case (#err _) return #err(BILLING_CHECK_DUE);
				case (#ok d) d;
			};
			// A drain under `deferred_delete` leaves the row serving, unbilled.
			if (not serving(driven.state) or not lifecycle.isManaged(driven.id)) {
				return #err(#BadRequest("the engine is not serving"));
			};
			let after = switch (await* positionOf(driven)) {
				case (#err e) return #err(e);
				case (#ok p) p;
			};
			if (decisionDue(after)) return #err(BILLING_CHECK_DUE);
			#ok(after.free);
		};

		/// `sub`'s funding position, off its balance read now.
		func positionOf(sub : Types.Subscription) : async* Types.Result<Types.FundingPosition> {
			switch (await* lifecycle.balanceOf(sub.id)) {
				case (#err e) #err(e);
				case (#ok balance) #ok(lifecycle.position(sub, balance));
			};
		};

		/// Whether a billing decision — a day-check, or the cycle's end — is
		/// due at `position`.
		func decisionDue(position : Types.FundingPosition) : Bool {
			let next = Int64.min(position.next_check_at, position.cycle_ends_at);
			next > 0 and next <= env.now();
		};

		/// The checks a top-up for `proxy`, whose canister is `canisterId`,
		/// makes before the engine's account is touched — taken before the
		/// write claim, so the claim covers only the account's own steps: room
		/// left in its hourly `allowance`, and its balance below its
		/// `low_threshold`, read off its status — this canister controls it —
		/// rather than taken from its word.
		public func readyForTopUp(proxy : Types.EngineProxy, canisterId : Principal) : async* Types.Result<()> {
			if (not roomInHour(proxy, proxy.top_up_amount + env.ledgerFee())) return #err(#BadRequest("proxy " # proxy.proxy_id # " was sent its allowance for this hour"));
			let status = try {
				await Management.ic().canister_status({ canister_id = canisterId });
			} catch (e) {
				return #err(#Internal("the status of proxy " # Principal.toText(canisterId) # " could not be read: " # Error.message(e)));
			};
			if (status.cycles >= proxy.low_threshold) {
				return #err(#BadRequest("proxy " # proxy.proxy_id # " holds " # Nat.toText(status.cycles) # " cycles, not below its threshold of " # Nat.toText(proxy.low_threshold)));
			};
			#ok(());
		};

		/// Whether `proxy`'s top-ups within the hour leave room for one more
		/// that costs `cost`, its fee included.
		func roomInHour(proxy : Types.EngineProxy, cost : Types.CyclesAmount) : Bool {
			sentWithinHour(proxy, env.now()) + cost <= proxy.allowance;
		};

		/// Send `proxy`, whose canister is `canisterId`, its `top_up_amount`
		/// out of `sub`'s billing account: while its top-ups within the hour
		/// still leave room for this one in its `allowance`, and the engine's
		/// free cycles cover it and the ledger's fee, which the ledger takes
		/// from the account on top, once a billing check due has been run
		/// ([freeOf]). The caller holds the write claim, has checked that
		/// `sub` serves, and found the proxy low ([readyForTopUp]).
		public func topUp(proxy : Types.EngineProxy, canisterId : Principal, sub : Types.Subscription) : async* Types.Result<Types.CyclesAmount> {
			let ledger = switch (env.ledger()) {
				case (#err e) return #err(e);
				case (#ok l) l;
			};
			// The caller's write claim holds the fee (`setLedgerFee`), and a
			// waiting top-up holds it after: the allowance, the free cycles,
			// the withdrawal and its record all take this one.
			let fee = env.ledgerFee();
			let cost = proxy.top_up_amount + fee;
			if (not roomInHour(proxy, cost)) return #err(#BadRequest("proxy " # proxy.proxy_id # " was sent its allowance for this hour"));
			let free = switch (await* freeOf(sub)) {
				case (#err e) return #err(e);
				case (#ok free) free;
			};
			if (free < cost) {
				return #err(#BadRequest("the engine's free cycles (" # Nat.toText(free) # ") do not cover a top-up's " # Nat.toText(cost)));
			};
			let now = env.now();
			// A payment intent before the ledger is asked, carrying the time the
			// ledger deduplicates the withdrawal by: should the answer never come
			// back, the settlement pass asks again and learns its block, and the
			// payment waiting keeps the top-up out of the free cycles until then.
			let intent = payments.open(sub.id, topUpKind(proxy, canisterId), proxy.top_up_amount, fee, now);
			// Counted against the hour before the ledger is asked: should the
			// answer never come back to this call, the allowance still holds.
			// Counted again once it does, at the time it does — the hour may
			// have turned meanwhile — and taken back on a refusal, all but what
			// a top-up the ledger could not deliver cost.
			put(countInHour(proxy, now, cost));
			let answer = await* withdraw(ledger, intent, canisterId);
			let at = env.now();
			put(afterWithdrawal(proxy, answer, now, at, proxy.top_up_amount, fee));
			let outcome : Types.Result<Types.CyclesAmount> = switch (answer) {
				case (#sent { block; earlier }) {
					ignore lifecycle.recordSettlement(intent, block, at, earlier);
					#ok(proxy.top_up_amount);
				};
				case (#bounced { refund }) {
					keepBounced(intent, refund, at);
					#err(#Internal("the cycles ledger could not deliver the top-up to proxy " # proxy.proxy_id # ", and gave it back less its fees"));
				};
				case (#refused e) {
					payments.drop(intent);
					#err(#Internal("cycles ledger withdraw refused: " # Ledger.withdrawErrorText(e)));
				};
				case (#unknown reason) {
					payments.fail(intent, reason, at);
					#err(#Internal("cycles ledger withdraw failed, outcome unknown; the settlement pass asks again: " # reason));
				};
			};
			// Read again whatever the answer: a withdrawal debits the account,
			// and one the ledger could not deliver still cost its fees.
			await* reread(sub.id);
			outcome;
		};

		/// Ask the ledger again for a top-up whose answer never came back, or
		/// for the block that took one it could not deliver: the settlement
		/// pass, holding the write claim of the account it is drawn from. The
		/// same withdrawal, so the ledger answers one that landed as its
		/// duplicate, naming its block, and sends one that never reached it.
		/// Recorded once the ledger names its block; dropped once it is known
		/// that nothing moved; left for the next pass otherwise — one past the
		/// ledger's deduplication day too, which can no longer be learned or
		/// sent again: it stays waiting, listed with its attempts and alerted
		/// on, for a person to settle against the ledger's history. Answers
		/// whether it was recorded.
		///
		/// A duplicate cannot tell a delivered top-up from one the ledger gave
		/// back: an answer lost on a top-up that bounced is recorded as sent,
		/// and only the refund's block, which no record names, shows it.
		public func settleTopUp(ledger : Ledger.Ledger, intent : Types.PaymentIntent) : async* Bool {
			let #ProxyTopUp(topUp) = intent.kind else return false;
			let answer = await* withdraw(ledger, intent, topUp.canister_id);
			let at = env.now();
			// A bounced one counted what it cost when its bounce was answered,
			// and its refund is on the account already.
			let bounced = Option.isSome(topUp.bounced);
			switch (answer) {
				case (#sent { block; earlier }) {
					ignore lifecycle.recordSettlement(intent, block, at, earlier or bounced);
					if (not bounced) settled(topUp.engine_id, topUp.proxy_id, topUp.canister_id, intent, at, not earlier);
					if (earlier or bounced) await* reread(intent.subscription_id);
					true;
				};
				case (#bounced { refund }) {
					keepBounced(intent, refund, at);
					// Counted at its whole cost when its answer was lost: what it
					// cost is what the bounce took.
					let charged = bounceCost(intent.amount, refund, intent.fee);
					recount(topUp.engine_id, topUp.proxy_id, topUp.canister_id, intent, at, charged);
					await* reread(intent.subscription_id);
					false;
				};
				case (#refused e) {
					if (Ledger.withdrawTooOld(e)) {
						payments.fail(intent, "the ledger's deduplication day has passed: whether it landed can no longer be asked; settle it against the ledger's history", at);
					} else if (Ledger.withdrawNeverLanded(e)) {
						// It moved nothing, and nothing earlier: its reservation goes.
						payments.drop(intent);
						recount(topUp.engine_id, topUp.proxy_id, topUp.canister_id, intent, at, 0);
					} else {
						// A temporary refusal says nothing of the earlier send: the
						// payment, its time and its reservation stay for the next
						// pass, as a burn's do.
						payments.fail(intent, Ledger.withdrawErrorText(e), at);
					};
					false;
				};
				case (#unknown reason) {
					payments.fail(intent, reason, at);
					false;
				};
			};
		};

		/// `intent`'s withdrawal to the proxy `canisterId`, always the same one:
		/// its amount, its account and its time, so the ledger deduplicates it.
		func withdraw(ledger : Ledger.Ledger, intent : Types.PaymentIntent, canisterId : Principal) : async* WithdrawAnswer {
			let answer = try {
				await ledger.withdraw({
					amount = intent.amount;
					from_subaccount = ?Subaccounts.billing(intent.subscription_id);
					to = canisterId;
					created_at_time = ?Nat64.fromIntWrap(Int64.toInt(intent.created_at_time));
				});
			} catch (e) {
				return #unknown(Error.message(e));
			};
			switch (answer) {
				case (#Ok block) #sent({ block; earlier = false });
				case (#Err(#Duplicate { duplicate_of })) #sent({ block = duplicate_of; earlier = true });
				case (#Err(#FailedToWithdraw { fee_block })) #bounced({ refund = fee_block });
				case (#Err e) #refused(e);
			};
		};

		/// Keep a top-up the ledger could not deliver waiting, marked with the
		/// refund it named: the ledger does not name the block that took it, so
		/// the settlement pass asks for it — the same withdrawal, answered as
		/// its duplicate, moving nothing — and records the two.
		func keepBounced(intent : Types.PaymentIntent, refund : ?Nat, at : Types.Timestamp) {
			let #ProxyTopUp(topUp) = intent.kind else return;
			payments.fail(
				{ intent with kind = #ProxyTopUp({ topUp with bounced = ?{ refund_block = refund } }) },
				"the ledger could not deliver it and gave it back less its fees; asking for the block that took it",
				at
			);
		};

		/// The proxy a top-up's payment names — its canister, off the account it
		/// was drawn from — and not another made since under its name, nor one
		/// gone.
		func proxyOf(engineId : Types.EngineId, proxyId : Text, canisterId : Principal, subscriptionId : Types.SubscriptionId) : ?Types.EngineProxy {
			let ?proxy = get(engineId, proxyId) else return null;
			let same = proxy.subscription_id == subscriptionId and (
				switch (proxy.state) {
					case (#Created { canister_id } or #Ready { canister_id }) canister_id == canisterId;
					case (#Creating) false;
				}
			);
			if (same) ?proxy else null;
		};

		/// Count what a top-up the settlement pass found sent took into its
		/// proxy's `drawn`, and against the hour under way when this pass sent
		/// it itself after the hour it was asked in ([afterSettlement]).
		func settled(engineId : Types.EngineId, proxyId : Text, canisterId : Principal, intent : Types.PaymentIntent, at : Types.Timestamp, fresh : Bool) {
			let ?proxy = proxyOf(engineId, proxyId, canisterId, intent.subscription_id) else return;
			put(afterSettlement(proxy, intent.at, at, intent.amount + intent.fee, fresh));
		};

		/// A top-up whose lost answer the settlement pass learned took
		/// `charged` (nothing for one that moved nothing) instead of the whole
		/// cost it was counted at: the hour gets back the difference, while it
		/// is still the one the top-up was counted in, and `drawn` counts what
		/// it took.
		func recount(engineId : Types.EngineId, proxyId : Text, canisterId : Principal, intent : Types.PaymentIntent, at : Types.Timestamp, charged : Types.CyclesAmount) {
			let ?proxy = proxyOf(engineId, proxyId, canisterId, intent.subscription_id) else return;
			let cost = intent.amount + intent.fee;
			let refunded = uncountInHour(proxy, intent.at, at, if (cost > charged) (cost - charged : Nat) else 0);
			put({ refunded with drawn = proxy.drawn + charged });
		};

		/// Delete a proxy: what it holds sent back to the billing account, the
		/// canister stopped and deleted, the record dropped. Sending the cycles
		/// back is best effort — the delete would only burn them — but the
		/// delete is not: a refusal leaves the record for a repeat.
		public func delete(proxy : Types.EngineProxy) : async* Types.Result<()> {
			let canisterId = switch (proxy.state) {
				case (#Creating) {
					// Its creation's outcome is not known: the ledger may still
					// answer a repeat with the canister it made, until its
					// deduplication window has passed. Dropped before, a new
					// creation under the name could pay for a second canister.
					if (env.now() - proxy.created_at < Payments.DEDUPLICATION_WINDOW_NS) {
						return #err(#BadRequest("the creation of proxy " # proxy.proxy_id # " may still have made a canister: repeat createProxy to learn it, or delete it once the ledger's day has passed"));
					};
					remove(proxy.engine_id, proxy.proxy_id);
					return #ok(());
				};
				case (#Created { canister_id } or #Ready { canister_id }) canister_id;
			};
			await* reclaim(proxy, canisterId);
			let ic = Management.ic();
			try {
				await ic.stop_canister({ canister_id = canisterId });
				await ic.delete_canister({ canister_id = canisterId });
			} catch (e) {
				// No such canister: an earlier attempt deleted it and its answer
				// never came back. Gone is what was asked.
				if (Error.code(e) != #destination_invalid) {
					return #err(#Internal("deleting proxy " # Principal.toText(canisterId) # " failed: " # Error.message(e)));
				};
			};
			remove(proxy.engine_id, proxy.proxy_id);
			#ok(());
		};

		/// Relay what `proxy`, whose canister is `canisterId`, can spare to the
		/// ledger's `deposit`, crediting the billing account: this canister
		/// controls the proxy, so the proxy relays for it. Recorded off the
		/// block the ledger answers with. Failures only cost the cycles the
		/// delete burns.
		func reclaim(proxy : Types.EngineProxy, canisterId : Principal) : async* () {
			let ?ledgerId = env.ledgerId() else return;
			let status = try { await Management.ic().canister_status({ canister_id = canisterId }) } catch (e) {
				telemetry.log(#proxy_reclaim, "engine-canister: proxy " # Principal.toText(canisterId) # " status unread, its cycles go with it: " # Error.message(e));
				return;
			};
			let ?amount = reclaimable(status) else return;
			// The record's id, taken first: the deposit carries its memo, so a
			// credit whose answer never came back still names this reclaim on
			// the ledger.
			let id = payments.allocate();
			let fee = env.ledgerFee();
			let relay : ProxyCanister = actor (Principal.toText(canisterId));
			try {
				switch (
					await relay.proxy({
						canister_id = ledgerId;
						method = "deposit";
						args = to_candid ({ to = billingAccount(proxy.subscription_id); memo = ?Payments.memoFor(id) } : Ledger.DepositArgs);
						cycles = amount;
					})
				) {
					case (#Ok { result }) {
						let deposited : ?Ledger.DepositResult = from_candid (result);
						switch (deposited) {
							case (?{ block_index }) recordReclaim(proxy, canisterId, id, amount, block_index, fee);
							case null telemetry.log(#proxy_reclaim, "engine-canister: proxy " # Principal.toText(canisterId) # " sent its cycles home, but the ledger's answer did not decode: not recorded; its credit carries the memo of payment " # Nat.toText(id));
						};
					};
					case (#Err e) telemetry.log(#proxy_reclaim, "engine-canister: proxy " # Principal.toText(canisterId) # " cycles not known to be sent home: " # debug_show (e) # "; a credit carries the memo of payment " # Nat.toText(id));
				};
			} catch (e) {
				telemetry.log(#proxy_reclaim, "engine-canister: proxy " # Principal.toText(canisterId) # " cycles not known to be sent home: " # Error.message(e) # "; a credit carries the memo of payment " # Nat.toText(id));
			};
			await* reread(proxy.subscription_id);
		};

		/// What `proxy` sent home: `sent` cycles, of which the ledger credited
		/// all but its `fee` in `block`, recorded under `id`.
		func recordReclaim(proxy : Types.EngineProxy, canisterId : Principal, id : Nat, sent : Nat, block : Nat, fee : Types.CyclesAmount) {
			ignore payments.record(
				id,
				proxy.subscription_id,
				#ProxyReclaim({
					engine_id = proxy.engine_id;
					proxy_id = proxy.proxy_id;
					canister_id = canisterId;
				}),
				if (sent > fee) (sent - fee : Nat) else 0,
				fee,
				block,
				env.now()
			);
		};
	};
};
