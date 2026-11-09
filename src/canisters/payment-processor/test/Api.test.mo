/// Pins the processor API's pure rules: how the charge reads (the fee as its
/// own line, labelled as the console lists it), what a funding, a payment
/// and a top-up's problem say for every state an order can be in, the
/// refusals the internal errors become, a saved method's label, the ids the
/// API mints, the price of cycles at a rate (which rate is priced with:
/// `Rate.test.mo`), a funding page's expiry against its reservation, and the
/// top-up rules (settings
/// bounds, runway, the gate, the cap, the month's days, the decision log, the
/// forecast's cover and its coupons). Driven by
/// `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Int "mo:core/Int";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import Api "../src/Api";
import Orders "../src/Orders";
import Pricing "../src/Pricing";
import Topups "../src/Topups";
import Types "../src/Types";

let payer = Principal.fromText("aaaaa-aa");

func order(state : Types.OrderState, kind : Types.OrderKind) : Types.OrderRecord {
	let id = "order-123e4567-e89b-42d3-a456-426614174000";
	let target = { engine_id = "eng-7"; subscription_id = 7 };
	{
		id;
		kind;
		target;
		payer;
		request = #page({
			order_id = id;
			kind;
			target;
			payer;
			email = null;
			money = {
				cycles = 71_000_000_000_000;
				price_cents = 10_000;
				cycles_per_usd = 710_000_000_000;
			};
			description = "OpenCloud engine eng-7";
			promotion_code = null;
			save_card = true;
			success_url = "https://console.example/back";
			cancel_url = "https://console.example/back";
			expires_at = null;
		});
		price_cents = 10_000;
		fee_cents = 320;
		discount_cents = 0;
		total_cents = 10_320;
		cycles = 71_000_000_000_000;
		cycles_per_usd = 710_000_000_000;
		memo = Orders.memo(id);
		state;
		opened_at = 1_000;
		updated_at = 2_000;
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
		invoice_url = ?"https://invoice.stripe.com/i/in_1";
		receipt_url = ?"https://pay.stripe.com/receipts/r1";
		coupon = null;
		card = null;
		card_saved = false;
		payer_email = null;
		card_brand = ?"visa";
		card_last4 = ?"4242";
		card_country = ?"CH";
		decline = null;
		invoice_stage = #none;
		funded_block = null;
		funded_at = null;
		refunds = [];
		dispute = null;
		review_reason = null;
	};
};

// --- the charge ------------------------------------------------------------------

assert Api.percent(290) == "2.9%";
assert Api.percent(300) == "3%";
assert Api.percent(305) == "3.05%";
assert Api.percent(50) == "0.5%";
assert Api.cents(30) == "30¢";
assert Api.cents(150) == "$1.50";
assert Api.feeLabel(290, 30) == "Card fee (2.9% + 30¢)";
assert Api.feeLabel(290, 0) == "Card fee (2.9%)";
assert Api.feeLabel(0, 30) == "Card fee (30¢)";

do {
	let c = Api.charge({
		price_cents = 10_000;
		fee_cents = 320;
		total_cents = 10_320;
		fee_bps = 290;
		fee_fixed_cents = 30;
	});
	assert c.subtotal == { currency = "usd"; amount = 10_000; decimals = 2 };
	assert c.fees.size() == 1 and c.fees[0].label_ == "Card fee (2.9% + 30¢)" and c.fees[0].amount.amount == 320;
	assert c.total.amount == 10_320;
	// No fee, no fee line: DFINITY's processor charges none.
	let free = Api.charge({
		price_cents = 10_000;
		fee_cents = 0;
		total_cents = 10_000;
		fee_bps = 0;
		fee_fixed_cents = 0;
	});
	assert free.fees.size() == 0 and free.total.amount == 10_000;
};
assert Api.isUsd(Api.usd(5)) and not Api.isUsd({ currency = "usd"; amount = 5; decimals = 0 });

// --- fundings, payments and problems ---------------------------------------------

do {
	let f = Api.fundingOf(order(#open, #purchase), false, 290, 30);
	assert f.reference == "order-123e4567-e89b-42d3-a456-426614174000";
	assert f.state == #awaiting_owner({ url = "https://checkout.stripe.com/c/pay/cs_1" });
	assert f.started_at == 1_000 and not f.automatic;
	assert (switch (f.charge) { case (?c) c.total.amount == 10_320; case null false });
	// A page not made yet, or a charge Stripe is settling, is on its way.
	assert Api.fundingOf({ order(#open, #topup) with page_url = null }, true, 0, 0).state == #pending;
	// A top-up the bank wants confirmed waits on its hosted invoice.
	assert Api.fundingOf(order(#requiresAction, #topup), true, 0, 0).state == #awaiting_owner({
		url = "https://invoice.stripe.com/i/in_1";
	});
	assert Api.fundingOf(order(#paid, #purchase), false, 0, 0).state == #pending;
	assert Api.fundingOf(order(#needsReview, #purchase), false, 0, 0).state == #pending;
	assert Api.fundingOf({ order(#funded, #purchase) with funded_block = ?42 }, false, 0, 0).state == #done({
		block = 42;
	});
	switch (Api.fundingOf({ order(#declined, #topup) with decline = ?{ code = "insufficient_funds"; next_step = #retryLater } }, true, 0, 0).state) {
		case (#failed { code; refunded }) assert code == #declined and not refunded;
		case _ assert false;
	};
	switch (Api.fundingOf({ order(#declined, #topup) with decline = ?{ code = "expired_card"; next_step = #updateCard } }, true, 0, 0).state) {
		case (#failed { code }) assert code == #expired_method;
		case _ assert false;
	};
	switch (Api.fundingOf(order(#expired, #purchase), false, 0, 0).state) {
		case (#failed { code }) assert code == #expired;
		case _ assert false;
	};
	switch (Api.fundingOf(order(#cancelled, #addFunds), false, 0, 0).state) {
		case (#failed { code }) assert code == #canceled;
		case _ assert false;
	};
	// A card authorized is on its way while the processor secures what it
	// pays for; released, it says why when the payer can act on it, and that
	// nothing was charged.
	assert Api.fundingOf(order(#authorized, #purchase), false, 0, 0).state == #pending;
	switch (Api.fundingOf({ order(#cancelled, #purchase) with decline = ?{ code = Api.NODES_TAKEN; next_step = #retryLater } }, false, 0, 0).state) {
		case (#failed { code; refunded }) assert code == #nodes_taken and not refunded;
		case _ assert false;
	};
	switch (Api.fundingOf({ order(#cancelled, #addFunds) with decline = ?{ code = Api.NOT_ACCEPTING; next_step = #retryLater } }, false, 0, 0).state) {
		case (#failed { code; refunded }) assert code == #not_accepting and not refunded;
		case _ assert false;
	};
	assert not Api.tookMoney(#authorized);
	// Paid and undeliverable: refunded once the refund is recorded.
	switch (Api.fundingOf(order(#undeliverable, #purchase), false, 0, 0).state) {
		case (#failed { code; refunded }) assert code == #not_delivered and not refunded;
		case _ assert false;
	};
	let refundedLate = {
		order(#refunded, #purchase) with refunds = [{
			id = "re_1";
			amount_cents = 10_320;
			at = 3_000 : Int64;
		}]
	};
	switch (Api.fundingOf(refundedLate, false, 0, 0).state) {
		case (#failed { code; refunded }) assert code == #not_delivered and refunded;
		case _ assert false;
	};
	// Delivered, and refunded on Stripe since: the cycles landed.
	assert Api.fundingOf({ refundedLate with funded_block = ?9 }, false, 0, 0).state == #done({
		block = 9;
	});
};

assert Api.failureOfDecline("authentication_required") == #authentication_failed;
assert Api.failureOfDecline("expired_card") == #expired_method;
assert Api.failureOfDecline("resource_missing") == #no_payment_method;
assert Api.failureOfDecline("insufficient_funds") == #declined;

do {
	assert Api.paymentOf(order(#open, #purchase), false, 0, 0) == null;
	assert Api.paymentOf(order(#declined, #topup), true, 0, 0) == null;
	let ?p = Api.paymentOf({ order(#funded, #purchase) with funded_block = ?42; funded_at = ?(5_000 : Int64) }, false, 290, 30) else Runtime.trap("expected a value");
	assert p.engine_id == "eng-7" and p.at == 5_000 and p.block == ?42 and not p.automatic;
	assert p.method == ?"Visa •• 4242" and p.refunded == null;
	assert p.receipt_url == ?"https://pay.stripe.com/receipts/r1";
	let ?r = Api.paymentOf({ order(#refunded, #purchase) with refunds = [{ id = "re_1"; amount_cents = 500; at = 3_000 : Int64 }] }, false, 0, 0) else Runtime.trap("expected a value");
	assert r.refunded == ?Api.usd(500) and r.block == null;
};

do {
	let ?confirm = Api.problemOfTopup(order(#requiresAction, #topup)) else Runtime.trap("expected a value");
	assert confirm.code == #needs_confirmation and confirm.url == ?"https://invoice.stripe.com/i/in_1" and confirm.since == 2_000;
	// A top-up whose attempt failed waits on its owner with its invoice
	// open: the problem says why, and its url is the invoice's hosted page.
	let awaiting = func(code : Text) : ?Api.Problem = Api.problemOfTopup({
		order(#requiresAction, #topup) with decline = ?{ code; next_step = #retryLater }
	});
	let ?open = awaiting("insufficient_funds") else Runtime.trap("expected a value");
	assert open.code == #declined and open.url == ?"https://invoice.stripe.com/i/in_1" and open.since == 2_000;
	assert open.message == "the payment was declined (insufficient_funds)";
	assert (switch (awaiting("expired_card")) { case (?p) p.code == #expired_method and p.url != null; case null false });
	assert (switch (awaiting("no_payment_method")) { case (?p) p.code == #no_payment_method and p.url != null; case null false });
	assert (switch (awaiting("authentication_required")) { case (?p) p.code == #needs_confirmation and p.url != null; case null false });
	let ?declined = Api.problemOfTopup({
		order(#declined, #topup) with decline = ?{ code = "card_declined"; next_step = #retryLater }
	}) else Runtime.trap("expected a value");
	assert declined.code == #declined and declined.url == null;
	let ?gone = Api.problemOfTopup({
		order(#declined, #topup) with decline = ?{ code = "missing"; next_step = #updateCard }
	}) else Runtime.trap("expected a value");
	assert gone.code == #no_payment_method;
	// A charge the bank wanted the cardholder for that ended declined (its
	// invoice not left open) reads as a confirmation, with no page.
	let ?asked = Api.problemOfTopup({
		order(#declined, #topup) with decline = ?{
			code = "authentication_required";
			next_step = #updateCard;
		}
	}) else Runtime.trap("expected a value");
	assert asked.code == #needs_confirmation and asked.url == null;
	assert Api.problemOfTopup({ order(#funded, #topup) with funded_block = ?1 }) == null;
	assert Api.problemOfTopup(order(#paid, #topup)) == null;
	// An open invoice voided because nothing wants it any more leaves no
	// problem behind.
	assert Api.problemOfTopup({
		order(#cancelled, #topup) with decline = ?{ code = "card_declined"; next_step = #retryLater }
	}) == null;
	// Its funding waits on the owner, on the same page.
	let waiting = Api.fundingOf({ order(#requiresAction, #topup) with decline = ?{ code = "card_declined"; next_step = #retryLater } }, true, 290, 30);
	assert waiting.state == #awaiting_owner({ url = "https://invoice.stripe.com/i/in_1" });
};

// --- refusals and labels --------------------------------------------------------------

assert Api.refusalOf(#Unauthorized) == #not_owner;
assert Api.refusalOf(#Paused) == #not_accepting;
assert Api.refusalOf(#InsufficientFunds({ needed = 2; available = 1 })) == #not_accepting;
assert Api.refusalOf(#NotFound("x")) == #not_found;
assert Api.refusalOf(#BadRequest("bad")) == #invalid("bad");
assert Api.refusalOf(#Stripe("down")) == #unavailable("down");

assert Api.methodLabel("visa", ?"4242", null) == "Visa •• 4242";
assert Api.methodLabel("amex", ?"0005", null) == "American Express •• 0005";
assert Api.methodLabel("link", null, null) == "Link";
assert Api.methodLabel("visa", ?"4242", ?"apple_pay") == "Apple Pay (Visa •• 4242)";
assert Api.methodLabel("someday", ?"1111", null) == "Someday •• 1111";

// --- the ids the API mints ---------------------------------------------------------

do {
	let a = Orders.idOfDigest(Orders.memo("seed-a"));
	let b = Orders.idOfDigest(Orders.memo("seed-b"));
	assert Orders.isValidId(a) and Orders.isValidId(b) and a != b;
	assert a.size() == 42;
	// Every byte pattern comes out as a v4 id.
	assert Orders.isValidId(Orders.idOfDigest("\FF\FF\FF\FF\FF\FF\FF\FF\FF\FF\FF\FF\FF\FF\FF\FF"));
	assert Orders.isValidId(Orders.idOfDigest("\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"));
};

// --- prices at the rate ---------------------------------------------------------------

// Rounded up: never sold for less than the rate says they are worth.
assert Pricing.centsForCycles(71_000_000_000_000, 710_000_000_000) == 10_000;
assert Pricing.centsForCycles(71_000_000_000_001, 710_000_000_000) == 10_001;
assert Pricing.centsForCycles(1, 710_000_000_000) == 1;
assert Pricing.cyclesForCents(50, 710_000_000_000) == 355_000_000_000;

do {
	let now = 1_800_000_000;
	let ns = func(s : Int) : Types.Timestamp = Int.toInt64(s * 1_000_000_000);
	// Five minutes before the reservation lapses.
	assert Pricing.fundingPageExpiry(now, ?ns(now + 3_600), 3_600) == ?(now + 3_300);
	// Never past Stripe's day.
	assert Pricing.fundingPageExpiry(now, ?ns(now + 200_000), 3_600) == ?(now + Pricing.MAX_EXPIRY_SECONDS);
	// Too soon for a page Stripe keeps open half an hour: none.
	assert Pricing.fundingPageExpiry(now, ?ns(now + 2_000), 3_600) == null;
	// No reservation: the setting's default.
	assert Pricing.fundingPageExpiry(now, null, 3_600) == ?(now + 3_600);
};

// --- top-ups ---------------------------------------------------------------------------

let settings : Api.TopupSettings = {
	enabled = true;
	trigger_days = 5;
	amount_days = 30;
	monthly_cap = ?Api.usd(50_000);
};
assert Topups.settingsProblem(settings) == null;
// The backend's own bounds, so every engine it imports fits.
assert Topups.settingsProblem({ settings with trigger_days = 1; amount_days = 1 }) == null;
assert Topups.settingsProblem({ settings with trigger_days = 365; amount_days = 365 }) == null;
assert Topups.settingsProblem({ settings with trigger_days = 0 }) != null;
assert Topups.settingsProblem({ settings with trigger_days = 366 }) != null;
assert Topups.settingsProblem({ settings with amount_days = 0 }) != null;
assert Topups.settingsProblem({ settings with amount_days = 366 }) != null;
assert Topups.settingsProblem({
	settings with monthly_cap = ?{ currency = "eur"; amount = 1; decimals = 2 }
}) != null;

do {
	let r = Topups.record("eng-7", payer, settings, null, 10);
	assert r.cap_cents == ?50_000 and r.enabled and r.created_at == 10;
	assert Topups.settingsOf(r) == settings;
	// New settings keep what was delivered and forget what blocked the old.
	let used = {
		r with last_funded = ?"order-x";
		blocked = ?{ code = #cap_reached; message = "m"; since = 5 : Int64 };
	};
	let again = Topups.record("eng-7", payer, { settings with enabled = false }, ?used, 20);
	assert again.last_funded == ?"order-x" and again.blocked == null and not again.enabled;
	assert again.created_at == 10 and again.updated_at == 20;

	let day = 86_400_000_000_000;
	let now = 100 * day;
	assert Topups.runwayDays(now, null) == null;
	assert Topups.runwayDays(now, ?Int.toInt64(now + 5 * day + 1)) == ?5;
	assert Topups.runwayDays(now, ?Int.toInt64(now - 1)) == ?0;
	assert Topups.isDue(r, now, ?Int.toInt64(now + 5 * day));
	assert not Topups.isDue(r, now, ?Int.toInt64(now + 5 * day + 1));
	assert not Topups.isDue(r, now, null);
	assert Topups.cyclesFor(r, 1_000) == 30_000;

	// One attempt a UTC day, named as the backend names its charge.
	assert Topups.reference("eng-7", "2026-10-20") == "topup-eng-7-2026-10-20";
	assert r.failed_days == 0 and r.last_attempt_at == null and r.next_attempt_at == null;
	// An attempt opened at 23:00 on day 100 that declines: one day failed,
	// the next tried from midnight.
	let late = Int.toInt64(now + 23 * 3_600_000_000_000);
	let opened = Topups.opened({ r with blocked = ?{ code = #cap_reached; message = "m"; since = 5 : Int64 } }, "topup-eng-7-a", late);
	assert opened.last_order == ?"topup-eng-7-a" and opened.blocked == null and opened.last_attempt_at == ?late;
	let failedOnce = Topups.failed(opened, "topup-eng-7-a", late);
	assert failedOnce.failed_days == 1 and failedOnce.next_attempt_at == ?Int.toInt64(now + day);
	// The same failure reported again (the event after the answer, a read of
	// the open invoice) counts once.
	assert Topups.failed(failedOnce, "topup-eng-7-a", late) == failedOnce;
	// An attempt that is no longer the last one counts for nothing.
	assert Topups.failed(failedOnce, "topup-eng-7-old", 0).failed_days == 1;
	// Day 100 is 1970-04-11.
	assert Topups.attemptedOn(failedOnce, "1970-04-11") and not Topups.attemptedOn(failedOnce, "1970-04-12");
	assert not Topups.attemptedOn(r, "1970-04-11");
	let next = Topups.opened(failedOnce, "topup-eng-7-b", Int.toInt64(now + day + 1));
	assert next.next_attempt_at == null and next.failed_days == 1;
	let failedTwice = Topups.failed(next, "topup-eng-7-b", Int.toInt64(now + day + 1));
	assert failedTwice.failed_days == 2 and failedTwice.next_attempt_at == ?Int.toInt64(now + 2 * day);
	// The next day pays the first attempt's open invoice again: that day's
	// attempt, counted from when it was made, not when the invoice opened.
	let retried = Topups.retried(failedOnce, "topup-eng-7-a", Int.toInt64(now + day + 3_600_000_000_000));
	assert retried.last_order == ?"topup-eng-7-a" and retried.next_attempt_at == null and retried.failed_days == 1;
	assert Topups.attemptedOn(retried, "1970-04-12");
	let failedAgain = Topups.failed(retried, "topup-eng-7-a", late);
	assert failedAgain.failed_days == 2 and failedAgain.next_attempt_at == ?Int.toInt64(now + 2 * day);
	// Voided as no longer wanted: nothing is failing, nothing to try.
	let closed = Topups.closed(failedAgain);
	assert closed.failed_days == 0 and closed.next_attempt_at == null and closed.last_order == ?"topup-eng-7-a";
	// Funds the owner added take the failure away; a top-up that paid is the
	// last one delivered.
	let added = Topups.paid(failedTwice, "order-added", false, false);
	assert added.failed_days == 0 and added.next_attempt_at == null and added.last_order == null and added.last_funded == null;
	let topped = Topups.paid(failedTwice, "topup-eng-7-b", true, false);
	assert topped.failed_days == 0 and topped.last_order == ?"topup-eng-7-b" and topped.last_funded == ?"topup-eng-7-b";
	// An attempt still open (under way, or its invoice waiting on the owner)
	// keeps showing until it ends: its order, its days failed, its next try.
	assert Topups.paid(next, "order-added", false, true).last_order == ?"topup-eng-7-b";
	let stillOpen = Topups.paid(failedTwice, "order-added", false, true);
	assert stillOpen.last_order == ?"topup-eng-7-b" and stillOpen.failed_days == 2 and stillOpen.next_attempt_at == failedTwice.next_attempt_at;
	let olderPaid = Topups.paid(failedTwice, "topup-eng-7-a", true, true);
	assert olderPaid.last_order == ?"topup-eng-7-b" and olderPaid.last_funded == ?"topup-eng-7-a";
	// New settings keep what the attempts left.
	assert Topups.record("eng-7", payer, settings, ?failedTwice, 30).failed_days == 2;
};

assert Topups.gate({ in_progress = false; tried_today = false; reading_shows_delivery = true }) == null;
assert Topups.gate({ in_progress = true; tried_today = false; reading_shows_delivery = true }) != null;
assert Topups.gate({ in_progress = false; tried_today = true; reading_shows_delivery = true }) != null;
assert Topups.gate({ in_progress = false; tried_today = false; reading_shows_delivery = false }) != null;
assert Topups.capAllows(null, 1_000_000, 1);
assert Topups.capAllows(?100, 40, 60);
assert not Topups.capAllows(?100, 41, 60);

// The month's days so far: 2026-10-16 is the 16th.
do {
	let days = Topups.daysOfMonthSoFar(1_792_108_800_000_000_000);
	assert days.size() == 16;
	assert days[0] == "2026-10-01" and days[15] == "2026-10-16";
	assert Topups.daysOfMonthSoFar(1_790_812_800_000_000_000) == ["2026-10-01"];
};

// The cap counts a top-up in the month it took the money: an invoice a
// September attempt left open, paid in October, is October's.
do {
	let oct16 : Int64 = 1_792_108_800_000_000_000;
	let sep30 : Int64 = 1_790_726_400_000_000_000;
	let now : Int = 1_792_108_800_000_000_000;
	let openedSep = {
		order(#funded, #topup) with opened_at = sep30;
		updated_at = oct16;
		funded_at = ?oct16;
	};
	assert Topups.paidInMonthOf(openedSep, now);
	assert not Topups.paidInMonthOf({ openedSep with funded_at = ?sep30 }, now);
	// Paid, its cycles on their way: when it was paid.
	assert Topups.paidInMonthOf({ openedSep with state = #paid; funded_at = null }, now);
	// Still open, or ended unpaid: nothing taken.
	assert not Topups.paidInMonthOf({ openedSep with state = #requiresAction; funded_at = null }, now);
	assert not Topups.paidInMonthOf({ openedSep with state = #cancelled; funded_at = null }, now);
};

do {
	let older = ?{ code = #declined; message = "a"; since = 1 : Int64; url = null : ?Text };
	let newer = ?{ code = #cap_reached; message = "b"; since = 2 : Int64; url = null : ?Text };
	assert Topups.newer(older, newer) == newer;
	assert Topups.newer(newer, older) == newer;
	assert Topups.newer(null, older) == older;
	assert Topups.newer(null, null) == null;
};

// The decision log keeps the newest, pages oldest first.
do {
	let log = Map.empty<Nat, Topups.Decision>();
	for (i in Nat.range(1, Topups.MAX_DECISIONS + 3)) {
		Topups.remember(log, { id = i; at = 0; engine_id = "eng-7"; subscription_id = 7; mode = #shadow; owner = payer; runway_days = ?3; daily_cost = 1; action = #skip("x") });
	};
	assert Map.size(log) == Topups.MAX_DECISIONS;
	let (first, next) = Topups.page(log, null, 2);
	assert first.size() == 2 and first[0].id == 3 and first[1].id == 4 and next == ?4;
	let (second, _) = Topups.page(log, next, 1);
	assert second[0].id == 5;
	let (rest, last) = Topups.page(log, ?(Topups.MAX_DECISIONS + 1), 0);
	assert rest.size() == 1 and rest[0].id == Topups.MAX_DECISIONS + 2 and last == null;
	let view = Topups.view({ first[0] with action = #charge({ cycles = 9; price_cents = 100; fee_cents = 3; total_cents = 103; reference = null }) }, 290, 30);
	assert view.mode == #shadow and view.engine_id == "eng-7";
	switch (view.action) {
		case (#charge c) assert c.charge.total.amount == 103 and c.charge.fees.size() == 1 and c.cycles == 9;
		case (#skip _) assert false;
	};
	assert Topups.view({ first[0] with mode = #live }, 0, 0).mode == #live;
};

assert Topups.pageSize(0, 500) == 500 and Topups.pageSize(10, 500) == 10 and Topups.pageSize(900, 500) == 500;

// The forecast covers each top-up in due order while the free cycles last; a
// blocked one charges nothing, and the first one not covered is when the
// processor runs short.
do {
	func item(engine : Text, due : Int64, cycles : Nat, blocked : ?Text) : Topups.ForecastItem = {
		engine_id = engine;
		due_at = due;
		cycles;
		charge = null;
		covered = false;
		blocked;
		discount = null;
	};
	let (items, short) = Topups.cover([item("c", 30, 50, null), item("a", 10, 40, null), item("b", 20, 100, ?"cap reached"), item("d", 40, 1, null)], 100, 5);
	assert items[0].engine_id == "a" and items[0].covered;
	// Blocked: not charged, so it takes nothing from what is free.
	assert items[1].engine_id == "b" and not items[1].covered;
	assert items[2].engine_id == "c" and items[2].covered;
	assert items[3].engine_id == "d" and not items[3].covered;
	assert short == ?40;
	let (_, plenty) = Topups.cover([item("a", 10, 40, null)], 1_000, 5);
	assert plenty == null;
};

// What the payer's coupon takes off each top-up the forecast expects, in due
// order: a `once` coupon off the first one charged only, whichever of the
// payer's engines it is for; a repeating one off those due before it ends; a
// blocked, uncovered or unpriced top-up none; a payer with no coupon known
// none. The charge stays what the invoice's line says, before the coupon.
do {
	let day : Int = 86_400_000_000_000;
	let now : Int = 1_792_108_800_000_000_000;
	let at = func(days : Int) : Int64 = Int.toInt64(now + days * day);
	let charge = ?Api.charge({
		price_cents = 4_226;
		fee_cents = 152;
		total_cents = 4_378;
		fee_bps = 290;
		fee_fixed_cents = 30;
	});
	func due(engine : Text, days : Int, blocked : ?Text) : Topups.ForecastItem = {
		engine_id = engine;
		due_at = at(days);
		cycles = 30_000_000_000_000;
		charge;
		covered = true;
		blocked;
		discount = null;
	};
	let base : Types.CustomerDiscount = {
		customer = "cus_1";
		id = "di_1";
		coupon = "co_once";
		name = null;
		off = #percent_bp(2_500);
		duration = #once;
		duration_in_months = null;
		end = null;
		used_by = null;
		read_at = 0;
	};
	// Alice pays for eng-a and eng-b with a once coupon; Bob for eng-c, 100 %
	// off until day 20; Carol for eng-d, with no coupon known.
	let bob = {
		base with id = "di_2";
		coupon = "co_platform";
		off = #percent_bp(10_000);
		duration = #repeating;
		duration_in_months = ?1;
		end = ?at(20);
	};
	let discountOf = func(engine : Text) : ?Types.CustomerDiscount = switch (engine) {
		case ("eng-a" or "eng-b") ?base;
		case "eng-c" ?bob;
		case _ null;
	};
	let items = Topups.discounted(
		[
			due("eng-b", 1, ?"cap reached"),
			due("eng-a", 2, null),
			due("eng-b", 3, null),
			due("eng-c", 4, null),
			{ due("eng-c", 5, null) with charge = null },
			due("eng-d", 6, null),
			due("eng-c", 25, null)
		],
		discountOf
	);
	// Blocked: charged nothing, so it leaves the once coupon to the next.
	assert items[0].discount == null;
	// 25 % of $43.78, to the nearest cent: Alice pays $32.83.
	assert items[1].discount == ?{ coupon = "co_once"; cents = 1_095 };
	// Her other engine's top-up comes after: the coupon is used up by then.
	assert items[2].discount == null;
	// Bob's: $0 while his coupon lasts, and the charge is unchanged.
	assert items[3].discount == ?{ coupon = "co_platform"; cents = 4_378 };
	assert items[3].charge == charge;
	// No rate, no charge priced: nothing to take off.
	assert items[4].discount == null;
	assert items[5].discount == null;
	// Past the end of Bob's coupon: the full price.
	assert items[6].discount == null;
	// One an invoice used up already takes nothing off the first either.
	let usedUp = Topups.discounted([due("eng-a", 2, null)], func(_) = ?{ base with used_by = ?"topup-eng-a-2026-10-15" });
	assert usedUp[0].discount == null;
	// One the free cycles do not cover is not invoiced (the pass skips it,
	// "float short"): it takes nothing off, and leaves the once coupon to the
	// payer's next one covered.
	let short = Topups.discounted([{ due("eng-a", 2, null) with covered = false }, due("eng-b", 3, null)], discountOf);
	assert short[0].discount == null;
	assert short[1].discount == ?{ coupon = "co_once"; cents = 1_095 };
};

Debug.print("PAYMENT PROCESSOR API OK");
