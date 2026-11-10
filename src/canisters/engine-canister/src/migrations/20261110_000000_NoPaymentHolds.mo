/// Migration 27 — reservations hold their nodes again, always.
///
/// `20261109_000100_PaymentHolds` added three stable fields for a payment
/// flow that is withdrawn: `reservationsHoldNodes`, `paymentProcessors` and
/// `paymentHolds`. This step drops them, so a canister that ran that step
/// (dev) and one that never did (prod, which runs both in one upgrade) end
/// on the fields the code declares: every unpaid reservation holds its nodes,
/// as it did before.

import Map "mo:core/Map";

module {
	public func migration(
		_ : {
			var reservationsHoldNodes : Bool;
			var paymentProcessors : [Principal];
			var paymentHolds : Map.Map<Nat, Int64>;
		}
	) : {} {
		{};
	};
};
