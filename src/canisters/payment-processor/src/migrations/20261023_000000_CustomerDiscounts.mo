/// Migration 10 — each payer's customer discount, as last read.
///
/// Stripe takes a customer's coupon off a top-up's invoice, which names no
/// discount of its own, so what a top-up costs the payer is known only with
/// that coupon. The customer read every charge already makes (the payer's
/// default method, `Stripe.retrieveCustomer`) now expands the discount's
/// coupon too, and the processor keeps it by payer: the forecast prices each
/// expected top-up after it. A `once` coupon an invoice used up is marked
/// with that order. It starts empty: nothing is known of a coupon until the
/// payer's customer is next read.
///
/// **Frozen**, as every step of the chain.

import Map "mo:core/Map";

module {

	public type V1CouponOff = {
		#percent_bp : Nat;
		#amount : { cents : Nat; currency : Text };
	};

	public type V1CouponDuration = { #once; #repeating; #forever };

	public type V1CustomerDiscount = {
		customer : Text;
		id : Text;
		coupon : Text;
		name : ?Text;
		off : V1CouponOff;
		duration : V1CouponDuration;
		duration_in_months : ?Nat;
		end : ?Int64;
		used_by : ?Text;
		read_at : Int64;
	};

	public func migration(_ : {}) : {
		var customerDiscounts : Map.Map<Principal, V1CustomerDiscount>;
	} {
		{ var customerDiscounts = Map.empty<Principal, V1CustomerDiscount>() };
	};
};
