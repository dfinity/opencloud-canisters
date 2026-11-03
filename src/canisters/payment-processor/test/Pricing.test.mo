/// Pins what an order costs at a processor now that the backend prices it:
/// the price echoed as given, the fee on top of it (its basis points rounded
/// down, plus the fixed part), the discount a code takes off price and fee
/// together, the total the buyer pays, and the cycles — exactly the ones
/// asked, whatever the fee or the discount; what cannot be one order (no
/// cycles, too many, no rate to stamp, a price past what one order takes, a
/// subtotal past the most one charge may be, a total below Stripe's minimum
/// charge); the page's deadline held to Stripe's window; and what a
/// customer's coupon takes off a top-up's invoice while it applies. Driven by
/// `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Int "mo:core/Int";
import Runtime "mo:core/Runtime";

import Pricing "../src/Pricing";
import Types "../src/Types";

// 0.75 T cycles a dollar: what the backend priced at, stamped on Stripe.
let RATE : Nat = 750_000_000_000;
let T : Nat = 1_000_000_000_000;

/// The money the backend names for `cycles` at `RATE`, priced as its
/// `CyclesRate::cents_for_cycles` prices them (rounded up to the cent).
func money(cycles : Nat) : Types.Money = {
	cycles;
	price_cents = (cycles * 100 + RATE - 1) / RATE;
	cycles_per_usd = RATE;
};

func priced(m : Types.Money, feeBps : Nat, feeFixedCents : Nat, discount : ?Pricing.Discount) : Types.Quote {
	switch (
		Pricing.quote({
			money = m;
			fee_bps = feeBps;
			fee_fixed_cents = feeFixedCents;
			discount;
			code_allows_nano = false;
			can_fund = true;
		})
	) {
		case (#ok q) q;
		case (#err reason) Runtime.trap("refused: " # reason);
	};
};

func refusal(m : Types.Money, feeBps : Nat, feeFixedCents : Nat, discount : ?Pricing.Discount) : Text {
	switch (
		Pricing.quote({
			money = m;
			fee_bps = feeBps;
			fee_fixed_cents = feeFixedCents;
			discount;
			code_allows_nano = false;
			can_fund = true;
		})
	) {
		case (#ok q) Runtime.trap("priced at " # debug_show (q.total_cents) # " cents");
		case (#err reason) reason;
	};
};

// The fee: 2.9 % rounded down, plus 30 cents.
assert Pricing.feeCents(10_000, 290, 30) == 320;
assert Pricing.feeCents(999, 290, 30) == 28 + 30; // 28.97 rounds down
assert Pricing.feeCents(10_000, 0, 0) == 0;

// No fee, no code: the price is the total, echoed exactly as given.
do {
	let q = priced(money(75 * T), 0, 0, null);
	assert q.price_cents == 10_000 and q.fee_cents == 0 and q.discount_cents == 0 and q.total_cents == 10_000;
	assert q.code_valid and q.code_reason == null;
};

// The processor converts nothing: a price the backend names is the price,
// however little it matches the cycles at the rate it stamped.
do {
	let q = priced({ cycles = 75 * T; price_cents = 4_200; cycles_per_usd = RATE }, 0, 0, null);
	assert q.price_cents == 4_200 and q.total_cents == 4_200;
};

// A fee: the buyer pays it on top of the price as given.
do {
	let q = priced(money(75 * T), 290, 30, null);
	assert q.price_cents == 10_000 and q.fee_cents == 320 and q.total_cents == 10_320;
};

// A price of a cent more carries a fee on that cent too.
do {
	let q = priced(money(75 * T + 1), 290, 30, null);
	assert q.price_cents == 10_001;
	assert q.fee_cents == 290 + 30; // 290.029 rounds down
	assert q.total_cents == 10_321;
};

// A code: off price and fee together, as Stripe takes it off the one line.
do {
	let percent = priced(money(75 * T), 290, 30, ?#percent_bp(2_000));
	assert percent.discount_cents == 2_064; // 20 % of 10,320
	assert percent.total_cents == 10_320 - 2_064;
	let amount = priced(money(75 * T), 0, 0, ?#amount_cents(2_500));
	assert amount.discount_cents == 2_500 and amount.total_cents == 7_500;
};

// The percent rounds to the nearest cent, as Stripe's does; a code never
// takes off more than the subtotal.
assert Pricing.discountCents(999, #percent_bp(1_250)) == 125; // 124.875
assert Pricing.discountCents(1_000, #percent_bp(10_000)) == 1_000;
assert Pricing.discountCents(1_050, #amount_cents(5_000)) == 1_050;

// Stripe's minimum charge: a total of 50 cents is charged, one below is
// refused, with the fee, or after a code, alike; nothing at all is a page a
// code makes free.
assert Pricing.totalProblem(0) == null;
assert Pricing.totalProblem(1) == ?"the total of $0.01 is below Stripe's minimum charge of $0.50";
assert Pricing.totalProblem(30) == ?"the total of $0.30 is below Stripe's minimum charge of $0.50";
assert Pricing.totalProblem(49) == ?"the total of $0.49 is below Stripe's minimum charge of $0.50";
assert Pricing.totalProblem(50) == null;
do {
	// 50 cents' worth of cycles, no fee.
	let fifty = 375_000_000_000;
	assert priced(money(fifty), 0, 0, null).total_cents == 50;
	assert refusal(money(fifty - 7_500_000_000), 0, 0, null) == "the total of $0.49 is below Stripe's minimum charge of $0.50";
	// The fee lifts a 20-cent price over it.
	assert priced(money(150_000_000_000), 0, 30, null).total_cents == 50;
	// A code that leaves less than the minimum is refused: $0.30 of $103.20.
	assert refusal(money(75 * T), 290, 30, ?#amount_cents(10_290)) == "the total of $0.30 is below Stripe's minimum charge of $0.50";
	assert refusal(money(75 * T), 0, 0, ?#amount_cents(9_951)) == "the total of $0.49 is below Stripe's minimum charge of $0.50";
	assert priced(money(75 * T), 0, 0, ?#amount_cents(9_950)).total_cents == 50;
	// A code that takes everything off: free, whether it is 100 % or worth
	// more than the subtotal.
	let free = priced(money(75 * T), 290, 30, ?#percent_bp(10_000));
	assert free.price_cents == 10_000 and free.fee_cents == 320;
	assert free.discount_cents == 10_320 and free.total_cents == 0;
	let over = priced(money(75 * T), 0, 30, ?#amount_cents(50_000));
	assert over.discount_cents == 10_030 and over.total_cents == 0;
	// Too small a price stays refused without a code.
	assert refusal(money(7_500_000_000), 0, 0, null) == "the total of $0.01 is below Stripe's minimum charge of $0.50";
};

// The price and fee before any code: bounded like the quote, never floored,
// so a code can be judged on a subtotal below the minimum.
switch (Pricing.priceAndFee({ money = money(7_500_000_000); fee_bps = 0; fee_fixed_cents = 0 })) {
	case (#ok p) assert p.price_cents == 1 and p.fee_cents == 0;
	case (#err reason) Runtime.trap(reason);
};
switch (Pricing.priceAndFee({ money = money(0); fee_bps = 0; fee_fixed_cents = 0 })) {
	case (#ok _) Runtime.trap("priced no cycles");
	case (#err reason) assert reason == "cycles is zero";
};

// No cycles, or more than an order takes.
assert Pricing.cyclesProblem(0) == ?"cycles is zero";
assert Pricing.cyclesProblem(1) == null;
assert Pricing.cyclesProblem(Pricing.MAX_CYCLES) == null;
assert Pricing.cyclesProblem(Pricing.MAX_CYCLES + 1) == ?"cycles is beyond what one order takes";
assert refusal(money(0), 0, 30, null) == "cycles is zero";

// What the money itself must be: cycles, a rate to stamp, and a price one
// order takes. The price is never second-guessed, only bounded.
assert Pricing.moneyProblem(money(75 * T)) == null;
assert Pricing.moneyProblem({ cycles = 0; price_cents = 10_000; cycles_per_usd = RATE }) == ?"cycles is zero";
assert Pricing.moneyProblem({ cycles = 75 * T; price_cents = 10_000; cycles_per_usd = 0 }) == ?"cycles_per_usd is zero";
assert Pricing.moneyProblem({
	cycles = 75 * T;
	price_cents = Pricing.MAX_AMOUNT_CENTS;
	cycles_per_usd = RATE;
}) == null;
assert Pricing.moneyProblem({
	cycles = 75 * T;
	price_cents = Pricing.MAX_AMOUNT_CENTS + 1;
	cycles_per_usd = RATE;
}) == ?"the price of $1000000.01 is beyond what one order takes";
assert refusal({ cycles = 75 * T; price_cents = Pricing.MAX_AMOUNT_CENTS + 1; cycles_per_usd = RATE }, 0, 0, null) == "the price of $1000000.01 is beyond what one order takes";

// One charge comes to at most $10,000 with the fee, before any code: a code
// that would bring a bigger one under it does not make it chargeable.
do {
	let most = { cycles = 75 * T; price_cents = Pricing.MAX_CHARGE_CENTS; cycles_per_usd = RATE };
	assert priced(most, 0, 0, null).total_cents == Pricing.MAX_CHARGE_CENTS;
	assert refusal({ most with price_cents = Pricing.MAX_CHARGE_CENTS + 1 }, 0, 0, null) == "over the maximum per charge";
	// $9,717.89 and its fee of $282.11 (2.9 %, rounded down, and 30 cents)
	// are the most; a cent more is over.
	assert priced({ most with price_cents = 971_789 }, 290, 30, null).total_cents == Pricing.MAX_CHARGE_CENTS;
	assert refusal({ most with price_cents = 971_790 }, 290, 30, null) == "over the maximum per charge";
	assert refusal({ most with price_cents = Pricing.MAX_CHARGE_CENTS + 1 }, 0, 0, ?#percent_bp(5_000)) == "over the maximum per charge";
};

// A code that applies opens nano nodes when its coupon does.
do {
	let args = {
		money = money(75 * T);
		fee_bps = 0;
		fee_fixed_cents = 0;
		discount = ?#percent_bp(1_000);
		code_allows_nano = true;
		can_fund = true;
	};
	switch (Pricing.quote(args)) {
		case (#ok q) assert q.code_allows_nano and q.code_valid;
		case (#err reason) Runtime.trap(reason);
	};
	switch (Pricing.quote({ args with code_allows_nano = false })) {
		case (#ok q) assert not q.code_allows_nano;
		case (#err reason) Runtime.trap(reason);
	};
};

// The page's deadline: the backend's, held between half an hour (and a
// minute) and a day (less a minute); the setting when none.
do {
	let now = 1_700_000_000;
	assert Pricing.expiresAt(now, null, 3_600) == now + 3_600;
	assert Pricing.expiresAt(now, null, 60) == now + Pricing.MIN_EXPIRY_SECONDS;
	assert Pricing.expiresAt(now, ?(1_700_007_200_000_000_000 : Int64), 3_600) == now + 7_200;
	assert Pricing.expiresAt(now, ?(1_700_000_100_000_000_000 : Int64), 3_600) == now + Pricing.MIN_EXPIRY_SECONDS;
	assert Pricing.expiresAt(now, ?(1_800_000_000_000_000_000 : Int64), 3_600) == now + Pricing.MAX_EXPIRY_SECONDS;
	assert Pricing.expiresAt(now, ?(0 : Int64), 3_600) == now + Pricing.MIN_EXPIRY_SECONDS;
};

// Whether the account covers the cycles rides the quote as given: the price
// is the same either way, and the flag only says the buyer should pick
// another processor.
do {
	let args = {
		money = money(75 * T);
		fee_bps = 290;
		fee_fixed_cents = 30;
		discount = null;
		code_allows_nano = false;
		can_fund = false;
	};
	switch (Pricing.quote(args)) {
		case (#ok q) {
			assert not q.can_fund;
			assert q.total_cents == priced(money(75 * T), 290, 30, null).total_cents;
		};
		case (#err reason) Runtime.trap(reason);
	};
	switch (Pricing.quote({ args with can_fund = true })) {
		case (#ok q) assert q.can_fund;
		case (#err reason) Runtime.trap(reason);
	};
};

// A customer's coupon off a top-up's invoice, its one line $43.79 (the
// price and the fee): what Stripe takes off, as a code's is taken, and only
// while it applies.
do {
	let DAY : Int = 86_400_000_000_000;
	let now : Int = 1_792_108_800_000_000_000;
	let line = 4_379;
	let coupon : Types.CustomerDiscount = {
		customer = "cus_1";
		id = "di_1";
		coupon = "co_1";
		name = ?"Launch";
		off = #percent_bp(2_000);
		duration = #forever;
		duration_in_months = null;
		end = null;
		used_by = null;
		read_at = 0;
	};
	// A percent, to the nearest cent: 20 % of $43.79 is $8.758.
	assert Pricing.customerDiscountCents(coupon, line, now) == ?876;
	assert Pricing.customerDiscountCents({ coupon with off = #percent_bp(1_250) }, 999, now) == ?125;
	// An amount, in the invoice's currency.
	assert Pricing.customerDiscountCents({ coupon with off = #amount({ cents = 1_000; currency = "usd" }) }, line, now) == ?1_000;
	// One in another currency is not taken off a USD invoice.
	assert Pricing.customerDiscountCents({ coupon with off = #amount({ cents = 1_000; currency = "eur" }) }, line, now) == null;
	// Never below $0: 100 % off, or an amount worth more than the line, makes
	// the charge $0, the platform-paid customer's top-up.
	assert Pricing.customerDiscountCents({ coupon with off = #percent_bp(10_000) }, line, now) == ?line;
	assert Pricing.customerDiscountCents({ coupon with off = #amount({ cents = 50_000; currency = "usd" }) }, line, now) == ?line;
	// A `once` coupon applies until an invoice uses it up, then never again.
	let once = { coupon with duration = #once };
	assert Pricing.customerDiscountCents(once, line, now) == ?876;
	assert Pricing.customerDiscountCents({ once with used_by = ?"topup-eng-7-2026-10-16" }, line, now) == null;
	// A `repeating` coupon applies until its discount ends, not at or after.
	let repeating = {
		coupon with duration = #repeating;
		duration_in_months = ?3;
		end = ?Int.toInt64(now + 10 * DAY);
	};
	assert Pricing.customerDiscountCents(repeating, line, now) == ?876;
	assert Pricing.customerDiscountCents(repeating, line, now + 10 * DAY - 1) == ?876;
	assert Pricing.customerDiscountCents(repeating, line, now + 10 * DAY) == null;
	assert Pricing.customerDiscountCents(repeating, line, now + 30 * DAY) == null;
	// A `forever` one never ends; nor does marking one used stop it.
	assert Pricing.customerDiscountCents({ coupon with used_by = ?"order-1" }, line, now + 3_650 * DAY) == ?876;
};

assert Pricing.dollars(12_345) == "$123.45";
assert Pricing.dollars(5) == "$0.05";

Debug.print("PAYMENT PROCESSOR PRICING OK");
