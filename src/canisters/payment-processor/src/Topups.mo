/// Automatic top-ups: what an engine's owner set (`setTopup`), and the rules
/// the five-minute pass decides by. Every pass reads the engine canister's
/// funding positions and charges an active engine when its runway has fallen
/// to the owner's trigger, nothing of its is in progress, nothing was tried
/// for it this UTC day (one attempt a day, under `reference`), the month's
/// cap allows the charge, and the account's last reading already shows this
/// processor's last delivery — so a top-up never follows one the engine
/// canister has not counted yet. An attempt that fails leaves its invoice
/// open: the next day's attempt pays that same invoice again, and nothing
/// new is invoiced while it is open. Pure, but for the store.
///
/// The settings belong to the principal that set them (`owner`); before every
/// charge the pass asks the engine canister again whether the engine exists
/// and the owner may still manage it, and drops the settings otherwise.

import Array "mo:core/Array";
import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Order "mo:core/Order";
import Text "mo:core/Text";

import Api "./Api";
import Dates "./Dates";
import Pricing "./Pricing";
import Types "./Types";

module {

	/// `off`: nothing is decided. `shadow`: every decision is recorded and
	/// nothing is charged, to compare with the backend's own top-ups before
	/// the cutover. `live`: decisions are charged.
	public type Mode = Types.TopupMode;

	/// One engine's settings as the backend kept them, for the migration
	/// (`importTopups`): the payer whose card the backend charged, and that
	/// payer's customer on the Stripe account the backend shares with this
	/// processor.
	public type Imported = {
		engine_id : Text;
		owner : Principal;
		settings : Api.TopupSettings;
		customer : Text;
	};

	/// A decision as `listTopupDecisions` answers it (§4, operator calls).
	/// `off` decides nothing, so a decision was `shadow` or `live`.
	public type DecisionView = {
		at : Int64;
		engine_id : Text;
		mode : { #shadow; #live };
		action : {
			#charge : { cycles : Nat; charge : Api.Charge };
			#skip : Text;
		};
	};

	public type DecisionsArgs = { after : ?Nat; limit : Nat };

	public type DecisionsPage = { decisions : [DecisionView]; next : ?Nat };

	public type Row = { engine_id : Text; topup : Api.Topup };

	public type RowsArgs = { after : ?Text; limit : Nat };

	public type RowsPage = { rows : [Row]; next : ?Text };

	/// What the payer's coupon takes off a top-up the forecast expects: the
	/// coupon's id, and the cents off its charge's total.
	public type ForecastDiscount = { coupon : Text; cents : Nat };

	/// One top-up the forecast expects (§4, operator calls).
	public type ForecastItem = {
		engine_id : Text;
		/// When the runway reaches `trigger_days`.
		due_at : Int64;
		cycles : Nat;
		/// At today's rate, before the payer's coupon: what the invoice's
		/// line says.
		charge : ?Api.Charge;
		/// The processor's free cycles cover it, after the ones before it.
		covered : Bool;
		blocked : ?Text;
		/// What the payer's coupon, as last read, takes off `charge`
		/// (`discounted`): the payer pays the total less this.
		discount : ?ForecastDiscount;
	};

	public type Forecast = {
		horizon_days : Nat;
		/// Soonest first.
		items : [ForecastItem];
		/// When free cycles stop covering the next one.
		runs_short_at : ?Int64;
		positions_read_at : ?Int64;
		/// What the covered flags were counted against.
		free_cycles : Nat;
	};

	/// How far the forecast looks.
	public let FORECAST_DAYS : Nat = 30;
	public let MAX_ROWS_PAGE : Nat = 500;

	/// Why a due pass charged nothing before it got as far as a charge.
	public type Blocked = {
		code : { #cap_reached; #no_payment_method; #other };
		message : Text;
		since : Int64;
	};

	/// One engine's settings, as stored. The cap is held in cents: the only
	/// currency this processor takes.
	public type Record = {
		engine_id : Text;
		owner : Principal;
		enabled : Bool;
		trigger_days : Nat;
		amount_days : Nat;
		cap_cents : ?Nat;
		/// The automatic funding attempted last, and the one delivered last.
		/// Whatever funding of the engine pays next clears `last_order` when
		/// it is not a top-up and the attempt is over: its failure is no
		/// longer the owner's problem. An attempt whose invoice is still open
		/// stays (`paid`).
		last_order : ?Text;
		last_funded : ?Text;
		blocked : ?Blocked;
		/// Attempts that failed since a funding of the engine last paid. One
		/// attempt a UTC day, so the days in a row the top-up failed.
		failed_days : Nat;
		/// When the last attempt was made: `last_order` opened, or its open
		/// invoice paid again.
		last_attempt_at : ?Int64;
		/// While the last attempt failed and nothing paid since: the first
		/// pass of the next UTC day, when the engine is still due then.
		next_attempt_at : ?Int64;
		created_at : Int64;
		updated_at : Int64;
	};

	public type Store = Map.Map<Text, Record>;

	/// What a pass decided for one engine, as `listTopupDecisions` reads it.
	public type Action = {
		/// Charged (`live`), or what would have been (`shadow`, no reference).
		#charge : {
			cycles : Nat;
			price_cents : Nat;
			fee_cents : Nat;
			total_cents : Nat;
			reference : ?Text;
		};
		#skip : Text;
	};

	public type Decision = {
		id : Nat;
		at : Int64;
		engine_id : Text;
		subscription_id : Nat;
		mode : Mode;
		owner : Principal;
		runway_days : ?Nat;
		daily_cost : Nat;
		action : Action;
	};

	public type Decisions = Map.Map<Nat, Decision>;

	public let MIN_TRIGGER_DAYS : Nat = 1;
	public let MAX_TRIGGER_DAYS : Nat = 365;
	public let MIN_AMOUNT_DAYS : Nat = 1;
	public let MAX_AMOUNT_DAYS : Nat = 365;

	public let PASS_SECONDS : Nat = 300;
	/// Decisions kept; the oldest go first.
	public let MAX_DECISIONS : Nat = 5_000;
	public let MAX_DECISIONS_PAGE : Nat = 500;
	/// Settings an import takes at a time.
	public let MAX_IMPORT : Nat = 500;

	/// Why the settings cannot be stored.
	public func settingsProblem(s : Api.TopupSettings) : ?Text {
		if (s.trigger_days < MIN_TRIGGER_DAYS or s.trigger_days > MAX_TRIGGER_DAYS) return ?("trigger_days is " # Nat.toText(MIN_TRIGGER_DAYS) # " to " # Nat.toText(MAX_TRIGGER_DAYS));
		if (s.amount_days < MIN_AMOUNT_DAYS or s.amount_days > MAX_AMOUNT_DAYS) return ?("amount_days is " # Nat.toText(MIN_AMOUNT_DAYS) # " to " # Nat.toText(MAX_AMOUNT_DAYS));
		switch (s.monthly_cap) {
			case (?cap) if (not Api.isUsd(cap)) return ?"monthly_cap is in usd cents (decimals 2)";
			case null {};
		};
		null;
	};

	public func record(engineId : Text, owner : Principal, s : Api.TopupSettings, previous : ?Record, now : Int64) : Record {
		let cap_cents = switch (s.monthly_cap) { case (?cap) ?cap.amount; case null null };
		switch (previous) {
			case (?p) ({
				p with owner;
				enabled = s.enabled;
				trigger_days = s.trigger_days;
				amount_days = s.amount_days;
				cap_cents;
				// New settings start clean: what blocked the old ones is
				// decided again on the next pass.
				blocked = null;
				updated_at = now;
			});
			case null ({
				engine_id = engineId;
				owner;
				enabled = s.enabled;
				trigger_days = s.trigger_days;
				amount_days = s.amount_days;
				cap_cents;
				last_order = null;
				last_funded = null;
				blocked = null;
				failed_days = 0;
				last_attempt_at = null;
				next_attempt_at = null;
				created_at = now;
				updated_at = now;
			});
		};
	};

	/// The funding id of the engine's attempt on `day` (`YYYY-MM-DD`, UTC),
	/// whoever decides it: the backend's monitor names its charges the same
	/// way, so both deciding on one day answer one funding.
	public func reference(engineId : Text, day : Types.Day) : Text = "topup-" # engineId # "-" # day;

	/// The settings once an automatic funding of the engine opened: what the
	/// owner is shown of the attempt until it ends. Nothing blocked it.
	public func opened(r : Record, orderId : Text, at : Int64) : Record = {
		r with last_order = ?orderId;
		last_attempt_at = ?at;
		next_attempt_at = null;
		blocked = null;
	};

	/// The settings once the last attempt, on `orderId`, failed: one more day
	/// failed, and the next tried from the UTC midnight after the attempt
	/// (`last_attempt_at`, else `fallbackAt`, when the order opened). Once an
	/// attempt: its invoice stays open, so its failure is reported again (the
	/// signed event after the charge's answer, every read of the invoice), and
	/// a report once `next_attempt_at` is set counts for nothing. Nor does an
	/// attempt that is no longer the last one.
	public func failed(r : Record, orderId : Text, fallbackAt : Int64) : Record {
		if (r.last_order != ?orderId or r.next_attempt_at != null) return r;
		let at = switch (r.last_attempt_at) { case (?a) a; case null fallbackAt };
		{
			r with failed_days = r.failed_days + 1;
			next_attempt_at = ?Int.toInt64(Dates.dayStart(Int64.toInt(at)) + Dates.NANOS_PER_DAY);
		};
	};

	/// The settings once the open invoice of `orderId`, whose attempt failed
	/// on an earlier day, is paid again at `at`: that day's attempt, on the
	/// same invoice. No new invoice is made while one is open.
	public func retried(r : Record, orderId : Text, at : Int64) : Record = {
		r with last_order = ?orderId;
		last_attempt_at = ?at;
		next_attempt_at = null;
		blocked = null;
	};

	/// The settings once the open invoice of their last attempt is voided
	/// because nothing wants it any more (the engine no longer due, the
	/// settings off, another owner): nothing is failing, and nothing is to be
	/// tried.
	public func closed(r : Record) : Record = {
		r with failed_days = 0;
		next_attempt_at = null;
		blocked = null;
	};

	/// Whether an attempt was made on `day` (`YYYY-MM-DD`, UTC): a new
	/// invoice, or the open one paid again. One a day, either way.
	public func attemptedOn(r : Record, day : Types.Day) : Bool {
		switch (r.last_attempt_at) {
			case (?at) Dates.utcDay(Int64.toInt(at)) == day;
			case null false;
		};
	};

	/// The settings once a funding of the engine paid. A top-up is the last
	/// one delivered, and nothing is failing any more. Any other funding
	/// takes the failed attempt's problem away. While another attempt is
	/// still open (`attemptInProgress`: a charge under way, or an invoice
	/// that failed and waits on its owner), its outcome is still to show:
	/// its order, the days failed and the next try stay, until it pays or
	/// the pass voids it once the engine is no longer due.
	public func paid(r : Record, orderId : Text, topup : Bool, attemptInProgress : Bool) : Record {
		let last_funded = if (topup) ?orderId else r.last_funded;
		if (attemptInProgress) return { r with last_funded; blocked = null };
		{
			r with last_order = if (topup) ?orderId else null;
			last_funded;
			blocked = null;
			failed_days = 0;
			next_attempt_at = null;
		};
	};

	public func settingsOf(r : Record) : Api.TopupSettings = {
		enabled = r.enabled;
		trigger_days = r.trigger_days;
		amount_days = r.amount_days;
		monthly_cap = switch (r.cap_cents) { case (?c) ?Api.usd(c); case null null };
	};

	/// Whole days left before the engine drains, floored; `null` while
	/// nothing bills it.
	public func runwayDays(now : Int, drainsAt : ?Int64) : ?Nat {
		let ?drains = drainsAt else return null;
		let left = Int64.toInt(drains) - now;
		?(if (left <= 0) 0 else Int.abs(left) / Int.abs(Dates.NANOS_PER_DAY));
	};

	/// Whether the runway has fallen to the trigger: the engine drains within
	/// `trigger_days` days.
	public func isDue(r : Record, now : Int, drainsAt : ?Int64) : Bool {
		let ?drains = drainsAt else return false;
		Int64.toInt(drains) - now <= r.trigger_days * Dates.NANOS_PER_DAY;
	};

	/// Cycles a top-up adds: `amount_days` of the current daily cost.
	public func cyclesFor(r : Record, dailyCost : Nat) : Nat = r.amount_days * dailyCost;

	/// What stands between a due engine and its charge, in the order the pass
	/// checks it; `null` when nothing does.
	public func gate(
		facts : {
			in_progress : Bool;
			tried_today : Bool;
			reading_shows_delivery : Bool;
		}
	) : ?Text {
		if (facts.in_progress) return ?"a funding of this engine is in progress";
		if (facts.tried_today) return ?"tried already today";
		if (not facts.reading_shows_delivery) return ?"the engine canister has not read the last delivery yet";
		null;
	};

	/// Whether the month's cap leaves room for `totalCents` more.
	public func capAllows(capCents : ?Nat, spentCents : Nat, totalCents : Nat) : Bool {
		switch (capCents) {
			case (?cap) spentCents + totalCents <= cap;
			case null true;
		};
	};

	/// Whether `order` took its money in the UTC month `nanos` falls in: when
	/// its cycles landed, else when it last changed (paid, the cycles on their
	/// way). An invoice an earlier month's attempt left open counts in the
	/// month it paid.
	public func paidInMonthOf(order : Types.OrderRecord, nanos : Int) : Bool {
		if (not Api.tookMoney(order.state)) return false;
		let at = switch (order.funded_at) { case (?f) f; case null order.updated_at };
		Dates.utcMonth(Int64.toInt(at)) == Dates.utcMonth(nanos);
	};

	/// The UTC days of the month `nanos` falls in, `YYYY-MM-DD`, up to and
	/// including its own day: the days a month's spend is summed over.
	public func daysOfMonthSoFar(nanos : Int) : [Text] {
		let today = Dates.daysSinceEpoch(nanos);
		let (_, _, dayOfMonth) = Dates.civil(today);
		let out = List.empty<Text>();
		var d = today - (dayOfMonth - 1);
		while (d <= today) {
			List.add(out, Dates.utcDay(d * Dates.NANOS_PER_DAY));
			d += 1;
		};
		List.toArray(out);
	};

	/// The problem a pass that charged nothing left, as the API names it.
	public func blockedProblem(b : Blocked) : Api.Problem = {
		code = switch (b.code) {
			case (#cap_reached) #cap_reached;
			case (#no_payment_method) #no_payment_method;
			case (#other) #other;
		};
		message = b.message;
		since = b.since;
		url = null;
	};

	/// The newer of two problems; one alone, or neither.
	public func newer(a : ?Api.Problem, b : ?Api.Problem) : ?Api.Problem {
		switch (a, b) {
			case (?x, ?y) if (x.since >= y.since) a else b;
			case (?_, null) a;
			case (null, _) b;
		};
	};

	public func view(d : Decision, feeBps : Nat, feeFixedCents : Nat) : DecisionView = {
		at = d.at;
		engine_id = d.engine_id;
		mode = if (d.mode == #live) #live else #shadow;
		action = switch (d.action) {
			case (#charge c) #charge({
				cycles = c.cycles;
				charge = Api.charge({
					price_cents = c.price_cents;
					fee_cents = c.fee_cents;
					total_cents = c.total_cents;
					fee_bps = feeBps;
					fee_fixed_cents = feeFixedCents;
				});
			});
			case (#skip reason) #skip(reason);
		};
	};

	/// A page size as the operator calls take one: 0, or past the most, is
	/// the most.
	public func pageSize(limit : Nat, most : Nat) : Nat = if (limit == 0 or limit > most) most else limit;

	/// Add a decision, forgetting the oldest past `MAX_DECISIONS`.
	public func remember(decisions : Decisions, decision : Decision) {
		Map.add(decisions, Nat.compare, decision.id, decision);
		while (Map.size(decisions) > MAX_DECISIONS) {
			switch (Map.minEntry(decisions)) {
				case (?(id, _)) Map.remove(decisions, Nat.compare, id);
				case null return;
			};
		};
	};

	/// The decisions after `after`, oldest first, and where the next page
	/// starts when there is one.
	public func page(decisions : Decisions, after : ?Nat, limit : Nat) : ([Decision], ?Nat) {
		let max = pageSize(limit, MAX_DECISIONS_PAGE);
		let out = List.empty<Decision>();
		var next : ?Nat = null;
		var last : ?Nat = null;
		let iter = switch (after) {
			case (?from) Map.entriesFrom(decisions, Nat.compare, from + 1);
			case null Map.entries(decisions);
		};
		// `next` is this page's last id: the page after starts past it.
		label walk for ((id, d) in iter) {
			if (List.size(out) == max) {
				next := last;
				break walk;
			};
			List.add(out, d);
			last := ?id;
		};
		(List.toArray(out), next);
	};

	/// The forecast's arithmetic, pure: each expected top-up in due order,
	/// covered while the free cycles last — every one before it charged, a
	/// blocked one charging nothing — and when they stop covering the next.
	public func cover(items : [ForecastItem], free : Nat, fee : Nat) : ([ForecastItem], ?Int64) {
		let sorted = items.sort(func(a : ForecastItem, b : ForecastItem) : Order.Order = Int64.compare(a.due_at, b.due_at));
		var left = free;
		var short : ?Int64 = null;
		let out = sorted.map<ForecastItem, ForecastItem>(
			func item {
				let needs = item.cycles + fee;
				let covered = left >= needs;
				if (item.blocked == null) {
					if (covered) left -= needs else if (short == null) short := ?item.due_at;
				};
				{ item with covered };
			}
		);
		(out, short);
	};

	/// Each expected top-up with what its payer's coupon takes off it
	/// (`Pricing.customerDiscountCents`), walked in due order (`cover`'s): a
	/// `once` coupon comes off the first one charged only — one invoice,
	/// whichever of the payer's engines it is for — a repeating one off those
	/// due before its end. A blocked top-up charges nothing and takes no
	/// coupon, nor does one the free cycles do not cover — the pass skips it
	/// with no invoice, so the coupon goes to the payer's next one covered —
	/// or one with no charge priced. `discountOf` is the discount known for an
	/// engine's payer.
	public func discounted(items : [ForecastItem], discountOf : Text -> ?Types.CustomerDiscount) : [ForecastItem] {
		let usedUp = Map.empty<Text, ()>();
		items.map<ForecastItem, ForecastItem>(
			func item {
				let none = { item with discount = null : ?ForecastDiscount };
				if (item.blocked != null or not item.covered) return none;
				let ?charge = item.charge else return none;
				let ?d = discountOf(item.engine_id) else return none;
				if (d.duration == #once and Map.containsKey(usedUp, Text.compare, d.id)) return none;
				let ?cents = Pricing.customerDiscountCents(d, charge.total.amount, Int64.toInt(item.due_at)) else return none;
				if (d.duration == #once) Map.add(usedUp, Text.compare, d.id, ());
				{ item with discount = ?{ coupon = d.coupon; cents } };
			}
		);
	};
};
