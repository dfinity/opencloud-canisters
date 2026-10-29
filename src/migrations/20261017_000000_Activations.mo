/// Migration 4 — activating a purchased engine.
///
/// The backend is out of the purchase (slim payments §8, "Activation"): once
/// a purchase's cycles land on a reserved engine's billing account, the
/// processor asks the engine canister to activate it, retrying while the
/// canister says the account does not cover the quote yet or that it read it
/// moments ago — so a buyer who closed the tab still gets the engine. What is
/// still to activate is kept here, by engine, so an upgrade does not forget
/// it; it starts empty.
///
/// A store of its own rather than a new job kind: the job store's element
/// type is invariant, so a new kind would mean re-emitting every job.
/// **Frozen**, as every step of the chain.

import Map "mo:core/Map";

module {

	public type V1Activation = {
		/// The purchase whose delivery asked for it.
		order_id : Text;
		attempts : Nat;
		next_at : Int64;
		/// Past this, nothing is tried any more: the reservation has lapsed.
		until : Int64;
		last_error : ?Text;
	};

	public func migration(_ : {}) : {
		var activations : Map.Map<Text, V1Activation>;
	} {
		{ var activations = Map.empty<Text, V1Activation>() };
	};
};
