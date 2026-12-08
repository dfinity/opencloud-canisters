/// Subscription store + lifecycle state machine.
///
/// The machine is one table, [`Service.allowed`]. [`check`] is the pure
/// guard over it and [`move`] is the one write: it guards again against the
/// row as stored *now* and refuses a caller whose snapshot is stale. Every
/// writer here awaits between reading a row and moving it — the machine
/// reads a balance, the halt for non-payment halts a subnet — and another
/// writer can move the same row meanwhile (a halt during a billing step, a
/// teardown during a halt), so a snapshot alone is never enough to commit
/// on. The halt endpoints [`check`] first as well, so an illegal transition
/// never reaches the controller.
///
/// The service owns the whole subscription slice: the store, the
/// `engineId → subscriptionId` index, and the transition log, whose
/// entries are only ever written alongside a subscription write. That is
/// what keeps the cache/log invariant (`state` == log head `to`)
/// enforceable in one place — every write path here appends its log
/// entry, and [`dropForEngine`] purges the log with the row.
///
/// `allocateId` is a closure rather than a value because the counter it
/// reads is a reassigned stable `var` in the actor; see [`mint`].

import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Text "mo:core/Text";

import Log "./Log";
import Types "./Types";

module {

	public type Store = Map.Map<Types.SubscriptionId, Types.Subscription>;

	/// `engineId → subscriptionId` for the engine's current subscription.
	public type ByEngine = Map.Map<Types.EngineId, Types.SubscriptionId>;

	public class Service(
		store : Store,
		byEngine : ByEngine,
		log : Log.Service,
		allocateId : () -> Types.SubscriptionId
	) {

		public func get(id : Types.SubscriptionId) : ?Types.Subscription = Map.get(store, Nat.compare, id);

		public func all() : [Types.Subscription] = Iter.toArray(Map.values(store));

		/// The rows from id `start` on, in id order, read lazily: a walk that
		/// stops early copies nothing.
		public func from(start : Types.SubscriptionId) : Iter.Iter<Types.Subscription> = Iter.map<(Types.SubscriptionId, Types.Subscription), Types.Subscription>(Map.entriesFrom(store, Nat.compare, start), func((_, sub)) = sub);

		public func idForEngine(engineId : Types.EngineId) : ?Types.SubscriptionId = Map.get(byEngine, Text.compare, engineId);

		/// The subscription currently linked to `engineId`.
		public func forEngine(engineId : Types.EngineId) : ?Types.Subscription {
			switch (idForEngine(engineId)) {
				case null null;
				case (?subId) get(subId);
			};
		};

		/// Persist a subscription and (re)point its engine's index entry.
		///
		/// Private on purpose: a bare write leaves the cache/log invariant
		/// (`state` == log head `to`) broken, so the only ways in are
		/// [`mint`] and [`commit`], which append the matching log entry.
		func put(sub : Types.Subscription) {
			Map.add(store, Nat.compare, sub.id, sub);
			Map.add(byEngine, Text.compare, sub.engine_id, sub.id);
		};

		/// Drop the engine's subscription, its index entry, and its whole
		/// transition log. Idempotent — an engine with no subscription is
		/// a no-op. The log is purged here rather than by the caller so
		/// the row and its history can never outlive one another.
		public func dropForEngine(engineId : Types.EngineId) {
			switch (idForEngine(engineId)) {
				case null ();
				case (?subId) {
					Map.remove(store, Nat.compare, subId);
					Map.remove(byEngine, Text.compare, engineId);
					log.purge(subId);
				};
			};
		};

		// --- creation ---

		/// Mint the engine's subscription in `state`: allocate the next id,
		/// persist the row, and seed its `#Created` genesis log entry.
		/// An engine nothing bills (free, voucher, backfilled) is born
		/// `#Active`; a canister-managed reserve is born `#Pending`, waiting
		/// for its quote to be funded.
		/// Returns the new id so the caller can link it onto the engine.
		///
		/// The id comes from `allocateId`, which reads-and-bumps the
		/// actor's `nextSubscriptionId` stable `var`. It has to be a
		/// closure: a `Nat` captured at construction would be a snapshot
		/// of the counter as of the last actor start, so every mint after
		/// the first would reuse the same id.
		public func mint(
			engineId : Types.EngineId,
			state : Types.SubscriptionState,
			caller : Principal,
			now : Types.Timestamp
		) : Types.SubscriptionId {
			let id = allocateId();
			let sub : Types.Subscription = {
				id;
				engine_id = engineId;
				state;
				state_since = now;
				created_at = now;
			};
			put(sub);
			ignore log.append(id, sub.state_since, null, sub.state, #Created, caller, null);
			id;
		};

		/// Persist a transitioned subscription and append its log entry,
		/// keeping the cache/log invariant (`state` == log head `to`).
		/// `from` is the state the guard was applied to. Private: the only way
		/// to write a transition is [`move`], which guards against the stored
		/// row first.
		func commit(
			next : Types.Subscription,
			from : Types.SubscriptionState,
			reason : Types.TransitionReason,
			caller : Principal,
			note : ?Text
		) : Types.Subscription {
			put(next);
			ignore log.append(next.id, next.state_since, ?from, next.state, reason, caller, note);
			next;
		};

		/// Move the engine's linked subscription to `#Terminated{#Deleted}`.
		/// No-op if unlinked or already terminal. Called by `deleteEngine`,
		/// which owns the engine-side half of that teardown; the write
		/// itself touches only subscription state.
		public func terminateForEngine(
			engineId : Types.EngineId,
			caller : Principal,
			now : Types.Timestamp
		) {
			switch (forEngine(engineId)) {
				case null ();
				case (?sub) {
					switch (move(sub, #Terminated({ reason = #Deleted; at = now }), #UserCanceled, caller, now)) {
						case (#err _) (); // already terminal
						case (#ok _) ();
					};
				};
			};
		};

		// --- log reads ---

		/// Paginated transition history, ascending by `seq` from `fromSeq`.
		public func transitions(
			id : Types.SubscriptionId,
			fromSeq : Nat64,
			limit : Nat
		) : [Types.Transition] = log.getTransitions(id, fromSeq, limit);

		/// How many states the row entered: what [stateChanges] answers.
		public func stateChangeCount(id : Types.SubscriptionId) : Nat = Nat64.toNat(log.nextSeqFor(id));

		/// Every state the row entered, the oldest first, without who moved
		/// it or their note: what `listBilledEngines` shows anyone.
		public func stateChanges(id : Types.SubscriptionId) : [Types.StateChange] {
			let all = log.getTransitions(id, 0, stateChangeCount(id));
			Iter.toArray(Iter.map<Types.Transition, Types.StateChange>(all.vals(), func(t) = { at = t.at; state = t.to; reason = t.reason }));
		};

		/// Ids whose cached `state` disagrees with their log head (empty =
		/// healthy).
		public func inconsistentIds() : [Types.SubscriptionId] {
			let bad = List.empty<Types.SubscriptionId>();
			for (sub in Map.values(store)) {
				if (not cacheAgreesWithLog(sub, log.head(sub.id))) {
					List.add(bad, sub.id);
				};
			};
			List.toArray(bad);
		};

		// --- transitions ---

		/// The whole lifecycle in one table: the states reachable from each
		/// state. The machine, the deletes and the halt for non-payment share
		/// it; the edges only the halt takes are marked. Its endpoints allow
		/// the halt and the resume only on a row the canister bills.
		public func allowed(from : Types.SubscriptionState, to : Types.SubscriptionState) : Bool {
			switch (from, to) {
				case (#Pending, #ReadyToCreate or #Terminated _) true;
				case (#ReadyToCreate, #Active or #Deleting _ or #Terminated _) true;
				// #Frozen: the halt for non-payment (the halt line).
				case (#Active, #Deleting _ or #Frozen or #Terminated _) true;
				// #Active: the resume once paid (the halt line, reactivateSubscription).
				case (#Frozen, #Deleting _ or #Active or #Terminated _) true;
				// Nothing enters #Canceling any more: a delete from before the
				// managed teardown left the rows there, and they keep their
				// ways out.
				case (#Canceling, #Deleting _ or #Active or #Terminated _) true;
				// A row already on its way out keeps its cause, unless an admin
				// forces it: the override is recorded on the row.
				case (#Deleting _, #Deleting { cause = #Forced }) true;
				case (#Deleting _, #Terminated _) true;
				case (#Terminated _, _) false;
				case _ false;
			};
		};

		/// The proposed row for `sub` moved to `to`, or `#InvalidTransition`.
		/// Pure: nothing is persisted, so a caller that must talk downstream
		/// before writing (the halt for non-payment and its resume, which call
		/// the controller) can guard first and [move] after.
		public func check(
			sub : Types.Subscription,
			to : Types.SubscriptionState,
			now : Types.Timestamp
		) : Types.Result<Types.Subscription> {
			if (allowed(sub.state, to)) #ok(withState(sub, to, now)) else invalid(sub.state, to);
		};

		/// The one write: [check] against the row as stored now, then commit.
		/// `sub` is the caller's snapshot; if the stored row has moved since
		/// it was read — every caller awaits in between — the write is
		/// refused as `#InvalidTransition`, so a stale continuation never
		/// overwrites what another writer committed. The caller re-reads and
		/// decides again. Moved means any transition, not a different state:
		/// every commit stamps `state_since` strictly past the last one, so a
		/// row that went `Active → Frozen → Active` while a freeze awaited its
		/// controller call — even within one round, on one clock reading — is
		/// stale to that freeze too, though it reads `Active` again.
		public func move(
			sub : Types.Subscription,
			to : Types.SubscriptionState,
			reason : Types.TransitionReason,
			caller : Principal,
			now : Types.Timestamp
		) : Types.Result<Types.Subscription> {
			let ?current = get(sub.id) else return #err(#NotFound);
			if (current.state != sub.state or current.state_since != sub.state_since) {
				return #err(#InvalidTransition("stale " # label_(sub.state) # ": the subscription has moved since it was read and is now " # label_(current.state)));
			};
			switch (check(current, to, now)) {
				case (#err e) #err(e);
				case (#ok next) #ok(commit(next, current.state, reason, caller, null));
			};
		};

		// --- helpers ---

		/// The row moved to `state`, stamped `now` — or one nanosecond past the
		/// previous stamp when `now` is not past it, since IC time can be the
		/// same for every message of a round and [move] tells a stale snapshot
		/// by this stamp: every transition must change it.
		func withState(
			sub : Types.Subscription,
			state : Types.SubscriptionState,
			now : Types.Timestamp
		) : Types.Subscription = {
			sub with state = state;
			state_since = if (now > sub.state_since) now else sub.state_since + 1;
		};

		func invalid(from : Types.SubscriptionState, to : Types.SubscriptionState) : Types.Result<Types.Subscription> {
			#err(#InvalidTransition(label_(from) # " -> " # label_(to)));
		};

		func label_(s : Types.SubscriptionState) : Text {
			switch (s) {
				case (#Pending) "Pending";
				case (#ReadyToCreate) "ReadyToCreate";
				case (#Active) "Active";
				case (#Canceling) "Canceling";
				case (#Frozen) "Frozen";
				case (#Deleting _) "Deleting";
				case (#Terminated _) "Terminated";
			};
		};

		/// Cached `state` agrees with the log head (`null` head = no log).
		/// Structural `==` rather than a hand-written comparison: a state
		/// the comparison forgot would read as inconsistent on every row.
		public func cacheAgreesWithLog(sub : Types.Subscription, logHead : ?Types.Transition) : Bool {
			switch (logHead) {
				case null false;
				case (?h) sub.state == h.to;
			};
		};
	};
};
