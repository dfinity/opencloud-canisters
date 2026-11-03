/// What a declined charge tells the payer to do next, read off Stripe's
/// `decline_code` (else its `code`) and `advice_code`, as the backend's
/// decline ladder (`services/payment/orders.rs`) reads them. Pure.

import Types "./Types";

module {

	/// Declines Stripe says will fail again on the same card.
	let HARD_DECLINES : [Text] = [
		"stolen_card",
		"lost_card",
		"pickup_card",
		"incorrect_number",
		"revocation_of_authorization",
		"revocation_of_all_authorizations",
		"transaction_not_allowed",
		"highest_risk_level",
		"fraudulent",
		"merchant_blacklist",
		"expired_card"
	];

	/// What Stripe answers a `pay` with when the saved card cannot be charged
	/// at all: detached from the customer on the portal (`missing`), deleted
	/// (`resource_missing`), or of a kind an off-session charge does not take
	/// (`payment_method_unsupported_type`). Request errors rather than
	/// declines, and the reason no read of the card precedes a charge — the
	/// charge itself says it, and says it in one round trip less.
	let UNUSABLE_METHOD : [Text] = [
		"missing",
		"resource_missing",
		"payment_method_unsupported_type"
	];

	/// Declines that need the cardholder present: the hosted invoice page
	/// takes the authentication.
	let AUTHENTICATION_DECLINES : [Text] = [
		"authentication_required",
		"authentication_not_handled",
		"requires_action"
	];

	public let ADVICE_DO_NOT_TRY_AGAIN : Text = "do_not_try_again";

	/// The code an order records when Stripe named none.
	public let REQUIRES_ACTION : Text = "requires_action";

	func contains(list : [Text], item : Text) : Bool {
		for (x in list.vals()) if (x == item) return true;
		false;
	};

	public func needsAuthentication(code : Text) : Bool = contains(AUTHENTICATION_DECLINES, code);

	public func nextStep(code : Text, advice : ?Text) : Types.NextStep {
		if (advice == ?ADVICE_DO_NOT_TRY_AGAIN or contains(HARD_DECLINES, code) or contains(UNUSABLE_METHOD, code)) return #updateCard;
		if (needsAuthentication(code)) return #confirmPayment;
		#retryLater;
	};

	public func decline(code : Text, advice : ?Text) : Types.Decline = {
		code;
		next_step = nextStep(code, advice);
	};
};
