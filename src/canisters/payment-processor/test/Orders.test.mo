/// Pins the order transition table — which state changes exist, so a bug
/// cannot fund a cancelled order or expire a funded one — the order id
/// check, the memo, the status the backend reads (no Stripe id, the page
/// only while open), the auditor's record (who paid and what with), the
/// email precedence a confirmation records, and the service's indexes:
/// promised cycles, open orders, one top-up per engine per day, a delivery in
/// flight. Driven by `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Hex "../src/Hex";
import Orders "../src/Orders";
import Types "../src/Types";

let states : [Types.OrderState] = [#open, #requiresAction, #authorized, #declined, #paid, #funded, #expired, #cancelled, #undeliverable, #refunded, #needsReview];

// The allowed edges, and only those.
let allowed : [(Types.OrderState, Types.OrderState)] = [
	(#open, #paid),
	(#open, #expired),
	(#open, #cancelled),
	(#open, #needsReview),
	(#open, #requiresAction),
	(#open, #declined),
	(#open, #authorized),
	(#authorized, #paid),
	(#authorized, #cancelled),
	(#requiresAction, #paid),
	(#requiresAction, #declined),
	(#requiresAction, #expired),
	(#requiresAction, #cancelled),
	(#requiresAction, #needsReview),
	(#paid, #funded),
	(#paid, #needsReview),
	(#paid, #undeliverable),
	(#paid, #refunded),
	(#undeliverable, #refunded),
	(#undeliverable, #needsReview),
	(#funded, #refunded),
	(#needsReview, #paid),
	(#needsReview, #cancelled),
	(#needsReview, #funded),
	(#expired, #paid),
	(#cancelled, #paid),
	(#declined, #paid)
];

func isAllowed(from : Types.OrderState, to : Types.OrderState) : Bool {
	for ((f, t) in allowed.vals()) if (f == from and t == to) return true;
	false;
};

for (from in states.vals()) {
	for (to in states.vals()) {
		assert Orders.allowed(from, to) == isAllowed(from, to);
	};
};
// In particular, nothing moves out of a refund, a funded order never
// reopens, and an ended order is funded only through paid.
assert not Orders.allowed(#refunded, #paid);
assert not Orders.allowed(#funded, #open);
assert not Orders.allowed(#cancelled, #funded);
assert not Orders.allowed(#declined, #funded);
assert not Orders.allowed(#open, #funded);
// An authorization is taken (paid) or released (cancelled), and never sent to
// review, where a person's `fund` would send cycles for a payment not taken;
// a refused one is never authorized again.
assert not Orders.allowed(#authorized, #needsReview) and not Orders.allowed(#authorized, #funded);
assert not Orders.allowed(#cancelled, #authorized) and not Orders.allowed(#expired, #authorized);
for (s in [#funded, #refunded, #cancelled, #expired, #declined].vals()) assert Orders.isTerminal(s);
for (s in [#open, #requiresAction, #authorized, #paid, #needsReview, #undeliverable].vals()) assert not Orders.isTerminal(s);
assert not Orders.isOpen(#authorized);
assert Orders.isOpen(#open) and Orders.isOpen(#requiresAction) and not Orders.isOpen(#paid);

// Order ids: what the backend mints, and nothing looser.
assert Orders.isValidId("order-123e4567-e89b-42d3-a456-426614174000");
assert Orders.isValidId("order-00000000-0000-4000-8000-000000000000");
assert not Orders.isValidId("order-123e4567-e89b-12d3-a456-426614174000"); // not v4
assert not Orders.isValidId("order-123e4567-e89b-42d3-c456-426614174000"); // bad variant
assert not Orders.isValidId("order-123E4567-E89B-42D3-A456-426614174000"); // uppercase
assert not Orders.isValidId("123e4567-e89b-42d3-a456-426614174000");
assert not Orders.isValidId("order-123e4567-e89b-42d3-a456-42661417400");
assert not Orders.isValidId("");

// The memo is sha256 of the id's UTF-8 bytes, 32 bytes, as the backend's
// funding_memo.
assert Orders.memo("order-123e4567-e89b-42d3-a456-426614174000").size() == 32;
assert Hex.encode(Orders.memo("order-123e4567-e89b-42d3-a456-426614174000")) == "1b2a89a93726d887ee0690a2e20d73a169527c3bd8aa6f7dfa55f0950a367ffb";
assert Orders.memo("order-a") != Orders.memo("order-b");

let payer = Principal.fromText("aaaaa-aa");

func order(id : Text, kind : Types.OrderKind, subscription : Nat, state : Types.OrderState, cycles : Nat) : Types.OrderRecord {
	let target = { engine_id = "eng-" # debug_show (subscription); subscription_id = subscription };
	{
		id;
		kind;
		target;
		payer;
		request = #charge({
			order_id = id;
			kind;
			target;
			payer;
			card = "card-1";
			money = { cycles; price_cents = 100; cycles_per_usd = 1 };
			description = "d";
		});
		price_cents = 100;
		fee_cents = 3;
		discount_cents = 0;
		total_cents = 103;
		cycles;
		cycles_per_usd = 1;
		memo = Orders.memo(id);
		state;
		opened_at = 0;
		updated_at = 0;
		stripe = {
			customer = ?"cus_1";
			session = ?"cs_1";
			invoice = null;
			payment_intent = ?"pi_1";
			payment_method = null;
		};
		promotion_code_id = null;
		code_allows_nano = false;
		page_expires_at = null;
		page_url = ?"https://checkout.stripe.com/c/pay/cs_1";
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
};

// The status the backend reads: the page while open, none after; refunds
// summed; a dispute flagged.
do {
	let open = order("order-s", #purchase, 1, #open, 10);
	let s = Orders.status(open);
	assert s.url == ?"https://checkout.stripe.com/c/pay/cs_1";
	assert s.total_cents == 103 and s.fee_cents == 3 and s.price_cents == 100;
	assert Orders.status({ open with state = #paid }).url == null;
	let refunded : Types.OrderRecord = {
		open with state = #refunded;
		refunds = [{ id = "re_1"; amount_cents = 40; at = 0 }, { id = "re_2"; amount_cents = 63; at = 0 }];
		dispute = ?{ id = "dp_1"; amount_cents = 103; at = 0 };
	};
	assert Orders.status(refunded).refunded_cents == 103;
	assert Orders.status(refunded).disputed;
	assert Orders.view(refunded).stripe.session == ?"cs_1";
};

// The auditor's record carries who paid and what with; the backend's status
// does not know of them at all.
do {
	let paid : Types.OrderRecord = {
		order("order-r", #addFunds, 1, #funded, 10) with
		payer_email = ?"alice@example.com";
		card_brand = ?"visa";
		card_last4 = ?"4242";
		card_country = ?"CH";
	};
	let view = Orders.view(paid);
	assert view.payer_email == ?"alice@example.com";
	assert view.card_brand == ?"visa" and view.card_last4 == ?"4242" and view.card_country == ?"CH";
	// Nothing recorded stays nothing: a card Stripe was silent on is absent,
	// not a guess.
	let silent = Orders.view(order("order-s2", #topup, 1, #funded, 10));
	assert silent.payer_email == null;
	assert silent.card_brand == null and silent.card_last4 == null and silent.card_country == null;
	assert silent.promotion_code == null and silent.promotion_code_id == null;
};

// The auditor's record names the code a page applied, so a code can be traced
// to the engine it paid for.
do {
	let target = { engine_id = "eng-1"; subscription_id = 1 };
	let page : Types.OrderRecord = {
		order("order-c1", #purchase, 1, #funded, 10) with
		request = #page({
			order_id = "order-c1";
			kind = #purchase;
			target;
			payer;
			email = null;
			money = { cycles = 10; price_cents = 100; cycles_per_usd = 1 };
			description = "d";
			promotion_code = ?"ZZCGPIYQ";
			save_card = false;
			success_url = "https://console.example/ok";
			cancel_url = "https://console.example/back";
			expires_at = null;
		});
		promotion_code_id = ?"promo_1";
	};
	let view = Orders.view(page);
	assert view.promotion_code == ?"ZZCGPIYQ";
	assert view.promotion_code_id == ?"promo_1";
	assert view.status.target.engine_id == "eng-1";
};

// The email a confirmation records: the page's own first, then what Stripe
// said, then what is recorded already — and null when none of the three says
// anything.
do {
	let charge = order("order-e1", #topup, 1, #open, 10);
	// A charge has no page email: Stripe's answer is the only source.
	assert Orders.payerEmail(charge, ?"billed@example.com") == ?"billed@example.com";
	assert Orders.payerEmail(charge, null) == null;
	assert Orders.payerEmail({ charge with payer_email = ?"kept@example.com" }, null) == ?"kept@example.com";
	// Stripe's answer replaces what is recorded, so the latest seen wins.
	assert Orders.payerEmail({ charge with payer_email = ?"kept@example.com" }, ?"new@example.com") == ?"new@example.com";

	let target = { engine_id = "eng-1"; subscription_id = 1 };
	let page : Types.OrderRecord = {
		charge with
		id = "order-e2";
		request = #page({
			order_id = "order-e2";
			kind = #purchase;
			target;
			payer;
			email = ?"page@example.com";
			money = { cycles = 10; price_cents = 100; cycles_per_usd = 1 };
			description = "d";
			promotion_code = null;
			save_card = true;
			success_url = "https://console.example/ok";
			cancel_url = "https://console.example/back";
			expires_at = null;
		});
	};
	// The page's own email wins over the session's, so the buyer the backend
	// opened it for is the one on the record.
	assert Orders.payerEmail(page, ?"session@example.com") == ?"page@example.com";
	assert Orders.payerEmail(page, null) == ?"page@example.com";
	// A page opened without one falls back to the session's.
	let anonymous = switch (page.request) {
		case (#page args) ({ page with request = #page({ args with email = null }) } : Types.OrderRecord);
		case (#charge _) page;
	};
	assert Orders.payerEmail(anonymous, ?"session@example.com") == ?"session@example.com";
	assert Orders.payerEmail(anonymous, null) == null;
};

// The service: transitions through the table, promised cycles, open orders,
// one top-up per engine and day, a delivery in flight, pages.
do {
	let service = Orders.Service(Map.empty<Types.OrderId, Types.OrderRecord>(), Map.empty<Text, Types.OrderId>(), Map.empty<Text, Types.OrderId>());
	let a = order("order-a", #purchase, 1, #open, 1_000);
	let b = order("order-b", #topup, 1, #paid, 3_000);
	let c = order("order-c", #topup, 2, #requiresAction, 3_000);
	let d = order("order-d", #addFunds, 2, #funded, 7_000);
	for (o in [a, b, c, d].vals()) service.put(o);
	assert service.size() == 4;
	assert service.committedCycles(0) == 7_000; // a open, c waiting on the payer, b paid and not funded
	// Each of those three still owes a transfer, and the ledger takes its fee
	// on top of the cycles, so the account is on the hook for a fee apiece.
	assert service.committedCycles(10) == 7_030;
	assert service.openOrders().size() == 2;
	assert service.deliveryInFlight(1);
	assert not service.deliveryInFlight(2);
	// An engine's top-up of the day, and the cards earlier ones were tried on.
	assert service.topupOn("eng-1", "2026-10-14") == null;
	service.recordTopup("eng-1", "2026-10-14", "order-b");
	assert service.topupOn("eng-1", "2026-10-14") == ?"order-b";
	assert service.topupOn("eng-1", "2026-10-15") == null;
	assert service.topupOn("eng-2", "2026-10-14") == null;
	assert not service.toppedUpWith("eng-1", "2026-10-14", "pm_a");
	service.recordTopupCard("eng-1", "2026-10-14", "pm_a", "order-b");
	service.recordTopup("eng-1", "2026-10-14", "order-d");
	assert service.topupOn("eng-1", "2026-10-14") == ?"order-d";
	assert service.toppedUpWith("eng-1", "2026-10-14", "pm_a");
	assert not service.toppedUpWith("eng-1", "2026-10-14", "pm_b");
	assert not service.toppedUpWith("eng-1", "2026-10-15", "pm_a");
	assert not service.toppedUpWith("eng-2", "2026-10-14", "pm_a");
	// Funded, the delivery is no longer in flight nor promised.
	switch (service.transition(b, #funded, 3)) { case (?_) {}; case null assert false };
	assert not service.deliveryInFlight(1);
	assert service.committedCycles(0) == 4_000;
	// A refused transition changes nothing.
	assert service.transition(a, #funded, 1) == null;
	switch (service.get("order-a")) { case (?o) assert o.state == #open; case null assert false };
	switch (service.transition(a, #paid, 5)) {
		case (?moved) { assert moved.state == #paid and moved.updated_at == 5 };
		case null assert false;
	};
	assert service.openOrders().size() == 1;
	// Removed, an order is forgotten with its indexes.
	service.remove("order-c");
	assert service.get("order-c") == null;
	assert service.openOrders().size() == 0;
	assert service.committedCycles(0) == 1_000;
	// Stripe refs find their order.
	service.refer("cs_1", "order-a");
	assert service.referred("cs_1") and not service.referred("cs_none");
	switch (service.byRef("cs_1")) { case (?o) assert o.id == "order-a"; case null assert false };
	assert service.byRef("cs_none") == null;
	// Pages walk in id order and stop at the limit, naming where they
	// stopped; the next page starts after it.
	let page = service.page(null, ?2, false);
	assert page.orders.size() == 2 and page.orders[0].status.order_id == "order-a" and page.orders[1].status.order_id == "order-b";
	assert page.next == ?"order-b";
	let rest = service.page(page.next, ?10, false);
	assert rest.orders.size() == 1 and rest.orders[0].status.order_id == "order-d" and rest.next == null;
	// Flagged only: a dispute, a refund, a review.
	service.put({ d with dispute = ?{ id = "dp_1"; amount_cents = 700; at = 0 } });
	let flagged = service.page(null, null, true);
	assert flagged.orders.size() == 1 and flagged.orders[0].status.order_id == "order-d";
	assert Orders.flagged({ a with state = #needsReview });
	assert Orders.flagged({ a with state = #undeliverable });
	assert Orders.flagged({ a with refunds = [{ id = "re_1"; amount_cents = 1; at = 0 }] });
	assert Orders.flagged({ a with state = #funded; review_reason = ?"a job gave up" });
	assert not Orders.flagged({ a with state = #cancelled });
	assert not Orders.flagged(a);
};

// The indexes are rebuilt from the store, as after an upgrade.
do {
	let store = Map.empty<Types.OrderId, Types.OrderRecord>();
	Map.add(store, Text.compare, "order-x", order("order-x", #purchase, 9, #open, 500));
	Map.add(store, Text.compare, "order-y", order("order-y", #topup, 9, #paid, 250));
	let rebuilt = Orders.Service(store, Map.empty<Text, Types.OrderId>(), Map.empty<Text, Types.OrderId>());
	assert rebuilt.committedCycles(0) == 750;
	assert rebuilt.openOrders().size() == 1;
	assert rebuilt.deliveryInFlight(9);
};

// A page holds nothing of the float until it is paid, unless pages hold it
// (`pagesHold`, a processor that takes payments at once); a charge under
// way, a paid order and an invoice waiting on its owner always do.
do {
	let charge = order("order-p0", #addFunds, 3, #open, 100);
	let target = { engine_id = "eng-3"; subscription_id = 3 };
	let page : Types.OrderRecord = {
		charge with
		id = "order-p1";
		request = #page({
			order_id = "order-p1";
			kind = #addFunds;
			target;
			payer;
			email = null;
			money = { cycles = 400; price_cents = 100; cycles_per_usd = 1 };
			description = "d";
			promotion_code = null;
			save_card = false;
			success_url = "https://console.example/ok";
			cancel_url = "https://console.example/back";
			expires_at = null;
		});
		cycles = 400;
	};
	assert Orders.isUnpaidPage(page) and Orders.isUnpaidPage({ page with state = #requiresAction });
	// A card only authorized is not paid yet either.
	assert Orders.isUnpaidPage({ page with state = #authorized });
	assert not Orders.isUnpaidPage({ page with state = #paid }) and not Orders.isUnpaidPage(charge);
	for (pagesHold in [false, true].vals()) {
		assert Orders.holdsCycles({ page with state = #paid }, pagesHold);
		assert Orders.holdsCycles(charge, pagesHold) and Orders.holdsCycles({ charge with state = #requiresAction }, pagesHold);
		assert not Orders.holdsCycles({ charge with state = #funded }, pagesHold);
		assert not Orders.holdsCycles({ page with state = #expired }, pagesHold);
		assert Orders.holdsCycles(page, pagesHold) == pagesHold;
		assert Orders.holdsCycles({ page with state = #authorized }, pagesHold) == pagesHold;
	};

	let service = Orders.Service(Map.empty<Types.OrderId, Types.OrderRecord>(), Map.empty<Text, Types.OrderId>(), Map.empty<Text, Types.OrderId>());
	service.put(charge);
	service.put(page);
	assert service.committedCycles(10) == 110;
	assert service.unpaidPageCycles(10) == 410;
	assert service.openOrders().size() == 2;
	// Paid, the page's cycles are promised.
	switch (service.transition(page, #paid, 1)) { case (?_) {}; case null assert false };
	assert service.committedCycles(0) == 500 and service.unpaidPageCycles(0) == 0;
	// One that ends unpaid is forgotten by both.
	let other = { page with id = "order-p2" };
	service.put(other);
	assert service.unpaidPageCycles(0) == 400;
	switch (service.transition(other, #expired, 2)) { case (?_) {}; case null assert false };
	assert service.unpaidPageCycles(0) == 0 and service.committedCycles(0) == 500;
	service.put({ other with id = "order-p3" });
	service.remove("order-p3");
	assert service.unpaidPageCycles(0) == 0;
	// Authorized, a page is still unpaid, and no longer open: the confirmation
	// pass leaves it to its capture job.
	let authorized = { page with id = "order-p4"; state = #authorized };
	service.put(authorized);
	assert service.unpaidPageCycles(0) == 400 and service.committedCycles(0) == 500;
	assert service.openOrders().size() == 1;
	switch (service.transition(authorized, #paid, 3)) { case (?_) {}; case null assert false };
	assert service.unpaidPageCycles(0) == 0 and service.committedCycles(0) == 900;
};

Debug.print("PAYMENT PROCESSOR ORDERS OK");
