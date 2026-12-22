/// Pins the form bodies the Stripe client sends: percent-encoding, nested
/// keys, and the fields a customer, a Checkout page, an invoice, a payment, a
/// refund and a portal session carry — the metadata key for key (this
/// processor's stamp on every object), the order's own idempotency keys.
/// Driven by `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Form "../src/Form";
import Hex "../src/Hex";
import Orders "../src/Orders";
import Stripe "../src/Stripe";
import Types "../src/Types";

// Encoding: unreserved characters pass, everything else is percent-encoded,
// space included (Stripe takes %20).
assert Form.encodeComponent("abc-XYZ_0.9~") == "abc-XYZ_0.9~";
assert Form.encodeComponent("a b&c=d") == "a%20b%26c%3Dd";
assert Form.encodeComponent("line_items[0][quantity]") == "line_items%5B0%5D%5Bquantity%5D";
assert Form.encodeComponent("ä€") == "%C3%A4%E2%82%AC";
assert Form.encode([("a", "1"), ("b c", "x&y")]) == "a=1&b%20c=x%26y";
assert Form.encode([]) == "";
assert Form.key(["a"]) == "a";
assert Form.key(["payment_intent_data", "metadata", "order_id"]) == "payment_intent_data[metadata][order_id]";

func field(fields : [Form.Field], key : Text) : ?Text {
	for ((k, v) in fields.vals()) if (k == key) return ?v;
	null;
};

let orderId = "order-123e4567-e89b-42d3-a456-426614174000";
let payer = Principal.fromText("aaaaa-aa");
let target : Types.Target = { engine_id = "engine-1"; subscription_id = 7 };
let pageArgs : Types.OpenPageArgs = {
	order_id = orderId;
	kind = #purchase;
	target;
	payer;
	email = null;
	money = { cycles = 1_000; price_cents = 12_000; cycles_per_usd = 733_249_414_000 };
	description = "OpenCloud engine engine-1";
	promotion_code = null;
	save_card = true;
	success_url = "https://console.example/engines?paid=1";
	cancel_url = "https://console.example/engines";
	expires_at = null;
};
let order : Types.OrderRecord = {
	id = orderId;
	kind = #purchase;
	target;
	payer;
	request = #page(pageArgs);
	price_cents = 12_000;
	fee_cents = 345;
	discount_cents = 0;
	total_cents = 12_345;
	cycles = 1_000;
	cycles_per_usd = 733_249_414_000;
	memo = Orders.memo(orderId);
	state = #open;
	opened_at = 0;
	updated_at = 0;
	stripe = {
		customer = ?"cus_123";
		session = null;
		invoice = null;
		payment_intent = null;
		payment_method = null;
	};
	promotion_code_id = null;
	code_allows_nano = false;
	page_expires_at = null;
	page_url = null;
	invoice_url = null;
	receipt_url = null;
	coupon = null;
	card = null;
	card_saved = false;
	payer_email = null;
	card_brand = null;
	card_last4 = null;
	card_country = null;
	decline = null;
	invoice_stage = #none;
	funded_block = null;
	funded_at = null;
	refunds = [];
	dispute = null;
	review_reason = null;
};

// The metadata: the order, this processor's id, the kind, the engine and its
// subscription, the memo in hex, the rate, and the cycles the order delivers.
do {
	let meta = Stripe.orderMetadata(order, "dfinity");
	assert meta.size() == 8;
	assert field(meta, "order_id") == ?orderId;
	assert field(meta, "processor") == ?"dfinity";
	assert field(meta, "kind") == ?"purchase";
	assert field(meta, "engine_id") == ?"engine-1";
	assert field(meta, "subscription_id") == ?"7";
	assert field(meta, "memo") == ?Hex.encode(order.memo);
	assert field(meta, "memo") == ?"1b2a89a93726d887ee0690a2e20d73a169527c3bd8aa6f7dfa55f0950a367ffb";
	assert field(meta, "cycles_per_usd") == ?"733249414000";
	assert field(meta, "cycles") == ?"1000";
	assert Stripe.kindText(#addFunds) == "deposit";
	assert Stripe.kindText(#topup) == "auto_topup";
};

// The payer's customer: this processor's stamp and the payer, under the key the
// caller names.
do {
	let req = Stripe.createCustomer(payer, ?"a@b.c", "dfinity", "customer:dfinity:aaaaa-aa:x");
	assert req.method == #post;
	assert req.path == "/v1/customers";
	assert req.idempotency_key == ?"customer:dfinity:aaaaa-aa:x";
	assert field(req.fields, "email") == ?"a@b.c";
	assert field(req.fields, "metadata[processor]") == ?"dfinity";
	assert field(req.fields, "metadata[payer]") == ?"aaaaa-aa";
	assert field(Stripe.createCustomer(payer, null, "dfinity", "k").fields, "email") == null;
};

let args : Stripe.SessionArgs = {
	success_url = "https://console.example/engines?paid=1";
	cancel_url = "https://console.example/engines";
	customer = "cus_123";
	subtotal_cents = 12_345;
	name = "OpenCloud engine engine-1";
	detail = ?"Includes a fee of $3.45";
	promotion_code = null;
	save_card = true;
	free = false;
	expires_at = 1_700_000_000;
};

// The page: one line at the subtotal, the payer's customer, the card saved
// for later and only authorized, the metadata on the session and the payment
// intent, and the order's key. No invoice of Stripe's, which refuses one for a
// payment it does not take at once: the processor makes it after the
// capture, as a record.
do {
	let req = Stripe.createSession(order, "dfinity", args);
	assert req.method == #post;
	assert req.path == "/v1/checkout/sessions";
	assert req.idempotency_key == ?(orderId # ":session");
	assert field(req.fields, "mode") == ?"payment";
	assert field(req.fields, "customer") == ?"cus_123";
	assert field(req.fields, "customer_creation") == null;
	assert field(req.fields, "client_reference_id") == ?orderId;
	assert field(req.fields, "success_url") == ?"https://console.example/engines?paid=1";
	assert field(req.fields, "cancel_url") == ?"https://console.example/engines";
	assert field(req.fields, "expires_at") == ?"1700000000";
	assert field(req.fields, "line_items[0][quantity]") == ?"1";
	assert field(req.fields, "line_items[0][price_data][currency]") == ?"usd";
	assert field(req.fields, "line_items[0][price_data][unit_amount]") == ?"12345";
	assert field(req.fields, "line_items[0][price_data][product_data][name]") == ?"OpenCloud engine engine-1";
	assert field(req.fields, "line_items[0][price_data][product_data][description]") == ?"Includes a fee of $3.45";
	assert field(req.fields, "line_items[0][adjustable_quantity][enabled]") == null;
	assert field(req.fields, "payment_intent_data[setup_future_usage]") == ?"off_session";
	assert field(req.fields, "payment_intent_data[capture_method]") == ?"manual";
	assert field(req.fields, "invoice_creation[enabled]") == null;
	assert field(req.fields, "allow_promotion_codes") == null;
	assert field(req.fields, "discounts[0][promotion_code]") == null;
	assert field(req.fields, "metadata[order_id]") == ?orderId;
	assert field(req.fields, "metadata[processor]") == ?"dfinity";
	assert field(req.fields, "payment_intent_data[metadata][order_id]") == ?orderId;
	assert field(req.fields, "payment_intent_data[metadata][processor]") == ?"dfinity";
	assert field(req.fields, "payment_intent_data[metadata][memo]") == ?Hex.encode(order.memo);
	assert field(req.fields, "invoice_creation[invoice_data][metadata][order_id]") == null;
	assert Text.contains(Form.encode(req.fields), #text "line_items%5B0%5D%5Bprice_data%5D%5Bunit_amount%5D=12345");
};

// No card saved unless asked; a code applied as the page's discount; no fee,
// no line under the name.
do {
	let req = Stripe.createSession(order, "dfinity", { args with save_card = false; promotion_code = ?"promo_1"; detail = null });
	assert field(req.fields, "payment_intent_data[setup_future_usage]") == null;
	assert field(req.fields, "discounts[0][promotion_code]") == ?"promo_1";
	assert field(req.fields, "line_items[0][price_data][product_data][description]") == null;
};

// A page the code makes free that saves no card: the line and the code as
// any page's, but no payment intent to stamp and nothing to authorize, as
// Stripe makes none of them. Stripe makes its invoice, as nothing is taken
// later.
do {
	let req = Stripe.createSession(order, "dfinity", { args with promotion_code = ?"promo_100"; free = true; save_card = false });
	assert field(req.fields, "payment_intent_data[capture_method]") == null;
	assert field(req.fields, "line_items[0][price_data][unit_amount]") == ?"12345";
	assert field(req.fields, "discounts[0][promotion_code]") == ?"promo_100";
	assert field(req.fields, "payment_intent_data[setup_future_usage]") == null;
	assert field(req.fields, "payment_intent_data[metadata][order_id]") == null;
	assert field(req.fields, "metadata[order_id]") == ?orderId;
	assert field(req.fields, "invoice_creation[invoice_data][metadata][order_id]") == ?orderId;
};

// A page the code makes free that saves the card: Checkout in setup mode,
// which charges nothing, shows no line and takes no code (the record applies
// it), with the order's metadata on the session and its setup intent.
do {
	let req = Stripe.createSession(order, "dfinity", { args with promotion_code = ?"promo_100"; free = true });
	assert req.path == "/v1/checkout/sessions";
	assert req.idempotency_key == ?(orderId # ":session");
	assert field(req.fields, "mode") == ?"setup";
	assert field(req.fields, "currency") == ?"usd";
	assert field(req.fields, "customer") == ?"cus_123";
	assert field(req.fields, "client_reference_id") == ?orderId;
	assert field(req.fields, "expires_at") == ?"1700000000";
	assert field(req.fields, "payment_method_types[0]") == ?"card";
	assert field(req.fields, "custom_text[submit][message]") == ?Stripe.setupMessage("OpenCloud engine engine-1");
	assert field(req.fields, "line_items[0][price_data][unit_amount]") == null;
	assert field(req.fields, "discounts[0][promotion_code]") == null;
	assert field(req.fields, "invoice_creation[enabled]") == null;
	assert field(req.fields, "payment_intent_data[setup_future_usage]") == null;
	assert field(req.fields, "metadata[order_id]") == ?orderId;
	assert field(req.fields, "setup_intent_data[metadata][order_id]") == ?orderId;
	assert field(req.fields, "setup_intent_data[metadata][processor]") == ?"dfinity";
	assert field(req.fields, "setup_intent_data[metadata][memo]") == ?Hex.encode(order.memo);
};

// The session is read back with the card, its charge, a setup page's setup
// intent and card, the code's coupon and the invoice expanded.
do {
	let get = Stripe.retrieveSession("cs_1");
	assert get.method == #get;
	assert get.path == "/v1/checkout/sessions/cs_1";
	assert get.idempotency_key == null;
	assert Form.encode(get.fields) == "expand%5B%5D=payment_intent.payment_method&expand%5B%5D=payment_intent.latest_charge&expand%5B%5D=setup_intent.payment_method&expand%5B%5D=discounts.promotion_code&expand%5B%5D=invoice";
	assert Stripe.expireSession(order, "cs_1").path == "/v1/checkout/sessions/cs_1/expire";
	assert Stripe.expireSession(order, "cs_1").idempotency_key == ?(orderId # ":expire");
};

// A code is looked up by what the buyer typed, active ones only, one, with
// its coupon and the products the coupon applies to expanded.
do {
	let get = Stripe.listPromotionCodes("LAUNCH20");
	assert get.method == #get;
	assert get.path == "/v1/promotion_codes";
	assert Form.encode(get.fields) == "code=LAUNCH20&active=true&limit=1&expand%5B%5D=data.promotion.coupon&expand%5B%5D=data.promotion.coupon.applies_to";
};

// A charge goes through its invoice: a draft no one but our calls advances,
// charged automatically; a top-up takes the customer's coupon, funds added
// take none. Its line at the price and the fee; finalized; paid off-session
// on the card named, or on none. Each step under the order's own key; the
// pay's answer is the invoice, its payment intent and discounts expanded.
do {
	let topup = { order with kind = #topup; invoice_stage = #none };
	let create = Stripe.createInvoice(topup, "dfinity", "cus_123", "top-up");
	assert create.method == #post;
	assert create.path == "/v1/invoices";
	assert create.idempotency_key == ?(orderId # ":invoice");
	assert field(create.fields, "customer") == ?"cus_123";
	assert field(create.fields, "auto_advance") == ?"false";
	assert field(create.fields, "collection_method") == ?"charge_automatically";
	assert field(create.fields, "discounts") == null;
	assert field(create.fields, "metadata[kind]") == ?"auto_topup";
	assert field(create.fields, "metadata[order_id]") == ?orderId;
	let added = Stripe.createInvoice({ topup with kind = #addFunds }, "dfinity", "cus_123", "funds");
	assert field(added.fields, "discounts") == ?"";
	let item = Stripe.createInvoiceItem(topup, "dfinity", "in_1", "cus_123", "top-up");
	assert item.path == "/v1/invoiceitems";
	assert item.idempotency_key == ?(orderId # ":item");
	assert field(item.fields, "invoice") == ?"in_1";
	assert field(item.fields, "amount") == ?"12345";
	let fin = Stripe.finalizeInvoice(topup, "in_1");
	assert fin.path == "/v1/invoices/in_1/finalize";
	assert fin.idempotency_key == ?(orderId # ":finalize");
	let pay = Stripe.payInvoice(topup, "in_1", ?"pm_1");
	assert pay.path == "/v1/invoices/in_1/pay";
	assert pay.idempotency_key == ?(orderId # ":pay");
	assert field(pay.fields, "off_session") == ?"true";
	assert field(pay.fields, "payment_method") == ?"pm_1";
	assert Form.encode(pay.fields) == "off_session=true&payment_method=pm_1&expand%5B%5D=payments.data.payment.payment_intent&expand%5B%5D=discounts";
	assert field(Stripe.payInvoice(topup, "in_1", null).fields, "payment_method") == null;
	let get = Stripe.retrievePaymentIntent("pi_1");
	assert get.method == #get;
	assert get.path == "/v1/payment_intents/pi_1";
	assert Form.encode(get.fields) == "expand%5B%5D=latest_charge";
};

// Its invoice after it, as a record: a draft no one advances, stamped as a
// record; its line at the price and the fee, a page's discount on a line
// below it; paid out of band from the draft. Each key the order's own.
do {
	let charge = { order with kind = #addFunds };
	let invoice = Stripe.createRecordInvoice(charge, "dfinity", "cus_123", "funds", null);
	assert invoice.path == "/v1/invoices";
	assert invoice.idempotency_key == ?(orderId # ":record");
	assert field(invoice.fields, "customer") == ?"cus_123";
	assert field(invoice.fields, "auto_advance") == ?"false";
	assert field(invoice.fields, "collection_method") == ?"charge_automatically";
	assert field(invoice.fields, "pending_invoice_items_behavior") == ?"exclude";
	assert field(invoice.fields, "metadata[kind]") == ?"deposit";
	assert field(invoice.fields, "metadata[order_id]") == ?orderId;
	assert field(invoice.fields, "metadata[record]") == ?"true";
	assert field(invoice.fields, "discounts") == ?"";
	let line = Stripe.createRecordLine(charge, "dfinity", "in_1", "cus_123", "funds");
	assert line.path == "/v1/invoiceitems";
	assert line.idempotency_key == ?(orderId # ":record-line");
	assert field(line.fields, "invoice") == ?"in_1";
	assert field(line.fields, "amount") == ?"12345";
	let discount = Stripe.createRecordDiscountLine(charge, "dfinity", "in_1", "cus_123", 2345);
	assert discount.path == "/v1/invoiceitems";
	assert discount.idempotency_key == ?(orderId # ":record-discount");
	assert field(discount.fields, "invoice") == ?"in_1";
	assert field(discount.fields, "amount") == ?"-2345";
	assert field(discount.fields, "metadata[order_id]") == ?orderId;
	// A setup page's record takes its code, not an empty discount list.
	let coded = Stripe.createRecordInvoice(charge, "dfinity", "cus_123", "funds", ?"promo_100");
	assert field(coded.fields, "discounts[0][promotion_code]") == ?"promo_100";
	assert field(coded.fields, "discounts") == null;
	let paid = Stripe.payRecordOutOfBand(charge, "in_1");
	assert paid.path == "/v1/invoices/in_1/pay";
	assert paid.idempotency_key == ?(orderId # ":record-paid");
	assert Form.encode(paid.fields) == "paid_out_of_band=true";
	assert Stripe.voidInvoice(charge, "in_1").path == "/v1/invoices/in_1/void";
	assert Stripe.voidInvoice(charge, "in_1").idempotency_key == ?(orderId # ":void");
};

// A code an order used up and did not deliver on: read by its id, its coupon
// expanded; replaced by one of the payer's own, one redemption, for their
// customer alone, keyed by the order so a retry is the same code.
do {
	let read = Stripe.retrievePromotionCode("promo_1");
	assert read.method == #get;
	assert read.path == "/v1/promotion_codes/promo_1";
	assert read.idempotency_key == null;
	assert field(read.fields, "expand[]") == ?"promotion.coupon";
	let made = Stripe.createReplacementCode(order, "dfinity", "cus_123", "cpn_1", "promo_1", { minimum_amount = null; expires_at = null });
	assert made.method == #post;
	assert made.path == "/v1/promotion_codes";
	assert made.idempotency_key == ?(orderId # ":replace-code");
	assert field(made.fields, "promotion[type]") == ?"coupon";
	assert field(made.fields, "promotion[coupon]") == ?"cpn_1";
	assert field(made.fields, "customer") == ?"cus_123";
	assert field(made.fields, "max_redemptions") == ?"1";
	assert field(made.fields, "code") == null;
	assert field(made.fields, "metadata[order_id]") == ?orderId;
	assert field(made.fields, "metadata[processor]") == ?"dfinity";
	assert field(made.fields, "metadata[replaces]") == ?"promo_1";
	assert field(made.fields, "restrictions[minimum_amount]") == null;
	assert field(made.fields, "expires_at") == null;
	// The used code's minimum spend carries over: no easier to redeem. Its
	// first-time-only rule does not: the code is its payer's alone.
	let restricted = Stripe.promotionCodeRestrictions(#obj([("expires_at", #num("1900000000")), ("restrictions", #obj([("minimum_amount", #num("5000")), ("minimum_amount_currency", #str("usd")), ("first_time_transaction", #bool(true))]))]));
	assert restricted.minimum_amount == ?(5_000, "usd") and restricted.expires_at == ?1_900_000_000;
	let strict = Stripe.createReplacementCode(order, "dfinity", "cus_123", "cpn_1", "promo_1", restricted);
	assert field(strict.fields, "restrictions[minimum_amount]") == ?"5000";
	assert field(strict.fields, "restrictions[minimum_amount_currency]") == ?"usd";
	assert field(strict.fields, "restrictions[first_time_transaction]") == null;
	// Nor does it outlast the code it replaces.
	assert field(strict.fields, "expires_at") == ?"1900000000";
	// Whether a read code is still redeemable, and its coupon expanded or not.
	assert Stripe.promotionCodeActive(#obj([("active", #bool(true))]));
	assert not Stripe.promotionCodeActive(#obj([("active", #bool(false))]));
	assert Stripe.promotionCodeCoupon(#obj([("promotion", #obj([("coupon", #str("cpn_1"))]))])) == ?"cpn_1";
	assert Stripe.promotionCodeCoupon(#obj([("promotion", #obj([("coupon", #obj([("id", #str("cpn_2"))]))]))])) == ?"cpn_2";
};

// A refund carries the order's metadata and key.
do {
	let refund = Stripe.createRefund(order, "dfinity", "pi_1");
	assert refund.idempotency_key == ?(orderId # ":refund");
	assert field(refund.fields, "payment_intent") == ?"pi_1";
	assert field(refund.fields, "metadata[order_id]") == ?orderId;
	assert field(refund.fields, "metadata[processor]") == ?"dfinity";
};

// An authorized page's payment taken, all of it, with its charge for the
// receipt; or its card released. Each attempt under a key of its own, so a
// server error Stripe saved under one does not answer the next.
do {
	let capture = Stripe.capturePaymentIntent(order, "pi_1", 0);
	assert capture.method == #post;
	assert capture.path == "/v1/payment_intents/pi_1/capture";
	assert capture.idempotency_key == ?(orderId # ":capture:0");
	assert field(capture.fields, "amount_to_capture") == null;
	assert Form.encode(capture.fields) == "expand%5B%5D=latest_charge";
	assert Stripe.capturePaymentIntent(order, "pi_1", 2).idempotency_key == ?(orderId # ":capture:2");
	let cancel = Stripe.cancelPaymentIntent(order, "pi_1", 1);
	assert cancel.method == #post;
	assert cancel.path == "/v1/payment_intents/pi_1/cancel";
	assert cancel.idempotency_key == ?(orderId # ":release:1");
	assert cancel.fields.size() == 0;
};

// The customer read with its default expanded, which names and labels the
// card in one call; a saved card made the default.
do {
	let get = Stripe.retrieveCustomer("cus_1");
	assert get.path == "/v1/customers/cus_1";
	assert field(get.fields, "expand[]") == ?"invoice_settings.default_payment_method";
	let set = Stripe.setDefaultPaymentMethod(order, "cus_1", "pm_1");
	assert set.path == "/v1/customers/cus_1";
	assert set.idempotency_key == ?(orderId # ":default-card");
	assert field(set.fields, "invoice_settings[default_payment_method]") == ?"pm_1";
};

// The portal session: the customer, where to come back, and a key so the
// copies every node sends are one session.
do {
	let portal = Stripe.createPortalSession("cus_123", "https://console.example/engines/e", "portal:k");
	assert portal.method == #post;
	assert portal.path == "/v1/billing_portal/sessions";
	assert portal.idempotency_key == ?"portal:k";
	assert field(portal.fields, "customer") == ?"cus_123";
	assert field(portal.fields, "return_url") == ?"https://console.example/engines/e";
};

// Refunds and disputes are read with their payment intent expanded.
assert field(Stripe.retrieveCharge("ch_1").fields, "expand[]") == ?"payment_intent";
assert field(Stripe.retrieveDispute("dp_1").fields, "expand[]") == ?"payment_intent";

Debug.print("PAYMENT PROCESSOR FORM OK");
