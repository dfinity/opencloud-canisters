/// Pins the log `/logs` serves: what the redaction cuts and what it keeps,
/// the cut to a byte budget, the ring buffer's counts, order and wrap, the
/// `?time=` filter and its cap, the fetcher's JSON, and the Stripe call line
/// every outcall logs. Driven by `payment_processor_rules_log` through
/// `moc -r`.

import Debug "mo:core/Debug";
import Nat "mo:core/Nat";
import Text "mo:core/Text";

import Log "../src/Log";
import Stripe "../src/Stripe";

let USER = "g4bvb-z3hsi-c5zcj-ah6yr-kzizj-mx2zt-ejymj-wfhpn-oybye-txlcs-tqe";
let CANISTER = "rqkqg-niaaa-aaaay-aadpa-cai";

// --- redaction ---------------------------------------------------------------

// Principals: `<principal>`, wherever they sit. Even five characters would
// match an engine's manager in the engine canister's public records.
assert Log.redact("paused by " # USER) == "paused by <principal>";
assert Log.redact("withdrawing 5 cycles to " # CANISTER # ", by " # USER) == "withdrawing … cycles to <principal>, by <principal>";
assert Log.redact("payer " # USER # ": customer unreadable") == "payer <principal>: customer unreadable";
assert Log.redact("forgot the email of " # USER # ".") == "forgot the email of <principal>.";
assert Log.redact("anonymous 2vxsx-fae") == "anonymous <principal>";
assert Log.isPrincipalText(Text.toArray(USER));
assert Log.isPrincipalText(Text.toArray(CANISTER));
assert Log.isPrincipalText(Text.toArray("aaaaa-aa"));
// Not one: no dash, a group not of five, a character outside base32, an
// empty last group.
assert not Log.isPrincipalText(Text.toArray("abcde"));
assert not Log.isPrincipalText(Text.toArray("top-up"));
assert not Log.isPrincipalText(Text.toArray("abcdef-abc"));
assert not Log.isPrincipalText(Text.toArray("abcd1-abc"));
assert not Log.isPrincipalText(Text.toArray("abcde-"));
assert not Log.isPrincipalText(Text.toArray("Abcde-abc"));

// Stripe ids: the prefix and an ellipsis. Their last four characters would
// link one customer's or one session's lines together.
assert Log.redact("payment-processor stripe GET /v1/customers/cus_Q1w2E3r4T5y6 200 in 812 ms") == "payment-processor stripe GET /v1/customers/cus_… 200 in 812 ms";
assert Log.redact("stripe POST /v1/invoices/in_1PxYz2AbCdEf/pay 402 in 1500 ms") == "stripe POST /v1/invoices/in_…/pay 402 in 1500 ms";
assert Log.redact("webhook evt_1AbCdEfGh invoice.paid for in_9ZyXwVuT: applied") == "webhook evt_… invoice.paid for in_…: applied";
assert Log.redact("payment intent pi_3Abc123456 is not the order's; ignored") == "payment intent pi_… is not the order's; ignored";
assert Log.redact("session cs_test_a1B2c3D4e5 is not the order's") == "session cs_… is not the order's";
for (
	(id, cut) in [
		("ch_3Abcdefgh", "ch_…"),
		("dp_1Zzzzzzz99", "dp_…"),
		("re_1Qwertyuiop", "re_…"),
		("pm_1Card4242", "pm_…"),
		("promo_1Code0001", "promo_…"),
		("sub_1Plan7777", "sub_…"),
		("ii_1Item5555", "ii_…")
	].vals()
) {
	assert Log.redact("x " # id # " y") == "x " # cut # " y";
};
// Four characters or fewer after the prefix: nothing to hide.
assert Log.redact("cus_1234") == "cus_1234";
// A word that only starts like an id is no id: the prefix needs its `_`.
assert Log.redact("/v1/promotion_codes and /v1/payment_intents") == "/v1/promotion_codes and /v1/payment_intents";
assert Log.redact("insufficient_funds, card_declined") == "insufficient_funds, card_declined";

// Email addresses, whole: with or without a dot after the `@`, an
// apostrophe in the local part, a domain outside ASCII, Stripe's quotes
// around one (which go with it), brackets and separators around one (which
// stay).
assert Log.redact("No such email: 'alice+checkout@example.com'") == "No such email: <email>";
assert Log.redact("Invalid email address: bob@localhost") == "Invalid email address: <email>";
assert Log.redact("Invalid email address: alice.o'connor@example.com") == "Invalid email address: <email>";
assert Log.redact("Invalid email address: alice@éxample.com") == "Invalid email address: <email>";
assert Log.redact("Invalid email address: ålice@例え.jp, retry") == "Invalid email address: <email>, retry";
assert Log.redact("(\"alice@example.com\"); <bob@example.org>") == "(\"<email>\"); <<email>>";
assert Log.redact("@ alone and trailing@ stay") == "@ alone and trailing@ stay";

// An engine id the backend mints, and an order id, wherever they sit: a
// top-up's reference carries its engine's id. Not even their last four
// characters stay: those match an engine in the engine canister's public
// list, and an order id hashes to its transfer's memo on the cycles ledger.
let ENGINE = "engine-1b4e28ba-2fa1-4d2b-883f-0016d3cca427";
let ORDER = "order-6f9619ff-8b86-4d01-b42d-00cf4fc964ff";
assert Log.redact(ORDER # ": page for " # ENGINE # ", 10320 cents, 71000000000000 cycles") == "order-…: page for engine-…, … cents, … cycles";
assert Log.redact("topup-" # ENGINE # "-2026-10-26: automatic top-up of " # ENGINE # ", 4378 cents") == "topup-engine-…-2026-10-26: automatic top-up of engine-…, … cents";
assert Log.redact("the engine canister refused to answer for " # ENGINE) == "the engine canister refused to answer for engine-…";
assert Log.redact(ORDER # ": declined (insufficient_funds), next step #retry") == "order-…: declined (insufficient_funds), next step #retry";
// Not one: too short, not hex.
assert Log.redact("engine-1b4e28ba and engine-zz4e28ba-2fa1-4d2b-883f-0016d3cca427") == "engine-1b4e28ba and engine-zz4e28ba-2fa1-4d2b-883f-0016d3cca427";
assert Log.redact("order-6f9619ff and order-1") == "order-6f9619ff and order-1";

// Every figure, whatever word sits beside it: a `reason` or a `debug_show`
// payload carries amounts, blocks and subscriptions in shapes of its own.
assert Log.redact(ORDER # " funded subscription 190 with 73080079898000 cycles at block 17400365") == "order-… funded subscription … with … cycles at block …";
assert Log.redact("subscription 234: the engine canister refused the tick") == "subscription …: the engine canister refused the tick";
assert Log.redact(ORDER # " needs review: the engine canister names subscription 12 for " # ENGINE # ", not 7") == "order-… needs review: the engine canister names subscription … for engine-…, not …";
assert Log.redact(ORDER # " needs review: subtotal 9800 cents, expected 9900") == "order-… needs review: subtotal … cents, expected …";
assert Log.redact(ORDER # " needs review: taken 9800 cents, expected 9900") == "order-… needs review: taken … cents, expected …";
assert Log.redact("account short: 73080079898000 needed, 20 available") == "account short: … needed, … available";
assert Log.redact("the account holds 1_000_000 cycles; refused -5") == "the account holds … cycles; refused …";
// A top-up's funding state as `debug_show` writes it: the page's URL and
// the block go, the state's tag stays.
let TOPUP = "topup-" # ENGINE # "-2026-12-04: automatic top-up of " # ENGINE # ", 9467 cents, 70659765967800 cycles: ";
assert Log.redact(TOPUP # "#awaiting_owner({url = \"https://invoice.stripe.com/i/acct_1PxYz/live_YWNjdF8xUHh4LF9SZ0x2?s=ap\"})") == "topup-engine-…-2026-12-04: automatic top-up of engine-…, … cents, … cycles: #awaiting_owner({url = \"<url>\"})";
assert Log.redact(TOPUP # "#done({block = 17_400_365})") == "topup-engine-…-2026-12-04: automatic top-up of engine-…, … cents, … cycles: #done({block = …})";
assert Log.redact(TOPUP # "#pending") == "topup-engine-…-2026-12-04: automatic top-up of engine-…, … cents, … cycles: #pending";
// A URL anywhere, up to what ends it; a scheme inside a word is no URL.
assert Log.redact("page at https://checkout.stripe.com/c/pay/cs_live_a1#fidkdWxOYHwn, then 'http://x.io/a?b=1' (done)") == "page at <url>, then '…' (done)";
assert Log.redact("xhttps://a") == "xhttps://a";
// The once coupon a payer used up, all of it: Stripe's coupon id is any
// text. The word alone, and a coupon of any other kind, stay.
assert Log.redact(ORDER # ": used up the once coupon PARTNER-2026 of " # USER) == "order-…: used up the once coupon … of <principal>";
assert Log.redact(ORDER # ": used up the once coupon PARTNER.2026 deal, of a kind of " # USER) == "order-…: used up the once coupon … of <principal>";
assert Log.redact(ORDER # ": used up the once coupon spring sale") == "order-…: used up the once coupon …";
assert Log.redact("payer " # USER # ": a discount whose coupon terms were not read; priced as none") == "payer <principal>: a discount whose coupon terms were not read; priced as none";
assert Log.redact(ORDER # ": $0 after the coupon; waiting for Stripe's invoice.paid") == "order-…: $… after the coupon; waiting for Stripe's invoice.paid";
// A value Stripe quotes in its message, any text at all: a failed
// replacement forwards Stripe's words whole. An apostrophe opens nothing.
assert Log.redact(ORDER # ": its used promotion code was not replaced: stripe 400 resource_missing: No such coupon: 'PARTNER-ALICE'") == "order-…: its used promotion code was not replaced: stripe 400 resource_missing: No such coupon: '…'";
assert Log.redact("stripe 400 parameter_invalid: Invalid value 'spring sale, 2026' for 'coupon'; see the docs") == "stripe 400 parameter_invalid: Invalid value '…' for '…'; see the docs";
assert Log.redact("payment intent pi_3Abc123456 is not the order's; ignored, the processor's and the payers' own") == "payment intent pi_… is not the order's; ignored, the processor's and the payers' own";
assert Log.redact("a lone ' quote and 'unclosed") == "a lone ' quote and 'unclosed";

// What stays: a Stripe call's status and time, Stripe's status on a refusal,
// an id an admin gave an engine, top-up references of one, dates, event
// types, Stripe's words and words with digits in them.
let kept = "stripe GET /v1/promotion_codes 200 in 2084 ms; stripe POST /v1/invoices rejected in 2000 ms; stripe 402 card_declined (insufficient_funds): Your card has insufficient funds.; page for eng-7; topup-eng-7-2026-10-26: automatic top-up, invoice.paid, declined (card_declined), next step #retry; 4x type4_1";
assert Log.redact(kept) == kept;

// --- the byte budget -------------------------------------------------------------

assert Log.cut("abcdef", 4) == "abcd";
assert Log.cut("abc", 4) == "abc";
// `…` is three bytes: it fits whole or not at all.
assert Log.cut("ab…cd", 4) == "ab";
assert Log.cut("ab…cd", 5) == "ab…";
assert Text.encodeUtf8(Log.cut("ä€😀", 6)).size() == 5;

// --- kinds -------------------------------------------------------------------------

for (kind in Log.KINDS.vals()) {
	var same = 0;
	for (other in Log.KINDS.vals()) if (Log.kindText(other) == Log.kindText(kind)) same += 1;
	assert same == 1;
};
assert Log.priority(#job_given_up) == #error;
assert Log.priority(#stripe_refused) == #error;
assert Log.priority(#decline) == #warning;
assert Log.priority(#stripe) == #info;

// --- the buffer --------------------------------------------------------------------

do {
	let book = Log.Book(3);
	assert book.size() == 0;
	assert book.since(null, 10) == [];
	book.add(#stripe, "stripe GET /v1/customers/cus_Q1w2E3r4T5y6 200 in 812 ms", 100);
	book.add(#admin, "paused by " # USER, 200);
	book.add(#stripe, "stripe GET /v1/invoices/in_1PxYz2AbCdEf 200 in 700 ms", 200);
	assert book.size() == 3;
	assert book.count(#stripe) == 2;
	assert book.count(#admin) == 1;
	assert book.count(#dispute) == 0;
	// The copy is redacted; the counter runs from 0.
	let all = book.since(null, 10);
	assert all.size() == 3;
	assert all[0].counter == 0 and all[0].timestamp == 100;
	assert all[1].message == "paused by <principal>";
	// Two lines at one block time: the second a nanosecond after.
	assert all[1].timestamp == 200 and all[2].timestamp == 201;
	// `time` is inclusive; the oldest that match come first.
	let fromTwo = book.since(?200, 10);
	assert fromTwo.size() == 2 and fromTwo[0].counter == 1 and fromTwo[1].counter == 2;
	assert book.since(?202, 10) == [];
	let capped = book.since(null, 2);
	assert capped.size() == 2 and capped[0].counter == 0 and capped[1].counter == 1;
	// Full: the oldest goes first, the counts keep every line.
	book.add(#order, "a", 300);
	book.add(#order, "b", 400);
	assert book.size() == 3;
	assert book.count(#stripe) == 2 and book.count(#order) == 2;
	let held = book.since(null, 10);
	assert held.size() == 3;
	assert held[0].counter == 2 and held[1].counter == 3 and held[2].counter == 4;
	assert held[2].message == "b";
};

// More lines in one message than one answer carries (an import voiding 500
// open invoices, then its own line): each a nanosecond after the one before,
// so paging by `?time=` gets past them, and a line at an earlier block time
// still comes after.
do {
	let book = Log.Book(Log.CAPACITY);
	for (_ in Nat.range(0, 501)) book.add(#topup, "voided", 1_000);
	let first = book.since(?1_000, Log.MAX_ANSWER);
	assert first.size() == 500 and first[0].timestamp == 1_000 and first[499].timestamp == 1_499;
	let next = book.since(?first[499].timestamp, Log.MAX_ANSWER);
	assert next.size() == 2 and next[0].counter == 499 and next[1].counter == 500 and next[1].timestamp == 1_500;
	book.add(#order, "late", 1_200);
	let late = book.since(?1_501, 10);
	assert late.size() == 1 and late[0].counter == 501;
};

// A message past the budget is cut when it is kept.
do {
	let book = Log.Book(Log.CAPACITY);
	var long = "";
	for (_ in Nat.range(0, 110)) long #= "x123456789";
	book.add(#job_failed, long, 1);
	assert Text.encodeUtf8(book.since(null, 1)[0].message).size() == Log.MAX_MESSAGE_BYTES;
};

// --- `/logs` --------------------------------------------------------------------------

assert Log.timeParam("") == #ok(null);
assert Log.timeParam("time=1761490000000000000") == #ok(?1_761_490_000_000_000_000);
assert Log.timeParam("a=1&time=5") == #ok(?5);
assert Log.timeParam("other=5") == #ok(null);
assert Log.timeParam("time=") == #err;
assert Log.timeParam("time") == #err;
assert Log.timeParam("time=abc") == #err;
assert Log.timeParam("time=-1") == #err;

do {
	let book = Log.Book(4);
	book.add(#stripe, "payment-processor stripe GET /v1/customers/cus_Q1w2E3r4T5y6 200 in 812 ms", 1_761_490_000_000_000_000);
	book.add(#job_given_up, "payment-processor job \"x\" given up", 1_761_490_000_000_000_001);
	assert Log.json(book.since(null, 10), "payment-processor") == "{\"entries\":[" # "{\"counter\":0,\"file\":\"payment-processor/stripe\",\"line\":0,\"message\":\"payment-processor stripe GET /v1/customers/cus_… 200 in 812 ms\",\"priority\":\"info\",\"timestamp\":1761490000000000000}," # "{\"counter\":1,\"file\":\"payment-processor/job_given_up\",\"line\":0,\"message\":\"payment-processor job \\\"x\\\" given up\",\"priority\":\"error\",\"timestamp\":1761490000000000001}" # "]}";
	assert Log.json([], "payment-processor") == "{\"entries\":[]}";
};

// --- the Stripe call line -------------------------------------------------------------

assert Stripe.callLine({
	method = #get;
	path = "/v1/customers/cus_1";
	status = ?200;
	nanos = 812_400_000;
}) == "stripe GET /v1/customers/cus_1 200 in 812 ms";
assert Stripe.callLine({
	method = #post;
	path = "/v1/invoices";
	status = null;
	nanos = 2_000_000_000;
}) == "stripe POST /v1/invoices rejected in 2000 ms";
assert Stripe.statusClass(?200) == "2xx";
assert Stripe.statusClass(?302) == "3xx";
assert Stripe.statusClass(?409) == "4xx";
assert Stripe.statusClass(?503) == "5xx";
assert Stripe.statusClass(null) == "rejected";

Debug.print("PAYMENT PROCESSOR LOG OK");
