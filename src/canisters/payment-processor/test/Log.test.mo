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

// Principals: the first five characters and an ellipsis, wherever they sit.
assert Log.redact("paused by " # USER) == "paused by g4bvb…";
assert Log.redact("withdrawing 5 cycles to " # CANISTER # ", by " # USER) == "withdrawing 5 cycles to rqkqg…, by g4bvb…";
assert Log.redact("payer " # USER # ": customer unreadable") == "payer g4bvb…: customer unreadable";
assert Log.redact("forgot the email of " # USER # ".") == "forgot the email of g4bvb….";
assert Log.redact("anonymous 2vxsx-fae") == "anonymous 2vxsx…";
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

// Stripe ids: the prefix, an ellipsis and the last four characters.
assert Log.redact("payment-processor stripe GET /v1/customers/cus_Q1w2E3r4T5y6 200 in 812 ms") == "payment-processor stripe GET /v1/customers/cus_…T5y6 200 in 812 ms";
assert Log.redact("stripe POST /v1/invoices/in_1PxYz2AbCdEf/pay 402 in 1500 ms") == "stripe POST /v1/invoices/in_…CdEf/pay 402 in 1500 ms";
assert Log.redact("webhook evt_1AbCdEfGh invoice.paid for in_9ZyXwVuT: applied") == "webhook evt_…EfGh invoice.paid for in_…wVuT: applied";
assert Log.redact("payment intent pi_3Abc123456 is not the order's; ignored") == "payment intent pi_…3456 is not the order's; ignored";
assert Log.redact("session cs_test_a1B2c3D4e5 is not the order's") == "session cs_…D4e5 is not the order's";
for (
	(id, cut) in [
		("ch_3Abcdefgh", "ch_…efgh"),
		("dp_1Zzzzzzz99", "dp_…zz99"),
		("re_1Qwertyuiop", "re_…uiop"),
		("pm_1Card4242", "pm_…4242"),
		("promo_1Code0001", "promo_…0001"),
		("sub_1Plan7777", "sub_…7777"),
		("ii_1Item5555", "ii_…5555")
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

// An engine id the backend mints, wherever it sits: a top-up's reference
// carries it.
let ENGINE = "engine-1b4e28ba-2fa1-4d2b-883f-0016d3cca427";
assert Log.redact("order-1b4e28ba-2fa1-4d2b-883f-0016d3cca427: page for " # ENGINE # ", 10320 cents") == "order-1b4e28ba-2fa1-4d2b-883f-0016d3cca427: page for engine-…a427, 10320 cents";
assert Log.redact("topup-" # ENGINE # "-2026-10-26: automatic top-up of " # ENGINE # ", 4378 cents") == "topup-engine-…a427-2026-10-26: automatic top-up of engine-…a427, 4378 cents";
assert Log.redact("the engine canister refused to answer for " # ENGINE) == "the engine canister refused to answer for engine-…a427";
// Not one: too short, not hex.
assert Log.redact("engine-1b4e28ba and engine-zz4e28ba-2fa1-4d2b-883f-0016d3cca427") == "engine-1b4e28ba and engine-zz4e28ba-2fa1-4d2b-883f-0016d3cca427";

// What stays: amounts, order ids, an id an admin gave an engine, top-up
// references of one, dates, event types, Stripe's words.
let kept = "order-1b4e28ba-2fa1-4d2b-883f-0016d3cca427: page for eng-7, 10320 cents, 71000000000000 cycles; topup-eng-7-2026-10-26: automatic top-up, invoice.paid, declined (card_declined), next step #retry";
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
	assert all[1].message == "paused by g4bvb…";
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
	assert Log.json(book.since(null, 10), "payment-processor") == "{\"entries\":[" # "{\"counter\":0,\"file\":\"payment-processor/stripe\",\"line\":0,\"message\":\"payment-processor stripe GET /v1/customers/cus_…T5y6 200 in 812 ms\",\"priority\":\"info\",\"timestamp\":1761490000000000000}," # "{\"counter\":1,\"file\":\"payment-processor/job_given_up\",\"line\":0,\"message\":\"payment-processor job \\\"x\\\" given up\",\"priority\":\"error\",\"timestamp\":1761490000000000001}" # "]}";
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
