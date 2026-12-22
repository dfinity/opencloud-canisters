/// Pins the consensus transform: two nodes that asked Stripe the same thing
/// and were answered differently — another header set, another key order,
/// fields neither of them is read for, an expanded sub-object that moved on
/// or came as a bare id — write the **same bytes**, and those bytes still
/// carry everything the confirmation, the decline ladder and the dashboard
/// read. A replicated outcall is only delivered when every node's transform
/// output matches, so this is what makes a Stripe read land at all.
///
/// The PocketIC suite cannot see this: its fake answers every node from one
/// deterministic body. Driven by `payment_processor_rules_tests` through
/// `moc -r`.

import Debug "mo:core/Debug";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import Http "../src/Http";
import Json "../src/Json";
import Stripe "../src/Stripe";

// --- helpers ------------------------------------------------------------------

/// An answer as one node received it: Stripe's headers carry a request id, so
/// no two nodes ever see the same set.
func answer(status : Nat, requestId : Text, text : Text) : Http.ResponsePayload = {
	status;
	headers = [
		{ name = "request-id"; value = requestId },
		{ name = "stripe-should-retry"; value = "false" },
		{ name = "date"; value = "Thu, 16 Oct 2026 07:20:" # requestId # " GMT" }
	];
	body = Text.encodeUtf8(text);
};

/// Whether the two bodies are the same document key for key — what the
/// transform compared before it projected. Every pair below has to fail this:
/// a pair that passes it would have reached consensus on `v0.18.2` too, and
/// would prove nothing.
func differ(a : Text, b : Text) : Bool {
	let ?one = Json.parse(a) else Runtime.trap("a test body is not JSON");
	let ?two = Json.parse(b) else Runtime.trap("a test body is not JSON");
	Json.stringify(one) != Json.stringify(two);
};

func agree(shape : Http.Shape, a : Text, b : Text) : Bool {
	assert differ(a, b);
	let one = Http.canonical(shape, answer(200, "01", a));
	let two = Http.canonical(shape, answer(200, "27", b));
	one.status == two.status and one.headers.size() == 0 and two.headers.size() == 0 and one.body == two.body;
};

/// What the nodes agreed on, read back as the canister reads it.
func agreed(shape : Http.Shape, text : Text) : Json.Value {
	let response = Http.canonical(shape, answer(200, "01", text));
	// Never larger than what it was given: every field is dropped, kept, or
	// replaced by the id it carried.
	assert response.body.size() <= Text.encodeUtf8(text).size();
	let #ok json = Stripe.read(response) else Runtime.trap("the transform's own output is not readable: " # debug_show (Text.decodeUtf8(response.body)));
	json;
};

// --- the shape travels in the context -------------------------------------------

for (shape in [#sessionCreated, #session, #invoice, #paymentIntent, #customer, #promotionCodes, #promotionCatalogue, #charge, #dispute, #refund, #portal, #ack].vals()) {
	assert Http.shapeOf(Http.shapeContext(shape)) == shape;
};
// A context this version does not know (an outcall an upgrade left in flight)
// keeps the id alone, which moves no money.
assert Http.shapeOf(Text.encodeUtf8("invoice.v9")) == #ack;
assert Http.shapeOf("") == #ack;

// --- a free page, the order that hung in production ------------------------------

// A $0 page completes with no payment intent, and Stripe fills its invoice in
// afterwards: `status`, `status_transitions`, `webhooks_delivered_at`,
// `attempt_count`, `amount_paid` and the coupon's `times_redeemed` all move
// under a read, and none of them is read here.
let freeA = "{" #
"\"id\":\"cs_live_a1\",\"object\":\"checkout.session\",\"created\":1760000000,\"livemode\":true," #
"\"expires_at\":1760003600,\"url\":null,\"recovered_from\":null," #
"\"mode\":\"payment\",\"status\":\"complete\",\"payment_status\":\"no_payment_required\"," #
"\"amount_subtotal\":12345,\"amount_total\":0,\"currency\":\"usd\"," #
"\"customer\":\"cus_1\",\"client_reference_id\":\"order-1\",\"payment_intent\":null," #
"\"customer_details\":{\"email\":\"buyer@example.com\",\"address\":{\"country\":\"CH\"},\"tax_exempt\":\"none\"}," #
"\"invoice\":{\"id\":\"in_1\",\"object\":\"invoice\",\"status\":\"open\",\"amount_paid\":0," #
"\"hosted_invoice_url\":\"https://invoice.stripe.com/i/in_1\",\"invoice_pdf\":null," #
"\"webhooks_delivered_at\":null,\"attempt_count\":0,\"status_transitions\":{\"paid_at\":null}}," #
"\"total_details\":{\"amount_discount\":12345,\"amount_shipping\":0,\"amount_tax\":0}," #
"\"discounts\":[{\"coupon\":{\"id\":\"co_1\",\"object\":\"coupon\",\"valid\":true,\"times_redeemed\":41}," #
"\"promotion_code\":{\"id\":\"promo_1\",\"object\":\"promotion_code\",\"times_redeemed\":41," #
"\"promotion\":{\"type\":\"coupon\",\"coupon\":{\"id\":\"co_1\",\"times_redeemed\":41}}}}]," #
"\"metadata\":{\"order_id\":\"order-1\",\"processor\":\"dfinity\",\"cycles\":\"73015091500060\"," #
"\"cycles_per_usd\":\"733249414000\",\"memo\":\"a1b2\"}}";

// The same session a moment later, off another of Stripe's replicas: the keys
// come in another order, the invoice has moved on, the coupon has been
// redeemed again, and the discount's coupon came as a bare id rather than
// expanded.
let freeB = "{" #
"\"metadata\":{\"memo\":\"a1b2\",\"cycles_per_usd\":\"733249414000\",\"cycles\":\"73015091500060\"," #
"\"processor\":\"dfinity\",\"order_id\":\"order-1\"}," #
"\"payment_status\":\"no_payment_required\",\"status\":\"complete\",\"mode\":\"payment\"," #
"\"discounts\":[{\"coupon\":\"co_1\",\"promotion_code\":{\"id\":\"promo_1\",\"times_redeemed\":42," #
"\"promotion\":{\"coupon\":{\"id\":\"co_1\",\"times_redeemed\":42,\"valid\":true}}}}]," #
"\"total_details\":{\"amount_tax\":0,\"amount_discount\":12345,\"amount_shipping\":0}," #
"\"invoice\":{\"number\":\"B1C2D3-0001\",\"status\":\"paid\",\"amount_paid\":12345," #
"\"hosted_invoice_url\":\"https://invoice.stripe.com/i/in_1\",\"object\":\"invoice\",\"id\":\"in_1\"," #
"\"invoice_pdf\":\"https://invoice.stripe.com/i/in_1/pdf\",\"webhooks_delivered_at\":1760000012," #
"\"attempt_count\":1,\"status_transitions\":{\"paid_at\":1760000011}}," #
"\"customer_details\":{\"tax_ids\":[],\"email\":\"buyer@example.com\",\"name\":null}," #
"\"customer\":\"cus_1\",\"currency\":\"usd\",\"amount_total\":0,\"amount_subtotal\":12345," #
"\"payment_intent\":null,\"client_reference_id\":\"order-1\",\"object\":\"checkout.session\"," #
"\"id\":\"cs_live_a1\",\"created\":1760000000,\"livemode\":true}";

assert agree(#session, freeA, freeB);

do {
	let s = agreed(#session, freeA);
	// What `readSession` reads, and what the order records off it.
	assert Json.text(s, ["id"]) == ?"cs_live_a1";
	assert Json.text(s, ["mode"]) == ?"payment";
	assert Json.text(s, ["payment_status"]) == ?"no_payment_required";
	assert Json.text(s, ["status"]) == ?"complete";
	assert Json.nat(s, ["amount_subtotal"]) == ?12_345;
	assert Json.nat(s, ["amount_total"]) == ?0;
	assert Json.nat(s, ["total_details", "amount_discount"]) == ?12_345;
	assert Json.text(s, ["currency"]) == ?"usd";
	assert Json.idOrObjectId(s, ["customer"]) == ?"cus_1";
	assert Json.idOrObjectId(s, ["invoice"]) == ?"in_1";
	assert Json.text(s, ["invoice", "hosted_invoice_url"]) == ?"https://invoice.stripe.com/i/in_1";
	assert Stripe.sessionEmail(s) == ?"buyer@example.com";
	assert Stripe.couponOf(s) == ?"co_1";
	// The stamp that says whose order it is, and what the dashboard reconciles.
	assert Stripe.ownOrderId(s, "dfinity") == ?"order-1";
	assert Stripe.ownOrderId(s, "processor2") == null;
	assert Stripe.metadataValue(s, "cycles") == ?"73015091500060";
	assert Stripe.metadataValue(s, "cycles_per_usd") == ?"733249414000";
	assert Stripe.metadataValue(s, "memo") == ?"a1b2";
	// What is not read is not there — so it cannot break the round.
	assert Json.get(s, ["created"]) == null;
	assert Json.get(s, ["livemode"]) == null;
	assert Json.get(s, ["expires_at"]) == null;
	assert Json.get(s, ["invoice", "status"]) == null;
	assert Json.get(s, ["invoice", "webhooks_delivered_at"]) == null;
	assert Json.get(s, ["discounts", "0", "promotion_code", "times_redeemed"]) == null;
};

// --- a page paid by card ----------------------------------------------------------

let cardA = "{" #
"\"id\":\"cs_live_b2\",\"object\":\"checkout.session\",\"mode\":\"payment\",\"status\":\"complete\"," #
"\"payment_status\":\"paid\",\"amount_subtotal\":12345,\"amount_total\":12345,\"currency\":\"usd\"," #
"\"customer\":\"cus_1\",\"customer_details\":{\"email\":\"buyer@example.com\"}," #
"\"total_details\":{\"amount_discount\":0},\"discounts\":[],\"invoice\":\"in_2\"," #
"\"payment_intent\":{\"id\":\"pi_1\",\"object\":\"payment_intent\",\"status\":\"succeeded\"," #
"\"amount_received\":12345,\"client_secret\":\"pi_1_secret_one\",\"last_payment_error\":null," #
"\"payment_method\":{\"id\":\"pm_1\",\"object\":\"payment_method\",\"customer\":\"cus_1\"," #
"\"created\":1760000000,\"card\":{\"brand\":\"visa\",\"last4\":\"4242\",\"checks\":{\"cvc_check\":null}}}," #
"\"latest_charge\":{\"id\":\"ch_1\",\"object\":\"charge\",\"balance_transaction\":null," #
"\"receipt_url\":\"https://pay.stripe.com/receipts/r1\",\"outcome\":{\"risk_score\":12}," #
"\"payment_method_details\":{\"type\":\"card\",\"card\":{\"brand\":\"visa\",\"last4\":\"4242\"," #
"\"country\":\"CH\",\"three_d_secure\":null}}}}," #
"\"metadata\":{\"order_id\":\"order-2\",\"processor\":\"dfinity\"}}";

// A moment on: the charge has its balance transaction, the risk score was
// scored, and the payment method came back as a bare id.
let cardB = "{" #
"\"id\":\"cs_live_b2\",\"object\":\"checkout.session\",\"mode\":\"payment\",\"status\":\"complete\"," #
"\"payment_status\":\"paid\",\"amount_subtotal\":12345,\"amount_total\":12345,\"currency\":\"usd\"," #
"\"customer\":{\"id\":\"cus_1\",\"object\":\"customer\",\"balance\":0}," #
"\"customer_details\":{\"email\":\"buyer@example.com\"}," #
"\"total_details\":{\"amount_discount\":0},\"discounts\":[],\"invoice\":\"in_2\"," #
"\"payment_intent\":{\"id\":\"pi_1\",\"object\":\"payment_intent\",\"status\":\"succeeded\"," #
"\"amount_received\":12345,\"client_secret\":\"pi_1_secret_one\"," #
"\"payment_method\":{\"id\":\"pm_1\",\"customer\":{\"id\":\"cus_1\",\"object\":\"customer\"}," #
"\"created\":1760000001,\"card\":{\"brand\":\"visa\",\"last4\":\"4242\",\"wallet\":null}}," #
"\"latest_charge\":{\"id\":\"ch_1\",\"balance_transaction\":\"txn_1\",\"outcome\":{\"risk_score\":34}," #
"\"receipt_url\":\"https://pay.stripe.com/receipts/r1\"," #
"\"payment_method_details\":{\"card\":{\"last4\":\"4242\",\"brand\":\"visa\",\"country\":\"CH\"}}}}," #
"\"metadata\":{\"processor\":\"dfinity\",\"order_id\":\"order-2\"}}";

assert agree(#session, cardA, cardB);

do {
	let s = agreed(#session, cardA);
	assert Json.idOrObjectId(s, ["payment_intent"]) == ?"pi_1";
	assert Json.idOrObjectId(s, ["payment_intent", "payment_method"]) == ?"pm_1";
	// Whether the card sits on the payer's own customer is what saves it.
	assert Json.idOrObjectId(s, ["payment_intent", "payment_method", "customer"]) == ?"cus_1";
	assert Json.text(s, ["payment_intent", "latest_charge", "receipt_url"]) == ?"https://pay.stripe.com/receipts/r1";
	let card = Stripe.sessionCard(s);
	assert card.brand == ?"visa" and card.last4 == ?"4242" and card.country == ?"CH";
	// The intent's own status is read: `requires_capture` is a card only
	// authorized, which the session's own fields do not tell from one paid.
	assert Json.text(s, ["payment_intent", "status"]) == ?"succeeded";
	assert Json.get(s, ["payment_intent", "latest_charge", "balance_transaction"]) == null;
	assert Json.get(s, ["payment_intent", "latest_charge", "outcome"]) == null;
};

// --- a setup page that saved a card -----------------------------------------------

let setupA = "{" #
"\"id\":\"cs_live_s1\",\"object\":\"checkout.session\",\"mode\":\"setup\",\"status\":\"complete\"," #
"\"payment_status\":\"no_payment_required\",\"amount_subtotal\":null,\"amount_total\":null,\"currency\":\"usd\"," #
"\"customer\":\"cus_1\",\"customer_details\":{\"email\":\"buyer@example.com\"},\"payment_intent\":null," #
"\"setup_intent\":{\"id\":\"seti_1\",\"object\":\"setup_intent\",\"status\":\"succeeded\"," #
"\"client_secret\":\"seti_1_secret_one\",\"created\":1760000000," #
"\"payment_method\":{\"id\":\"pm_1\",\"object\":\"payment_method\",\"customer\":\"cus_1\"," #
"\"card\":{\"brand\":\"visa\",\"last4\":\"4242\",\"country\":\"CH\",\"checks\":{\"cvc_check\":\"pass\"}}}}," #
"\"metadata\":{\"order_id\":\"order-4\",\"processor\":\"dfinity\"}}";

// The same read off another replica: the secret and the card's checks differ,
// and the customer came back expanded.
let setupB = "{" #
"\"id\":\"cs_live_s1\",\"object\":\"checkout.session\",\"mode\":\"setup\",\"status\":\"complete\"," #
"\"payment_status\":\"no_payment_required\",\"amount_subtotal\":null,\"amount_total\":null,\"currency\":\"usd\"," #
"\"customer\":\"cus_1\",\"customer_details\":{\"email\":\"buyer@example.com\"},\"payment_intent\":null," #
"\"setup_intent\":{\"id\":\"seti_1\",\"object\":\"setup_intent\",\"status\":\"succeeded\"," #
"\"client_secret\":\"seti_1_secret_two\",\"created\":1760000000," #
"\"payment_method\":{\"id\":\"pm_1\",\"customer\":{\"id\":\"cus_1\",\"object\":\"customer\"}," #
"\"card\":{\"last4\":\"4242\",\"brand\":\"visa\",\"country\":\"CH\",\"checks\":null}}}," #
"\"metadata\":{\"processor\":\"dfinity\",\"order_id\":\"order-4\"}}";

assert agree(#session, setupA, setupB);

do {
	let s = agreed(#session, setupA);
	assert Stripe.isSetupSession(s);
	assert Json.text(s, ["setup_intent", "status"]) == ?"succeeded";
	assert Json.idOrObjectId(s, ["setup_intent", "payment_method"]) == ?"pm_1";
	assert Json.idOrObjectId(s, ["setup_intent", "payment_method", "customer"]) == ?"cus_1";
	let card = Stripe.setupCard(s);
	assert card.brand == ?"visa" and card.last4 == ?"4242" and card.country == ?"CH";
	assert Json.get(s, ["setup_intent", "client_secret"]) == null;
	assert not Stripe.isSetupSession(agreed(#session, cardA));
};

// A page whose async payment failed: the decline the order records.
let asyncFailed = "{\"id\":\"cs_live_c3\",\"mode\":\"payment\",\"status\":\"open\",\"payment_status\":\"unpaid\"," #
"\"payment_intent\":{\"id\":\"pi_2\",\"status\":\"requires_payment_method\",\"created\":1760000000," #
"\"last_payment_error\":{\"type\":\"card_error\",\"code\":\"card_declined\",\"decline_code\":\"insufficient_funds\"," #
"\"advice_code\":\"try_again_later\",\"message\":\"Your card has insufficient funds.\",\"charge\":\"ch_9\"}}," #
"\"metadata\":{\"order_id\":\"order-3\",\"processor\":\"dfinity\"}}";

do {
	let s = agreed(#session, asyncFailed);
	let ?intent = Json.get(s, ["payment_intent"]) else Runtime.trap("no intent");
	assert Stripe.declineOf(intent) == ?("insufficient_funds", ?"try_again_later");
};

// --- the page's url is read of the write, never of a read -------------------------

// Checkout's url carries a per-request fragment, so two nodes reading one
// session back need not see the same one. Nothing reads it there, and the
// transform does not keep it. The answer to the write does carry it — Stripe
// replays that one from its idempotency record, the same bytes to every node.
let openA = "{\"id\":\"cs_live_d4\",\"object\":\"checkout.session\",\"status\":\"open\"," #
"\"url\":\"https://checkout.stripe.com/c/pay/cs_live_d4#fidOne\",\"created\":1760000000}";
let openB = "{\"id\":\"cs_live_d4\",\"object\":\"checkout.session\",\"status\":\"open\"," #
"\"url\":\"https://checkout.stripe.com/c/pay/cs_live_d4#fidTwo\",\"created\":1760000111}";

assert agree(#session, openA, openB);
assert not agree(#sessionCreated, openA, openB);
do {
	let made = agreed(#sessionCreated, openA);
	assert Json.text(made, ["id"]) == ?"cs_live_d4";
	assert Json.text(made, ["url"]) == ?"https://checkout.stripe.com/c/pay/cs_live_d4#fidOne";
	assert Json.get(made, ["created"]) == null;
};

// --- a charge on a saved card: its payment intent -----------------------------------

let intentA = "{" #
"\"id\":\"pi_3\",\"object\":\"payment_intent\",\"status\":\"succeeded\",\"amount\":10000,\"amount_received\":10000," #
"\"currency\":\"usd\",\"customer\":\"cus_1\",\"payment_method\":\"pm_1\",\"created\":1760000000,\"client_secret\":\"pi_3_secret_x\"," #
"\"last_payment_error\":null,\"livemode\":true,\"next_action\":null," #
"\"latest_charge\":{\"id\":\"ch_3\",\"object\":\"charge\",\"created\":1760000001,\"receipt_url\":\"https://pay.stripe.com/receipts/r3\"," #
"\"balance_transaction\":\"txn_1\",\"payment_method_details\":{\"type\":\"card\",\"card\":{\"brand\":\"visa\",\"last4\":\"4242\",\"country\":\"CH\",\"network_transaction_id\":\"n1\"}}}," #
"\"metadata\":{\"order_id\":\"order-4\",\"processor\":\"dfinity\",\"memo\":\"c3d4\"}}";

let intentB = "{" #
"\"metadata\":{\"memo\":\"c3d4\",\"processor\":\"dfinity\",\"order_id\":\"order-4\"}," #
"\"latest_charge\":{\"payment_method_details\":{\"card\":{\"network_transaction_id\":\"n2\",\"country\":\"CH\",\"last4\":\"4242\",\"brand\":\"visa\"},\"type\":\"card\"}," #
"\"balance_transaction\":null,\"receipt_url\":\"https://pay.stripe.com/receipts/r3\",\"created\":1760000001,\"object\":\"charge\",\"id\":\"ch_3\"}," #
"\"payment_method\":{\"id\":\"pm_1\",\"object\":\"payment_method\"},\"customer\":{\"id\":\"cus_1\",\"object\":\"customer\"}," #
"\"client_secret\":\"pi_3_secret_x\",\"currency\":\"usd\",\"amount_received\":10000,\"amount\":10000," #
"\"status\":\"succeeded\",\"object\":\"payment_intent\",\"id\":\"pi_3\"}";

assert agree(#paymentIntent, intentA, intentB);

do {
	let pi = agreed(#paymentIntent, intentA);
	assert Json.text(pi, ["id"]) == ?"pi_3";
	assert Json.text(pi, ["status"]) == ?"succeeded";
	assert Json.nat(pi, ["amount"]) == ?10_000 and Json.nat(pi, ["amount_received"]) == ?10_000;
	assert Json.idOrObjectId(pi, ["customer"]) == ?"cus_1";
	assert Json.idOrObjectId(pi, ["payment_method"]) == ?"pm_1";
	assert Json.text(pi, ["latest_charge", "receipt_url"]) == ?"https://pay.stripe.com/receipts/r3";
	assert Json.text(pi, ["latest_charge", "payment_method_details", "card", "country"]) == ?"CH";
	assert Stripe.ownOrderId(pi, "dfinity") == ?"order-4";
	// Never the secret the browser would confirm it with.
	assert Json.get(pi, ["client_secret"]) == null;
	assert Json.get(pi, ["created"]) == null;
};

// A charge the bank wants the cardholder for, answered as an error with the
// payment intent in it.
let authError = "{\"error\":{\"type\":\"card_error\",\"code\":\"authentication_required\"," #
"\"decline_code\":\"authentication_required\",\"message\":\"This payment requires authentication.\",\"request_log_url\":\"https://dashboard.stripe.com/r\"," #
"\"payment_intent\":{\"id\":\"pi_4\",\"status\":\"requires_payment_method\",\"payment_method\":null,\"client_secret\":\"s\"," #
"\"last_payment_error\":{\"code\":\"authentication_required\",\"decline_code\":\"authentication_required\"," #
"\"payment_method\":{\"id\":\"pm_4\",\"object\":\"payment_method\",\"type\":\"card\"}}}}}";

do {
	let #err(#api e) = Stripe.read(Http.canonical(#paymentIntent, answer(402, "01", authError))) else Runtime.trap("a 402 is Stripe's error");
	assert Stripe.declineOfError(e) == ("authentication_required", null);
	let ?intent = e.payment_intent else Runtime.trap("the error carries its payment intent");
	assert Json.idOrObjectId(intent, []) == ?"pi_4";
	// The card it was tried on: the one its failure names.
	assert Stripe.attemptedMethod(intent) == ?"pm_4";
};

// The record invoice a charge gets after it: what is read of the answer to
// its last call is its page.
do {
	let i = agreed(
		#invoice,
		"{\"id\":\"in_5\",\"object\":\"invoice\",\"status\":\"paid\",\"number\":\"A-0001\",\"created\":1," #
		"\"hosted_invoice_url\":\"https://invoice.stripe.com/i/in_5\",\"metadata\":{\"order_id\":\"order-6\",\"processor\":\"dfinity\",\"record\":\"true\"}}"
	);
	assert Json.text(i, ["hosted_invoice_url"]) == ?"https://invoice.stripe.com/i/in_5";
	assert Stripe.metadataValue(i, Stripe.META_RECORD) == ?"true";
	assert Json.get(i, ["created"]) == null;
};

// --- customers and cards ------------------------------------------------------------

// The customer read with its default expanded, as `readSavedMethod` reads
// it: one call names the card and labels it. What moves under a read
// (`created`, a balance, the card's checks, a wallet's dynamic digits) is
// not kept, so two nodes that read the same card agree.
let customerA = "{\"id\":\"cus_1\",\"object\":\"customer\",\"balance\":0,\"created\":1760000000," #
"\"next_invoice_sequence\":3,\"default_source\":null,\"livemode\":true," #
"\"invoice_settings\":{\"footer\":null,\"default_payment_method\":{\"id\":\"pm_1\",\"object\":\"payment_method\",\"type\":\"card\"," #
"\"customer\":\"cus_1\",\"created\":1760000000,\"allow_redisplay\":\"unspecified\"," #
"\"card\":{\"brand\":\"visa\",\"last4\":\"4242\",\"exp_month\":12,\"exp_year\":2030," #
"\"wallet\":{\"type\":\"apple_pay\",\"dynamic_last4\":\"0001\"},\"checks\":{\"cvc_check\":\"pass\"}}}}}";
let customerB = "{\"invoice_settings\":{\"default_payment_method\":{\"card\":{\"checks\":{\"cvc_check\":null}," #
"\"wallet\":{\"dynamic_last4\":\"0002\",\"type\":\"apple_pay\"},\"exp_year\":2030,\"exp_month\":12,\"last4\":\"4242\",\"brand\":\"visa\"}," #
"\"created\":1760000009,\"customer\":\"cus_1\",\"type\":\"card\",\"object\":\"payment_method\",\"id\":\"pm_1\"},\"custom_fields\":null}," #
"\"next_invoice_sequence\":9,\"balance\":-100,\"created\":1760000000,\"object\":\"customer\"," #
"\"default_source\":null,\"id\":\"cus_1\",\"livemode\":true}";

assert agree(#customer, customerA, customerB);

do {
	let c = agreed(#customer, customerA);
	assert Stripe.defaultMethodOf(c) == ?"pm_1";
	assert not Stripe.hasNoDefault(c);
	assert Json.get(c, ["balance"]) == null;
	let ?pm = Stripe.defaultMethodObject(c) else Runtime.trap("the default came expanded");
	let ?summary = Stripe.methodSummary(pm) else Runtime.trap("not a card");
	assert summary.id == "pm_1" and summary.brand == "visa" and summary.last4 == ?"4242";
	assert summary.exp_month == ?12 and summary.exp_year == ?2030 and summary.wallet == ?"apple_pay";
	assert Stripe.customerOfMethod(pm) == ?"cus_1";
	assert Json.get(pm, ["created"]) == null;
	// Written by id (a customer made or updated here), it is still the id.
	let byId = agreed(#customer, "{\"id\":\"cus_1\",\"invoice_settings\":{\"default_payment_method\":\"pm_1\"}}");
	assert Stripe.defaultMethodOf(byId) == ?"pm_1";
	assert Stripe.defaultMethodObject(byId) == null;
};

do {
	// No default of any kind: what `setDefaultIfNone` turns on.
	let c = agreed(
		#customer,
		"{\"id\":\"cus_2\",\"object\":\"customer\",\"default_source\":null," #
		"\"invoice_settings\":{\"default_payment_method\":null},\"balance\":0,\"created\":1}"
	);
	assert Stripe.defaultMethodOf(c) == null and Stripe.hasNoDefault(c);
	// A legacy source still counts as a default set.
	let legacy = agreed(
		#customer,
		"{\"id\":\"cus_3\",\"default_source\":\"card_1\"," #
		"\"invoice_settings\":{\"default_payment_method\":null}}"
	);
	assert not Stripe.hasNoDefault(legacy);
	// A deleted customer has no card to charge.
	let gone = agreed(#customer, "{\"id\":\"cus_4\",\"object\":\"customer\",\"deleted\":true}");
	assert Stripe.defaultMethodOf(gone) == null and not Stripe.hasNoDefault(gone);
};

// The customer's discount, on the same read, its coupon expanded where
// `2026-04-22.dahlia` puts it (`discount.source.coupon`): what Stripe takes
// off a top-up's invoice. The coupon's `times_redeemed` moves as other
// customers redeem it, and its `valid` turns false once it can be redeemed
// no more — a discount applied stays applied — so neither is kept.
let couponedA = "{\"id\":\"cus_5\",\"object\":\"customer\",\"balance\":0,\"created\":1760000000," #
"\"invoice_settings\":{\"default_payment_method\":null},\"default_source\":null," #
"\"discount\":{\"id\":\"di_5\",\"object\":\"discount\",\"checkout_session\":null,\"customer\":\"cus_5\",\"customer_account\":null," #
"\"end\":1792800000,\"invoice\":null,\"invoice_item\":null,\"promotion_code\":null,\"start\":1790208000,\"subscription\":null," #
"\"subscription_item\":null,\"source\":{\"type\":\"coupon\",\"coupon\":{\"id\":\"co_platform\",\"object\":\"coupon\"," #
"\"amount_off\":null,\"created\":1790200000,\"currency\":null,\"duration\":\"repeating\",\"duration_in_months\":3," #
"\"livemode\":true,\"max_redemptions\":null,\"metadata\":{},\"name\":\"Platform-paid\",\"percent_off\":100.0," #
"\"redeem_by\":null,\"times_redeemed\":3,\"valid\":true}}}}";
let couponedB = "{\"discount\":{\"source\":{\"coupon\":{\"valid\":false,\"times_redeemed\":4,\"redeem_by\":null," #
"\"percent_off\":100.0,\"name\":\"Platform-paid\",\"metadata\":{},\"max_redemptions\":null,\"livemode\":true," #
"\"duration_in_months\":3,\"duration\":\"repeating\",\"currency\":null,\"created\":1790200000,\"amount_off\":null," #
"\"object\":\"coupon\",\"id\":\"co_platform\"},\"type\":\"coupon\"},\"subscription_item\":null,\"subscription\":null," #
"\"start\":1790208000,\"promotion_code\":null,\"invoice_item\":null,\"invoice\":null,\"end\":1792800000," #
"\"customer_account\":null,\"customer\":\"cus_5\",\"checkout_session\":null,\"object\":\"discount\",\"id\":\"di_5\"}," #
"\"default_source\":null,\"invoice_settings\":{\"default_payment_method\":null},\"created\":1760000000,\"balance\":-100," #
"\"object\":\"customer\",\"id\":\"cus_5\"}";

assert agree(#customer, couponedA, couponedB);

do {
	let c = agreed(#customer, couponedA);
	assert Json.get(c, ["discount", "start"]) == null;
	assert Json.get(c, ["discount", "source", "coupon", "times_redeemed"]) == null;
	assert Json.get(c, ["discount", "source", "coupon", "valid"]) == null;
	let ?d = Stripe.customerDiscountOf(c, "cus_5", 7) else Runtime.trap("the discount came with its coupon");
	assert d.customer == "cus_5" and d.id == "di_5" and d.coupon == "co_platform" and d.name == ?"Platform-paid";
	assert d.off == #percent_bp(10_000) and d.duration == #repeating and d.duration_in_months == ?3;
	assert d.end == ?(1_792_800_000_000_000_000 : Int64);
	assert d.used_by == null and d.read_at == 7;
	// The card read on it is untouched.
	assert Stripe.hasNoDefault(c);

	// An amount off, in its currency; a `once` coupon has no end.
	let amount = agreed(
		#customer,
		"{\"id\":\"cus_6\",\"discount\":{\"id\":\"di_6\",\"end\":null,\"source\":{\"type\":\"coupon\"," #
		"\"coupon\":{\"id\":\"co_ten\",\"amount_off\":1000,\"currency\":\"USD\",\"duration\":\"once\",\"duration_in_months\":null,\"name\":null,\"percent_off\":null}}}}"
	);
	let ?ten = Stripe.customerDiscountOf(amount, "cus_6", 0) else Runtime.trap("an amount off");
	assert ten.off == #amount({ cents = 1_000; currency = "usd" }) and ten.duration == #once and ten.end == null and ten.name == null;

	// Before `2026-04-22.dahlia` the coupon sat on the discount itself.
	let legacy = agreed(
		#customer,
		"{\"id\":\"cus_7\",\"discount\":{\"id\":\"di_7\",\"end\":null,\"coupon\":{\"id\":\"co_7\",\"percent_off\":12.5,\"duration\":\"forever\",\"times_redeemed\":1}}}"
	);
	let ?old = Stripe.customerDiscountOf(legacy, "cus_7", 0) else Runtime.trap("the coupon where it used to be");
	assert old.coupon == "co_7" and old.off == #percent_bp(1_250) and old.duration == #forever;

	// What is not known is priced as none: no discount, a coupon left as its
	// id, no terms, a duration this reader does not know, a deleted customer.
	assert Stripe.customerDiscountOf(agreed(#customer, "{\"id\":\"cus_8\",\"discount\":null}"), "cus_8", 0) == null;
	assert Stripe.customerDiscountOf(agreed(#customer, "{\"id\":\"cus_8\",\"discount\":{\"id\":\"di_8\",\"source\":{\"type\":\"coupon\",\"coupon\":\"co_8\"}}}"), "cus_8", 0) == null;
	assert Stripe.customerDiscountOf(agreed(#customer, "{\"id\":\"cus_8\",\"discount\":{\"id\":\"di_8\",\"source\":{\"coupon\":{\"id\":\"co_8\",\"duration\":\"once\"}}}}"), "cus_8", 0) == null;
	assert Stripe.customerDiscountOf(agreed(#customer, "{\"id\":\"cus_8\",\"discount\":{\"id\":\"di_8\",\"source\":{\"coupon\":{\"id\":\"co_8\",\"percent_off\":5,\"duration\":\"weekly\"}}}}"), "cus_8", 0) == null;
	assert Stripe.customerDiscountOf(agreed(#customer, "{\"id\":\"cus_8\",\"deleted\":true}"), "cus_8", 0) == null;
};

// A top-up's invoice names the discounts it took off, expanded: a
// customer's `once` coupon among them is used up.
do {
	let i = agreed(
		#invoice,
		"{\"id\":\"in_9\",\"object\":\"invoice\",\"status\":\"paid\",\"subtotal\":4378,\"total\":0," #
		"\"discounts\":[{\"id\":\"di_5\",\"object\":\"discount\",\"customer\":\"cus_5\",\"end\":null,\"start\":1790208000," #
		"\"source\":{\"coupon\":\"co_platform\",\"type\":\"coupon\"}}]," #
		"\"total_discount_amounts\":[{\"amount\":4378,\"discount\":\"di_5\"}]}"
	);
	assert Stripe.discountIdsOf(i) == ["di_5"];
	assert Stripe.couponOf(i) == ?"co_platform";
	assert Stripe.discountIdsOf(agreed(#invoice, "{\"id\":\"in_10\",\"discounts\":[]}")) == [];
	assert Stripe.discountIdsOf(agreed(#invoice, "{\"id\":\"in_11\"}")) == [];
};

// --- promotion codes ------------------------------------------------------------------

let codeA = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"promo_1\",\"object\":\"promotion_code\"," #
"\"code\":\"LAUNCH20\",\"active\":true,\"created\":1760000000,\"times_redeemed\":41,\"coupon\":null," #
"\"promotion\":{\"type\":\"coupon\",\"coupon\":{\"id\":\"co_5\",\"object\":\"coupon\",\"percent_off\":20," #
"\"amount_off\":null,\"currency\":null,\"valid\":true,\"times_redeemed\":41,\"created\":1760000000," #
"\"metadata\":{\"allow_nano\":\"true\"}}},\"restrictions\":{\"minimum_amount\":5000,\"first_time_transaction\":false}}]}";
let codeB = "{\"data\":[{\"restrictions\":{\"first_time_transaction\":false,\"minimum_amount\":5000}," #
"\"promotion\":{\"coupon\":{\"metadata\":{\"allow_nano\":\"true\"},\"created\":1760000000," #
"\"times_redeemed\":58,\"valid\":true,\"currency\":null,\"amount_off\":null,\"percent_off\":20," #
"\"object\":\"coupon\",\"id\":\"co_5\"},\"type\":\"coupon\"},\"coupon\":null,\"times_redeemed\":58," #
"\"created\":1760000000,\"active\":true,\"code\":\"LAUNCH20\",\"object\":\"promotion_code\"," #
"\"id\":\"promo_1\"}],\"has_more\":false,\"object\":\"list\"}";

assert agree(#promotionCodes, codeA, codeB);

do {
	let ?promo = Stripe.promotionCodeOf(agreed(#promotionCodes, codeA)) else Runtime.trap("no code");
	assert promo.id == "promo_1" and promo.code == "LAUNCH20" and promo.coupon == "co_5";
	// Whether the coupon came expanded is what says its terms are known, so
	// an expanded one stays an object and a bare id stays a string.
	assert promo.terms_known and promo.coupon_valid;
	assert promo.percent_bp == ?2_000 and promo.amount_off_cents == null;
	assert promo.minimum_amount_cents == ?5_000 and promo.allows_nano;
};

do {
	let unexpanded = "{\"object\":\"list\",\"data\":[{\"id\":\"promo_2\",\"code\":\"FLAT10\"," #
	"\"coupon\":\"co_6\",\"times_redeemed\":2,\"restrictions\":{\"minimum_amount\":null}}]}";
	let ?promo = Stripe.promotionCodeOf(agreed(#promotionCodes, unexpanded)) else Runtime.trap("no code");
	assert promo.coupon == "co_6" and not promo.terms_known and not promo.allows_nano;
	assert promo.minimum_amount_cents == null;
};

// The catalogue `quote` answers from: a page of every active code reads as the
// lookup reads one, with whether Stripe has more and where the next page
// starts — the page's last item, read as a code or not.
do {
	let pageA = "{\"object\":\"list\",\"has_more\":true,\"url\":\"/v1/promotion_codes\",\"data\":[" #
	"{\"id\":\"promo_1\",\"code\":\"LAUNCH20\",\"times_redeemed\":41,\"promotion\":{\"type\":\"coupon\"," #
	"\"coupon\":{\"id\":\"co_5\",\"percent_off\":20,\"valid\":true,\"times_redeemed\":41,\"metadata\":{\"allow_nano\":\"true\"}}}}," #
	"{\"id\":\"promo_9\",\"times_redeemed\":1}]}";
	let pageB = "{\"data\":[{\"promotion\":{\"coupon\":{\"metadata\":{\"allow_nano\":\"true\"},\"times_redeemed\":42," #
	"\"valid\":true,\"percent_off\":20,\"id\":\"co_5\"},\"type\":\"coupon\"},\"times_redeemed\":42,\"code\":\"LAUNCH20\"," #
	"\"id\":\"promo_1\"},{\"times_redeemed\":2,\"id\":\"promo_9\"}],\"url\":\"/v1/promotion_codes\",\"has_more\":true,\"object\":\"list\"}";
	assert agree(#promotionCatalogue, pageA, pageB);
	let page = Stripe.promotionCodesOf(agreed(#promotionCatalogue, pageA));
	assert page.codes.size() == 1 and page.codes[0].code == "LAUNCH20" and page.codes[0].allows_nano;
	assert page.next == ?"promo_9";
	let last = Stripe.promotionCodesOf(agreed(#promotionCatalogue, "{\"object\":\"list\",\"has_more\":false,\"data\":[]}"));
	assert last.codes.size() == 0 and last.next == null;
};

// --- refunds and disputes --------------------------------------------------------------

let chargeA = "{\"id\":\"ch_5\",\"object\":\"charge\",\"amount\":10000,\"amount_refunded\":10000," #
"\"balance_transaction\":\"txn_5\",\"created\":1760000000,\"outcome\":{\"risk_score\":4}," #
"\"metadata\":{},\"refunds\":{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"re_1\"," #
"\"object\":\"refund\",\"amount\":10000,\"created\":1760000010,\"status\":\"succeeded\"}]}," #
"\"payment_intent\":{\"id\":\"pi_5\",\"object\":\"payment_intent\",\"status\":\"succeeded\"," #
"\"created\":1760000000,\"metadata\":{\"order_id\":\"order-6\",\"processor\":\"dfinity\"}}}";
let chargeB = "{\"payment_intent\":{\"metadata\":{\"processor\":\"dfinity\",\"order_id\":\"order-6\"}," #
"\"created\":1760000000,\"status\":\"succeeded\",\"object\":\"payment_intent\",\"id\":\"pi_5\"}," #
"\"refunds\":{\"data\":[{\"status\":\"pending\",\"created\":1760000011,\"amount\":10000," #
"\"object\":\"refund\",\"id\":\"re_1\"}],\"has_more\":false,\"object\":\"list\"}," #
"\"metadata\":{},\"outcome\":{\"risk_score\":41},\"created\":1760000000," #
"\"balance_transaction\":\"txn_5\",\"amount_refunded\":10000,\"amount\":10000," #
"\"object\":\"charge\",\"id\":\"ch_5\"}";

assert agree(#charge, chargeA, chargeB);

do {
	let c = agreed(#charge, chargeA);
	assert Json.nat(c, ["amount_refunded"]) == ?10_000;
	let ?refunds = Json.array(c, ["refunds", "data"]) else Runtime.trap("no refunds");
	assert Json.text(refunds[0], ["id"]) == ?"re_1";
	// A charge's own order is its payment intent's stamp.
	assert Json.idOrObjectId(c, ["payment_intent"]) == ?"pi_5";
	let ?intent = Json.get(c, ["payment_intent"]) else Runtime.trap("no intent");
	assert Stripe.ownOrderId(intent, "dfinity") == ?"order-6";
	assert Json.get(c, ["balance_transaction"]) == null;
};

let disputeA = "{\"id\":\"dp_1\",\"object\":\"dispute\",\"amount\":10000,\"created\":1760000000," #
"\"status\":\"warning_needs_response\",\"evidence_details\":{\"due_by\":1760600000}," #
"\"payment_intent\":{\"id\":\"pi_6\",\"metadata\":{\"order_id\":\"order-7\",\"processor\":\"dfinity\"}}}";
let disputeB = "{\"payment_intent\":{\"metadata\":{\"processor\":\"dfinity\",\"order_id\":\"order-7\"}," #
"\"id\":\"pi_6\"},\"evidence_details\":{\"due_by\":1760600001},\"status\":\"needs_response\"," #
"\"created\":1760000000,\"amount\":10000,\"object\":\"dispute\",\"id\":\"dp_1\"}";

assert agree(#dispute, disputeA, disputeB);

do {
	let d = agreed(#dispute, disputeA);
	assert Json.text(d, ["id"]) == ?"dp_1" and Json.nat(d, ["amount"]) == ?10_000;
	let ?intent = Json.get(d, ["payment_intent"]) else Runtime.trap("no intent");
	assert Stripe.ownOrderId(intent, "dfinity") == ?"order-7";
};

do {
	let r = agreed(
		#refund,
		"{\"id\":\"re_2\",\"object\":\"refund\",\"amount\":10000," #
		"\"created\":1760000000,\"balance_transaction\":\"txn_6\",\"status\":\"succeeded\"}"
	);
	assert Json.text(r, ["id"]) == ?"re_2" and Json.nat(r, ["amount"]) == ?10_000;
	assert Json.get(r, ["status"]) == null;
};

do {
	let p = agreed(
		#portal,
		"{\"id\":\"bps_1\",\"object\":\"billing_portal.session\",\"created\":1760000000," #
		"\"url\":\"https://billing.stripe.com/p/session/live_1\",\"return_url\":\"https://console.example\"}"
	);
	assert Json.text(p, ["url"]) == ?"https://billing.stripe.com/p/session/live_1";
};

// --- errors ---------------------------------------------------------------------------

// A refused `pay`, as two nodes were answered it: the classification and the
// card it was tried on have to survive, and nothing else has to agree.
let declineA = "{\"error\":{\"type\":\"card_error\",\"code\":\"card_declined\",\"decline_code\":\"insufficient_funds\"," #
"\"advice_code\":\"try_again_later\",\"message\":\"Your card has insufficient funds.\",\"param\":\"payment_method\"," #
"\"request_log_url\":\"https://dashboard.stripe.com/logs/req_01\"," #
"\"payment_intent\":{\"id\":\"pi_7\",\"status\":\"requires_payment_method\",\"created\":1760000000," #
"\"last_payment_error\":{\"code\":\"card_declined\",\"decline_code\":\"insufficient_funds\"," #
"\"advice_code\":\"try_again_later\",\"message\":\"Your card has insufficient funds.\",\"charge\":\"ch_7\"," #
"\"payment_method\":{\"id\":\"pm_7\",\"object\":\"payment_method\",\"created\":1760000000}}}}}";
let declineB = "{\"error\":{\"payment_intent\":{\"last_payment_error\":{\"charge\":\"ch_8\",\"payment_method\":\"pm_7\"," #
"\"message\":\"Your card has insufficient funds.\",\"advice_code\":\"try_again_later\"," #
"\"decline_code\":\"insufficient_funds\",\"code\":\"card_declined\"},\"created\":1760000001," #
"\"status\":\"requires_payment_method\",\"id\":\"pi_7\"}," #
"\"request_log_url\":\"https://dashboard.stripe.com/logs/req_27\",\"param\":\"payment_method\"," #
"\"message\":\"Your card has insufficient funds.\",\"advice_code\":\"try_again_later\"," #
"\"decline_code\":\"insufficient_funds\",\"code\":\"card_declined\",\"type\":\"card_error\"}}";

do {
	let one = Http.canonical(#invoice, answer(402, "01", declineA));
	let two = Http.canonical(#invoice, answer(402, "27", declineB));
	assert one.body == two.body and one.status == 402 and one.headers.size() == 0;
	let #err(#api e) = Stripe.read(one) else Runtime.trap("not an API error");
	assert e.status == 402 and e.code == ?"card_declined" and e.decline_code == ?"insufficient_funds";
	assert e.advice_code == ?"try_again_later" and e.param == ?"payment_method";
	assert e.message == ?"Your card has insufficient funds.";
	assert Stripe.declineOfError(e) == ("insufficient_funds", ?"try_again_later");
	let ?intent = e.payment_intent else Runtime.trap("no payment intent");
	assert Stripe.attemptedMethod(intent) == ?"pm_7";
};

// A `pay` the bank wants confirmed: the intent keeps its card as its own, and
// its last error names none.
let confirmA = "{\"error\":{\"type\":\"card_error\",\"code\":\"authentication_required\",\"message\":\"Authenticate.\"," #
"\"payment_intent\":{\"id\":\"pi_9\",\"status\":\"requires_action\",\"created\":1760000000," #
"\"payment_method\":{\"id\":\"pm_9\",\"object\":\"payment_method\",\"type\":\"card\"}," #
"\"last_payment_error\":{\"code\":\"authentication_required\",\"message\":\"Authenticate.\"}}}}";
let confirmB = "{\"error\":{\"payment_intent\":{\"last_payment_error\":{\"message\":\"Authenticate.\"," #
"\"code\":\"authentication_required\"},\"payment_method\":\"pm_9\",\"created\":1760000002," #
"\"status\":\"requires_action\",\"id\":\"pi_9\"},\"message\":\"Authenticate.\"," #
"\"code\":\"authentication_required\",\"type\":\"card_error\"}}";

do {
	let one = Http.canonical(#paymentIntent, answer(402, "02", confirmA));
	let two = Http.canonical(#paymentIntent, answer(402, "29", confirmB));
	assert one.body == two.body;
	let #err(#api e) = Stripe.read(one) else Runtime.trap("not an API error");
	let ?intent = e.payment_intent else Runtime.trap("no payment intent");
	assert Stripe.attemptedMethod(intent) == ?"pm_9";
};

// A payment intent still waiting on the bank, read back: it names its card,
// and no error does.
do {
	let pi = agreed(
		#paymentIntent,
		"{\"id\":\"pi_10\",\"object\":\"payment_intent\",\"status\":\"requires_action\",\"payment_method\":\"pm_10\",\"last_payment_error\":null," #
		"\"metadata\":{\"order_id\":\"order-9\",\"processor\":\"dfinity\"}}"
	);
	assert Stripe.attemptedMethod(pi) == ?"pm_10";
	assert Stripe.declineOf(pi) == null;
};

// What is sent again under the same key, and what is final.
do {
	let api = func(status : Nat, code : ?Text) : Stripe.Failure = #api({
		status;
		code;
		decline_code = null;
		advice_code = null;
		message = null;
		param = null;
		payment_intent = null;
	});
	assert Stripe.isTransient(#retry("lock"));
	assert Stripe.isTransient(#malformed("html"));
	assert Stripe.isTransient(api(502, null));
	assert not Stripe.isTransient(api(402, ?"card_declined"));
	assert not Stripe.isTransient(api(404, ?"resource_missing"));
};

// --- lock refusals and bodies that are not Stripe's ----------------------------------

for (status in [409, 429].vals()) {
	let refused = Http.canonical(#invoice, answer(status, "01", "{\"error\":{\"code\":\"idempotency_key_in_use\"}}"));
	assert refused.status == Http.RETRY_STATUS and Http.isRetryMarker(refused.body) and refused.headers.size() == 0;
	let #err(#retry _) = Stripe.read(refused) else Runtime.trap("a lock refusal is a retry");
};

do {
	// A gateway's own page, which no two nodes need receive alike.
	let one = Http.canonical(#session, answer(502, "01", "<html><body>Bad gateway (edge-01)</body></html>"));
	let two = Http.canonical(#session, answer(502, "27", "<html><body>Bad gateway (edge-27)</body></html>"));
	assert one.body == two.body and Http.isMalformedMarker(one.body) and one.status == 502;
	let #err(#malformed _) = Stripe.read(one) else Runtime.trap("not Stripe's JSON is malformed");
	assert Stripe.isTransient(#malformed "x");
	// The marker is never read as an object: nothing is confirmed off it.
	let ok = Http.canonical(#session, { status = 200; headers = []; body = Text.encodeUtf8("not json") });
	let #err(#malformed _) = Stripe.read(ok) else Runtime.trap("a 200 that is not JSON is malformed too");
};

Debug.print("PAYMENT PROCESSOR HTTP OK");
