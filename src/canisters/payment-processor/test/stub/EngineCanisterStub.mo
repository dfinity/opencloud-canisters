/// A stand-in for the engine canister in the payment processor's PocketIC
/// suite: the public reads the processor makes — `getEngineFunding` (with
/// the named principal's role), `listFundingPositions` and
/// `getFundingPosition` — with positions a test sets (their reading stamped
/// when set), engines it knows but does not bill yet (a reservation, with the
/// end its quote stands until), engines being deleted, and who manages
/// each; `rate`, the cycles/USD rate a test sets (none until it does); `tickSubscription`, which only
/// records who it was asked for (or refuses, as a test sets); and
/// `holdNodesForPayment`, which holds a reservation's nodes for five minutes
/// or answers as a test sets, recording each ask. The subaccount derivation is the real module's, so the
/// suite checks the processor against the engine canister's own arithmetic.
/// Compiled at test time by `common::motoko::compile_actor`; not part of any
/// build.

import Array "mo:core/Array";
import Int "mo:core/Int";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Time "mo:core/Time";

import Subaccounts "../../../engine-canister/src/Subaccounts";
import Types "../../../engine-canister/src/Types";

persistent actor self {

	public type SetPositionArgs = {
		subscription_id : Types.SubscriptionId;
		engine_id : Types.EngineId;
		engine_balance : Nat;
		daily_cost : Nat;
		drains_at : ?Types.Timestamp;
	};

	/// The engine canister's `rate`, as its interface declares it.
	public type RateSource = { #xrc; #set };
	public type Rate = {
		cycles_per_usd : Nat;
		read_at : Types.Timestamp;
		source : RateSource;
	};

	/// The rate `rate` answers. `read_at` null is a rate the canister reads
	/// again every moment, as a healthy engine canister's hourly read keeps
	/// it: dated now whenever it is asked. A date is a rate no read replaced
	/// since, as when the exchange-rate canister stops answering.
	public type SetRateArgs = {
		cycles_per_usd : Nat;
		read_at : ?Types.Timestamp;
		source : RateSource;
	};

	var positions : [Types.FundingPosition] = [];
	/// Subscriptions known and not billed: what `getFundingPosition` answers
	/// `#BadRequest` for on the real canister, and `getEngineFunding` answers
	/// `#Pending` with no position.
	var reserved : [Types.SubscriptionId] = [];
	/// The engine each reserved subscription is for, when a test named one.
	var reservedEngines : [(Types.EngineId, Types.SubscriptionId)] = [];
	/// When each reserved engine's reservation lapses, as its quote says;
	/// none is a reservation that has lapsed.
	var reservationEnds : [(Types.EngineId, ?Types.Timestamp)] = [];
	/// Engines whose teardown is in flight: `getEngineFunding` answers them
	/// `#Deleting`.
	var deleting : [Types.EngineId] = [];
	/// Who manages each subscription's engine.
	var managers : [(Types.SubscriptionId, [Principal])] = [];
	/// `getFundingPosition` traps, as an engine canister that cannot answer.
	var failReads = false;
	/// Every `tickSubscription` asked, in order, refused or not.
	var ticks : [Types.SubscriptionId] = [];
	/// `tickSubscription` refuses, as an engine canister that does not take
	/// ticks from the processor.
	var refusingTicks = false;
	/// What `rate` answers; null, as a canister that has read none yet.
	var rateSet : ?SetRateArgs = null;

	func position(args : SetPositionArgs) : Types.FundingPosition = {
		subscription_id = args.subscription_id;
		engine_id = ?args.engine_id;
		engine_name = null;
		engine_balance = args.engine_balance;
		// Taken now, as the real canister stamps its reading.
		snapshot_at = ?Int.toInt64(Time.now());
		owed = 0;
		pending = 0;
		guaranteed = 0;
		free = args.engine_balance;
		daily_cost = args.daily_cost;
		unguaranteed_daily_cost = args.daily_cost;
		node_types = ?[];
		unpaid_backlog = 0;
		state = #Active;
		cycle_number = 0;
		days_charged_this_cycle = 0;
		unsettled_cycle_numbers = [];
		next_check_at = 0;
		cycle_started_at = 0;
		cycle_ends_at = 0;
		drains_at = args.drains_at;
		guarantees_end_at = null;
		halt_days = null;
		halts_at = null;
	};

	func billingAccount(id : Types.SubscriptionId) : Types.Account = {
		owner = Principal.fromActor(self);
		subaccount = Subaccounts.billing(id);
	};

	/// Replace the engine's position, or add it: a reading taken now. The
	/// engine is billed from here on, no longer a reservation.
	public func setPosition(args : SetPositionArgs) : async () {
		let others = Array.filter<Types.FundingPosition>(positions, func p = p.subscription_id != args.subscription_id);
		positions := Array.concat(others, [position(args)]);
		reserved := Array.filter<Types.SubscriptionId>(reserved, func r = r != args.subscription_id);
		reservedEngines := Array.filter<(Types.EngineId, Types.SubscriptionId)>(reservedEngines, func(_, s) = s != args.subscription_id);
	};

	/// A subscription the canister knows but neither bills nor has parked.
	public func reserve(id : Types.SubscriptionId) : async () {
		reserved := Array.concat(Array.filter<Types.SubscriptionId>(reserved, func r = r != id), [id]);
	};

	/// A reservation for an engine, as `reserveEngine` makes one, standing
	/// two hours.
	public func reserveEngine(id : Types.SubscriptionId, engineId : Types.EngineId) : async () {
		reserved := Array.concat(Array.filter<Types.SubscriptionId>(reserved, func r = r != id), [id]);
		reservedEngines := Array.concat(Array.filter<(Types.EngineId, Types.SubscriptionId)>(reservedEngines, func(e, _) = e != engineId), [(engineId, id)]);
		setEnd(engineId, ?Int.toInt64(Time.now() + 2 * 3_600_000_000_000));
	};

	func setEnd(engineId : Types.EngineId, end : ?Types.Timestamp) {
		reservationEnds := Array.concat(Array.filter<(Types.EngineId, ?Types.Timestamp)>(reservationEnds, func(e, _) = e != engineId), [(engineId, end)]);
	};

	/// Move the reservation's end, or lapse it with none.
	public func setReservationEnd(engineId : Types.EngineId, end : ?Types.Timestamp) : async () = async setEnd(engineId, end);

	/// The end `getEngineFunding` answers for the engine's reservation.
	public query func reservationEnd(engineId : Types.EngineId) : async ?Types.Timestamp = async endOf(engineId);

	func endOf(engineId : Types.EngineId) : ?Types.Timestamp {
		for ((e, end) in reservationEnds.vals()) if (e == engineId) return end;
		null;
	};

	/// Forget the subscription altogether, as a purged reservation is.
	public func forget(id : Types.SubscriptionId) : async () {
		positions := Array.filter<Types.FundingPosition>(positions, func p = p.subscription_id != id);
		reserved := Array.filter<Types.SubscriptionId>(reserved, func r = r != id);
		reservedEngines := Array.filter<(Types.EngineId, Types.SubscriptionId)>(reservedEngines, func(_, s) = s != id);
	};

	public func setDeleting(engineId : Types.EngineId, on : Bool) : async () {
		deleting := Array.filter<Types.EngineId>(deleting, func e = e != engineId);
		if (on) deleting := Array.concat(deleting, [engineId]);
	};

	/// Who manages the subscription's engine, replacing who did.
	public func setManagers(id : Types.SubscriptionId, who : [Principal]) : async () {
		managers := Array.concat(Array.filter<(Types.SubscriptionId, [Principal])>(managers, func(s, _) = s != id), [(id, who)]);
	};

	public func failPositionReads(on : Bool) : async () {
		failReads := on;
	};

	public func refuseTicks(on : Bool) : async () {
		refusingTicks := on;
	};

	/// The next `n` ticks are refused as the real canister refuses a caller
	/// that does not manage the engine within a minute of the last tick.
	var tooSoonTicks = 0;
	public func refuseTicksTooSoon(n : Nat) : async () {
		tooSoonTicks := n;
	};

	/// The subscription stepped now: here only recorded. The real canister
	/// answers the subscription; the processor reads none of it.
	public func tickSubscription(id : Types.SubscriptionId) : async Types.Result<{ id : Types.SubscriptionId }> {
		ticks := Array.concat(ticks, [id]);
		if (tooSoonTicks > 0) {
			tooSoonTicks -= 1;
			return #err(#BadRequest("the account was read moments ago; try again shortly"));
		};
		if (refusingTicks) #err(#Unauthorized) else #ok({ id });
	};

	public query func ticked() : async [Types.SubscriptionId] {
		ticks;
	};

	/// What `holdNodesForPayment` answers, as the engine canister's
	/// interface declares it.
	public type PaymentHoldResult = {
		#held : { expires_at : Types.Timestamp };
		#taken : [Principal];
		#err : Types.EngineError;
	};

	/// How a test has the next holds answered: held for five minutes (a
	/// reservation's, as the real canister holds one), its nodes taken by
	/// another, a refusal, or a trap.
	public type HoldAnswer = { #held; #taken : [Principal]; #refused : Types.EngineError; #trap };

	/// Every `holdNodesForPayment` asked, in order, whatever it answered.
	var holds : [Types.SubscriptionId] = [];
	var holdAnswer : HoldAnswer = #held;

	public func answerHolds(answer : HoldAnswer) : async () {
		holdAnswer := answer;
	};

	/// A reservation's nodes held for the payment being taken; anything not
	/// a reservation waiting on its funding is refused, as the real canister
	/// refuses it.
	public func holdNodesForPayment(id : Types.SubscriptionId) : async PaymentHoldResult {
		holds := Array.concat(holds, [id]);
		switch (holdAnswer) {
			case (#trap) Runtime.trap("holdNodesForPayment fails");
			case (#taken nodes) return #taken(nodes);
			case (#refused e) return #err(e);
			case (#held) {};
		};
		if (Array.find<Types.SubscriptionId>(reserved, func r = r == id) == null) return #err(#BadRequest("subscription " # debug_show (id) # " is not a reservation waiting on its payment"));
		#held({ expires_at = Int.toInt64(Time.now() + 5 * 60_000_000_000) });
	};

	public query func held() : async [Types.SubscriptionId] {
		holds;
	};

	/// Replace the rate `rate` answers; null answers none.
	public func setRate(args : ?SetRateArgs) : async () {
		rateSet := args;
	};

	public query func rate() : async ?Rate {
		let ?r = rateSet else return null;
		?{
			cycles_per_usd = r.cycles_per_usd;
			read_at = switch (r.read_at) {
				case (?at) at;
				case null Int.toInt64(Time.now());
			};
			source = r.source;
		};
	};

	public query func getFundingPosition(id : Types.SubscriptionId) : async Types.Result<Types.FundingPosition> {
		if (failReads) Runtime.trap("getFundingPosition fails");
		for (p in positions.vals()) if (p.subscription_id == id) return #ok(p);
		for (r in reserved.vals()) if (r == id) return #err(#BadRequest("the canister neither bills nor has parked this subscription; refreshFundingPosition reads its account"));
		#err(#NotFound);
	};

	public query func listFundingPositions() : async [Types.FundingPosition] {
		if (failReads) Runtime.trap("listFundingPositions fails");
		// An engine being torn down is listed in that state, as the real
		// canister lists its subscription.
		Array.map<Types.FundingPosition, Types.FundingPosition>(
			positions,
			func p = switch (p.engine_id) {
				case (?e) if (Array.find<Types.EngineId>(deleting, func d = d == e) != null) ({
					p with state = #Deleting({ cause = #Deleted })
				}) else p;
				case null p;
			}
		);
	};

	/// The principal's role on the subscription's engine: a manager is
	/// answered `#Owner`, anyone else `null`.
	func roleOf(id : Types.SubscriptionId, who : ?Principal) : ?Types.Role {
		let ?p = who else return null;
		for ((s, list) in managers.vals()) {
			if (s == id) return if (Array.find<Principal>(list, func m = m == p) != null) ?#Owner else null;
		};
		null;
	};

	public query func getEngineFunding(args : Types.EngineFundingArgs) : async Types.Result<Types.EngineFunding> {
		if (failReads) Runtime.trap("getEngineFunding fails");
		let engineId = args.engine_id;
		let teardown = Array.find<Types.EngineId>(deleting, func e = e == engineId) != null;
		for (p in positions.vals()) {
			if (p.engine_id == ?engineId) return #ok({
				subscription_id = p.subscription_id;
				billing_account = billingAccount(p.subscription_id);
				state = if (teardown) #Deleting({ cause = #Deleted }) else #Active;
				position = ?p;
				role = roleOf(p.subscription_id, args.principal);
				reservation_expires_at = null;
			});
		};
		for ((e, id) in reservedEngines.vals()) {
			if (e == engineId) return #ok({
				subscription_id = id;
				billing_account = billingAccount(id);
				state = if (teardown) #Deleting({ cause = #Canceled }) else #Pending;
				position = null;
				role = roleOf(id, args.principal);
				reservation_expires_at = if (teardown) null else endOf(engineId);
			});
		};
		#err(#NotFound);
	};

	public query func billingSubaccount(id : Types.SubscriptionId) : async Blob = async Subaccounts.billing(id);
};
