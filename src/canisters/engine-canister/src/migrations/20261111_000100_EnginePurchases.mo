/// Migration 30 — buying a reserved engine in one call.
///
/// Adds `reservationsHoldNodes` (minted on: every reservation holds its
/// nodes, as before) and `purchases` (empty), what each `buyEngine` did with
/// the cycles it took. Output-only, so existing state carries through
/// unchanged. Folded while the step had reached no environment that was
/// kept, and renamed from `20261110_000200_PaymentHoldsAgain` to sort after
/// `20261111_000000_OperatorPlatformAdmin`: it first re-added the payment
/// holds `20261109_000100_PaymentHolds` added and
/// `20261110_000000_NoPaymentHolds` dropped (`paymentProcessors`,
/// `paymentHolds`), which `buyEngine` replaced; a stack that applied that
/// shape is reinstalled.

import Map "mo:core/Map";

module {
	/// `Types.Purchase` as this step writes it.
	public type V1Purchase = {
		subscription_id : Nat;
		block : Nat;
		outcome : {
			#bought;
			#returned : {
				nodes : [Principal];
				to : { owner : Principal; subaccount : ?Blob };
				amount : Nat;
				block : ?Nat;
			};
		};
		at : Int64;
	};

	public func migration(_ : {}) : {
		var reservationsHoldNodes : Bool;
		var purchases : Map.Map<Text, V1Purchase>;
	} {
		{
			var reservationsHoldNodes = true;
			var purchases = Map.empty<Text, V1Purchase>();
		};
	};
};
