/// Each engine's halt line, as its owner set it (`setHaltDays`): the engine
/// is halted for non-payment once its balance runs out within that many
/// days, and runs again once a payment takes the drain past them. Keyed by
/// engine, not subscription, so the line follows the engine. An engine with
/// no line is never halted for non-payment, and one halted all the same —
/// parked by a drain, or halted before the canister drew lines — runs again
/// as soon as it is billed.
///
/// A halted engine is billed like a running one, its nodes held, so the line
/// buys its owner nothing but notice: the drain date does not move.
///
/// The write helpers mutate the captured map in place, like every other
/// store.

import Int "mo:core/Int";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Text "mo:core/Text";

import Billing "./Billing";
import Types "./Types";

module {

	public type Store = Map.Map<Types.EngineId, Nat>;

	/// The widest line an owner may draw: a cycle's length.
	public let MAX_DAYS : Nat = 30;

	/// What the line asks of a billed engine.
	public type Step = { #halt; #resume };

	/// When an engine draining at `drainsAt` reaches a line of `days`.
	public func haltsAt(days : ?Nat, drainsAt : ?Types.Timestamp) : ?Types.Timestamp {
		switch (days, drainsAt) {
			case (?d, ?at) ?(at - Int.toInt64(d) * Billing.DAY_NS);
			case _ null;
		};
	};

	/// The step for a billed engine in `state` that drains at `drainsAt`,
	/// with a line of `days`, at `now`: a running engine inside its line is
	/// halted, a halted one outside it — or with none — runs again. `null`
	/// when it is where its line puts it, or in a state no line moves. While
	/// a payment out of the account is `unresolved` the balance may count it
	/// twice, so it halts nothing, and still lets an engine run again.
	public func step(
		state : Types.SubscriptionState,
		days : ?Nat,
		drainsAt : ?Types.Timestamp,
		now : Types.Timestamp,
		unresolved : Bool
	) : ?Step {
		let inside = switch (haltsAt(days, drainsAt)) {
			case (?at) now >= at;
			case null false;
		};
		switch (state) {
			case (#Active) if (inside and not unresolved) ?#halt else null;
			case (#Frozen) if inside null else ?#resume;
			case _ null;
		};
	};

	public class Service(store : Store) {

		public func get(id : Types.EngineId) : ?Nat = Map.get(store, Text.compare, id);

		/// Draw the engine's line, or rub it out with `null`. A line is a
		/// whole number of days from one to [MAX_DAYS].
		public func set(id : Types.EngineId, days : ?Nat) : Types.Result<()> {
			switch (days) {
				case null Map.remove(store, Text.compare, id);
				case (?d) {
					if (d == 0 or d > MAX_DAYS) {
						return #err(#BadRequest("halt_days must be between 1 and " # Nat.toText(MAX_DAYS)));
					};
					Map.add(store, Text.compare, id, d);
				};
			};
			#ok(());
		};

		public func drop(id : Types.EngineId) = Map.remove(store, Text.compare, id);
	};
};
