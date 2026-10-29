/// Migration 5 — the automatic top-up a payment asks for.
///
/// `fund` may carry the top-up settings the payer wants (slim payments §4):
/// they are set once the payment is delivered, as the payment that saves the
/// method top-ups charge, so a buyer who closed the tab still has them. What
/// a page asked for is kept here, by order, until its order is delivered or
/// ends; it starts empty.
///
/// **Frozen**, as every step of the chain.

import Map "mo:core/Map";

module {

	public type V1Money = { currency : Text; amount : Nat; decimals : Nat8 };

	public type V1TopupSettings = {
		enabled : Bool;
		trigger_days : Nat;
		amount_days : Nat;
		monthly_cap : ?V1Money;
	};

	public func migration(_ : {}) : {
		var fundTopups : Map.Map<Text, V1TopupSettings>;
	} {
		{ var fundTopups = Map.empty<Text, V1TopupSettings>() };
	};
};
