/// Migration 2 — the journal carries withdrawals.
///
/// `Intent.kind` gained `#withdrawal` beside `#funding`, for the transfer a
/// withdrawal sends. A widened variant is a supertype, but the intents live in
/// a `Map`, whose element type moc holds invariant, so there is no implicit
/// upgrade: v0.18.1 was refused at the canister with M0170, "expected case
/// `#withdrawal` is missing". Every intent is re-emitted at the widened type
/// and nothing else about it changes — the same ids, amounts, destinations,
/// memos, fees, attempts and states — so a transfer in flight across the
/// upgrade is still, byte for byte, the same transfer to the ledger, which the
/// ledger deduplicates if it landed.
///
/// It reads `Init.V1Intent`, the shape the first release stored, and writes
/// `V2Intent`, frozen here as the engine canister's chain freezes its steps.
/// Widen `Types.IntentKind` again and the actor's `intents` no longer matches
/// what this step produces, so the build fails here — which is where a missing
/// migration should be found, not at the deploy.

import Map "mo:core/Map";
import Nat "mo:core/Nat";

import Init "20261014_000000_Init";

module {

	/// An intent funds an order, or sends cycles back to the nominated
	/// withdrawal account. **Frozen**: `Types.Intent` must stay this shape, or
	/// the step after this one re-emits them again.
	public type V2Intent = {
		id : Nat;
		kind : { #funding : { order_id : Text }; #withdrawal };
		to : { owner : Principal; subaccount : ?Blob };
		amount : Nat;
		fee : ?Nat;
		memo : Blob;
		created_at_time : Nat64;
		created_at : Int64;
		attempts : Nat;
		state : {
			#pending;
			#inFlight;
			#settled : { block : Nat };
			#held : Text;
			#needsReview : Text;
		};
	};

	public type V2IntentStore = Map.Map<Nat, V2Intent>;

	public func migration(old : { var intents : Init.V1IntentStore }) : {
		var intents : V2IntentStore;
	} {
		let intents = Map.empty<Nat, V2Intent>();
		for ((id, intent) in Map.entries(old.intents)) {
			// The one case there was, at the only type there now is.
			let kind = switch (intent.kind) { case (#funding order) #funding(order) };
			Map.add(intents, Nat.compare, id, { intent with kind });
		};
		{ var intents };
	};
};
