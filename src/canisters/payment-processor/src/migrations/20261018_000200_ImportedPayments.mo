/// Migration 7 — the payments the backend took before the processor.
///
/// The processor becomes where an account's payment history lives (slim
/// payments §9): the payments the backend's own Stripe path took — engine
/// purchases, deposits, automatic top-ups, proxy charges and the legacy
/// subscriptions' invoices — are imported by an admin (`importPayments`) and
/// answered by `payments` beside the processor's own. Kept by the backend's
/// id for each, so an import run again replaces rather than adds; it starts
/// empty.
///
/// **Frozen**, as every step of the chain.

import Map "mo:core/Map";

module {

	public type V1Money = { currency : Text; amount : Nat; decimals : Nat8 };

	public type V1Charge = {
		subtotal : V1Money;
		fees : [{ label_ : Text; amount : V1Money }];
		total : V1Money;
	};

	public type V1PaymentKind = {
		#purchase;
		#deposit;
		#auto_topup;
		#proxy_deploy;
		#proxy_topup;
		#subscription;
	};

	public type V1ImportedPayment = {
		source_id : Text;
		payer : Principal;
		engine_id : Text;
		at : Int64;
		kind : V1PaymentKind;
		charge : V1Charge;
		cycles : ?Nat;
		block : ?Nat;
		method : ?Text;
		invoice_url : ?Text;
		receipt_url : ?Text;
		refunded : ?V1Money;
	};

	public func migration(_ : {}) : {
		var importedPayments : Map.Map<Text, V1ImportedPayment>;
	} {
		{ var importedPayments = Map.empty<Text, V1ImportedPayment>() };
	};
};
