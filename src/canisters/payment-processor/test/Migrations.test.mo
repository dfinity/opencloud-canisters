/// Pins what the journal's migration carries across: every intent the first
/// release stored comes out at the widened kind and otherwise untouched — the
/// same id, destination, amount, fee, memo, `created_at_time`, attempts and
/// state — so a transfer in flight across the upgrade is sent again exactly as
/// it was written, and the ledger deduplicates it if it landed. And what the
/// later steps add: the processor API's settings, the top-up records with
/// their attempts, the payers' customer discounts, the settings and rate
/// reading once the processor prices at the engine canister's rate, and the
/// settings once a page may only authorize the card. Driven by
/// `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Orders "../src/Orders";
import Init "../src/migrations/20261014_000000_Init";
import WithdrawAccount "../src/migrations/20261015_000000_WithdrawAccount";
import WithdrawalIntents "../src/migrations/20261015_000100_WithdrawalIntents";
import ProcessorApi "../src/migrations/20261016_000000_ProcessorApi";
import TopupAttempts "../src/migrations/20261020_000000_TopupAttempts";
import CustomerDiscounts "../src/migrations/20261023_000000_CustomerDiscounts";
import RateFromEngineCanister "../src/migrations/20261026_000000_RateFromEngineCanister";
import AuthorizePayments "../src/migrations/20261109_000000_AuthorizePayments";
import NoAuthorizePayments "../src/migrations/20261110_000000_NoAuthorizePayments";
import AuthorizePaymentsAgain "../src/migrations/20261110_000100_AuthorizePaymentsAgain";
import AlwaysAuthorizePayments "../src/migrations/20261112_000000_AlwaysAuthorizePayments";

let billing : { owner : Principal; subaccount : ?Blob } = {
	owner = Principal.fromText("q6cfj-fyaaa-aaaar-qb77q-cai");
	subaccount = ?Orders.memo("7");
};

let stored = Map.empty<Nat, Init.V1Intent>();
Map.add(
	stored,
	Nat.compare,
	1,
	{
		id = 1;
		kind = #funding({ order_id = "order-1" });
		to = billing;
		amount = 71_000_000_000_000;
		fee = ?100_000_000;
		memo = Orders.memo("order-1");
		created_at_time = 1_000 : Nat64;
		created_at = 1_000 : Int64;
		attempts = 3;
		state = #held("InsufficientFunds: the account holds 10");
	}
);
Map.add(
	stored,
	Nat.compare,
	2,
	{
		id = 2;
		kind = #funding({ order_id = "order-2" });
		to = billing;
		amount = 1_000;
		fee = null;
		memo = Orders.memo("order-2");
		created_at_time = 2_000 : Nat64;
		created_at = 2_000 : Int64;
		attempts = 0;
		state = #settled({ block = 7 });
	}
);

let migrated = WithdrawalIntents.migration({ var intents = stored }).intents;

assert Map.size(migrated) == 2;

switch (Map.get(migrated, Nat.compare, 1)) {
	case null assert false;
	case (?held) {
		// The kind is the one there was, at the type that now also has #withdrawal.
		assert held.kind == #funding({ order_id = "order-1" });
		assert held.id == 1;
		assert held.to == billing;
		assert held.amount == 71_000_000_000_000;
		assert held.fee == ?100_000_000;
		assert held.memo == Orders.memo("order-1");
		assert held.created_at_time == 1_000;
		assert held.created_at == 1_000;
		assert held.attempts == 3;
		assert held.state == #held("InsufficientFunds: the account holds 10");
	};
};

switch (Map.get(migrated, Nat.compare, 2)) {
	case null assert false;
	case (?settled) {
		assert settled.kind == #funding({ order_id = "order-2" });
		assert settled.fee == null;
		assert settled.state == #settled({ block = 7 });
		assert settled.memo == Orders.memo("order-2");
	};
};

// A journal with nothing in it migrates to one with nothing in it.
do {
	let empty = WithdrawalIntents.migration({ var intents = Map.empty<Nat, Init.V1Intent>() });
	assert Map.size(empty.intents) == 0;
};

// What the new case is for: a withdrawal is representable in what the
// migration wrote, and is no order's funding.
do {
	let withdrawal : WithdrawalIntents.V2Intent = {
		id = 3;
		kind = #withdrawal;
		to = billing;
		amount = 500;
		fee = null;
		memo = Orders.memo("withdrawal:3");
		created_at_time = 3_000 : Nat64;
		created_at = 3_000 : Int64;
		attempts = 0;
		state = #pending;
	};
	Map.add(migrated, Nat.compare, withdrawal.id, withdrawal);
	switch (Map.get(migrated, Nat.compare, 3)) {
		case null assert false;
		case (?back) {
			assert back.kind == #withdrawal;
			assert back.kind != #funding({ order_id = "order-1" });
		};
	};
};

// --- the processor API's step ---------------------------------------------------

// The settings the withdrawal step wrote come out with every field as it was,
// the exchange-rate canister unset and emails off, so a processor upgraded
// into this release quotes and funds nothing until a controller names one.
do {
	let before : WithdrawAccount.V2Settings = {
		name = "DFINITY Foundation";
		processor_id = ?"dfinity";
		cycles_ledger = ?Principal.fromText("um5iw-rqaaa-aaaaq-qaaba-cai");
		engine_canister = ?Principal.fromText("q6cfj-fyaaa-aaaar-qb77q-cai");
		withdraw_account = ?billing;
		stripe_api_base = "https://api.stripe.com";
		stripe_version = "2026-04-22.dahlia";
		fee_bps = 290;
		fee_fixed_cents = 30;
		return_origins = ["https://console.opencloud.org"];
		checkout_expiry_seconds = 3_600;
		webhook_tolerance_seconds = 300;
	};
	let after = ProcessorApi.migration({ var settings = before });
	let s = after.settings;
	assert s.name == before.name and s.processor_id == before.processor_id;
	assert s.cycles_ledger == before.cycles_ledger and s.engine_canister == before.engine_canister;
	assert s.withdraw_account == before.withdraw_account;
	assert s.stripe_api_base == before.stripe_api_base and s.stripe_version == before.stripe_version;
	assert s.fee_bps == 290 and s.fee_fixed_cents == 30;
	assert s.return_origins == before.return_origins;
	assert s.checkout_expiry_seconds == 3_600 and s.webhook_tolerance_seconds == 300;
	assert s.exchange_rate_canister == null;
	assert not s.emails;
	// Everything the API keeps starts empty, top-ups off.
	assert after.rateReading == null;
	assert Map.size(after.fundings) == 0 and Map.size(after.topups) == 0;
	assert Map.size(after.topupDecisions) == 0 and Map.size(after.savedMethods) == 0;
	assert after.topupMode == #off;
	assert after.apiCounters.reference == 1 and after.apiCounters.decision == 1;
};

// --- the top-up attempts' step ---------------------------------------------------

// Every top-up record comes out as it was, with no attempt known: no day
// failed, none made, none next. Settings imported from the backend, a
// delivered top-up and what blocked one survive the upgrade.
do {
	let owner = Principal.fromText("2vxsx-fae");
	let stored = Map.empty<Text, ProcessorApi.V1TopupRecord>();
	let record : ProcessorApi.V1TopupRecord = {
		engine_id = "eng-7";
		owner;
		enabled = true;
		trigger_days = 5;
		amount_days = 30;
		cap_cents = ?50_000;
		last_order = ?"order-a";
		last_funded = ?"order-b";
		blocked = ?{ code = #cap_reached; message = "the cap"; since = 7 : Int64 };
		created_at = 1 : Int64;
		updated_at = 2 : Int64;
	};
	Map.add(stored, Text.compare, "eng-7", record);
	Map.add(stored, Text.compare, "eng-8", { record with engine_id = "eng-8"; enabled = false; blocked = null; cap_cents = null });
	let migrated = TopupAttempts.migration({ var topups = stored }).topups;
	assert Map.size(migrated) == 2;
	switch (Map.get(migrated, Text.compare, "eng-7")) {
		case null assert false;
		case (?r) {
			assert r.engine_id == "eng-7" and r.owner == owner and r.enabled;
			assert r.trigger_days == 5 and r.amount_days == 30 and r.cap_cents == ?50_000;
			assert r.last_order == ?"order-a" and r.last_funded == ?"order-b";
			assert r.blocked == record.blocked;
			assert r.created_at == 1 and r.updated_at == 2;
			assert r.failed_days == 0 and r.last_attempt_at == null and r.next_attempt_at == null;
		};
	};
	switch (Map.get(migrated, Text.compare, "eng-8")) {
		case null assert false;
		case (?r) assert not r.enabled and r.cap_cents == null and r.failed_days == 0;
	};
};

// --- the customer discounts' step ---------------------------------------------

// Nothing is known of any payer's coupon until their customer is next read:
// the store starts empty, and holds what that read finds.
do {
	let minted = CustomerDiscounts.migration({}).customerDiscounts;
	assert Map.size(minted) == 0;
	let payer = Principal.fromText("2vxsx-fae");
	Map.add(
		minted,
		Principal.compare,
		payer,
		{
			customer = "cus_1";
			id = "di_1";
			coupon = "co_1";
			name = null;
			off = #percent_bp(10_000);
			duration = #forever;
			duration_in_months = null;
			end = null;
			used_by = null;
			read_at = 1 : Int64;
		}
	);
	assert Map.size(minted) == 1;
};

// --- the engine canister's rate's step -----------------------------------------

// The settings come out with every field as it was and no exchange-rate
// canister; the processor's own last XRC reading is carried as the rate it
// holds, read and fetched when it was read, so it prices on until the first
// fetch of the engine canister's rate replaces it.
do {
	let before : ProcessorApi.V3Settings = {
		name = "DFINITY Foundation";
		processor_id = ?"dfinity";
		cycles_ledger = ?Principal.fromText("um5iw-rqaaa-aaaaq-qaaba-cai");
		engine_canister = ?Principal.fromText("q6cfj-fyaaa-aaaar-qb77q-cai");
		withdraw_account = ?billing;
		stripe_api_base = "https://api.stripe.com";
		stripe_version = "2026-04-22.dahlia";
		fee_bps = 290;
		fee_fixed_cents = 30;
		return_origins = ["https://console.opencloud.org"];
		checkout_expiry_seconds = 3_600;
		webhook_tolerance_seconds = 300;
		exchange_rate_canister = ?Principal.fromText("uf6dk-hyaaa-aaaaq-qaaaq-cai");
		emails = true;
	};
	let reading : ProcessorApi.V1RateReading = {
		rate = 710_000_000;
		decimals = 9;
		cycles_per_usd = 710_000_000_000;
		at = 7_000 : Int64;
	};
	let after = RateFromEngineCanister.migration({
		var settings = before;
		var rateReading = ?reading;
	});
	let s = after.settings;
	assert s.name == before.name and s.processor_id == before.processor_id;
	assert s.cycles_ledger == before.cycles_ledger and s.engine_canister == before.engine_canister;
	assert s.withdraw_account == before.withdraw_account;
	assert s.stripe_api_base == before.stripe_api_base and s.stripe_version == before.stripe_version;
	assert s.fee_bps == 290 and s.fee_fixed_cents == 30;
	assert s.return_origins == before.return_origins;
	assert s.checkout_expiry_seconds == 3_600 and s.webhook_tolerance_seconds == 300;
	assert s.emails;
	assert after.rateReading == ?{
		cycles_per_usd = 710_000_000_000;
		read_at = 7_000 : Int64;
		source = ?#xrc;
		fetched_at = 7_000 : Int64;
	};
	// No reading yet: none after either.
	let none = RateFromEngineCanister.migration({
		var settings = before;
		var rateReading = null : ?ProcessorApi.V1RateReading;
	});
	assert none.rateReading == null;

	// Every processor keeps taking a page's payment at once until a
	// controller turns authorizing first on; every other setting is carried.
	let paidOrder : Init.V1OrderRecord = {
		id = "order-1";
		kind = #purchase;
		target = { engine_id = "eng-1"; subscription_id = 7 };
		payer = Principal.fromText("aaaaa-aa");
		request = #page({
			order_id = "order-1";
			kind = #purchase;
			target = { engine_id = "eng-1"; subscription_id = 7 };
			payer = Principal.fromText("aaaaa-aa");
			email = null;
			money = {
				cycles = 71_000_000_000_000;
				price_cents = 10_000;
				cycles_per_usd = 710_000_000_000;
			};
			description = "OpenCloud engine eng-1";
			promotion_code = null;
			save_card = true;
			success_url = "https://opencloud.org/ok";
			cancel_url = "https://opencloud.org/back";
			expires_at = ?(9_000 : Int64);
		});
		price_cents = 10_000;
		fee_cents = 320;
		discount_cents = 0;
		total_cents = 10_320;
		cycles = 71_000_000_000_000;
		cycles_per_usd = 710_000_000_000;
		memo = Orders.memo("order-1");
		state = #paid;
		opened_at = 1_000;
		updated_at = 2_000;
		stripe = {
			customer = ?"cus_1";
			session = ?"cs_1";
			invoice = null;
			payment_intent = ?"pi_1";
			payment_method = ?"pm_1";
		};
		promotion_code_id = null;
		code_allows_nano = false;
		page_expires_at = ?(8_700 : Int64);
		page_url = ?"https://checkout.stripe.com/c/pay/cs_1";
		invoice_url = null;
		receipt_url = null;
		coupon = null;
		card = ?"card-1";
		card_saved = true;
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
	let oldOrders = Map.empty<Text, Init.V1OrderRecord>();
	Map.add(oldOrders, Text.compare, paidOrder.id, paidOrder);
	let oldJobs = Map.empty<Nat, Init.V1Job>();
	Map.add(oldJobs, Nat.compare, 3, { id = 3; kind = #fundOrder({ order_id = "order-1" }); attempts = 2; next_at = 5_000 : Int64; created_at = 4_000 : Int64; last_error = ?"short" } : Init.V1Job);
	let widened = AuthorizePayments.migration({
		var settings = s;
		var orders = oldOrders;
		var jobs = oldJobs;
	});
	let authorizing = widened.settings;
	assert not authorizing.authorize_payments;
	// The orders and the jobs, each as it was, at the widened types.
	assert Map.size(widened.orders) == 1 and Map.size(widened.jobs) == 1;
	assert Map.get(widened.orders, Text.compare, "order-1") == ?{ paidOrder with state = #paid };
	switch (Map.get(widened.jobs, Nat.compare, 3)) {
		case (?job) assert job.kind == #fundOrder({ order_id = "order-1" }) and job.attempts == 2 and job.next_at == 5_000 and job.last_error == ?"short";
		case null assert false;
	};
	assert authorizing.name == s.name and authorizing.processor_id == s.processor_id;
	assert authorizing.cycles_ledger == s.cycles_ledger and authorizing.engine_canister == s.engine_canister;
	assert authorizing.withdraw_account == s.withdraw_account and authorizing.return_origins == s.return_origins;
	assert authorizing.stripe_api_base == s.stripe_api_base and authorizing.stripe_version == s.stripe_version;
	assert authorizing.fee_bps == 290 and authorizing.fee_fixed_cents == 30;
	assert authorizing.checkout_expiry_seconds == 3_600 and authorizing.webhook_tolerance_seconds == 300;
	assert authorizing.emails;

	// --- the step that withdraws authorizing first ---------------------------------

	// Back to v0.29.6's shapes: the settings as they were before the setting
	// came, every order and job as it was, an authorized order cancelled, and
	// the capture and release jobs dropped.
	Map.add(widened.orders, Text.compare, "order-2", { paidOrder with id = "order-2"; state = #authorized });
	Map.add(widened.jobs, Nat.compare, 4, { id = 4; kind = #capture({ order_id = "order-2" }); attempts = 0; next_at = 6_000 : Int64; created_at = 6_000 : Int64; last_error = null } : AuthorizePayments.V2Job);
	Map.add(widened.jobs, Nat.compare, 5, { id = 5; kind = #releaseAuthorization({ order_id = "order-2" }); attempts = 1; next_at = 7_000 : Int64; created_at = 6_500 : Int64; last_error = null } : AuthorizePayments.V2Job);
	let narrowed = NoAuthorizePayments.migration({
		var settings = { authorizing with authorize_payments = true };
		var orders = widened.orders;
		var jobs = widened.jobs;
	});
	assert narrowed.settings == s;
	assert Map.size(narrowed.orders) == 2;
	assert Map.get(narrowed.orders, Text.compare, "order-1") == ?paidOrder;
	assert Map.get(narrowed.orders, Text.compare, "order-2") == ?{
		paidOrder with id = "order-2";
		state = #cancelled;
	};
	assert Map.size(narrowed.jobs) == 1;
	assert Map.get(narrowed.jobs, Nat.compare, 3) == Map.get(oldJobs, Nat.compare, 3);

	// --- the step that brings authorizing first back ------------------------------

	// Off again, every order and job carried at the widened types, and no
	// code replaced yet.
	let again = AuthorizePaymentsAgain.migration({
		var settings = narrowed.settings;
		var orders = narrowed.orders;
		var jobs = narrowed.jobs;
	});
	assert not again.settings.authorize_payments;
	assert again.settings.name == s.name and again.settings.fee_bps == s.fee_bps and again.settings.emails == s.emails;
	assert Map.size(again.orders) == 2 and Map.size(again.jobs) == 1;
	assert Map.get(again.orders, Text.compare, "order-1") == ?{ paidOrder with state = #paid };
	assert Map.get(again.orders, Text.compare, "order-2") == ?{
		paidOrder with id = "order-2";
		state = #cancelled;
	};
	switch (Map.get(again.jobs, Nat.compare, 3)) {
		case (?job) assert job.kind == #fundOrder({ order_id = "order-1" }) and job.attempts == 2;
		case null assert false;
	};
	assert Map.size(again.codeReplacements) == 0;

	// --- the step that drops the setting: every page authorizes first ------------

	// Turned on, as dev and prod ran it, then dropped: every other field
	// carried as it was.
	let always = AlwaysAuthorizePayments.migration({
		var settings = { again.settings with authorize_payments = true };
	});
	assert always.settings == {
		name = s.name;
		processor_id = s.processor_id;
		cycles_ledger = s.cycles_ledger;
		engine_canister = s.engine_canister;
		withdraw_account = s.withdraw_account;
		stripe_api_base = s.stripe_api_base;
		stripe_version = s.stripe_version;
		fee_bps = s.fee_bps;
		fee_fixed_cents = s.fee_fixed_cents;
		return_origins = s.return_origins;
		checkout_expiry_seconds = s.checkout_expiry_seconds;
		webhook_tolerance_seconds = s.webhook_tolerance_seconds;
		emails = s.emails;
	};
};

Debug.print("PAYMENT PROCESSOR MIGRATIONS OK");
