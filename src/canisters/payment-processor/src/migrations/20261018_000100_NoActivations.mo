/// Migration 6 — the processor no longer activates engines.
///
/// The money decides (slim payments, revised 2026-10-18): the engine canister
/// starts a reservation itself once its account covers the quote, at its own
/// tick or when the buyer's console ticks it. The processor only delivers the
/// cycles before the reservation's `expires_at`, so the engines it still had
/// to activate are dropped.
///
/// **Frozen**, as every step of the chain.

import Map "mo:core/Map";

module {

	public type V1Activation = {
		order_id : Text;
		attempts : Nat;
		next_at : Int64;
		until : Int64;
		last_error : ?Text;
	};

	public func migration(_ : { var activations : Map.Map<Text, V1Activation> }) : {} {
		{};
	};
};
