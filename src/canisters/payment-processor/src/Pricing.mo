/// What an order costs at this processor. The backend names the cycles and
/// what it priced them at; the processor converts nothing — it adds its fee on
/// top and takes off what a promotion code takes off the two. The buyer pays
/// `price + fee − discount`; the cycles delivered are exactly the ones asked,
/// whatever the fee or the discount, so N days bought are N days at every
/// processor and the fee is the only difference between them. Pure.

import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import Nat "mo:core/Nat";

import Types "./Types";

module {

	/// Stripe's floor: a charge below 50 cents is refused. A page a code
	/// makes free charges nothing and is no charge.
	public let MIN_CHARGEABLE_CENTS : Nat = 50;
	/// The most one order's cycles may cost: a million dollars.
	public let MAX_AMOUNT_CENTS : Nat = 100_000_000;
	/// The most one charge may come to before a discount: ten thousand
	/// dollars. A bound on the card, not on the arithmetic: a misread daily
	/// cost or a slip in the console's amount stops here, before Stripe is
	/// asked. Before the discount because a top-up's coupon is Stripe's to
	/// apply: its invoice line is what the processor sends, and the coupon
	/// it knows is only as last read (`customerDiscountCents`).
	public let MAX_CHARGE_CENTS : Nat = 1_000_000;
	public let OVER_MAX_CHARGE : Text = "over the maximum per charge";
	/// The most cycles one order may ask for: a thousand times what a million
	/// dollars buys at the most a dollar is ever worth (one XDR), so it only
	/// bounds the arithmetic.
	public let MAX_CYCLES : Nat = 1_000_000_000_000_000_000_000;
	/// A fee is at most the price itself, and its fixed part a hundred dollars.
	public let MAX_FEE_BPS : Nat = 10_000;
	public let MAX_FEE_FIXED_CENTS : Nat = 10_000;
	public let MAX_CODE_LENGTH : Nat = 64;

	/// Stripe refuses a page that closes in under half an hour, or past a
	/// day: a minute of margin on each side for the clocks.
	public let MIN_EXPIRY_SECONDS : Nat = 1_860;
	public let MAX_EXPIRY_SECONDS : Nat = 86_340;

	public type Discount = {
		#percent_bp : Nat;
		#amount_cents : Nat;
	};

	/// Why `cycles` cannot be one order's.
	public func cyclesProblem(cycles : Nat) : ?Text {
		if (cycles == 0) return ?"cycles is zero";
		if (cycles > MAX_CYCLES) return ?"cycles is beyond what one order takes";
		null;
	};

	/// Why the money the backend named cannot be one order's: no cycles, more
	/// than an order takes, a price past what one order takes, or no rate to
	/// stamp. The price itself is never second-guessed — every processor is
	/// locked to the same peg — these are only the bounds of the arithmetic
	/// and of what Stripe charges.
	public func moneyProblem(money : Types.Money) : ?Text {
		switch (cyclesProblem(money.cycles)) { case (?r) return ?r; case null {} };
		if (money.cycles_per_usd == 0) return ?"cycles_per_usd is zero";
		if (money.price_cents > MAX_AMOUNT_CENTS) return ?("the price of " # dollars(money.price_cents) # " is beyond what one order takes");
		null;
	};

	/// The processor's fee on a price: its basis points, rounded down, plus the
	/// fixed part.
	public func feeCents(priceCents : Nat, feeBps : Nat, feeFixedCents : Nat) : Nat = priceCents * feeBps / 10_000 + feeFixedCents;

	/// Cents a code takes off a subtotal, as Stripe takes them: its percent
	/// to the nearest cent, or its amount, never more than the subtotal.
	public func discountCents(subtotalCents : Nat, discount : Discount) : Nat {
		let off = switch (discount) {
			case (#percent_bp bp) (subtotalCents * bp + 5_000) / 10_000;
			case (#amount_cents cents) cents;
		};
		if (off > subtotalCents) subtotalCents else off;
	};

	/// What a payer's customer discount takes off a top-up invoice of
	/// `subtotalCents` (its one line: the cycles' price and the fee)
	/// finalized at `at` (nanoseconds), as `discountCents` takes a code's: never
	/// more than the subtotal, so a 100% coupon makes the charge $0 and none
	/// makes it less. `null` when it does not apply: a `once` coupon an
	/// invoice used up, a discount ended by `at`, or an amount off in a
	/// currency other than the invoice's (USD).
	public func customerDiscountCents(d : Types.CustomerDiscount, subtotalCents : Nat, at : Int) : ?Nat {
		if (d.duration == #once and d.used_by != null) return null;
		switch (d.end) {
			case (?end) if (at >= Int64.toInt(end)) return null;
			case null {};
		};
		switch (d.off) {
			case (#percent_bp bp) ?discountCents(subtotalCents, #percent_bp bp);
			case (#amount { cents; currency }) if (currency == "usd") ?discountCents(subtotalCents, #amount_cents cents) else null;
		};
	};

	/// Why a total cannot be paid: Stripe charges nothing below its minimum.
	/// Nothing at all is fine: a code that takes the whole subtotal off makes
	/// a free page, which Stripe completes without a charge. A charge on a
	/// saved card has no code, so its total is never 0.
	public func totalProblem(totalCents : Nat) : ?Text {
		if (totalCents == 0 or totalCents >= MIN_CHARGEABLE_CENTS) return null;
		?("the total of " # dollars(totalCents) # " is below Stripe's minimum charge of " # dollars(MIN_CHARGEABLE_CENTS));
	};

	/// The money as given and the processor's fee on its price, before any
	/// code; or why it cannot be one order (`moneyProblem`), or one charge
	/// (`MAX_CHARGE_CENTS`).
	public func priceAndFee(
		args : {
			money : Types.Money;
			fee_bps : Nat;
			fee_fixed_cents : Nat;
		}
	) : { #ok : { price_cents : Nat; fee_cents : Nat }; #err : Text } {
		switch (moneyProblem(args.money)) { case (?r) return #err(r); case null {} };
		let price = args.money.price_cents;
		let fee = feeCents(price, args.fee_bps, args.fee_fixed_cents);
		if (price + fee > MAX_CHARGE_CENTS) return #err(OVER_MAX_CHARGE);
		#ok({ price_cents = price; fee_cents = fee });
	};

	/// The quote of the money the backend named, with the discount of a code
	/// that applies (a code judged not to is the caller's to report, on the
	/// quote without it); or why it cannot be sold as one order:
	/// `priceAndFee`'s reasons, or a total Stripe would not charge
	/// (`totalProblem`).
	public func quote(
		args : {
			money : Types.Money;
			fee_bps : Nat;
			fee_fixed_cents : Nat;
			discount : ?Discount;
			code_allows_nano : Bool;
			/// Whether the account covers the money's cycles right now
			/// (`Status.canCover`); the quote carries it for the buyer's picker.
			can_fund : Bool;
		}
	) : { #ok : Types.Quote; #err : Text } {
		let { price_cents = price; fee_cents = fee } = switch (priceAndFee(args)) {
			case (#ok p) p;
			case (#err r) return #err(r);
		};
		let subtotal = price + fee;
		let discount = switch (args.discount) {
			case (?d) discountCents(subtotal, d);
			case null 0;
		};
		// A discount is at most the subtotal.
		let total : Nat = subtotal - discount;
		switch (totalProblem(total)) { case (?r) return #err(r); case null {} };
		#ok({
			price_cents = price;
			fee_cents = fee;
			discount_cents = discount;
			total_cents = total;
			code_valid = true;
			code_reason = null;
			code_allows_nano = args.code_allows_nano;
			can_fund = args.can_fund;
		});
	};

	/// Unix seconds the page closes at: the backend's deadline when it named
	/// one (nanoseconds), else the setting, held to Stripe's window.
	public func expiresAt(nowSeconds : Int, requested : ?Types.Timestamp, defaultSeconds : Nat) : Int {
		let wanted : Int = switch (requested) {
			case (?ns) Int64.toInt(ns) / 1_000_000_000;
			case null nowSeconds + defaultSeconds;
		};
		let earliest = nowSeconds + MIN_EXPIRY_SECONDS;
		let latest = nowSeconds + MAX_EXPIRY_SECONDS;
		Int.max(earliest, Int.min(latest, wanted));
	};

	// --- the processor API: priced here, at the processor's own rate ------------

	/// How long before a reservation lapses its page closes: the margin in
	/// which a payment made at the last moment still lands before it.
	public let RESERVATION_LEAD_SECONDS : Nat = 300;

	/// What `cycles` cost at `cyclesPerUsd`, rounded up to the cent, as the
	/// backend's `CyclesRate::cents_for_cycles` rounds: a processor never
	/// sells cycles for less than the rate says they are worth.
	public func centsForCycles(cycles : Nat, cyclesPerUsd : Nat) : Nat {
		if (cyclesPerUsd == 0) return 0;
		(cycles * 100 + cyclesPerUsd - 1) / cyclesPerUsd;
	};

	/// The cycles `cents` buy at `cyclesPerUsd`, rounded down: never more
	/// than was paid for.
	public func cyclesForCents(cents : Nat, cyclesPerUsd : Nat) : Nat = cents * cyclesPerUsd / 100;

	/// Unix seconds a funding's page closes at. A reserved engine's page
	/// closes `RESERVATION_LEAD_SECONDS` before the reservation lapses
	/// (`reservationEnd`, nanoseconds), and never later than Stripe's day;
	/// `null` when that is sooner than the least Stripe accepts, since the
	/// page would then outlive the reservation. Without a reservation, the
	/// setting's default within Stripe's window.
	public func fundingPageExpiry(nowSeconds : Int, reservationEnd : ?Types.Timestamp, defaultSeconds : Nat) : ?Int {
		let ?end = reservationEnd else return ?expiresAt(nowSeconds, null, defaultSeconds);
		let deadline = Int64.toInt(end) / 1_000_000_000 - RESERVATION_LEAD_SECONDS;
		if (deadline < nowSeconds + MIN_EXPIRY_SECONDS) return null;
		?Int.min(deadline, nowSeconds + MAX_EXPIRY_SECONDS);
	};

	/// `$12.34`: cents as a buyer reads them.
	public func dollars(cents : Nat) : Text {
		let c = cents % 100;
		"$" # Nat.toText(cents / 100) # "." # (if (c < 10) "0" else "") # Nat.toText(c);
	};
};
