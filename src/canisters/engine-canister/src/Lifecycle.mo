/// The canister-managed subscription lifecycle: one function per state, and
/// the driver that runs them.
///
/// Two kinds of state. A **decision** state (`#Pending`; `#Active`, with
/// `#Frozen` — halted for non-payment — and a `#Canceling` row left by a
/// delete from before the managed teardown, which bill the same way) awaits
/// at most one read, the billing balance, and only before it writes
/// anything; then it decides and writes. The one exception is a drain under
/// `deferred_delete` of a running engine, which halts the subnet before it
/// writes ([Service.freeze]). An **effect** state (`#ReadyToCreate`, `#Deleting`)
/// awaits exactly one downstream controller call and records the outcome
/// with a few writes; a failed call leaves the state where it is and the
/// next pass retries it. No step calls another step. [Service.drive] runs
/// steps until neither the state nor the billing clock moves, so a decision
/// and the effect it asked for run in one tick.
///
/// Invariants the states carry: `#ReadyToCreate` has a live quote and, until
/// its call lands, no subnet; `#Deleting` has a subnet not yet soft-deleted,
/// or nothing to delete; effect states never touch the billing clock.
///
/// Under `FeatureFlags.deferred_delete` the one deletion the machine decides
/// on its own — an unfunded check's `#Drained` — is not made: the cycle
/// closes at the check it could not pay, the engine is halted (`#Frozen`)
/// if it was not already, alive and unmanaged
/// (the billing hold on its nodes released; the engine record still holds
/// them, as any live engine's does), and the drain is recorded
/// for an admin to decide — `adoptEngine` brings the engine back under
/// billing, [Service.executeDeferredDeletion] ends it. Explicit teardowns —
/// the owner's delete (`deleteEngine`, which the backend calls for them),
/// an admin's force — delete whatever the flag says: someone asked.
///
/// A reservation is a `Quote`: the nodes on it are held from every other
/// engine and their prices stand for `Billing.RESERVATION_VALIDITY_NS`. A
/// `#Pending` row's quote reserves the whole engine until it is
/// funded — [awaitFunding] activates it, or lapses it; an `#Active` row's
/// reserves an addition until the change that takes it — made by
/// [reserveAdditions], quoted off by [quoteAdditions] and consumed by
/// [changeMembership]. [cancelQuote] ends either on request. A lapsed
/// quote holds nothing from the instant it lapses; the record is swept by
/// the row's next step, and goes with the engine on a teardown or a drain.
///
/// Every `await` here is a real inter-canister call. The functions are
/// `async*`, evaluated inline in the caller's message, so no step adds a
/// self-send or a commit point of its own.

import Error "mo:core/Error";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Option "mo:core/Option";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Billing "./Billing";
import Controller "./Controller";
import Deferrals "./Deferrals";
import Engines "./Engines";
import Halts "./Halts";
import Ledger "./Ledger";
import Marketplace "./Marketplace";
import Payments "./Payments";
import Readings "./Readings";
import Registry "./Registry";
import ResourceLimits "./ResourceLimits";
import Subaccounts "./Subaccounts";
import Subscriptions "./Subscriptions";
import Telemetry "./Telemetry";
import Types "./Types";

module {

	/// How many registry reads one quote keeps in flight: enough that an
	/// engine of ordinary size is priced in one batch, few enough that a
	/// large one cannot crowd the canister's outbound queue or its callback
	/// table.
	let MAX_REGISTRY_READS_IN_FLIGHT = 16;

	/// How many balance reads one refresh of the readings keeps in flight,
	/// for the same reason: a pass over every engine stays a few round trips
	/// long, and cannot crowd the outbound queue to the ledger.
	let MAX_BALANCE_READS_IN_FLIGHT = 16;

	/// A change's additions before the nodes new to the cycle are priced
	/// ([Service.planAdditions]).
	type AdditionPlan = {
		/// The nodes back on a line they left, at that line's locked quote.
		rejoining : [Types.QuotedNode];
		/// Every node new to the cycle, in the order it was asked.
		fresh : [Principal];
		/// The engine's reservation while it stands.
		reserved : [Types.QuotedNode];
		/// The nodes in `fresh` the reservation does not hold: the ones still
		/// to price.
		unpriced : List.List<Principal>;
	};

	/// What the machine needs from the actor beyond the services: the
	/// reassigned scalars, the switches and the actor's identity, read live.
	public type Env = {
		controller : () -> Types.Result<Controller.Shell>;
		ledger : () -> Types.Result<Ledger.Ledger>;
		ledgerFee : () -> Types.CyclesAmount;
		flags : () -> Types.FeatureFlags;
		/// What a reservation's account still owes back to `buyEngine`
		/// purchases another buyer beat to its nodes (`Purchases.owedReturn`):
		/// those nodes and the cycles, which the account shows and which are
		/// not its buyer's to build on or hold nodes with.
		owedReturn : Types.SubscriptionId -> ?{ nodes : [Principal]; amount : Nat; returns : Nat };
		self : () -> Principal;
		now : () -> Types.Timestamp;
	};

	/// The most steps one drive takes. Funding to serving is two (fund,
	/// build — which prepays the first day); a shortfall is two (decide,
	/// delete); the rest is catch-up after downtime, a day per step.
	public let MAX_STEPS : Nat = 8;

	/// The days a parked engine's account must cover for a deposit to bring
	/// it back ([Service.revive]): a month. A revival turns automatic top-up
	/// on, which charges once the runway comes within its trigger (7 days by
	/// default): a month ahead keeps the first charge weeks away, so a code
	/// that paid the revival is not followed by a charge within minutes.
	public let REVIVE_MIN_DAYS : Nat = 30;

	let SHORT_OF_QUOTE = "insufficient funds: required ";

	/// A reservation's tick while its account does not cover the quote
	/// ([awaitFunding]): the buyer has not paid yet.
	func shortOfQuote(required : Nat, balance : Nat) : Types.EngineError = #BadRequest(SHORT_OF_QUOTE # Nat.toText(required) # ", balance " # Nat.toText(balance));

	/// Whether a tick answered [shortOfQuote]: a reservation waiting for its
	/// money, which the tick pass counts as gone through rather than failed,
	/// so an unpaid reservation raises no error for the hour it stands.
	public func isShortOfQuote(e : Types.EngineError) : Bool = switch (e) {
		case (#BadRequest message) Text.startsWith(message, #text SHORT_OF_QUOTE);
		case _ false;
	};

	let NODES_TAKEN = "nodes_taken: ";

	/// A reservation's tick while its account covers the quote but some of
	/// its nodes are held by someone else ([awaitFunding]): it is not built,
	/// and its buyer reserves the engine again on other nodes. Opens with
	/// `nodes_taken:`, then the nodes, so a caller can name them.
	public func nodesTaken(nodes : [Principal]) : Types.EngineError {
		let ids = List.empty<Text>();
		for (n in nodes.vals()) List.add(ids, Principal.toText(n));
		#BadRequest(NODES_TAKEN # Text.join(List.values(ids), ", ") # " are held by another engine; reserve the engine again on other nodes");
	};

	/// Whether a tick answered [nodesTaken]: like [isShortOfQuote], a
	/// reservation waiting on its buyer, which the tick pass counts as gone
	/// through rather than failed.
	public func isNodesTaken(e : Types.EngineError) : Bool = switch (e) {
		case (#BadRequest message) Text.startsWith(message, #text NODES_TAKEN);
		case _ false;
	};

	/// The states a row with an open cycle is billed in, a day-check at a
	/// time: `#Active`, halted for non-payment (`#Frozen`), or a `#Canceling`
	/// straggler — its nodes are held whether or not the subnet serves.
	public func billsDaily(state : Types.SubscriptionState) : Bool {
		switch (state) {
			case (#Active or #Frozen or #Canceling) true;
			case (#Pending or #ReadyToCreate or #Deleting _ or #Terminated _) false;
		};
	};

	public class Service(
		engines : Engines.Service,
		subscriptions : Subscriptions.Service,
		billing : Billing.Service,
		payments : Payments.Service,
		deferrals : Deferrals.Service,
		marketplace : Marketplace.Service,
		halts : Halts.Service,
		telemetry : Telemetry.Service,
		env : Env
	) {

		/// Canister-managed: an open billing cycle, or a quote waiting to be
		/// funded (an addition's quote only ever sits beside an open cycle).
		/// Every other row is an engine nothing bills (free, voucher,
		/// backfilled, or parked by a drain): `#Active` until it is deleted.
		public func isManaged(id : Types.SubscriptionId) : Bool = billing.hasOpenCycle(id) or Option.isSome(billing.quote(id));

		/// On the deferred list: parked by a drain — alive, unmanaged — or
		/// the build fence's orphan whose deletion the pass retries.
		public func isParked(id : Types.SubscriptionId) : Bool = Option.isSome(deferrals.get(id));

		/// Kept read by the tick pass: every engine the canister bills or has
		/// parked — the ones anyone reads the funding position of.
		public func isTracked(id : Types.SubscriptionId) : Bool = isManaged(id) or isParked(id);

		/// Drop the readings of accounts no longer tracked, as a pass over the
		/// tracked ones begins.
		public func retainReadings() = readings.retain(isTracked);

		/// Every managed row ([isManaged]), ordered, read off the open cycles
		/// and the quotes: what the billing pass ticks.
		public func managedIds() : [Types.SubscriptionId] {
			let ids = Map.empty<Types.SubscriptionId, ()>();
			for (id in billing.openCycleIds().vals()) Map.add(ids, Nat.compare, id, ());
			for (id in billing.quotedIds().vals()) Map.add(ids, Nat.compare, id, ());
			let out = List.empty<Types.SubscriptionId>();
			for (id in Map.keys(ids)) List.add(out, id);
			List.toArray(out);
		};

		/// Every tracked account, ordered, read off the stores that make one
		/// tracked — the open cycles and the quotes ([managedIds]), the parked
		/// engines — rather than off every row the canister ever had, so the
		/// pass and the list scale with the live estate.
		public func trackedIds() : [Types.SubscriptionId] {
			let ids = Map.empty<Types.SubscriptionId, ()>();
			for (id in managedIds().vals()) Map.add(ids, Nat.compare, id, ());
			for (parked in deferrals.all().vals()) Map.add(ids, Nat.compare, parked.subscription_id, ());
			let out = List.empty<Types.SubscriptionId>();
			for (id in Map.keys(ids)) List.add(out, id);
			List.toArray(out);
		};

		// --- the machine ---

		/// One step: a decision, or one downstream call.
		public func step(sub : Types.Subscription) : async* Types.Result<Types.Subscription> {
			switch (sub.state) {
				case (#Pending) await* awaitFunding(sub);
				case (#ReadyToCreate) await* build(sub);
				// A row halted for non-payment, or a `#Canceling` straggler,
				// bills like an active one: its nodes are held whether or not
				// the subnet serves. An addition's reservation that lapsed is
				// swept on the way: it held nothing since it lapsed, and
				// nothing takes it.
				case (#Active or #Frozen or #Canceling) {
					dropLapsedReservation(sub.id);
					await* bill(sub);
				};
				case (#Deleting { cause }) await* deleteSubnetNow(sub, cause);
				// A terminated row still holding an open cycle: no path
				// produces one — every exit of a managed row closes its cycle
				// before it terminates — so this arm is defensive, kept so such
				// a row could never hold its nodes. The same for a quote: every
				// exit drops it, and one left behind would keep the row managed
				// and its nodes held for nothing.
				case (#Terminated _) {
					switch (billing.openCycle(sub.id)) {
						case (?_) await* deleteSubnetNow(sub, #Canceled);
						case null {
							billing.dropQuote(sub.id);
							#ok(sub);
						};
					};
				};
			};
		};

		/// Steps until neither the state nor the billing clock moves, so a
		/// funded quote reaches its first served day in one call and a
		/// shortfall is torn down in the tick that found it. Bounded, so a
		/// long catch-up spreads over several passes rather than one message.
		public func drive(start : Types.Subscription) : async* Types.Result<Types.Subscription> {
			var sub = start;
			var steps = 0;
			while (steps < MAX_STEPS) {
				let before = marker(sub);
				let next = switch (await* step(sub)) {
					case (#err e) return #err(e);
					case (#ok n) n;
				};
				if (marker(next) == before) return #ok(next);
				sub := next;
				steps += 1;
			};
			#ok(sub);
		};

		/// What a step can move: the state, and the open cycle's clock.
		func marker(sub : Types.Subscription) : (Types.SubscriptionState, ?Nat, ?Types.Timestamp) {
			let clock = switch (billing.openCycle(sub.id)) {
				case null null;
				case (?cycle) ?cycle.next_check_at;
			};
			(sub.state, billing.openCycleNumber(sub.id), clock);
		};

		/// `#Pending`: the money decides. The balance is read first: an
		/// account that covers the quote starts the engine, even past
		/// `expires_at`, and only one still short after it lapses. A quote
		/// that holds its nodes holds them until this decides it, however late
		/// the tick ([Billing.heldNodeIdsExcept]), so a late start takes
		/// nothing another engine was quoted. One that did not hold them —
		/// unpaid until the money landed — may find some taken ([takenFrom]):
		/// it is not built, holds none of its other nodes meanwhile
		/// ([engineReservationHolds]), and waits [nodesTaken] for its buyer to
		/// move it onto other nodes or cancel it. Cycles a `buyEngine` took
		/// and owes back are not the buyer's to build on. A failed read
		/// decides nothing: the next tick reads again. With no cycles ledger
		/// configured nothing can have landed on the account, so the clock
		/// alone decides. `buyEngine` takes a quote to `#ReadyToCreate` itself
		/// ([startBought]), its cycles landed and its nodes checked.
		func awaitFunding(sub : Types.Subscription) : async* Types.Result<Types.Subscription> {
			let ?quote = billing.quote(sub.id) else return #err(#BadRequest("no quote to activate"));
			switch (env.owedReturn(sub.id)) {
				case (?{ nodes }) return #err(nodesTaken(nodes));
				case null ();
			};
			if (not ledgerConfigured() and env.now() > quote.expires_at) return lapse(sub);
			let balance = switch (await* balanceOf(sub.id)) {
				case (#err e) return #err(e);
				case (#ok b) b;
			};
			if (balance >= quote.required) {
				let taken = takenFrom(sub, nodeIdsOf(quote));
				if (taken.size() > 0) return #err(nodesTaken(taken));
				return subscriptions.move(sub, #ReadyToCreate, #PaymentReceived, env.self(), env.now());
			};
			if (env.now() > quote.expires_at) return lapse(sub);
			#err(shortOfQuote(quote.required, balance));
		};

		/// A `#Pending` reservation `buyEngine` paid for: its cycles landed on
		/// the account and its nodes were free in the same message, so it is
		/// `#ReadyToCreate` now, as a tick that saw the money would make it.
		public func startBought(sub : Types.Subscription) : Types.Result<Types.Subscription> {
			subscriptions.move(sub, #ReadyToCreate, #PaymentReceived, env.self(), env.now());
		};

		/// A quote that lapsed unfunded: nothing was built, so there is
		/// nothing to delete and the row ends here.
		func lapse(sub : Types.Subscription) : Types.Result<Types.Subscription> {
			let now = env.now();
			billing.dropQuote(sub.id);
			ignore engines.softDelete(sub.engine_id);
			subscriptions.move(sub, #Terminated({ reason = #Cancelled; at = now }), #TimerExpiry, env.self(), now);
		};

		/// `#ReadyToCreate`: the one `create_engine` call, then cycle 0 opens
		/// with every node's first day prepaid and its next check a day out.
		func build(sub : Types.Subscription) : async* Types.Result<Types.Subscription> {
			let ?quote = billing.quote(sub.id) else return #err(#BadRequest("no quote to build from"));
			let ?engine = engines.get(quote.engine_id) else return #err(#NotFound);
			switch (engine.subnet_id) {
				// A previous attempt's reply was lost after the subnet was
				// built: nothing to call, only to record.
				case (?_) ();
				case null {
					let nodeIds = List.empty<Principal>();
					let nodeTypes = List.empty<Types.NodeType>();
					for (n in quote.nodes.vals()) {
						List.add(nodeIds, n.node_id);
						List.add(nodeTypes, n.node_type);
					};
					let args : Controller.CreateEngineArgs = {
						node_ids = List.toArray(nodeIds);
						subnet_admins = engines.subnetAdminsForController(engine.id, quote.extra_subnet_admins);
						replica_version_id = quote.replica_version;
						resource_limits = ResourceLimits.forNodeTypes(List.toArray(nodeTypes));
					};
					switch (await* Controller.createEngine(env.controller(), args)) {
						case (#err e) return #err(e);
						case (#ok sid) {
							// The legacy deletes take this engine's write claim,
							// so the record cannot have gone while the shell was
							// building — but a subnet nothing owns must never be
							// left standing, whatever the path.
							switch (engines.get(engine.id)) {
								case (?{ deleted_at = null }) ignore engines.stampSubnet(engine.id, sid);
								case _ {
									// The reservation is void: the row goes on its way
									// out `#Deleted` and the subnet nothing owns goes now,
									// whatever `deferred_delete` says — the switch holds
									// back the machine's own verdict, not a record the
									// backend has already deleted. Recorded before the
									// call, so a refused `delete_engine` leaves a row the
									// next pass retries, not a subnet nothing names.
									let deleting = switch (subscriptions.move(sub, #Deleting({ cause = #Deleted }), logReason(#Deleted), env.self(), env.now())) {
										case (#err e) return #err(e);
										case (#ok d) d;
									};
									recordDeletion(deleting, sid, #Deleted, env.now());
									return await* deleteSubnetNow(deleting, #Deleted);
								};
							};
						};
					};
				};
			};
			let at = env.now();
			if (Option.isNull(billing.openCycleNumber(sub.id))) {
				ignore billing.openFirstCycle(sub.id, quote.nodes, at);
			};
			billing.dropQuote(sub.id);
			subscriptions.move(sub, #Active, #Created, env.self(), at);
		};

		/// `#Active`: prepay the day that starts at the due checkpoint, or
		/// decide the engine goes. The day is not charged in that case: what
		/// the guarantees still owe is paid when the subnet is deleted.
		func bill(sub : Types.Subscription) : async* Types.Result<Types.Subscription> {
			let ?cycle = dueCycle(sub.id) else return #ok(sub);
			// The cycle's end came before its next check — an adopted cycle
			// ending inside its last day — so it closes there, charging
			// nothing more: its last day was prepaid. The next cycle opens
			// at the end with its first check due, and decides.
			if (cycle.next_check_at >= cycle.ends_at) {
				return switch (closeAndRoll(cycle, cycle.ends_at)) {
					case (#err e) #err(e);
					case (#ok()) #ok(sub);
				};
			};
			let balance = switch (await* balanceOf(sub.id)) {
				case (#err e) return #err(e);
				case (#ok b) b;
			};
			if (not billing.coversCheck(cycle, uncommittedBalance(sub.id, cycle, balance))) {
				// A proxy's top-up whose answer was lost may have landed: the
				// balance would show it while its payment still takes it off
				// again. The verdict waits for the settlement pass to learn it,
				// which the ledger answers within its deduplication window; no
				// top-up goes out meanwhile, the check being due.
				if (payments.topUpUnresolvedFor(sub.id, env.now())) return #ok(sub);
				if (env.flags().deferred_delete) {
					let halted = switch (sub.state) {
						case (#Active) switch (await* freeze(sub, env.self())) {
							case (#err e) return #err(e);
							case (#ok h) h;
						};
						case _ sub;
					};
					return drain(halted, cycle);
				};
				return subscriptions.move(sub, #Deleting({ cause = #Drained }), #RenewalFailed, env.self(), cycle.next_check_at);
			};
			closeDay(sub, billing.chargeDay(cycle));
		};

		/// A running engine, draining, or one an earlier drain parked running:
		/// nothing pays for it, so it does not serve. Halted (`#Active →
		/// #Frozen`, the subnet halted controller-first) whatever drives the
		/// billing — a tick catching up on missed days, a proxy's request — so
		/// it is parked halted, its data kept for the admin's decision. A
		/// refused halt leaves the drain to the next step that finds the check
		/// due. Adopted again, the engine's tick runs it once its balance is
		/// past its halt line, or at once with none ([Halts.step]).
		func freeze(sub : Types.Subscription, by : Principal) : async* Types.Result<Types.Subscription> {
			switch (liveSubnet(sub)) {
				case (?sid) {
					switch (await* Controller.updateSubnet(env.controller(), sid, null, ?true)) {
						case (#err e) return #err(e);
						case (#ok()) ();
					};
				};
				case null ();
			};
			subscriptions.move(sub, #Frozen, #RenewalFailed, by, env.now());
		};

		/// The drain under `deferred_delete`: the cycle closes at the check it
		/// could not pay — the days served are settled from what the account
		/// holds, the billing hold on the nodes released (the engine record
		/// still holds them, as any live engine's does) — and the engine is
		/// parked, halted ([freeze]), for a decision. The row stays `#Frozen`,
		/// unmanaged, so the pass leaves it alone, since only a row the
		/// canister bills can be resumed. The drain is recorded with its instant for the admin's
		/// list. A deposit and `adoptEngine` bring it back under billing
		/// (dropping the record), `executeDeferredDeletion` ends it. Nothing is
		/// deleted, so a mistaken drain costs the parked days and nothing else.
		func drain(sub : Types.Subscription, cycle : Types.BillingCycle) : Types.Result<Types.Subscription> {
			let at = cycle.next_check_at;
			ignore closeCycleAndBill(billing.releaseAll(cycle, at), at);
			// An addition reserved for the engine goes with its cycle: nothing
			// is left to join it to.
			billing.dropQuote(sub.id);
			switch (liveSubnet(sub)) {
				case (?sid) recordDeletion(sub, sid, #Drained, at);
				case null ();
			};
			#ok(sub);
		};

		/// The open cycle if its next decision is due: its next check, or its
		/// end when that comes first.
		func dueCycle(id : Types.SubscriptionId) : ?Types.BillingCycle {
			switch (billing.openCycle(id)) {
				case null null;
				case (?cycle) {
					let due = if (cycle.next_check_at < cycle.ends_at) cycle.next_check_at else cycle.ends_at;
					if (due > env.now()) null else ?cycle;
				};
			};
		};

		/// Move the clock past the day just charged; once the cycle's last
		/// check has been charged, close it, turn its accrual into payment
		/// intents and carry the subnet into the next cycle at its locked
		/// prices. The close is stamped with that last check's instant, not the
		/// cycle's end: the end is a day ahead, and the ledger refuses a
		/// transfer created in the future.
		func closeDay(sub : Types.Subscription, charged : Types.BillingCycle) : Types.Result<Types.Subscription> {
			let advanced = billing.advanceOneDay(charged);
			if (advanced.next_check_at < advanced.ends_at) return #ok(sub);
			switch (closeAndRoll(advanced, charged.next_check_at)) {
				case (#err e) #err(e);
				case (#ok()) #ok(sub);
			};
		};

		/// Close a cycle, stamped `at` (never in the future: the ledger refuses
		/// a transfer created there), turn its accrual into payment intents
		/// and carry the subnet into the next cycle at its locked prices.
		func closeAndRoll(cycle : Types.BillingCycle, at : Types.Timestamp) : Types.Result<()> {
			let closed = closeCycleAndBill(cycle, at);
			switch (billing.rollover(closed)) {
				case (?_) #ok(());
				// A live engine always has MIN_NODES in its subnet, and a
				// teardown closes its cycle itself.
				case null #err(#Internal("a cycle with no node in the subnet reached its end"));
			};
		};

		/// A teardown, start to finish: settle the clock, decide the engine
		/// goes, drive the delete. Every explicit exit of a managed row comes
		/// here — the owner's delete (`deleteEngine`, which the backend calls
		/// for them) and the admin's force — with the cause naming which. A
		/// row already terminal that still holds an open cycle is settled
		/// rather than refused: already terminal is the goal state, not a
		/// conflict.
		public func teardown(sub : Types.Subscription, cause : Types.DeletionCause) : async* Types.Result<Types.Subscription> {
			if (not billsDaily(sub.state)) return await* decideAndDrive(sub, cause);
			// A billing row settles its clock first, so the lump sums are
			// computed against every check already charged: a pass running
			// late is caught up here, not skipped — and a clock too far
			// behind for one call is refused until a retry has caught it
			// up ([settled]). A check the account cannot cover ends the
			// engine on its own terms.
			switch (await* settled(sub)) {
				case (#err e) #err(e);
				case (#ok current) await* decideAndDrive(current, cause);
			};
		};

		/// A billing row with its clock current: drive the due checks, and
		/// refuse to go on while any remain. `drive` is bounded, so after a
		/// long outage one call may not catch all the way up, and an exit
		/// priced on a stale clock would skip served days — the caller
		/// retries, and every call moves the clock [MAX_STEPS] checks on. A
		/// row the catch-up ended (an unfunded check) comes back as it is.
		func settled(sub : Types.Subscription) : async* Types.Result<Types.Subscription> {
			let current = switch (await* drive(sub)) {
				case (#err e) return #err(e);
				case (#ok s) s;
			};
			if (billsDaily(current.state) and Option.isSome(dueCycle(current.id))) {
				return #err(#BadRequest("billing is still catching up on overdue day-checks; retry"));
			};
			#ok(current);
		};

		func decideAndDrive(sub : Types.Subscription, cause : Types.DeletionCause) : async* Types.Result<Types.Subscription> {
			switch (requestDeletion(sub, cause)) {
				case (#err e) #err(e);
				case (#ok next) await* drive(next);
			};
		};

		/// Decide that the engine goes: the sync half of a teardown.
		/// Idempotent — a row already on its way out, or gone, is returned
		/// as is, except that an admin's force is recorded over any cause. A
		/// quote nothing was built for ends here and now.
		func requestDeletion(sub : Types.Subscription, cause : Types.DeletionCause) : Types.Result<Types.Subscription> {
			switch (sub.state, cause) {
				case (#Terminated _, _) #ok(sub);
				// A row already on its way out keeps its cause — except that an
				// admin's force is recorded over it, so the row then terminates
				// `#Deleted` with `#AdminOverride` whatever started its exit.
				case (#Deleting { cause = #Forced }, _) #ok(sub);
				case (#Deleting _, #Forced) takeOver(sub, #Forced, #AdminOverride);
				case (#Deleting _, _) #ok(sub);
				case (#Pending, _) endPending(sub, cause);
				case (#ReadyToCreate or #Active or #Frozen or #Canceling, _) {
					subscriptions.move(sub, #Deleting({ cause }), logReason(cause), env.self(), env.now());
				};
			};
		};

		/// A reservation nothing was built for ends here and now.
		func endPending(sub : Types.Subscription, cause : Types.DeletionCause) : Types.Result<Types.Subscription> {
			let at = env.now();
			billing.dropQuote(sub.id);
			ignore engines.softDelete(sub.engine_id);
			subscriptions.move(sub, #Terminated({ reason = terminalReason(cause); at }), logReason(cause), env.self(), at);
		};

		/// Record an admin's force over a row already on its way out: on the
		/// row, and on the record the build fence left for it — which keeps
		/// its instant — so the list and the go-ahead's answer show the force
		/// as the row does should the `delete_engine` that follows be refused.
		func takeOver(sub : Types.Subscription, cause : Types.DeletionCause, reason : Types.TransitionReason) : Types.Result<Types.Subscription> {
			switch (subscriptions.move(sub, #Deleting({ cause }), reason, env.self(), env.now())) {
				case (#err e) #err(e);
				case (#ok next) {
					switch (deferrals.get(sub.id)) {
						case (?first) ignore deferrals.record({ first with cause });
						case null ();
					};
					#ok(next);
				};
			};
		};

		/// The subnet of an engine record still live — the one a drain is
		/// recorded against. None before the build has landed, and none once
		/// the engine is soft-deleted: its subnet went with it.
		func liveSubnet(sub : Types.Subscription) : ?Principal {
			switch (engines.get(sub.engine_id)) {
				case (?{ deleted_at = null; subnet_id = ?sid }) ?sid;
				case _ null;
			};
		};

		/// `#Deleting`: the one `delete_engine` call, whatever the flag says,
		/// then the settlement. A refusal leaves the row where it is, with
		/// nothing charged, for the next pass to retry. On success the engine
		/// is soft-deleted, every guarantee left is paid at once, the cycle
		/// closes and the row terminates.
		///
		/// Every cause deletes whatever `deferred_delete` says: a `#Drained`
		/// reaches the step only with the switch off ([drain] takes the other
		/// path), and every other cause is someone asking — the owner's
		/// delete (or a platform admin's for them), or an admin's force.
		///
		/// The subnet is the one the row's record names — the record is
		/// authoritative, made for the build fence's orphan precisely because
		/// no live engine record names it — else the live engine's. A record
		/// stands only while its subnet does, so it is dropped the moment
		/// `delete_engine` succeeds: a settlement that then fails leaves the
		/// row for the next pass, which finds nothing left to delete and only
		/// settles.
		///
		/// Also the settlement for a row already terminated while its cycle
		/// still held its nodes: with nothing to move, it only settles.
		func deleteSubnetNow(sub : Types.Subscription, cause : Types.DeletionCause) : async* Types.Result<Types.Subscription> {
			let subnet : ?Principal = switch (deferrals.get(sub.id)) {
				case (?deferred) ?deferred.subnet_id;
				case null liveSubnet(sub);
			};
			switch (subnet) {
				case (?sid) {
					switch (await* Controller.deleteSubnet(env.controller(), sid)) {
						case (#err e) return #err(e);
						case (#ok()) deferrals.drop(sub.id);
					};
				};
				case null ();
			};
			settleAfterDeletion(sub, cause, env.now());
		};

		/// Halt an engine a drain parked running, before drains halted it
		/// ([freeze]): `by` is the admin who decided. Answers the row as it
		/// stands after; a `#Frozen` row is answered as it is. `#NotFound`
		/// when nothing is parked for the subscription; refused for a build
		/// fence's orphan, which has no engine left to halt. A refused halt
		/// leaves everything as it was, for another call.
		public func freezeParked(id : Types.SubscriptionId, by : Principal) : async* Types.Result<Types.Subscription> {
			let ?deferred = deferrals.get(id) else return #err(#NotFound);
			let ?sub = subscriptions.get(id) else return #err(#NotFound);
			switch (deferred.cause, sub.state) {
				case (#Drained, #Active) await* freeze(sub, by);
				case (#Drained, #Frozen) #ok(sub);
				case _ #err(#InvalidTransition("only an engine a drain parked is frozen"));
			};
		};

		/// Name the subnet a parked engine still runs on — a drain's, or the
		/// build fence's orphan the pass retries — for the admin's list;
		/// `deferred_at` is the instant of the drain, or of the refused
		/// `delete_engine`, kept from the first record on a repeat.
		func recordDeletion(sub : Types.Subscription, subnetId : Principal, cause : Types.DeletionCause, at : Types.Timestamp) {
			ignore deferrals.record({
				subscription_id = sub.id;
				engine_id = sub.engine_id;
				subnet_id = subnetId;
				cause;
				deferred_at = at;
			});
		};

		/// End a parked engine — one a drain parked, or a build fence's
		/// orphan the controller refused — this one row whatever the flag
		/// says: the admin's decision after reviewing it. The subnet the
		/// record names is deleted, the record dropped, and the row settles:
		/// a drained row, alive and unmanaged, terminates with its engine
		/// soft-deleted and nothing more to pay (its cycle closed at the
		/// drain); a row on its way out, or already terminal, has its lump
		/// sums paid, its cycle closed and its engine soft-deleted. A refused
		/// `delete_engine` leaves everything as it was. Answers with the
		/// record carried out; `#NotFound` when nothing is recorded for the
		/// subscription.
		public func executeDeferredDeletion(id : Types.SubscriptionId) : async* Types.Result<Types.DeferredDeletion> {
			let ?deferred = deferrals.get(id) else return #err(#NotFound);
			let ?sub = subscriptions.get(id) else return #err(#NotFound);
			// The row's cause where it has one — a force may have changed it
			// since the record was made — else the record's: `#Drained` for a
			// parked engine, which terminates `#Cancelled`.
			let cause = switch (sub.state) {
				case (#Deleting { cause }) cause;
				case _ deferred.cause;
			};
			switch (await* deleteSubnetNow(sub, cause)) {
				case (#err e) #err(e);
				case (#ok _) #ok(deferred);
			};
		};

		/// End the row once its subnet is gone, or there was none to delete:
		/// the engine record is soft-deleted, the open cycle closed into
		/// intents, the quote dropped — the engine's own, or an addition's,
		/// whose nodes go free with the engine's — and the row terminated. The
		/// record is the machine's while the row is managed or parked — no
		/// backfill or hard delete touches it — so it is the engine the subnet
		/// belonged to.
		func settleAfterDeletion(sub : Types.Subscription, cause : Types.DeletionCause, at : Types.Timestamp) : Types.Result<Types.Subscription> {
			ignore engines.softDelete(sub.engine_id);
			switch (billing.openCycle(sub.id)) {
				case (?cycle) ignore closeCycleAndBill(billing.releaseAll(cycle, at), at);
				case null ();
			};
			billing.dropQuote(sub.id);
			switch (sub.state) {
				case (#Terminated _) #ok(sub);
				case _ subscriptions.move(sub, #Terminated({ reason = terminalReason(cause); at }), logReason(cause), env.self(), at);
			};
		};

		func logReason(cause : Types.DeletionCause) : Types.TransitionReason {
			switch (cause) {
				case (#Drained) #RenewalFailed;
				case (#Canceled or #Deleted) #UserCanceled;
				case (#Forced) #AdminOverride;
			};
		};

		func terminalReason(cause : Types.DeletionCause) : Types.TerminationReason {
			switch (cause) {
				case (#Forced or #Deleted) #Deleted;
				case (#Drained or #Canceled) #Cancelled;
			};
		};

		/// Close a cycle and record what it owes ([Payments.obligationsOf]): a
		/// payout to the provider of every node line whose net survives the
		/// ledger fee it carries, and one burn for the protocol share plus
		/// every dense node's whole gross, net of the one fee its withdraw
		/// costs. Each intent carries the fee it was opened under, and sends
		/// that one however many times it is retried.
		func closeCycleAndBill(cycle : Types.BillingCycle, at : Types.Timestamp) : Types.BillingCycle {
			let fee = env.ledgerFee();
			let closed = billing.closeCycle(cycle, at);
			for (owed in Payments.obligationsOf(closed, fee).vals()) {
				ignore payments.open(closed.subscription_id, owed.kind, owed.amount, fee, at);
			};
			closed;
		};

		// --- membership ---

		/// Add and remove nodes in one change: the clock is settled; a node new
		/// to the cycle has to be reserved for the engine ([reserveAdditions]);
		/// the additions are quoted ([quoteAdditions]: a reserved node at its
		/// reserved price, a node back on its own line at that line's locked
		/// price), and the free balance must cover
		/// what they take on ([Billing.Service.joinCost]: a fresh guarantee for
		/// a new node, the rejoin day for a node back on its own line); the
		/// shell is told; then the cycle records the exits (a node inside its
		/// guarantee stays reserved and billed daily) and the joins (first day
		/// prepaid, a rejoin only when that day is unpaid), and a join that took
		/// from the engine's reservation consumes it.
		///
		/// The clock comes first because a join is priced against the checks
		/// still to come and a removal reserves what its guarantee owes from
		/// the checks already charged, so neither may run on a clock a late
		/// pass left behind: a clock too far behind for one call is refused
		/// until a retry has caught it up ([settled]). The catch-up can end the
		/// engine — an unfunded check — and then there is nothing to change.
		public func changeMembership(
			sub : Types.Subscription,
			args : Types.ManagedMembershipArgs
		) : async* Types.Result<Types.BillingCycle> {
			switch (await* settled(sub)) {
				case (#err e) return #err(e);
				case (#ok current) {
					switch (current.state) {
						case (#Active) ();
						case _ return #err(#InvalidTransition("membership changes need an active subscription"));
					};
				};
			};
			let ?open = billing.openCycle(sub.id) else return #err(#BadRequest("engine is not canister-managed"));
			// Every node new to the cycle joins from the engine's reservation
			// ([reserveAdditions]): held for the engine, and priced, when the
			// change was asked for. A node back on a line it left needs none:
			// its line holds it.
			switch (unreservedAddition(sub.id, open, args.node_ids_add)) {
				case (?n) return #err(#BadRequest("node " # Principal.toText(n) # " is not reserved for this engine; reserve it first"));
				case null ();
			};
			let quoted = switch (await* quoteAdditions(sub, open, args.node_ids_add)) {
				case (#err e) return #err(e);
				case (#ok q) q;
			};
			let balance = switch (await* balanceOf(sub.id)) {
				case (#err e) return #err(e);
				case (#ok b) b;
			};
			let ?cycle = billing.openCycle(sub.id) else return #err(#BadRequest("engine is not canister-managed"));
			let required = billing.joinCost(cycle, quoted);
			if (required > 0 and freeBalance(sub.id, cycle, balance) < required) {
				return #err(#BadRequest("insufficient free balance for what the additions take on (a new node's guarantee, a rejoin's unpaid day): required " # Nat.toText(required)));
			};
			let ?engine = engines.get(sub.engine_id) else return #err(#NotFound);
			let ?subnetId = engine.subnet_id else return #err(#BadRequest("engine has no subnet"));
			let payload : Controller.ChangeSubnetMembershipPayload = {
				subnet_id = subnetId;
				node_ids_add = args.node_ids_add;
				node_ids_remove = args.node_ids_remove;
			};
			switch (await* Controller.changeMembership(env.controller(), payload)) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};
			ignore engines.updateNodeIds(engine.id, args.node_ids_add, args.node_ids_remove);
			let at = env.now();
			let changed = billing.addNodes(billing.removeNodes(cycle, args.node_ids_remove, at), quoted, at);
			// The reservation was made for this join: taken from, it is spent
			// whole, whatever it held beyond what joined — read as stored, so
			// one that lapsed while the change awaited, after it gave the join
			// its price, is spent too.
			switch (billing.quote(sub.id)) {
				case (?reserved) if (reservesAnyOf(reserved, args.node_ids_add)) billing.dropQuote(sub.id);
				case null ();
			};
			#ok(changed);
		};

		/// What a membership change ([changeMembership]) and a deposit would
		/// leave, as far as a query can read it: the additions quoted as the
		/// change quotes them, except that a node new to the cycle and not
		/// reserved is priced off `registryNode`, the canister's registry copy
		/// ([quoteRegistryNodes]), rather than off the registry; the
		/// change applied to a copy of the open cycle
		/// ([Billing.Service.withMembership]); the deposit added to the
		/// account's last reading ([Readings]); and the funding position read
		/// off both with [positionOf], as [snapshotPosition] reads it.
		/// `required` is what the free balance must cover for the change to be
		/// accepted.
		///
		/// A pure read, on the clock as it stands. A check already due is left
		/// to the tick pass, so until it runs the answer can be a day
		/// behind the change it names — a rejoin's day read as paid when it is
		/// not, a joiner charged by a check that fell before it joined — as the
		/// position [snapshotPosition] answers can; the change itself settles
		/// the clock before it quotes anything ([changeMembership]).
		/// `#BadRequest` while nothing has read the account ([lastReading]). A
		/// quote waiting on its funding has no clock and no cycle: a deposit
		/// alone is read against the quote, as [position] reads it.
		public func previewFunding(
			sub : Types.Subscription,
			args : Types.FundingPreviewArgs,
			registryNode : Principal -> Types.Result<Types.RegistryNode>
		) : Types.Result<Types.FundingPreview> {
			let changesNodes = args.node_ids_add.size() > 0 or args.node_ids_remove.size() > 0;
			if (changesNodes) {
				switch (sub.state) {
					case (#Active) ();
					case _ return #err(#InvalidTransition("membership changes need an active subscription"));
				};
			};
			let tally = tallyOf(sub.id);
			let ?open = billing.openCycle(sub.id) else {
				if (changesNodes or Option.isNull(billing.quote(sub.id))) {
					return #err(#BadRequest("engine is not canister-managed"));
				};
				let reading = switch (lastReading(sub.id)) {
					case (#err e) return #err(e);
					case (#ok r) r;
				};
				return #ok({
					current = positionOf(sub, null, reading.balance, reading.read_at, tally);
					after = positionOf(sub, null, reading.balance + args.deposit, reading.read_at, tally);
					required = 0;
				});
			};
			let quoted = switch (quoteRegistryNodes(sub, open, args.node_ids_add, registryNode)) {
				case (#err e) return #err(e);
				case (#ok q) q;
			};
			let reading = switch (lastReading(sub.id)) {
				case (#err e) return #err(e);
				case (#ok r) r;
			};
			let after = billing.withMembership(open, args.node_ids_remove, quoted, env.now());
			#ok({
				current = positionOf(sub, ?open, reading.balance, reading.read_at, tally);
				after = positionOf(sub, ?after, reading.balance + args.deposit, reading.read_at, tally);
				required = billing.joinCost(open, quoted);
			});
		};

		/// The account's last reading ([Readings]), or the refusal a query
		/// gives while nothing has read it: just after an upgrade, until the
		/// first readings pass lands.
		func lastReading(id : Types.SubscriptionId) : Types.Result<Readings.Reading> {
			switch (readings.get(id)) {
				case (?reading) #ok(reading);
				case null #err(#BadRequest("no balance has been read for this subscription yet; the readings pass reads it"));
			};
		};

		/// A change's additions as far as they are quoted before any is
		/// priced, read off the open cycle and the engine's reservation: a node
		/// back on a line it left keeps that line's locked quote and is not
		/// priced again ([Billing.Service.splitAdditions]), and one the
		/// lump-sum rule paid ahead may not rejoin yet ([Billing.isPaidAhead]);
		/// a node reserved for the engine ([reservation]) keeps its reserved
		/// quote — the price the owner was shown, read while it stands. Every
		/// other node is left to price ([quoteAdditions], [quoteRegistryNodes]).
		func planAdditions(id : Types.SubscriptionId, cycle : Types.BillingCycle, nodeIds : [Principal]) : Types.Result<AdditionPlan> {
			let split = billing.splitAdditions(cycle, nodeIds);
			let rejoining = List.empty<Types.QuotedNode>();
			for (line in split.rejoining.vals()) {
				if (Billing.isPaidAhead(cycle, line)) {
					return #err(#BadRequest("node " # Principal.toText(line.node.node_id) # " left this cycle with its guarantee paid at once, before reserved lines existed; it can rejoin once that guarantee has run out"));
				};
				List.add(rejoining, line.node);
			};
			let reserved : [Types.QuotedNode] = switch (reservation(id)) {
				case (?q) q.nodes;
				case null [];
			};
			let unpriced = List.empty<Principal>();
			for (n in split.fresh.vals()) {
				if (Option.isNull(quotedFor(reserved, n))) List.add(unpriced, n);
			};
			#ok({ rejoining = List.toArray(rejoining); fresh = split.fresh; reserved; unpriced });
		};

		/// An [AdditionPlan]'s quotes once its unpriced nodes are `priced`: the
		/// rejoining lines first, then every node new to the cycle in the order
		/// it was asked, at its reserved quote or at its price.
		func finishQuotes(plan : AdditionPlan, priced : [Types.QuotedNode]) : Types.Result<[Types.QuotedNode]> {
			let out = List.fromArray<Types.QuotedNode>(plan.rejoining);
			for (n in plan.fresh.vals()) {
				switch (quotedFor(plan.reserved, n), quotedFor(priced, n)) {
					case (?q, _) List.add(out, q);
					case (null, ?q) List.add(out, q);
					case (null, null) return #err(#Internal("node " # Principal.toText(n) # " was neither reserved nor priced"));
				};
			};
			#ok(List.toArray(out));
		};

		/// Quotes for a change's additions ([planAdditions]), every node new to
		/// the cycle and not reserved priced from the registry and the
		/// marketplace for the engine's owner ([priceNodes]), in the order it
		/// was asked.
		func quoteAdditions(sub : Types.Subscription, cycle : Types.BillingCycle, nodeIds : [Principal]) : async* Types.Result<[Types.QuotedNode]> {
			let plan = switch (planAdditions(sub.id, cycle, nodeIds)) {
				case (#err e) return #err(e);
				case (#ok p) p;
			};
			let customer = switch (customerOf(sub)) {
				case (#err e) return #err(e);
				case (#ok c) c;
			};
			let priced = switch (await* priceNodes(List.toArray(plan.unpriced), customer)) {
				case (#err e) return #err(e);
				case (#ok p) p;
			};
			finishQuotes(plan, priced);
		};

		/// [quoteAdditions] off `registryNode`'s records of each node it prices
		/// ([priceRegistryNode]) rather than off the registry: what a query can
		/// quote. Only the nodes left to price are looked up.
		func quoteRegistryNodes(
			sub : Types.Subscription,
			cycle : Types.BillingCycle,
			nodeIds : [Principal],
			registryNode : Principal -> Types.Result<Types.RegistryNode>
		) : Types.Result<[Types.QuotedNode]> {
			let plan = switch (planAdditions(sub.id, cycle, nodeIds)) {
				case (#err e) return #err(e);
				case (#ok p) p;
			};
			let customer = switch (customerOf(sub)) {
				case (#err e) return #err(e);
				case (#ok c) c;
			};
			let priced = List.empty<Types.QuotedNode>();
			for (nodeId in nodeIds.vals()) {
				if (listContains(plan.unpriced, nodeId)) {
					let node = switch (registryNode(nodeId)) {
						case (#err e) return #err(e);
						case (#ok n) n;
					};
					switch (priceRegistryNode(node, customer)) {
						case (#err e) return #err(e);
						case (#ok q) List.add(priced, q);
					};
				};
			};
			finishQuotes(plan, List.toArray(priced));
		};

		func quotedFor(quoted : [Types.QuotedNode], nodeId : Principal) : ?Types.QuotedNode {
			for (q in quoted.vals()) { if (Principal.equal(q.node_id, nodeId)) return ?q };
			null;
		};

		/// The first of `nodeIds` new to the cycle that the engine's
		/// reservation does not hold, if any: one a change may not join.
		func unreservedAddition(id : Types.SubscriptionId, cycle : Types.BillingCycle, nodeIds : [Principal]) : ?Principal {
			let reserved : [Types.QuotedNode] = switch (reservation(id)) {
				case (?q) q.nodes;
				case null [];
			};
			for (n in billing.splitAdditions(cycle, nodeIds).fresh.vals()) {
				if (Option.isNull(quotedFor(reserved, n))) return ?n;
			};
			null;
		};

		func reservesAnyOf(quote : Types.Quote, nodeIds : [Principal]) : Bool {
			for (n in nodeIds.vals()) { if (Option.isSome(quotedFor(quote.nodes, n))) return true };
			false;
		};

		// --- reservations ---

		/// The engine's reservation while it stands: an engine's quote waiting
		/// on its funding, or an addition's waiting on its join. A lapsed quote
		/// is none, whether or not a step has swept it yet.
		func reservation(id : Types.SubscriptionId) : ?Types.Quote {
			switch (billing.quote(id)) {
				case (?q) if (Billing.isLive(q, env.now())) ?q else null;
				case null null;
			};
		};

		func dropLapsedReservation(id : Types.SubscriptionId) {
			switch (billing.quote(id)) {
				case (?q) if (not Billing.isLive(q, env.now())) billing.dropQuote(id);
				case null ();
			};
		};

		/// Reserve the nodes of an addition to a running engine, as
		/// `quoteEngine` reserves an engine's: quoted as the change will quote
		/// them ([quoteAdditions] — a node back on a line it left this cycle at
		/// that line's locked price, every other node from the registry and the
		/// marketplace), held from every other engine, and standing for
		/// [Billing.RESERVATION_VALIDITY_NS]. `required` is what the change will
		/// have to find free ([Billing.Service.joinCost]), as of the cycle now;
		/// the change recomputes it on a settled clock. Re-requesting the same
		/// node set returns the standing reservation unchanged, so a retry keeps
		/// its price; a different set while one stands is refused until it is
		/// cancelled or consumed — one intended change at a time, and never a
		/// hold pulled from under a change that is paying for it. The caller
		/// validated the addition as a change is validated, holds the nodes and
		/// the row's claim across the awaits, and the row is read again after
		/// them: one that moved meanwhile is refused rather than reserved
		/// against.
		public func reserveAdditions(sub : Types.Subscription, nodeIds : [Principal]) : async* Types.Result<Types.Quote> {
			switch (standingFor(sub.id, nodeIds)) {
				case (#err e) return #err(e);
				case (#ok(?standing)) return #ok(standing);
				case (#ok null) ();
			};
			let ?cycle = billing.openCycle(sub.id) else return #err(#BadRequest("engine is not canister-managed"));
			let quoted = switch (await* quoteAdditions(sub, cycle, nodeIds)) {
				case (#err e) return #err(e);
				case (#ok q) q;
			};
			// Re-checked: the registry reads above are commit points.
			switch (standingFor(sub.id, nodeIds)) {
				case (#err e) return #err(e);
				case (#ok(?standing)) return #ok(standing);
				case (#ok null) ();
			};
			switch (subscriptions.get(sub.id)) {
				case (?{ state = #Active }) ();
				case _ return #err(#InvalidTransition("membership changes need an active subscription"));
			};
			let ?current = billing.openCycle(sub.id) else return #err(#BadRequest("engine is not canister-managed"));
			let at = env.now();
			let quote : Types.Quote = {
				subscription_id = sub.id;
				engine_id = sub.engine_id;
				nodes = quoted;
				account = billingAccountOf(sub.id);
				required = billing.joinCost(current, quoted);
				expires_at = at + Billing.RESERVATION_VALIDITY_NS;
				created_at = at;
				replica_version = "";
				extra_subnet_admins = [];
			};
			billing.putQuote(quote);
			#ok(quote);
		};

		/// The reservation standing for `id`, if it is the one asked for: the
		/// same node set, in any order. Another set is refused while it stands.
		func standingFor(id : Types.SubscriptionId, nodeIds : [Principal]) : Types.Result<?Types.Quote> {
			switch (reservation(id)) {
				case null #ok(null);
				case (?standing) {
					if (sameNodeSet(standing.nodes, nodeIds)) #ok(?standing) else #err(#BadRequest("another reservation stands for this engine; cancel it first"));
				};
			};
		};

		/// Whether `nodeIds`, which holds no duplicate, names exactly the nodes
		/// on `quoted`.
		public func sameNodeSet(quoted : [Types.QuotedNode], nodeIds : [Principal]) : Bool {
			if (quoted.size() != nodeIds.size()) return false;
			for (n in nodeIds.vals()) { if (Option.isNull(quotedFor(quoted, n))) return false };
			true;
		};

		/// End the engine's reservation — standing, or lapsed and not yet swept
		/// — and answer with it. A pending engine's ends the engine as a lapse
		/// does ([requestDeletion]: quote dropped, the never-built record
		/// soft-deleted, the row terminated `#Cancelled`, `#UserCanceled` on
		/// the log), so its nodes are free at once; a running engine's addition
		/// is simply released. A funded engine waiting on its build is not a
		/// reservation to cancel any more: its build is owed, and ending it is
		/// a teardown. `#NotFound` when nothing is reserved.
		public func cancelQuote(sub : Types.Subscription) : Types.Result<Types.Quote> {
			let ?quote = billing.quote(sub.id) else return #err(#NotFound);
			switch (sub.state) {
				case (#Pending) {
					switch (requestDeletion(sub, #Canceled)) {
						case (#err e) #err(e);
						case (#ok _) #ok(quote);
					};
				};
				case (#ReadyToCreate) #err(#BadRequest("the reservation is funded and its build owed; delete the engine instead"));
				case _ {
					billing.dropQuote(sub.id);
					#ok(quote);
				};
			};
		};

		// --- adoption (the migration's mid state) ---

		/// Bring an engine the backend has billed so far under the machine:
		/// price its nodes at today's marketplace (locked from here on), open
		/// a [Billing.CYCLE_DAYS] cycle with the first day prepaid, as every
		/// cycle runs, and leave the row where it is — an adopted row keeps its
		/// state; the open cycle is what makes it managed. No balance is asked
		/// for: the engine runs as far as its account reaches, like any other,
		/// and the account is read here so its position answers at once. One
		/// short of even the first day drains at the first check, that day
		/// owed to the next deposit. Adopted nodes start past any guarantee:
		/// their floor was the old model's, and nothing is owed on exit beyond
		/// the days served.
		public func adopt(
			sub : Types.Subscription,
			engine : Types.Engine
		) : async* Types.Result<Types.BillingCycle> {
			let quoted = switch (await* priceNodes(engine.node_ids, engine.owner)) {
				case (#err e) return #err(e);
				case (#ok q) q;
			};
			switch (await* balanceOf(sub.id)) {
				case (#err e) return #err(e);
				case (#ok _) ();
			};
			openAdopted(sub, engine, quoted);
		};

		/// [adopt] for a parked engine its owner paid for, off the balance the
		/// caller just read: only once the account's free balance covers
		/// [reviveDays] at the prices `quoted` locks, so the engine neither halts
		/// again at once nor drains within the week. Short of that, refused.
		public func revive(
			sub : Types.Subscription,
			engine : Types.Engine,
			quoted : [Types.QuotedNode],
			balance : Types.CyclesAmount
		) : Types.Result<Types.BillingCycle> {
			let required = reviveRequired(sub, quoted);
			let free = position(sub, balance).free;
			if (free < required) {
				return #err(#BadRequest("the balance covers " # Nat.toText(free) # " cycles of the " # Nat.toText(required) # " a revival needs"));
			};
			openAdopted(sub, engine, quoted);
		};

		/// The days a revival's balance covers: [REVIVE_MIN_DAYS] past the
		/// owner's halt line, which halts an engine with less ahead of it.
		public func reviveDays(sub : Types.Subscription) : Nat {
			REVIVE_MIN_DAYS + Option.get(halts.get(sub.engine_id), 0);
		};

		/// What a revival asks the account to hold: [reviveDays] of the
		/// engine's nodes at the prices `quoted` gives them.
		public func reviveRequired(sub : Types.Subscription, quoted : [Types.QuotedNode]) : Types.CyclesAmount {
			var day = 0;
			for (q in quoted.vals()) { day += q.price.gross_cycles };
			day * reviveDays(sub);
		};

		/// [adopt]'s writes, once the nodes are priced and the account read.
		func openAdopted(
			sub : Types.Subscription,
			engine : Types.Engine,
			quoted : [Types.QuotedNode]
		) : Types.Result<Types.BillingCycle> {
			switch (billing.openCycle(sub.id)) {
				case (?cycle) return #ok(cycle);
				case null ();
			};
			switch (engines.get(engine.id)) {
				case (?{ deleted_at = null }) ();
				case _ return #err(#NotFound);
			};
			// A parked engine is back under billing: its drain is history.
			deferrals.drop(sub.id);
			#ok(billing.adoptCycle(sub.id, quoted, env.now()));
		};

		// --- pricing (registry + marketplace) ---

		/// Price every node from the registry's record of it — so a caller
		/// cannot claim a node belongs to a cheaper provider — for `customer`,
		/// the owner of the engine the nodes join.
		///
		/// The registry sits on another subnet, so each read is a cross-subnet
		/// round trip. Read one after another, a quote for N nodes waited on
		/// 2N of them in a row. The nodes are now priced a batch of
		/// [MAX_REGISTRY_READS_IN_FLIGHT] at a time, each batch's reads in
		/// flight together, so an ordinary engine waits on two rounds of reads
		/// and a large one cannot fill the canister's outbound queue. Each
		/// distinct operator is read once per quote.
		///
		/// The refusal is the one the reads made one after another would give:
		/// the first node, in `nodeIds` order, that cannot be priced, and the
		/// first thing wrong with it.
		public func priceNodes(nodeIds : [Principal], customer : Principal) : async* Types.Result<[Types.QuotedNode]> {
			let out = List.empty<Types.QuotedNode>();
			let operators = Map.empty<Principal, Registry.Result<Registry.Entry<Registry.NodeOperatorRecord>>>();
			var from = 0;
			while (from < nodeIds.size()) {
				let to = Nat.min(from + MAX_REGISTRY_READS_IN_FLIGHT, nodeIds.size());
				switch (await* priceBatch(nodeIds, from, to, operators, out, customer)) {
					case (#err e) return #err(e);
					case (#ok) ();
				};
				from := to;
			};
			#ok(List.toArray(out));
		};

		/// [priceNodes] off `registryNode`'s record of each node (the
		/// canister's registry copy) rather than off the registry: no
		/// cross-subnet read. `null` once it has no priceable record of a
		/// node, for the caller to read the registry, whose refusal is the
		/// one [priceNodes] gives.
		public func priceRecords(
			nodeIds : [Principal],
			customer : Principal,
			registryNode : Principal -> ?Types.RegistryNode
		) : ?Types.Result<[Types.QuotedNode]> {
			let out = List.empty<Types.QuotedNode>();
			for (nodeId in nodeIds.vals()) {
				let ?node = registryNode(nodeId) else return null;
				switch (priceRegistryNode(node, customer)) {
					case (#err e) return ?#err(e);
					case (#ok quoted) List.add(out, quoted);
				};
			};
			?#ok(List.toArray(out));
		};

		/// [priceNodes] for `nodeIds[from..to)`: every node record read at
		/// once, then every operator not yet in `operators` read at once, then
		/// the nodes priced in order into `out`. A node's failure is only
		/// returned in that last, ordered pass, so a later node's failed read
		/// never takes the place of an earlier node's refusal.
		func priceBatch(
			nodeIds : [Principal],
			from : Nat,
			to : Nat,
			operators : Map.Map<Principal, Registry.Result<Registry.Entry<Registry.NodeOperatorRecord>>>,
			out : List.List<Types.QuotedNode>,
			customer : Principal
		) : async* Types.Result<()> {
			let nodeReads = List.empty<async Registry.Result<Registry.Entry<Registry.NodeRecord>>>();
			var i = from;
			while (i < to) {
				List.add(nodeReads, Registry.fetchNodeRecord(nodeIds[i]));
				i += 1;
			};

			let judged = List.empty<Types.Result<(Types.NodeType, Principal)>>();
			let operatorReads = Map.empty<Principal, async Registry.Result<Registry.Entry<Registry.NodeOperatorRecord>>>();
			i := from;
			for (read in List.values(nodeReads)) {
				let verdict = judgeNode(nodeIds[i], await read);
				i += 1;
				switch (verdict) {
					case (#ok((_, operatorId))) {
						if (not Map.containsKey(operators, Principal.compare, operatorId) and not Map.containsKey(operatorReads, Principal.compare, operatorId)) {
							Map.add(operatorReads, Principal.compare, operatorId, Registry.fetchNodeOperatorRecord(operatorId));
						};
					};
					case (#err _) ();
				};
				List.add(judged, verdict);
			};

			i := from;
			for (verdict in List.values(judged)) {
				let nodeId = nodeIds[i];
				i += 1;
				let (nodeType, operatorId) = switch (verdict) {
					case (#err e) return #err(e);
					case (#ok typed) typed;
				};
				let operatorRead = switch (Map.get(operators, Principal.compare, operatorId)) {
					case (?settled) settled;
					case null {
						let ?pending = Map.get(operatorReads, Principal.compare, operatorId) else return #err(#BadRequest("node operator " # Principal.toText(operatorId) # " was never read"));
						let settled = await pending;
						Map.add(operators, Principal.compare, operatorId, settled);
						settled;
					};
				};
				let operator = switch (operatorRead) {
					case (#err e) return #err(#BadRequest("node operator " # Principal.toText(operatorId) # ": " # registryErrorText(e)));
					case (#ok entry) entry.record;
				};
				switch (priceNode(nodeId, nodeType, operatorId, operator, customer)) {
					case (#err e) return #err(e);
					case (#ok quoted) List.add(out, quoted);
				};
			};
			#ok(());
		};

		/// What a node's registry record says it is: its type and its
		/// operator, or why it cannot be priced.
		func judgeNode(
			nodeId : Principal,
			read : Registry.Result<Registry.Entry<Registry.NodeRecord>>
		) : Types.Result<(Types.NodeType, Principal)> {
			let node = switch (read) {
				case (#err e) return #err(#BadRequest("node " # Principal.toText(nodeId) # ": " # registryErrorText(e)));
				case (#ok entry) entry.record;
			};
			let ?nodeType = nodeTypeOf(node.node_reward_type) else return #err(#BadRequest("node " # Principal.toText(nodeId) # " has no priceable node_reward_type"));
			let ?operatorId = node.node_operator_id else return #err(#BadRequest("node " # Principal.toText(nodeId) # " has no node_operator_id"));
			#ok((nodeType, operatorId));
		};

		/// One node's quote from its registry records: its provider and data
		/// centre off the operator ([priceRegistryNode]).
		func priceNode(
			nodeId : Principal,
			nodeType : Types.NodeType,
			operatorId : Principal,
			operator : Registry.NodeOperatorRecord,
			customer : Principal
		) : Types.Result<Types.QuotedNode> {
			let ?provider = operator.node_provider_principal_id else return #err(#BadRequest("node operator " # Principal.toText(operatorId) # " has no provider"));
			let dc = if (operator.dc_id == "") null else ?operator.dc_id;
			priceRegistryNode({ node_id = nodeId; provider; node_type = nodeType; dc }, customer);
		};

		/// A node's quote off the marketplace for `customer`, the owner of the
		/// engine it joins ([Marketplace.Service.quote]), by what the registry
		/// records of it: its type, and its operator's provider and data centre.
		func priceRegistryNode(node : Types.RegistryNode, customer : Principal) : Types.Result<Types.QuotedNode> {
			switch (marketplace.quote(node.node_type, node.dc, node.provider, customer)) {
				case null #err(#BadRequest("no marketplace price for node " # Principal.toText(node.node_id)));
				case (?price) #ok({
					node_id = node.node_id;
					provider = node.provider;
					node_type = node.node_type;
					dc = node.dc;
					price;
				});
			};
		};

		/// Whom an engine's nodes are priced for: its owner.
		func customerOf(sub : Types.Subscription) : Types.Result<Principal> {
			switch (engines.get(sub.engine_id)) {
				case (?engine) #ok(engine.owner);
				case null #err(#NotFound);
			};
		};

		func nodeTypeOf(t : ?Registry.NodeRewardType) : ?Types.NodeType {
			switch (t) {
				case (?#type4) ?#type4;
				case (?#type4_1) ?#type4_1;
				case (?#type4_2) ?#type4_2;
				case (?#type4_3) ?#type4_3;
				case (?#type4_4) ?#type4_4;
				case (?#type4_5) ?#type4_5;
				case _ null;
			};
		};

		func registryErrorText(e : Registry.Error) : Text {
			switch (e) {
				case (#NotFound) "not in the registry";
				case (#Failed msg) msg;
			};
		};

		/// Nodes a reserve or a join is claiming while it awaits — the registry
		/// pricing them, the controller adding them — before it can persist the
		/// quote or the cycle line that holds them. Transient like the write
		/// claims: an in-flight call does not survive an upgrade either.
		let pendingHolds = Map.empty<Principal, ()>();

		/// Refuse a node another engine holds ([heldList]) — and one a call in
		/// flight is claiming ([hold]), with a refusal of its own, since that
		/// call may yet let it go. Duplicates are refused too.
		public func refuseHeldNodes(nodeIds : [Principal], rejoining : ?Types.SubscriptionId) : Types.Result<()> = refuseHeld(nodeIds, heldList(rejoining, null, reservationHolds()));

		func refuseHeld(nodeIds : [Principal], held : List.List<Principal>) : Types.Result<()> {
			let seen = List.empty<Principal>();
			for (n in nodeIds.vals()) {
				if (listContains(seen, n)) {
					return #err(#BadRequest("node " # Principal.toText(n) # " is listed twice"));
				};
				List.add(seen, n);
				if (listContains(held, n)) {
					return #err(#BadRequest("node " # Principal.toText(n) # " is already held by an engine"));
				};
				// Claimed by a call still in flight, which may yet fail and let
				// it go: a refusal to retry, not a verdict on the node.
				if (Map.containsKey(pendingHolds, Principal.compare, n)) {
					return #err(#BadRequest("node " # Principal.toText(n) # " is being claimed by a call in flight; retry"));
				};
			};
			#ok(());
		};

		/// Every node [refuseHeldNodes] would refuse as held, each once, in
		/// principal order: what the backend leaves out of the nodes it offers.
		/// A node a call in flight is claiming is listed too: offered, it would
		/// be refused until that call ends.
		public func heldNodeIds(rejoining : ?Types.SubscriptionId) : [Principal] {
			let unique = Map.empty<Principal, ()>();
			for (n in List.values(heldList(rejoining, null, reservationHolds()))) Map.add(unique, Principal.compare, n, ());
			for (n in Map.keys(pendingHolds)) Map.add(unique, Principal.compare, n, ());
			let out = List.empty<Principal>();
			for (n in Map.keys(unique)) List.add(out, n);
			List.toArray(out);
		};

		/// The nodes another engine holds: listed on a live engine record that
		/// holds them ([recordHolds]), on an engine's quote `engineHolds` says
		/// holds them, on an addition's quote that stands, in a managed subnet,
		/// or reserved for the engine that removed it. What `rejoining`'s own
		/// engine holds for itself is not held against it: a node reserved on a
		/// line it removed, which it may bring back, and a node on its own
		/// quote, which its join is about to take. Nor is the record of
		/// `reserving`, an engine whose own pending reservation is asked about.
		/// A lapsed quote holds nothing. A node may be listed more than once.
		func heldList(
			rejoining : ?Types.SubscriptionId,
			reserving : ?Types.EngineId,
			engineHolds : Types.Quote -> Bool
		) : List.List<Principal> {
			let held = List.empty<Principal>();
			for (engine in engines.all().vals()) {
				if (reserving != ?engine.id and Option.isNull(engine.deleted_at) and recordHolds(engine, engineHolds)) {
					for (n in engine.node_ids.vals()) { List.add(held, n) };
				};
			};
			for (n in billing.heldNodeIdsExcept(rejoining, env.now(), engineHolds).vals()) {
				List.add(held, n);
			};
			held;
		};

		/// Whether a live engine record holds its nodes by itself. Any engine
		/// with a subnet does, and so does one whose build is owed
		/// (`#ReadyToCreate`: funds proven, `create_engine` retried until it
		/// lands, however long that takes). A record a reservation made —
		/// `#Pending`, never built — holds them only through its quote, while
		/// that stands and `engineHolds` says it holds them: lapsed, it holds
		/// nothing, whether or not the pass has swept it yet.
		func recordHolds(engine : Types.Engine, engineHolds : Types.Quote -> Bool) : Bool {
			if (Option.isSome(engine.subnet_id)) return true;
			switch (subscriptions.forEngine(engine.id)) {
				case (?{ state = #Pending; id }) {
					switch (reservation(id)) {
						case (?q) engineHolds(q);
						case null false;
					};
				};
				case _ true;
			};
		};

		/// Whether an engine's quote holds its nodes: a `#Pending` row's as
		/// [Billing.engineQuoteHolds] rules, off its account's last reading,
		/// as long as it can be built — one some of whose nodes another engine
		/// took ([unbuildable]) holds none of the others, which would
		/// otherwise stay off the market for as long as it waits on its owner;
		/// any other row's — a `#ReadyToCreate` row's, its funds
		/// proven and its build owed — always. `blocked`: the nodes that keep
		/// any `#Pending` reservation from being built ([reservationHolds]).
		func engineReservationHolds(q : Types.Quote, blocked : () -> Map.Map<Principal, ()>) : Bool {
			switch (subscriptions.get(q.subscription_id)) {
				case (?{ state = #Pending }) ();
				case _ return true;
			};
			if (not covered(q)) return false;
			let taken = blocked();
			for (n in q.nodes.vals()) if (Map.containsKey(taken, Principal.compare, n.node_id)) return false;
			true;
		};

		/// Whether `q`'s account covered it at its last reading
		/// ([Billing.engineQuoteHolds]): its buyer paid. `false` while nothing
		/// has read the account.
		public func covered(q : Types.Quote) : Bool {
			// Cycles owed back to a beaten purchase are not this buyer's: they
			// hold nothing.
			let owed = switch (env.owedReturn(q.subscription_id)) {
				case (?o) o.amount + o.returns * env.ledgerFee();
				case null 0;
			};
			let balance = switch (readings.get(q.subscription_id)) {
				case (?r) ?(if (r.balance > owed) Nat.sub(r.balance, owed) else 0);
				case null null;
			};
			Billing.engineQuoteHolds(q, balance);
		};

		/// [engineReservationHolds] for one lookup of the held nodes. What
		/// keeps a `#Pending` reservation from being built is the same for
		/// every one of them — nothing of its own counts, its record and quote
		/// holding nothing against a build ([blocksBuild]) — so it is gathered
		/// once, when the first covered quote is asked about, not once a quote.
		func reservationHolds() : Types.Quote -> Bool {
			var gathered : ?Map.Map<Principal, ()> = null;
			let blocked = func() : Map.Map<Principal, ()> {
				switch (gathered) {
					case (?b) b;
					case null {
						let b = Map.empty<Principal, ()>();
						for (n in List.values(heldList(null, null, blocksBuild))) Map.add(b, Principal.compare, n, ());
						gathered := ?b;
						b;
					};
				};
			};
			func(q : Types.Quote) : Bool = engineReservationHolds(q, blocked);
		};

		/// The nodes of `nodeIds` that keep `sub`'s reservation from being
		/// built for good, until it moves: another engine's record or subnet,
		/// an addition's quote, a line reserved for its engine. Not a call in
		/// flight claiming them, which lets them go within the call. What a
		/// covered reservation holds nothing for ([engineReservationHolds]),
		/// and may be cancelled for (`cancelQuote`).
		public func unbuildable(sub : Types.Subscription, nodeIds : [Principal]) : [Principal] = takenBy(sub, nodeIds, blocksBuild, false);

		/// Whether an engine's quote stands in the way of another reservation's
		/// build: a `#Pending` row's never, since it is not built; any other
		/// row's always. Two reservations on one node can both be paid for,
		/// since an unpaid one holds nothing, and the first whose tick sees
		/// its money, or whose `buyEngine` lands first, is built.
		func blocksBuild(q : Types.Quote) : Bool {
			switch (subscriptions.get(q.subscription_id)) {
				case (?{ state = #Pending }) false;
				case _ true;
			};
		};

		/// The nodes of `nodeIds` held by anyone but `sub`'s own reservation —
		/// its quote and its record — that `sub` could not be built on: another
		/// engine's record or subnet, an addition's quote, a line reserved for
		/// its engine, or a call in flight claiming them. What an activation
		/// waits on ([awaitFunding]).
		public func takenFrom(sub : Types.Subscription, nodeIds : [Principal]) : [Principal] = takenBy(sub, nodeIds, blocksBuild, true);

		/// The nodes of `nodeIds` someone holds against `sub`'s purchase: an
		/// engine, a reservation that holds them ([engineReservationHolds]) —
		/// one whose account covers it included, paid first — an addition's
		/// quote or a line reserved for its engine. Not a call in flight
		/// claiming them ([claimedInFlight]), which may yet let them go: what
		/// `buyEngine` checks before it takes the cycles, and again, its own
		/// claim on them then held, once they landed.
		public func takenToBuy(sub : Types.Subscription, nodeIds : [Principal]) : [Principal] = takenBy(sub, nodeIds, reservationHolds(), false);

		/// Whether a call in flight is claiming any of `nodeIds` ([hold]): a
		/// purchase collecting its cycles, a reserve or a join persisting its
		/// claim. Asked again shortly, it may have let them go.
		public func claimedInFlight(nodeIds : [Principal]) : Bool {
			for (n in nodeIds.vals()) if (Map.containsKey(pendingHolds, Principal.compare, n)) return true;
			false;
		};

		func takenBy(sub : Types.Subscription, nodeIds : [Principal], engineHolds : Types.Quote -> Bool, inFlight : Bool) : [Principal] {
			let held = heldList(?sub.id, ?sub.engine_id, engineHolds);
			let out = List.empty<Principal>();
			for (n in nodeIds.vals()) {
				if (listContains(held, n) or (inFlight and Map.containsKey(pendingHolds, Principal.compare, n))) List.add(out, n);
			};
			List.toArray(out);
		};

		/// Hold `nodeIds` for the length of a call that has to await before it
		/// can persist its claim on them: [refuseHeldNodes], then the hold, in
		/// one message, so two such calls racing over a node cannot both pass.
		/// Release with [releaseHolds] in a `finally` — once the quote or the
		/// cycle line is persisted, that is what holds the node.
		public func hold(nodeIds : [Principal], rejoining : ?Types.SubscriptionId) : Types.Result<()> = holdAgainst(nodeIds, heldList(rejoining, null, reservationHolds()));

		/// [hold], for `sub` moving its own `#Pending` reservation onto
		/// `nodeIds` (`quoteEngine`): what that reservation holds, its quote
		/// and its record, is not held against it.
		public func holdToMove(sub : Types.Subscription, nodeIds : [Principal]) : Types.Result<()> = holdAgainst(nodeIds, heldList(?sub.id, ?sub.engine_id, reservationHolds()));

		/// [holdToMove], for `buyEngine` claiming `sub`'s nodes while it
		/// collects their cycles: refused while anyone holds them or a call in
		/// flight claims them, else held until [releaseHolds].
		public func holdToBuy(sub : Types.Subscription, nodeIds : [Principal]) : Types.Result<()> = holdToMove(sub, nodeIds);

		/// [refuseHeldNodes] for `sub` moving its own `#Pending` reservation
		/// onto `nodeIds`, holding nothing: what a move checks, since the quote
		/// it persists holds no node either, so a move in flight never stands
		/// in the way of a buyer ([takenToBuy]).
		public func refuseToMove(sub : Types.Subscription, nodeIds : [Principal]) : Types.Result<()> = refuseHeld(nodeIds, heldList(?sub.id, ?sub.engine_id, reservationHolds()));

		func holdAgainst(nodeIds : [Principal], held : List.List<Principal>) : Types.Result<()> {
			switch (refuseHeld(nodeIds, held)) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};
			for (n in nodeIds.vals()) { Map.add(pendingHolds, Principal.compare, n, ()) };
			#ok(());
		};

		/// The quote's nodes, in its order.
		public func nodeIdsOf(quote : Types.Quote) : [Principal] {
			let out = List.empty<Principal>();
			for (n in quote.nodes.vals()) List.add(out, n.node_id);
			List.toArray(out);
		};

		public func releaseHolds(nodeIds : [Principal]) {
			for (n in nodeIds.vals()) { Map.remove(pendingHolds, Principal.compare, n) };
		};

		func listContains(xs : List.List<Principal>, p : Principal) : Bool {
			for (x in List.values(xs)) { if (Principal.equal(x, p)) return true };
			false;
		};

		/// `days` of every quoted node's gross — the guarantee a reservation or
		/// a join takes on, at the quoted rates.
		public func daysCost(nodes : [Types.QuotedNode], days : Nat) : Types.CyclesAmount {
			var total : Types.CyclesAmount = 0;
			for (n in nodes.vals()) { total += days * n.price.gross_cycles };
			total;
		};

		// --- money ---

		public func billingAccountOf(id : Types.SubscriptionId) : Types.Account = {
			owner = env.self();
			subaccount = Subaccounts.billing(id);
		};

		public func billingLedgerAccount(id : Types.SubscriptionId) : Ledger.Account = {
			owner = env.self();
			subaccount = ?Subaccounts.billing(id);
		};

		/// The balance on the ledger now, recorded as the account's reading.
		/// Every caller holds the row's write claim, so no payout out of the
		/// account is in flight and the reading matches the intents still
		/// waiting.
		/// Whether a cycles ledger is configured: with none, nothing can have
		/// landed on any billing account.
		public func ledgerConfigured() : Bool {
			switch (env.ledger()) {
				case (#ok _) true;
				case (#err _) false;
			};
		};

		public func balanceOf(id : Types.SubscriptionId) : async* Types.Result<Types.CyclesAmount> {
			let ledger = switch (env.ledger()) {
				case (#err e) return #err(e);
				case (#ok l) l;
			};
			try {
				let balance = await ledger.icrc1_balance_of(billingLedgerAccount(id));
				readings.record(id, balance, env.now());
				#ok(balance);
			} catch (e) {
				telemetry.balanceReadFailed();
				#err(#Internal("cycles ledger icrc1_balance_of failed: " # Error.message(e)));
			};
		};

		/// Each billing account's last reading ([Readings]): what a query reads
		/// the funding position off ([snapshotPosition]), since a query cannot
		/// call the ledger. Every balance read records one — the reads of the
		/// calls that change something ([balanceOf]) and the refresh pass's
		/// ([refreshReadings]) — and every payout takes off it what it took off
		/// the account ([recordSettlement]), so a reading always matches the
		/// intents still waiting; only a deposit waits for the next read.
		/// Transient like the write claims: an upgrade starts empty, and the
		/// actor reads every tracked account again as it starts.
		let readings = Readings.Service();

		/// When the oldest reading among the tracked accounts ([isTracked]) was
		/// read, as `getFundingPosition` dates it: what the readings' age is
		/// watched by. An account nothing has read is left out, as
		/// `listFundingPositions` leaves it out; `null` when none has a reading.
		public func oldestReadingAt() : ?Types.Timestamp {
			var oldest : ?Types.Timestamp = null;
			for (id in trackedIds().vals()) {
				switch (readings.get(id), oldest) {
					case (?r, ?o) if (r.read_at < o) oldest := ?r.read_at;
					case (?r, null) oldest := ?r.read_at;
					case (null, _) ();
				};
			};
			oldest;
		};

		/// Forget the account's reading: a write moved the balance and the read
		/// that would have followed failed, so the reading would overstate it.
		/// The query then says nothing has been read until the next read.
		public func forgetReading(id : Types.SubscriptionId) = readings.drop(id);

		/// Record a payout the ledger took: the intent becomes its record, and
		/// the account's reading drops by what left the account — the amount
		/// and the fee its settlement cost, which is what [pendingDebit]
		/// counted for it — so a position read off the reading is the same
		/// before and after. Every settlement goes through here.
		///
		/// A payout the ledger answered as a duplicate (`landedEarlier`) left
		/// the account on an earlier attempt whose answer never came back, and
		/// a reading made since may already have it: that reading is dropped
		/// rather than moved, for the caller to read the balance again.
		public func recordSettlement(intent : Types.PaymentIntent, block : Nat, at : Types.Timestamp, landedEarlier : Bool) : Types.PaymentRecord {
			let fee = settlementFee(intent);
			let debit = debitOf(intent);
			if (landedEarlier) readings.drop(intent.subscription_id) else readings.debit(intent.subscription_id, debit);
			payments.settle(intent, block, fee, at);
		};

		/// Read every tracked account ([isTracked]) into its reading, without
		/// the write claim, so the pass never refuses a billing step, a payout
		/// or a backend call. An account `busy` says a write holds is not read:
		/// that write reads the balance itself if it needs it, and a payout
		/// moves the reading by what it paid. An answer is kept only if no write
		/// holds the account when it comes and nothing wrote its reading since
		/// the read went out ([Readings.Service.recordIfUnmoved]).
		/// [MAX_BALANCE_READS_IN_FLIGHT] reads at a time. Answers how many
		/// readings it kept; a read that fails leaves the old one, which
		/// `snapshot_at` then dates. The readings of accounts no longer tracked
		/// go first.
		public func refreshReadings(busy : Types.SubscriptionId -> Bool) : async* Nat {
			let ledger = switch (env.ledger()) {
				case (#err _) return 0;
				case (#ok l) l;
			};
			readings.retain(isTracked);
			let ids = trackedIds();
			var kept = 0;
			var from = 0;
			while (from < ids.size()) {
				let to = Nat.min(from + MAX_BALANCE_READS_IN_FLIGHT, ids.size());
				let reads = List.empty<(Types.SubscriptionId, Nat, async Nat)>();
				var i = from;
				while (i < to) {
					let id = ids[i];
					if (not busy(id)) {
						try {
							List.add(reads, (id, readings.version(id), ledger.icrc1_balance_of(billingLedgerAccount(id))));
						} catch (e) {
							telemetry.balanceReadFailed();
							telemetry.log(#balance_read, "engine-canister: balance read not sent for subscription " # Nat.toText(id) # ": " # Error.message(e));
						};
					};
					i += 1;
				};
				for ((id, version, read) in List.values(reads)) {
					try {
						let balance = await read;
						if (not busy(id) and readings.recordIfUnmoved(id, version, balance, env.now())) {
							kept += 1;
						};
					} catch (e) {
						telemetry.balanceReadFailed();
						telemetry.log(#balance_read, "engine-canister: balance read failed for subscription " # Nat.toText(id) # ": " # Error.message(e));
					};
				};
				from := to;
			};
			kept;
		};

		/// What the settlement pass will take off the account for the payments
		/// still waiting: each intent's amount plus the fee its settlement
		/// costs — the fee a transfer carries, fixed on the intent; for a burn
		/// the ledger's fee at the time, since a `withdraw` names none and
		/// takes whatever the ledger charges then. [closeCycleAndBill] opens
		/// every intent one fee short, so a closed cycle's intents debit
		/// exactly its `total_gross` while the fee stands. The amounts alone
		/// would overstate the balance by a fee per intent, and a check or a
		/// join decided inside that margin would be found short once they
		/// settle.
		func pendingDebit(id : Types.SubscriptionId) : Types.CyclesAmount {
			var total : Types.CyclesAmount = 0;
			for (intent in payments.pendingFor(id).vals()) {
				total += debitOf(intent);
			};
			total;
		};

		/// What settling one intent takes off the account: its amount and the
		/// fee its settlement costs ([settlementFee]). Nothing for a proxy's
		/// top-up the ledger could not deliver: its refund is on the account
		/// already, and asking for the block that took it moves nothing.
		func debitOf(intent : Types.PaymentIntent) : Types.CyclesAmount {
			switch (intent.kind) {
				case (#ProxyTopUp { bounced = ?_ }) 0;
				case _ intent.amount + settlementFee(intent);
			};
		};

		/// The payments waiting on one account, summed for a position: what
		/// they will take off it ([pendingDebit]) and the cycles they settle,
		/// in the order their intents were opened.
		type Tally = { var pending : Types.CyclesAmount; cycles : List.List<Nat> };

		/// [Tally] every account `intents` names, in one pass over them: one
		/// account's intents for its position, every intent for the list.
		func tallyByAccount(intents : [Types.PaymentIntent]) : Map.Map<Types.SubscriptionId, Tally> {
			let out = Map.empty<Types.SubscriptionId, Tally>();
			for (intent in intents.vals()) {
				let tally = switch (Map.get(out, Nat.compare, intent.subscription_id)) {
					case (?t) t;
					case null {
						let t : Tally = { var pending = 0; cycles = List.empty<Nat>() };
						Map.add(out, Nat.compare, intent.subscription_id, t);
						t;
					};
				};
				tally.pending += debitOf(intent);
				switch (Payments.cycleNumberOf(intent.kind)) {
					case (?number) if (not List.contains(tally.cycles, Nat.equal, number)) List.add(tally.cycles, number);
					case null ();
				};
			};
			out;
		};

		func tallyOf(id : Types.SubscriptionId) : ?Tally = Map.get(tallyByAccount(payments.pendingFor(id)), Nat.compare, id);

		/// The fee an intent's settlement costs the account on top of its
		/// amount: the intent's own for a transfer, and for a proxy's top-up
		/// the one in force when it was sent; the ledger's at the time for a
		/// burn's `withdraw`. A proxy's creation and reclaim are never
		/// intents: they are recorded as they land.
		public func settlementFee(intent : Types.PaymentIntent) : Types.CyclesAmount {
			switch (intent.kind) {
				case (#Burn _) env.ledgerFee();
				case (#Payout _ or #Return _ or #ProxyTopUp _ or #ProxyCreation _ or #ProxyReclaim _) intent.fee;
			};
		};

		/// Whatever is left of `balance` once this cycle's accrual and the
		/// payments already waiting on the settlement pass are taken off it.
		/// Not yet free: the guarantees still have a claim on it.
		func uncommittedBalance(
			id : Types.SubscriptionId,
			cycle : Types.BillingCycle,
			balance : Types.CyclesAmount
		) : Types.CyclesAmount = uncommittedWith(cycle, balance, pendingDebit(id));

		/// [uncommittedBalance] with the waiting payments' debit already summed.
		func uncommittedWith(
			cycle : Types.BillingCycle,
			balance : Types.CyclesAmount,
			pending : Types.CyclesAmount
		) : Types.CyclesAmount {
			let committed = billing.accruedGross(cycle) + pending;
			if (balance <= committed) 0 else balance - committed;
		};

		/// The part of the billing account nothing has a claim on: the
		/// uncommitted balance less every guaranteed day-check still to come.
		/// What a join must cover.
		func freeBalance(
			id : Types.SubscriptionId,
			cycle : Types.BillingCycle,
			balance : Types.CyclesAmount
		) : Types.CyclesAmount {
			let uncommitted = uncommittedBalance(id, cycle, balance);
			let guaranteed = billing.guaranteeLiability(cycle);
			if (uncommitted <= guaranteed) 0 else uncommitted - guaranteed;
		};

		/// The funding position as of the cycle's next check, off a balance
		/// just read. `owed`, `guaranteed`, `free` and `drains_at` all derive
		/// from the same three numbers, so they cannot disagree with each other.
		public func position(sub : Types.Subscription, balance : Types.CyclesAmount) : Types.FundingPosition = positionOf(sub, billing.openCycle(sub.id), balance, env.now(), tallyOf(sub.id));

		/// [position] off the account's last reading, which `snapshot_at`
		/// dates: what a query can answer. `null` while nothing has read the
		/// account.
		public func snapshotPosition(sub : Types.Subscription) : ?Types.FundingPosition {
			let ?reading = readings.get(sub.id) else return null;
			?positionOf(sub, billing.openCycle(sub.id), reading.balance, reading.read_at, tallyOf(sub.id));
		};

		/// [snapshotPosition] of every tracked account that has a reading,
		/// ordered by subscription: what the list query answers. It walks the
		/// tracked accounts ([trackedIds]) rather than every row the canister
		/// ever had, and tallies the payments waiting once for every account
		/// rather than per account.
		public func trackedSnapshots() : [Types.FundingPosition] {
			let tallies = tallyByAccount(payments.all());
			let out = List.empty<Types.FundingPosition>();
			for (id in trackedIds().vals()) {
				switch (subscriptions.get(id), readings.get(id)) {
					case (?sub, ?reading) {
						List.add(out, positionOf(sub, billing.openCycle(id), reading.balance, reading.read_at, Map.get(tallies, Nat.compare, id)));
					};
					case _ ();
				};
			};
			List.toArray(out);
		};

		/// [position] for a given cycle — the open one, or a copy with a change
		/// applied that a preview projects from — and the account's [Tally];
		/// `null` when no payment waits on it.
		func positionOf(
			sub : Types.Subscription,
			openCycle : ?Types.BillingCycle,
			balance : Types.CyclesAmount,
			readAt : Types.Timestamp,
			tally : ?Tally
		) : Types.FundingPosition {
			let (pending, unsettled) : (Types.CyclesAmount, [Nat]) = switch (tally) {
				case (?t) (t.pending, List.toArray(t.cycles));
				case null (0, []);
			};
			let engine_name = engines.nameOf(sub.engine_id);
			let halt_days = halts.get(sub.engine_id);
			switch (openCycle) {
				case null {
					// No cycle means no node is serving yet: `guaranteed` stands
					// in for `quote.required`, the funding activation demands.
					let guaranteed = switch (billing.quote(sub.id)) {
						case (?q) q.required;
						case null 0;
					};
					let committed = pending + guaranteed;
					{
						subscription_id = sub.id;
						engine_id = ?sub.engine_id;
						engine_name;
						engine_balance = balance;
						snapshot_at = ?readAt;
						owed = 0;
						pending;
						guaranteed;
						free = if (balance <= committed) 0 else balance - committed;
						daily_cost = 0;
						unguaranteed_daily_cost = 0;
						node_types = ?[];
						unpaid_backlog = 0;
						state = sub.state;
						cycle_number = 0;
						days_charged_this_cycle = 0;
						unsettled_cycle_numbers = unsettled;
						next_check_at = 0;
						cycle_started_at = 0;
						cycle_ends_at = 0;
						drains_at = null;
						guarantees_end_at = null;
						halt_days;
						halts_at = null;
					};
				};
				case (?cycle) {
					let owed = billing.accruedGross(cycle);
					let guaranteed = billing.guaranteeLiability(cycle);
					let uncommitted = uncommittedWith(cycle, balance, pending);
					// The next decision is the next check, or the cycle's end when
					// that comes first (an adopted cycle ending inside its last
					// day): the projection counts checks off whichever it is.
					let nextDecision = if (cycle.next_check_at < cycle.ends_at) cycle.next_check_at else cycle.ends_at;
					let drains_at = if (billsDaily(sub.state)) {
						switch (billing.drainDays(cycle, uncommitted)) {
							case null null;
							case (?days) ?Billing.addDays(nextDecision, days);
						};
					} else null;
					{
						subscription_id = sub.id;
						engine_id = ?sub.engine_id;
						engine_name;
						engine_balance = balance;
						snapshot_at = ?readAt;
						owed;
						pending;
						guaranteed;
						free = if (uncommitted <= guaranteed) 0 else uncommitted - guaranteed;
						daily_cost = billing.dailyGross(cycle);
						unguaranteed_daily_cost = billing.unguaranteedDailyGross(cycle);
						node_types = ?billing.nodeTypes(cycle);
						// Nothing banks a day any more; kept at zero for readers.
						unpaid_backlog = 0;
						state = sub.state;
						cycle_number = cycle.cycle_number;
						days_charged_this_cycle = billing.daysCharged(cycle);
						unsettled_cycle_numbers = unsettled;
						next_check_at = cycle.next_check_at;
						cycle_started_at = cycle.started_at;
						cycle_ends_at = cycle.ends_at;
						drains_at;
						guarantees_end_at = billing.guaranteesEndAt(cycle);
						halt_days;
						halts_at = Halts.haltsAt(halt_days, drains_at);
					};
				};
			};
		};
	};
};
