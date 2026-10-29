/// Pins the JSON reader on realistic Stripe bodies and hostile input, the
/// typed readers the flows use, and the canonical writer. What the transform
/// does with that writer is `Http.test.mo`. Driven by
/// `payment_processor_rules_tests` through `moc -r`.

import Char "mo:core/Char";
import Debug "mo:core/Debug";
import Nat32 "mo:core/Nat32";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import Json "../src/Json";
import Stripe "../src/Stripe";

func parse(text : Text) : Json.Value {
	switch (Json.parse(text)) {
		case (?v) v;
		case null { Debug.print("could not parse: " # text); assert false; #null_ };
	};
};

// A Checkout session, as Stripe returns it (trimmed to what is read).
let session = parse(
	"{\"id\":\"cs_test_a1\",\"object\":\"checkout.session\",\"amount_subtotal\":12345,\"amount_total\":11345,\"currency\":\"usd\"," #
	"\"customer\":\"cus_9\",\"payment_intent\":\"pi_7\",\"setup_intent\":null,\"mode\":\"payment\",\"payment_status\":\"paid\"," #
	"\"status\":\"complete\",\"url\":null,\"livemode\":false,\"expires_at\":1700003600," #
	"\"metadata\":{\"order_id\":\"order-123e4567-e89b-42d3-a456-426614174000\",\"kind\":\"purchase\",\"engine_id\":\"eng-1\"," #
	"\"memo\":\"1b2a89a93726d887ee0690a2e20d73a169527c3bd8aa6f7dfa55f0950a367ffb\",\"cycles_per_usd\":\"733249414000\"}," #
	"\"total_details\":{\"amount_discount\":1000,\"amount_shipping\":0,\"amount_tax\":0}," #
	"\"discounts\":[{\"coupon\":\"3t1ete6i\",\"promotion_code\":\"promo_1\"}]," #
	"\"custom_text\":{\"after_submit\":null},\"client_reference_id\":\"order-123e4567-e89b-42d3-a456-426614174000\"}"
);

assert Json.text(session, ["id"]) == ?"cs_test_a1";
assert Json.nat(session, ["amount_subtotal"]) == ?12_345;
assert Json.nat(session, ["amount_total"]) == ?11_345;
assert Json.nat(session, ["total_details", "amount_discount"]) == ?1_000;
assert Json.text(session, ["payment_status"]) == ?"paid";
assert Json.bool(session, ["livemode"]) == ?false;
// null reads as absent, whatever the reader.
assert Json.get(session, ["setup_intent"]) == null;
assert Json.text(session, ["url"]) == null;
assert Json.idOrObjectId(session, ["customer"]) == ?"cus_9";
assert Json.idOrObjectId(session, ["payment_intent"]) == ?"pi_7";
assert Stripe.metadataValue(session, "order_id") == ?"order-123e4567-e89b-42d3-a456-426614174000";
assert Stripe.metadataValue(session, "kind") == ?"purchase";
assert Stripe.metadataValue(session, "cycles_per_usd") == ?"733249414000";
assert Stripe.metadataValue(session, "nothing") == null;
assert Stripe.couponOf(session) == ?"3t1ete6i";
// A path into an array by index.
assert Json.text(session, ["discounts", "0", "promotion_code"]) == ?"promo_1";
assert Json.text(session, ["discounts", "1", "promotion_code"]) == null;
// A number is not text and text is not a number.
assert Json.text(session, ["amount_total"]) == null;
assert Json.nat(session, ["id"]) == null;

// An expanded object answers its id too.
do {
	let expanded = parse("{\"customer\":{\"id\":\"cus_obj\",\"object\":\"customer\"},\"discount\":{\"coupon\":{\"id\":\"cpn_1\"}}}");
	assert Json.idOrObjectId(expanded, ["customer"]) == ?"cus_obj";
	assert Stripe.couponOf(expanded) == ?"cpn_1";
	assert Stripe.couponOf(parse("{\"discounts\":[]}")) == null;
	// A page paid with a promotion code on `2026-04-22.dahlia`: no coupon of
	// its own; the code's, once the code is expanded.
	assert Stripe.couponOf(parse("{\"discounts\":[{\"coupon\":null,\"promotion_code\":{\"id\":\"promo_1\",\"object\":\"promotion_code\",\"promotion\":{\"coupon\":\"75wLYdFM\",\"type\":\"coupon\"}}}]}")) == ?"75wLYdFM";
	assert Stripe.couponOf(parse("{\"discounts\":[{\"coupon\":null,\"promotion_code\":\"promo_1\"}]}")) == null;
	// An expanded code on an earlier version names its coupon itself.
	assert Stripe.couponOf(parse("{\"discounts\":[{\"promotion_code\":{\"id\":\"promo_2\",\"coupon\":{\"id\":\"cpn_old\"}}}]}")) == ?"cpn_old";
};

// A declined payment intent, and the decline on it.
do {
	let pi = parse(
		"{\"id\":\"pi_1\",\"object\":\"payment_intent\",\"status\":\"requires_payment_method\"," #
		"\"last_payment_error\":{\"code\":\"card_declined\",\"decline_code\":\"insufficient_funds\",\"advice_code\":\"try_again_later\",\"message\":\"Your card has insufficient funds.\",\"payment_method\":{\"id\":\"pm_9\"}}}"
	);
	assert Json.text(pi, ["id"]) == ?"pi_1";
	assert Stripe.declineOf(pi) == ?("insufficient_funds", ?"try_again_later");
	// The card it was tried on: the one its failure names.
	assert Stripe.attemptedMethod(pi) == ?"pm_9";
	// No decline code falls back to the error code; no error is no decline.
	assert Stripe.declineOf(parse("{\"last_payment_error\":{\"code\":\"authentication_required\"}}")) == ?("authentication_required", null);
	assert Stripe.declineOf(parse("{\"status\":\"succeeded\"}")) == null;
};

// Strings: every escape, surrogate pairs, raw UTF-8.
do {
	let v = parse("{\"s\":\"a\\\"b\\\\c\\/d\\n\\t\\u00e9\\ud83d\\ude00 ü\"}");
	assert Json.text(v, ["s"]) == ?("a\"b\\c/d\n\t" # "é" # "😀" # " ü");
};

// Numbers keep their text; only whole non-negative ones are nats.
do {
	let v = parse("{\"a\":0,\"b\":-5,\"c\":1.5,\"d\":2e3,\"e\":12345678901234567890123}");
	assert Json.nat(v, ["a"]) == ?0;
	assert Json.nat(v, ["b"]) == null;
	assert Json.int(v, ["b"]) == ?(-5);
	assert Json.nat(v, ["c"]) == null;
	assert Json.nat(v, ["d"]) == null;
	assert Json.nat(v, ["e"]) == ?12_345_678_901_234_567_890_123;
};

// A coupon's percent is read in hundredths: whole, one or two places; more
// places, a sign or an exponent is not one.
do {
	let v = parse("{\"a\":20,\"b\":12.5,\"c\":33.33,\"d\":0.5,\"e\":1.234,\"f\":-5,\"g\":2e1,\"h\":\"20\"}");
	assert Json.hundredths(v, ["a"]) == ?2_000;
	assert Json.hundredths(v, ["b"]) == ?1_250;
	assert Json.hundredths(v, ["c"]) == ?3_333;
	assert Json.hundredths(v, ["d"]) == ?50;
	assert Json.hundredths(v, ["e"]) == null;
	assert Json.hundredths(v, ["f"]) == null;
	assert Json.hundredths(v, ["g"]) == null;
	assert Json.hundredths(v, ["h"]) == null;
	assert Json.hundredths(v, ["missing"]) == null;
};

// A promotion code off Stripe's list on `2026-04-22.dahlia` (both shapes
// read off the dev sandbox): no `coupon` of its own, the coupon under
// `promotion.coupon` — an id as listed, the object with its terms once
// expanded — Stripe's verdict and the minimum; an empty list is none.
do {
	// `GET /v1/promotion_codes?code=off&active=true&limit=1`, as listed: the
	// coupon an id, its terms unknown.
	let listed = parse("{\"object\":\"list\",\"data\":[{\"id\":\"promo_1UJYVxDukLKTP1N1LI5RxkXp\",\"object\":\"promotion_code\",\"active\":true,\"code\":\"off\",\"coupon\":null,\"created\":1790613988,\"customer\":null,\"customer_account\":null,\"expires_at\":null,\"livemode\":false,\"max_redemptions\":null,\"metadata\":{},\"promotion\":{\"coupon\":\"test1\",\"type\":\"coupon\"},\"restrictions\":{\"first_time_transaction\":false,\"minimum_amount\":null,\"minimum_amount_currency\":null},\"times_redeemed\":0}],\"has_more\":false,\"url\":\"/v1/promotion_codes\"}");
	let ?off = Stripe.promotionCodeOf(listed) else Runtime.trap("a code");
	assert off.id == "promo_1UJYVxDukLKTP1N1LI5RxkXp";
	assert off.code == "off";
	assert off.coupon == "test1";
	assert not off.terms_known;
	assert off.percent_bp == null and off.amount_off_cents == null;
	assert off.coupon_valid;
	assert off.minimum_amount_cents == null;
	// The same with `expand[]=data.promotion.coupon`: the terms are on the
	// coupon.
	let expanded = parse("{\"object\":\"list\",\"data\":[{\"id\":\"promo_1UKhhADOVGLyMopdaf6cWKRZ\",\"object\":\"promotion_code\",\"active\":true,\"code\":\"100off\",\"created\":1790613988,\"customer\":null,\"customer_account\":null,\"expires_at\":null,\"livemode\":false,\"max_redemptions\":null,\"metadata\":{},\"promotion\":{\"coupon\":{\"id\":\"VhPisZjJ\",\"object\":\"coupon\",\"amount_off\":null,\"created\":1790613929,\"currency\":null,\"duration\":\"forever\",\"duration_in_months\":null,\"livemode\":false,\"max_redemptions\":null,\"metadata\":{},\"name\":\"100off\",\"percent_off\":100.0,\"redeem_by\":null,\"times_redeemed\":0,\"valid\":true},\"type\":\"coupon\"},\"restrictions\":{\"first_time_transaction\":false,\"minimum_amount\":1000,\"minimum_amount_currency\":\"usd\"},\"times_redeemed\":0}],\"has_more\":false,\"url\":\"/v1/promotion_codes\"}");
	let ?promo = Stripe.promotionCodeOf(expanded) else Runtime.trap("a code");
	assert promo.id == "promo_1UKhhADOVGLyMopdaf6cWKRZ";
	assert promo.code == "100off";
	assert promo.coupon == "VhPisZjJ";
	assert promo.terms_known;
	assert promo.percent_bp == ?10_000;
	assert promo.amount_off_cents == null;
	assert promo.currency == null;
	assert promo.coupon_valid;
	assert promo.minimum_amount_cents == ?1_000;
	// An amount off, a coupon Stripe calls no longer valid.
	let amount = parse("{\"object\":\"list\",\"data\":[{\"id\":\"promo_2\",\"code\":\"TEN\",\"coupon\":null,\"promotion\":{\"coupon\":{\"id\":\"cpn_ten\",\"object\":\"coupon\",\"percent_off\":null,\"amount_off\":1000,\"currency\":\"usd\",\"valid\":false},\"type\":\"coupon\"},\"restrictions\":{\"minimum_amount\":null}}]}");
	let ?ten = Stripe.promotionCodeOf(amount) else Runtime.trap("a code");
	assert ten.terms_known;
	assert ten.percent_bp == null;
	assert ten.amount_off_cents == ?1_000;
	assert ten.currency == ?"usd";
	assert not ten.coupon_valid;
	assert ten.minimum_amount_cents == null;
	// A coupon without `allow_nano` opens no nano nodes; one whose
	// `metadata.allow_nano` is `true` (trimmed, any case) does, and any other
	// value does not.
	assert not promo.allows_nano and not ten.allows_nano;
	let nano = func(value : Text) : Bool {
		let v = parse("{\"data\":[{\"id\":\"promo_n\",\"code\":\"NANO\",\"promotion\":{\"coupon\":{\"id\":\"3t1ete6i\",\"object\":\"coupon\",\"amount_off\":5000,\"currency\":\"usd\",\"valid\":true,\"metadata\":{\"allow_nano\":\"" # value # "\"}},\"type\":\"coupon\"},\"restrictions\":{}}]}");
		let ?p = Stripe.promotionCodeOf(v) else Runtime.trap("a code");
		p.allows_nano;
	};
	assert nano("true") and nano(" TRUE ") and nano("True");
	assert not nano("false") and not nano("yes") and not nano("");
	// A coupon deleted since (expanded as `{id, object, deleted}`) is not valid.
	let gone = parse("{\"object\":\"list\",\"data\":[{\"id\":\"promo_1ULA3pDOVGLyMopdFT3pUi67\",\"code\":\"AUDIT1\",\"promotion\":{\"coupon\":{\"id\":\"zHW2OHZD\",\"object\":\"coupon\",\"deleted\":true},\"type\":\"coupon\"},\"restrictions\":{\"minimum_amount\":null}}]}");
	let ?deleted = Stripe.promotionCodeOf(gone) else Runtime.trap("a code");
	assert deleted.coupon == "zHW2OHZD" and not deleted.coupon_valid;
	// Earlier API versions put the coupon on the code itself: still read.
	let old = parse("{\"object\":\"list\",\"data\":[{\"id\":\"promo_3\",\"code\":\"X\",\"coupon\":{\"id\":\"cpn_x\",\"percent_off\":20,\"valid\":true}}]}");
	let ?x = Stripe.promotionCodeOf(old) else Runtime.trap("a code");
	assert x.coupon == "cpn_x" and x.terms_known and x.coupon_valid and x.percent_bp == ?2_000;
	assert Stripe.promotionCodeOf(parse("{\"object\":\"list\",\"data\":[{\"id\":\"promo_4\",\"code\":\"Y\",\"coupon\":null,\"promotion\":{\"coupon\":null,\"type\":\"coupon\"}}]}")) == null;
	assert Stripe.promotionCodeOf(parse("{\"object\":\"list\",\"data\":[]}")) == null;
	assert Stripe.promotionCodeOf(parse("{\"error\":{\"message\":\"no\"}}")) == null;
};

// A customer's default off the customer read with it expanded (or not);
// none set, or a customer deleted since, is none.
do {
	let withCard = parse("{\"id\":\"cus_1\",\"object\":\"customer\",\"invoice_settings\":{\"default_payment_method\":{\"id\":\"pm_1\",\"object\":\"payment_method\",\"type\":\"card\",\"card\":{\"brand\":\"visa\",\"last4\":\"4242\",\"exp_month\":12,\"exp_year\":2030}},\"footer\":null},\"default_source\":null}");
	assert Stripe.defaultMethodOf(withCard) == ?"pm_1";
	assert not Stripe.hasNoDefault(withCard);
	let noDefault = parse("{\"id\":\"cus_2\",\"object\":\"customer\",\"invoice_settings\":{\"default_payment_method\":null},\"default_source\":null}");
	assert Stripe.defaultMethodOf(noDefault) == null;
	assert Stripe.hasNoDefault(noDefault);
	assert not Stripe.hasNoDefault(parse("{\"id\":\"cus_2b\",\"invoice_settings\":{\"default_payment_method\":null},\"default_source\":\"card_legacy\"}"));
	assert Stripe.defaultMethodOf(parse("{\"id\":\"cus_3\",\"object\":\"customer\",\"invoice_settings\":{\"default_payment_method\":\"pm_unexpanded\"}}")) == ?"pm_unexpanded";
	assert Stripe.defaultMethodOf(parse("{\"id\":\"cus_5\",\"object\":\"customer\",\"deleted\":true}")) == null;
	assert not Stripe.hasNoDefault(parse("{\"id\":\"cus_5\",\"object\":\"customer\",\"deleted\":true}"));
};

// A method as a card listing shows it: a card's brand, last four, expiry and
// wallet (`card.wallet.type`); Link as `link`; anything else is no card.
do {
	let applePay = parse("{\"id\":\"pm_ap\",\"object\":\"payment_method\",\"type\":\"card\",\"customer\":\"cus_1\",\"card\":{\"brand\":\"mastercard\",\"last4\":\"4444\",\"exp_month\":3,\"exp_year\":2031,\"wallet\":{\"type\":\"apple_pay\",\"apple_pay\":{}}}}");
	assert Stripe.methodSummary(applePay) == ?{
		id = "pm_ap";
		brand = "mastercard";
		last4 = ?"4444";
		exp_month = ?3;
		exp_year = ?2031;
		wallet = ?"apple_pay";
	};
	assert Stripe.customerOfMethod(applePay) == ?"cus_1";
	let plain = parse("{\"id\":\"pm_v\",\"type\":\"card\",\"card\":{\"brand\":\"visa\",\"last4\":\"4242\",\"exp_month\":12,\"exp_year\":2030,\"wallet\":null}}");
	switch (Stripe.methodSummary(plain)) {
		case (?m) assert m.brand == "visa" and m.wallet == null and m.last4 == ?"4242";
		case null assert false;
	};
	// A Link method, as the dev sandbox answers it on 2026-04-22.dahlia:
	// `type` link, the email under `link`, no `card` object.
	let link = parse("{\"id\":\"pm_1UQ4X3DOVGLyMopdTfVKbLpC\",\"object\":\"payment_method\",\"customer\":\"cus_VQwPjJcrI0BDek\",\"link\":{\"email\":\"operator-w5bul-v7@example.com\"},\"type\":\"link\"}");
	assert Stripe.methodSummary(link) == ?{
		id = "pm_1UQ4X3DOVGLyMopdTfVKbLpC";
		brand = "link";
		last4 = null;
		exp_month = null;
		exp_year = null;
		wallet = null;
	};
	assert Stripe.methodSummary(parse("{\"id\":\"pm_5\",\"type\":\"sepa_debit\",\"sepa_debit\":{\"last4\":\"3000\"}}")) == null;
	assert Stripe.methodSummary(parse("{\"id\":\"pm_6\",\"type\":\"card\",\"card\":{}}")) == null;
	assert Stripe.customerOfMethod(parse("{\"id\":\"pm_7\",\"customer\":null}")) == null;
	assert Stripe.customerOfMethod(parse("{\"id\":\"pm_8\",\"customer\":{\"id\":\"cus_9\"}}")) == ?"cus_9";
};

// What a refused `pay` names as the decline: its payment intent's, else the
// error's own codes, else a generic failure.
do {
	let base : Stripe.ApiError = {
		status = 402;
		code = ?"card_declined";
		decline_code = ?"insufficient_funds";
		advice_code = ?"try_again_later";
		message = null;
		param = null;
		payment_intent = null;
	};
	assert Stripe.declineOfError(base) == ("insufficient_funds", ?"try_again_later");
	assert Stripe.declineOfError({ base with decline_code = null }) == ("card_declined", ?"try_again_later");
	assert Stripe.declineOfError({ base with decline_code = null; code = null; advice_code = null }) == ("payment_failed", null);
	let withIntent = {
		base with payment_intent = ?parse("{\"id\":\"pi_1\",\"last_payment_error\":{\"code\":\"authentication_required\",\"decline_code\":\"authentication_required\"}}")
	};
	assert Stripe.declineOfError(withIntent) == ("authentication_required", null);
};

// This processor's stamp: `metadata.processor` its own and an `order_id`; another
// processor's, the backend's own (no processor) or none at all is not its own.
do {
	let ours = parse("{\"id\":\"cs_1\",\"metadata\":{\"processor\":\"dfinity\",\"order_id\":\"order-1\"}}");
	assert Stripe.ownOrderId(ours, "dfinity") == ?"order-1";
	assert Stripe.ownOrderId(ours, "other") == null;
	assert Stripe.ownOrderId(parse("{\"id\":\"cs_2\",\"metadata\":{\"order_id\":\"order-1\",\"kind\":\"purchase\"}}"), "dfinity") == null;
	assert Stripe.ownOrderId(parse("{\"id\":\"cs_3\",\"metadata\":{}}"), "dfinity") == null;
	assert Stripe.ownOrderId(parse("{\"id\":\"cs_4\"}"), "dfinity") == null;
};

// The coupon of a discounted session and invoice on `2026-04-22.dahlia`
// (shapes read off the dev sandbox): a session's `discounts[].coupon`; an
// invoice's `discounts[]` expanded, the coupon under `source.coupon`;
// unexpanded, the ids say nothing; a `total_details.breakdown` entry wraps
// the discount.
do {
	let session = parse("{\"id\":\"cs_test_1\",\"amount_subtotal\":63540,\"amount_total\":0,\"discounts\":[{\"coupon\":\"wZ0EPPB2\",\"promotion_code\":null}],\"total_details\":{\"amount_discount\":63540,\"amount_shipping\":0,\"amount_tax\":0}}");
	assert Stripe.couponOf(session) == ?"wZ0EPPB2";
	let invoice = parse("{\"id\":\"in_1ULnvrDOVGLyMopdGupGKibc\",\"status\":\"paid\",\"subtotal\":12345,\"total\":0,\"discount\":null,\"discounts\":[{\"id\":\"di_1ULnvqDOVGLyMopdGhrkA3PC\",\"object\":\"discount\",\"checkout_session\":null,\"customer\":\"cus_VMWzZH7EQLKwM8\",\"customer_account\":null,\"end\":null,\"invoice\":null,\"invoice_item\":null,\"promotion_code\":null,\"source\":{\"coupon\":\"SXqyOLOF\",\"type\":\"coupon\"},\"start\":1790876290,\"subscription\":null,\"subscription_item\":null}],\"total_discount_amounts\":[{\"amount\":12345,\"discount\":\"di_1ULnvqDOVGLyMopdGhrkA3PC\"}]}");
	assert Stripe.couponOf(invoice) == ?"SXqyOLOF";
	assert Stripe.couponOf(parse("{\"discounts\":[\"di_1ULnvqDOVGLyMopdGhrkA3PC\"],\"total_discount_amounts\":[{\"amount\":12345,\"discount\":\"di_1ULnvqDOVGLyMopdGhrkA3PC\"}]}")) == null;
	let breakdown = parse("{\"discounts\":[{\"amount\":63540,\"discount\":{\"id\":\"di_1\",\"object\":\"discount\",\"promotion_code\":null,\"source\":{\"coupon\":\"wZ0EPPB2\",\"type\":\"coupon\"}}}]}");
	assert Stripe.couponOf(breakdown) == ?"wZ0EPPB2";
	assert Stripe.couponOf(parse("{\"discount\":{\"source\":{\"coupon\":{\"id\":\"cpn_obj\"},\"type\":\"coupon\"}}}")) == ?"cpn_obj";
};

// What is not JSON is refused, never a trap.
assert Json.parse("") == null;
assert Json.parse("{") == null;
assert Json.parse("{\"a\":}") == null;
assert Json.parse("{\"a\":1,}") == null;
assert Json.parse("[1,]") == null;
assert Json.parse("{\"a\":1} x") == null;
assert Json.parse("\"unterminated") == null;
assert Json.parse("\"bad \\q escape\"") == null;
assert Json.parse("\"\\ud83d\"") == null;
assert Json.parse("\"raw\ncontrol\"") == null;
assert Json.parse("01") == null;
assert Json.parse("-01") == null;
assert Json.parse("0") != null;
assert Json.parse("-0.5") != null;
assert Json.parse("10") != null;
assert Json.parse("-") == null;
assert Json.parse("1.") == null;
assert Json.parse("tru") == null;
assert Json.parse(" {\"a\": [1, 2, {\"b\": null}]} ") != null;
// Nesting past the bound is refused.
do {
	var deep = "";
	var i = 0;
	while (i < 70) { deep #= "["; i += 1 };
	i := 0;
	while (i < 70) { deep #= "]"; i += 1 };
	assert Json.parse(deep) == null;
	var ok = "";
	i := 0;
	while (i < 30) { ok #= "["; i += 1 };
	i := 0;
	while (i < 30) { ok #= "]"; i += 1 };
	assert Json.parse(ok) != null;
};

// The canonical writer: compact, keys sorted, escapes back.
do {
	let v = parse("{ \"b\" : [1, true, null, \"x\\ny\"], \"a\" : {\"d\":1, \"c\":\"é\"} }");
	assert Json.stringify(v) == "{\"a\":{\"c\":\"é\",\"d\":1},\"b\":[1,true,null,\"x\\ny\"]}";
	// Control characters come out as four hex digits, and read back.
	let control = #str(Char.toText(Nat32.toChar(0x10)) # Char.toText(Nat32.toChar(0x0b)) # Char.toText(Nat32.toChar(0x1f)));
	assert Json.stringify(control) == "\"\\u0010\\u000b\\u001f\"";
	assert Json.parse(Json.stringify(control)) == ?control;
	// Two spellings of one document, one output.
	assert Json.stringify(parse("{\"a\":1,\"b\":2}")) == Json.stringify(parse("{ \"b\":2 , \"a\":1 }"));
	// A round trip through the writer is a fixed point: the keys come out
	// sorted, so the second writing equals the first.
	assert Json.stringify(parse(Json.stringify(session))) == Json.stringify(session);
};

// Who paid, and what with, off the reads that confirm a payment. Nothing is
// guessed: a field Stripe is silent on comes back null.
do {
	let paid = parse(
		"{\"id\":\"cs_1\",\"object\":\"checkout.session\",\"customer_details\":{\"email\":\"alice@example.com\",\"name\":\"Alice\"}," #
		"\"payment_intent\":{\"id\":\"pi_1\",\"latest_charge\":{\"id\":\"ch_1\",\"receipt_url\":\"https://pay.stripe.com/receipts/r1\"," #
		"\"payment_method_details\":{\"type\":\"card\",\"card\":{\"brand\":\"visa\",\"last4\":\"4242\",\"country\":\"CH\",\"exp_month\":12}}}}}"
	);
	assert Stripe.sessionEmail(paid) == ?"alice@example.com";
	let card = Stripe.sessionCard(paid);
	assert card.brand == ?"visa" and card.last4 == ?"4242" and card.country == ?"CH";

	// A page a code made free: no payment intent at all, so no card and no
	// email beyond what Checkout collected.
	let free = parse("{\"id\":\"cs_2\",\"object\":\"checkout.session\",\"customer_details\":{\"email\":null},\"payment_intent\":null}");
	assert Stripe.sessionEmail(free) == null;
	assert Stripe.sessionCard(free) == Stripe.NO_CARD;
	assert Stripe.sessionCard(parse("{\"id\":\"cs_3\"}")) == Stripe.NO_CARD;

	// A charge whose details Stripe only half fills: each field stands alone.
	let partial = parse(
		"{\"id\":\"cs_4\",\"payment_intent\":{\"id\":\"pi_2\",\"latest_charge\":{\"id\":\"ch_2\"," #
		"\"payment_method_details\":{\"type\":\"card\",\"card\":{\"brand\":\"amex\",\"last4\":null}}}}}"
	);
	let half = Stripe.sessionCard(partial);
	assert half.brand == ?"amex" and half.last4 == null and half.country == null;

	// An invoice names its recipient; its charge is out of reach of a read
	// that already expands four levels, so no card is recorded from one.
	let invoice = parse("{\"id\":\"in_1\",\"object\":\"invoice\",\"status\":\"paid\",\"customer_email\":\"bob@example.com\"}");
	assert Stripe.invoiceEmail(invoice) == ?"bob@example.com";
	assert Stripe.invoiceEmail(parse("{\"id\":\"in_2\",\"object\":\"invoice\"}")) == null;
};

Debug.print("PAYMENT PROCESSOR JSON OK");
