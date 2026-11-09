/// Migration 26 — reservations held for a payment.
///
/// Three new stable fields:
///   * `reservationsHoldNodes`, whether an unpaid engine reservation holds
///     its nodes (`setReservationsHoldNodes`). Minted on: every reservation
///     holds its nodes, as before.
///   * `paymentProcessors`, the principals allowed to hold a reservation's
///     nodes while they take its payment (`setPaymentProcessors`). Minted
///     empty, so nobody may until a platform admin names one.
///   * `paymentHolds`, until when each reservation is held for a payment
///     (`holdNodesForPayment`), by subscription id. Minted empty.
///
/// Output-only, so existing state carries through unchanged. The shape is
/// spelled out rather than read off `Types` so this step keeps type-checking
/// against what it wrote should the live type ever change.

import Map "mo:core/Map";

module {
	public func migration(_ : {}) : {
		var reservationsHoldNodes : Bool;
		var paymentProcessors : [Principal];
		var paymentHolds : Map.Map<Nat, Int64>;
	} {
		{
			var reservationsHoldNodes = true;
			var paymentProcessors : [Principal] = [];
			var paymentHolds = Map.empty<Nat, Int64>();
		};
	};
};
