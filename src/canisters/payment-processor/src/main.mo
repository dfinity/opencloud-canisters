/// payment processor — one party that takes payments for OpenCloud engines, as a
/// canister.
///
/// Every processor runs this same code with its own Stripe account, fee and
/// cycles account. The console calls it as the signed-in user: it prices
/// cycles at its own rate, adds its fee, opens the hosted page (`fund`) or
/// charges the saved card, and decides and charges each engine's automatic
/// top-ups on its own timer (`setTopup`, `topupMode`). It confirms each
/// payment with its own read of Stripe (Stripe's signed event, a read of the
/// order's own invoice or session, and a timer that reads open orders), and
/// sends the order's cycles from its own account to the subscription's billing
/// account under memo `sha256(order_id)`. Customers and cards live here, keyed
/// by the payer's principal; no caller ever holds a Stripe id. The backend
/// takes no payments and asks the processor for none.
///
/// The one rule every path keeps: cycles leave the processor's account only for
/// a funding opened here, after a Stripe payment the processor
/// confirmed itself, to that order's subscription billing account. No method
/// sends cycles to an account a caller chooses, and nothing is charged that
/// the account cannot fund. The one other way out is `withdraw`, which sends
/// what no order is owed back to the account a controller nominated — so
/// funding this canister is not a one-way door, and a stolen admin key still
/// reaches no other account.
///
/// Processors may share one Stripe account with each other and with the
/// backend. Every object made here carries `metadata.processor` (this processor's
/// id) and `metadata.order_id`; an event or a read that is not stamped as
/// this processor's and naming an order it holds is acknowledged and left
/// alone, and only customers this processor made or imported are ever used.
///
/// A controller can pause the canister: no new page opens and no new charge
/// is made, while what is already paid is still confirmed and delivered.

import Prim "mo:⛔";
import Array "mo:core/Array";
import Cycles "mo:core/Cycles";
import Debug "mo:core/Debug";
import Error "mo:core/Error";
import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Order "mo:core/Order";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";
import Time "mo:core/Time";
import Timer "mo:core/Timer";

import Api "./Api";
import ApiDoc "./ApiDoc";
import Cards "./Cards";
import Dates "./Dates";
import Declines "./Declines";
import Discounts "./Discounts";
import EngineCanister "./EngineCanister";
import Hex "./Hex";
import Hmac "./Hmac";
import Http "./Http";
import Jobs "./Jobs";
import Journal "./Journal";
import Json "./Json";
import Ledger "./Ledger";
import Log "./Log";
import LookupBudget "./LookupBudget";
import Metrics "./Metrics";
import Orders "./Orders";
import Pricing "./Pricing";
import Rate "./Rate";
import Signature "./Signature";
import Status "./Status";
import Stripe "./Stripe";
import Topups "./Topups";
import Types "./Types";
import Url "./Url";
import Webhooks "./Webhooks";
import Init "./migrations/20261014_000000_Init";
import ProcessorApi "./migrations/20261016_000000_ProcessorApi";
import FundTopups "./migrations/20261018_000000_FundTopups";
import ImportedPayments "./migrations/20261018_000200_ImportedPayments";
import RecordInvoices "./migrations/20261019_000000_RecordInvoices";
import AuthorizePaymentsAgain "./migrations/20261110_000100_AuthorizePaymentsAgain";

shared actor class PaymentProcessor(initArgs : ?Types.InitArgs) = self {

	// Stable state — minted by the `Init` migration, never initialized here.
	var paused : Bool;
	var settings : Types.Settings;
	/// The `backends` role (`Types.RolesArgs`): two reads, `fundingStatus`
	/// and `getTopup`, which tell the backend which processor an engine is at.
	var backends : Map.Map<Principal, ()>;
	var admins : Map.Map<Principal, ()>;
	var auditors : Map.Map<Principal, ()>;
	var stripeApiKey : ?Text;
	var webhookSecrets : [Text];
	var orders : Orders.Store;
	var orderRefs : Orders.Refs;
	var topupDays : Orders.TopupDays;
	var intents : Journal.Store;
	/// One Stripe customer per paying principal, made here or imported.
	var payers : Map.Map<Principal, Types.Payer>;
	var cardStore : Cards.Store;
	var cardIndex : Cards.ByMethod;
	var seenEvents : Webhooks.Seen;
	var seenEventsByTime : Webhooks.SeenByTime;
	/// When this processor last landed cycles on each subscription's account. A
	/// top-up is charged only off a reading of the account taken after it.
	var deliveries : Map.Map<Types.SubscriptionId, Types.Timestamp>;
	var jobs : Jobs.Store;
	var counters : Init.Counters;
	var balanceReading : ?Init.BalanceReading;
	// The processor API's (`ProcessorApi` migration).
	/// The engine canister's rate as last fetched (`RateFromEngineCanister`):
	/// `quote` is a query, so it prices off this.
	var rateReading : ?Rate.Reading;
	/// Each engine's latest funding through the API, page or top-up.
	var fundings : Map.Map<Types.EngineId, Types.OrderId>;
	var topups : Topups.Store;
	var topupMode : Types.TopupMode;
	var topupDecisions : Topups.Decisions;
	var savedMethods : Map.Map<Principal, Types.SavedMethod>;
	var apiCounters : ProcessorApi.ApiCounters;
	/// The automatic top-up each page asked for, by order, until the order
	/// is delivered or ends (`FundTopups`).
	var fundTopups : Map.Map<Types.OrderId, FundTopups.V1TopupSettings>;
	/// The payments the backend took before the processor, by the backend's
	/// id for each (`ImportedPayments`): read-only history `payments` answers.
	var importedPayments : Map.Map<Text, ImportedPayments.V1ImportedPayment>;
	/// The invoice each charge gets after its cycles are sent, as a record, by
	/// order (`RecordInvoices`).
	var records : Map.Map<Types.OrderId, RecordInvoices.V1RecordInvoice>;
	/// The discount each payer's customer carries, as the customer read that
	/// reads their default method last found it (`CustomerDiscounts`): what
	/// Stripe takes off their top-ups, which the forecast prices after.
	var customerDiscounts : Map.Map<Principal, Types.CustomerDiscount>;
	/// The codes issued in place of codes orders used up and did not deliver
	/// on, by order (`AuthorizePaymentsAgain`).
	var codeReplacements : AuthorizePaymentsAgain.V1CodeReplacementStore;
	/// Authorized purchases whose `buyEngine` got no answer, by order, with
	/// when it was first asked (`PurchasesInDoubt`): their engine may be
	/// bought, so only the same request asked again decides them ([buyFor]).
	var buysInDoubt : Map.Map<Types.OrderId, Types.Timestamp>;
	/// The discounts invoices took off, by id (`Discounts.Used`): what a
	/// customer read coming back late must not undo.
	transient let usedDiscounts : Discounts.Used = Map.empty<Text, Types.OrderId>();
	/// How many reads each payer started of a customer (`Discounts.Reads`):
	/// one that comes back after a newer read of theirs started writes nothing.
	transient let customerReads : Discounts.Reads = Map.empty<(Principal, Text), Nat>();
	/// The ledger's transfer fee, read beside the balance. Transient because it
	/// is the ledger's to state, not ours to keep: an upgrade reserves nothing
	/// for it until the next reading, exactly as a fresh install does.
	transient var ledgerFee : Nat = 0;

	// --- install / upgrade arguments -------------------------------------------

	func replaceRoles(target : Map.Map<Principal, ()>, list : [Principal]) {
		if (Array.any<Principal>(list, func p = Principal.isAnonymous(p))) {
			Runtime.trap("payment-processor: the anonymous principal cannot hold a role");
		};
		Map.clear(target);
		for (p in list.vals()) Map.add(target, Principal.compare, p, ());
	};

	func applyRoles(roles : Types.RolesArgs) {
		switch (roles.backends) { case (?list) replaceRoles(backends, list); case null {} };
		switch (roles.admins) { case (?list) replaceRoles(admins, list); case null {} };
		switch (roles.auditors) { case (?list) replaceRoles(auditors, list); case null {} };
	};

	/// A processor id as the backend's config writes one: 1 to 64 of
	/// `[a-z0-9_-]`, safe in metadata and in an idempotency key.
	func validProcessorId(id : Text) : Bool {
		if (id.size() == 0 or id.size() > 64) return false;
		for (c in id.chars()) {
			if (not ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '-')) return false;
		};
		true;
	};

	/// What is wrong with a settings change, if anything.
	func settingsProblem(args : Types.SettingsArgs) : ?Text {
		switch (args.processor_id) {
			case (?id) {
				if (not validProcessorId(id)) return ?("a processor id is 1 to 64 of [a-z0-9_-]: " # id);
				switch (settings.processor_id) {
					case (?current) if (current != id) return ?("the processor id is set once; it is " # current);
					case null {};
				};
			};
			case null {};
		};
		switch (args.return_origins) {
			case (?list) {
				for (origin in list.vals()) {
					if (Url.origin(origin) != ?Text.toLower(Text.trimEnd(origin, #char '/'))) return ?("a return origin is scheme://host[:port], nothing more: " # origin);
				};
			};
			case null {};
		};
		switch (args.fee_bps) {
			case (?bps) if (bps > Pricing.MAX_FEE_BPS) return ?("fee_bps is at most " # Nat.toText(Pricing.MAX_FEE_BPS));
			case null {};
		};
		switch (args.fee_fixed_cents) {
			case (?cents) if (cents > Pricing.MAX_FEE_FIXED_CENTS) return ?("fee_fixed_cents is at most " # Nat.toText(Pricing.MAX_FEE_FIXED_CENTS));
			case null {};
		};
		switch (args.name) {
			case (?name) if (name.size() > 100) return ?"the name is at most 100 bytes";
			case null {};
		};
		switch (args.withdraw_account) {
			case (?account) {
				if (Principal.isAnonymous(account.owner)) return ?"the anonymous principal owns no account";
				switch (account.subaccount) {
					case (?bytes) if (bytes.size() != 32) return ?"a subaccount is 32 bytes";
					case null {};
				};
			};
			case null {};
		};
		null;
	};

	func applySettings(args : Types.SettingsArgs) {
		settings := {
			name = switch (args.name) { case (?v) v; case null settings.name };
			processor_id = switch (args.processor_id) { case (?v) ?v; case null settings.processor_id };
			cycles_ledger = switch (args.cycles_ledger) { case (?v) ?v; case null settings.cycles_ledger };
			engine_canister = switch (args.engine_canister) {
				case (?v) ?v;
				case null settings.engine_canister;
			};
			withdraw_account = switch (args.withdraw_account) {
				case (?v) ?v;
				case null settings.withdraw_account;
			};
			stripe_api_base = switch (args.stripe_api_base) {
				case (?v) v;
				case null settings.stripe_api_base;
			};
			stripe_version = switch (args.stripe_version) {
				case (?v) v;
				case null settings.stripe_version;
			};
			fee_bps = switch (args.fee_bps) { case (?v) v; case null settings.fee_bps };
			fee_fixed_cents = switch (args.fee_fixed_cents) {
				case (?v) v;
				case null settings.fee_fixed_cents;
			};
			return_origins = switch (args.return_origins) {
				case (?list) list;
				case null settings.return_origins;
			};
			checkout_expiry_seconds = switch (args.checkout_expiry_seconds) {
				case (?v) v;
				case null settings.checkout_expiry_seconds;
			};
			webhook_tolerance_seconds = switch (args.webhook_tolerance_seconds) {
				case (?v) v;
				case null settings.webhook_tolerance_seconds;
			};
			emails = switch (args.emails) { case (?v) v; case null settings.emails };
		};
	};

	switch (initArgs) {
		case (?args) {
			switch (args.roles) { case (?roles) applyRoles(roles); case null {} };
			switch (args.settings) {
				case (?s) {
					switch (settingsProblem(s)) {
						case (?reason) Runtime.trap("payment-processor: " # reason);
						case null applySettings(s);
					};
				};
				case null {};
			};
		};
		case null {};
	};

	// --- services ------------------------------------------------------------------

	transient let orderService = Orders.Service(orders, orderRefs, topupDays);
	transient let journal = Journal.Service(intents, func() = counters.intent, func() { counters.intent += 1 });
	transient let cardService = Cards.Service(cardStore, cardIndex, func() = counters.card, func() { counters.card += 1 });
	transient let dedup = Webhooks.Dedup(seenEvents, seenEventsByTime);
	transient let jobQueue = Jobs.Service(jobs, func() = counters.job, func() { counters.job += 1 });

	/// Per-order, per-payer single-writer claims, so two steps on one order
	/// never interleave across an await. Transient: an upgrade clears every
	/// claim, which is also the way out should a call never return.
	transient let claims = Map.empty<Text, ()>();
	transient var workerRunning = false;
	transient var confirmRunning = false;
	/// When the confirmation pass last read each open order off Stripe.
	transient let lastChecked = Map.empty<Types.OrderId, Types.Timestamp>();
	transient var confirmPasses = 0;

	// --- helpers -------------------------------------------------------------------

	func now() : Types.Timestamp = Int.toInt64(Time.now());

	func nowSeconds() : Int = Time.now() / Dates.NANOS_PER_SECOND;

	func isController(p : Principal) : Bool = Principal.isController(p);

	func isAdmin(p : Principal) : Bool = isController(p) or Map.containsKey(admins, Principal.compare, p);

	func isAuditor(p : Principal) : Bool = isAdmin(p) or Map.containsKey(auditors, Principal.compare, p);

	func isBackend(p : Principal) : Bool = not Principal.isAnonymous(p) and Map.containsKey(backends, Principal.compare, p);

	func requireController(p : Principal) : Types.Result<()> = if (not Principal.isAnonymous(p) and isController(p)) #ok(()) else #err(#Unauthorized);

	func requireAdmin(p : Principal) : Types.Result<()> = if (not Principal.isAnonymous(p) and isAdmin(p)) #ok(()) else #err(#Unauthorized);

	func requireAuditor(p : Principal) : Types.Result<()> = if (not Principal.isAnonymous(p) and isAuditor(p)) #ok(()) else #err(#Unauthorized);

	func selfAccount() : Types.LedgerAccount = {
		owner = Principal.fromActor(self);
		subaccount = null;
	};

	func ledger() : Types.Result<Ledger.Ledger> {
		switch (settings.cycles_ledger) {
			case (?id) #ok(Ledger.at(id));
			case null #err(#NotConfigured("cycles_ledger"));
		};
	};

	func engineCanisterId() : Types.Result<Principal> {
		switch (settings.engine_canister) {
			case (?id) #ok(id);
			case null #err(#NotConfigured("engine_canister"));
		};
	};

	func processorId() : Types.Result<Text> {
		switch (settings.processor_id) {
			case (?id) #ok(id);
			case null #err(#NotConfigured("processor_id"));
		};
	};

	func stripeConfig() : Types.Result<Stripe.Config> {
		switch (stripeApiKey) {
			case (?api_key) #ok({
				api_base = settings.stripe_api_base;
				version = settings.stripe_version;
				api_key;
				transform = transformStripe;
				called = stripeCalled;
			});
			case null #err(#NotConfigured("stripe api key"));
		};
	};

	func configured() : Bool = settings.cycles_ledger != null and settings.engine_canister != null and settings.processor_id != null and stripeApiKey != null;

	func acceptingPayments() : Bool = not paused and configured() and settings.return_origins.size() > 0;

	/// What `status().accepting` says: payments taken, at a usable rate.
	func acceptingNow() : Bool = acceptingPayments() and usableRate() != null;

	/// The account's figures as the processor promises against them now. A
	/// page only authorizes its card, so an unpaid one holds nothing of the
	/// float: its cycles are kept from a withdrawal only, and the payments
	/// being taken (`capturingCycles`) are promised while they are.
	func statusFigures() : Status.Figures = floatFiguresExcept(null);

	/// `statusFigures` as the order `except` sees them: what it promises
	/// itself is not counted against it.
	func floatFiguresExcept(except : ?Types.OrderId) : Status.Figures {
		{
			balance = switch (balanceReading) { case (?r) r.balance; case null 0 };
			pending = journal.pendingCycles(ledgerFee);
			committed = orderService.committedCycles(ledgerFee) + capturingCycles(except);
			unpaid = orderService.unpaidPageCycles(ledgerFee);
			fee = ledgerFee;
		};
	};

	/// The authorized orders whose payment is being taken, with their
	/// cycles: promised from the float check until each reads paid, so
	/// nothing else is admitted against them across the hold and the
	/// capture. Several at once: the worker, the confirmation pass and a
	/// `fund` that finds a page authorized each take the one they read.
	transient let capturing = Map.empty<Types.OrderId, Nat>();

	/// The cycles of the authorized orders being taken now, and of those
	/// whose capture is queued to be tried again or whose card is being
	/// released after it gave up: a capture whose answer was lost may have
	/// taken the payment, so its cycles stay promised until a read says
	/// which. The queue is stable, so an upgrade keeps them
	/// promised too. `except` is the order asking, left out.
	func capturingCycles(except : ?Types.OrderId) : Nat {
		var total = 0;
		let counted = Map.empty<Types.OrderId, ()>();
		let count = func(id : Types.OrderId) {
			if (?id == except or Map.get(counted, Text.compare, id) != null) return;
			switch (orderService.get(id)) {
				case (?o) if (o.state == #authorized) {
					total += o.cycles + ledgerFee;
					Map.add(counted, Text.compare, id, ());
				};
				case null {};
			};
		};
		for (id in Map.keys(capturing)) count(id);
		for (job in Map.values(jobs)) switch (job.kind) {
			case (#capture { order_id } or #releaseAuthorization { order_id }) count(order_id);
			case _ {};
		};
		total;
	};

	// --- monitoring (`/metrics`, `/logs`) --------------------------------------------
	// Transient, every figure: an upgrade starts the counters at 0, which
	// Prometheus's `increase()` reads as a reset, and each `last` time at the
	// upgrade, so an upgrade never looks like a stall.

	/// When this install or upgrade ran.
	transient let startedAt : Int = Time.now();
	transient let logBook = Log.Book(Log.CAPACITY);
	transient var workerLastRun : Int = startedAt;
	transient var confirmLastRun : Int = startedAt;
	transient var topupPassCompleted : Int = startedAt;
	/// Decisions recorded, by `charge` or `skip`.
	transient let topupDecisionCounts = Metrics.Counts();
	transient var jobsFailed = 0;
	transient var jobsGivenUp = 0;
	/// Stripe calls by `<METHOD> <status class>`, and their time and number
	/// by method.
	transient let stripeCalls = Metrics.Counts();
	transient let stripeNanos = Metrics.Counts();
	transient let stripeCallsByMethod = Metrics.Counts();
	/// Webhooks answered, by `applied`, `confirming`, `ignored`, `rejected`.
	transient let webhookResults = Metrics.Counts();
	transient var disputesRecorded = 0;
	transient var refundsRecorded = 0;
	transient var ordersUndeliverable = 0;

	/// Every line the processor prints: whole to the on-chain log, which only
	/// controllers read, and redacted to the buffer `/logs` serves to anyone,
	/// counted by its kind (`Log.Kind`, each with one priority).
	func log(kind : Log.Kind, line : Text) {
		let text = "payment-processor " # line;
		Debug.print(text);
		logBook.add(kind, text, Time.now());
	};

	/// A Stripe call as `Stripe.send` made it: counted, and its line logged.
	func stripeCalled(call : Stripe.Call) {
		let method = Stripe.methodText(call.method);
		stripeCalls.add(method # " " # Stripe.statusClass(call.status), 1);
		stripeNanos.add(method, call.nanos);
		stripeCallsByMethod.add(method, 1);
		log(#stripe, Stripe.callLine(call));
	};

	func claim(key : Text) : Bool {
		if (Map.containsKey(claims, Text.compare, key)) return false;
		Map.add(claims, Text.compare, key, ());
		true;
	};

	func release(key : Text) = Map.remove(claims, Text.compare, key);

	func kick<system>() {
		ignore Timer.setTimer<system>(#seconds 0, runWorkerTimer);
	};

	func refreshBalanceReading() : async* ?Nat {
		let #ok l = ledger() else return null;
		// The fee rides along: what the account can promise depends on it, and
		// a reading that misses it over-promises by one fee an order. Both are
		// reads of the one ledger and neither needs the other's answer, so both
		// messages go out before either is awaited: the pair costs one round
		// trip, not two, on every page and every charge.
		let balanceCall = l.icrc1_balance_of(selfAccount());
		let feeCall = l.icrc1_fee();
		switch (try { ?(await feeCall) } catch (e) { log(#ledger_read_failed, "fee read failed: " # Error.message(e)); null }) {
			case (?fee) ledgerFee := fee;
			case null {};
		};
		try {
			let balance = await balanceCall;
			balanceReading := ?{ balance; at = now() };
			?balance;
		} catch (e) {
			log(#ledger_read_failed, "balance read failed: " # Error.message(e));
			null;
		};
	};

	/// Whether the account, less what is already spoken for, covers `cycles`
	/// more, as it stands now.
	func coversNow(cycles : Nat) : Types.Result<()> = covers(statusFigures(), cycles);

	func covers(figures : Status.Figures, cycles : Nat) : Types.Result<()> {
		if (Status.canCover(figures, cycles)) return #ok(());
		let available = Status.available(figures);
		log(#float_short, "account short: " # Nat.toText(cycles) # " needed, " # Nat.toText(available) # " available");
		#err(#InsufficientFunds({ needed = cycles; available }));
	};

	func trimmedCode(code : ?Text) : ?Text {
		let ?c = code else return null;
		let trimmed = Text.trim(c, #char ' ');
		if (trimmed.size() == 0) null else ?trimmed;
	};

	// --- controllers ---------------------------------------------------------------

	public shared ({ caller }) func setPaused(pause : Bool) : async Types.Result<()> {
		switch (requireController(caller)) { case (#err e) return #err(e); case (#ok) {} };
		paused := pause;
		log(#admin, (if (pause) "paused" else "unpaused") # " by " # Principal.toText(caller));
		#ok(());
	};

	public shared ({ caller }) func setRoles(args : Types.RolesArgs) : async Types.Result<()> {
		switch (requireController(caller)) { case (#err e) return #err(e); case (#ok) {} };
		for (list in [args.backends, args.admins, args.auditors].vals()) {
			switch (list) {
				case (?l) if (Array.any<Principal>(l, func p = Principal.isAnonymous(p))) return #err(#BadRequest("the anonymous principal cannot hold a role"));
				case null {};
			};
		};
		applyRoles(args);
		#ok(());
	};

	public shared query ({ caller }) func getRoles() : async Types.Result<Types.Roles> {
		switch (requireController(caller)) { case (#err e) return #err(e); case (#ok) {} };
		#ok({
			backends = Array.fromIter(Map.keys(backends));
			admins = Array.fromIter(Map.keys(admins));
			auditors = Array.fromIter(Map.keys(auditors));
		});
	};

	public shared ({ caller }) func setSettings(args : Types.SettingsArgs) : async Types.Result<()> {
		switch (requireController(caller)) { case (#err e) return #err(e); case (#ok) {} };
		switch (settingsProblem(args)) {
			case (?reason) return #err(#BadRequest(reason));
			case null {};
		};
		let previousEngine = settings.engine_canister;
		applySettings(args);
		// A new engine canister's rate is fetched now: until then the processor
		// prices nothing (or at the old one's), and the timer is up to 15
		// minutes away. A failed fetch leaves that to the timer.
		if (args.engine_canister != null and settings.engine_canister != previousEngine) {
			ignore await* refreshRate({ alongside = true });
		};
		#ok(());
	};

	public shared ({ caller }) func setStripeSecrets(args : Types.StripeSecretsArgs) : async Types.Result<()> {
		switch (requireController(caller)) { case (#err e) return #err(e); case (#ok) {} };
		switch (args.api_key) {
			case (?key) {
				if (not (Text.startsWith(key, #text "sk_") or Text.startsWith(key, #text "rk_"))) {
					return #err(#BadRequest("the API key must be a secret (sk_) or restricted (rk_) key"));
				};
			};
			case null {};
		};
		switch (args.webhook_secrets) {
			case (?list) {
				for (secret in list.vals()) {
					if (not Text.startsWith(secret, #text "whsec_")) return #err(#BadRequest("a webhook signing secret starts with whsec_"));
				};
			};
			case null {};
		};
		switch (args.api_key) { case (?key) stripeApiKey := ?key; case null {} };
		switch (args.webhook_secrets) { case (?list) webhookSecrets := list; case null {} };
		#ok(());
	};

	// --- arguments ----------------------------------------------------------------

	transient let MAX_ENGINE_ID_BYTES : Nat = 128;
	transient let MAX_RETURN_URL_BYTES : Nat = 2_048;

	func engineIdProblem(engineId : Text) : ?Text {
		if (engineId.size() == 0 or engineId.size() > MAX_ENGINE_ID_BYTES) return ?"engine_id is empty or too long";
		if (not Url.headerSafe(engineId)) return ?"engine_id has characters a Stripe field cannot carry";
		null;
	};

	func returnUrlProblem(url : Text) : ?Text {
		if (url.size() > MAX_RETURN_URL_BYTES or not Url.originAllowed(url, settings.return_origins)) return ?("a return URL must point at an allowed origin: " # url);
		null;
	};

	func codeProblem(code : ?Text) : ?Text {
		switch (trimmedCode(code)) {
			case (?c) if (c.size() > Pricing.MAX_CODE_LENGTH) ?"the code is too long" else null;
			case null null;
		};
	};

	func fundProblem(args : Api.FundArgs) : ?Text {
		switch (engineIdProblem(args.engine_id)) { case (?r) return ?r; case null {} };
		switch (Pricing.cyclesProblem(args.cycles)) { case (?r) return ?r; case null {} };
		switch (codeProblem(args.code)) { case (?r) return ?r; case null {} };
		if (args.use_saved_method == ?true and args.code != null) return ?"a code applies on the processor's page, not to a saved method";
		switch (args.topup) {
			case (?settings) switch (Topups.settingsProblem(settings)) {
				case (?r) return ?r;
				case null {};
			};
			case null {};
		};
		returnUrlProblem(args.return_url);
	};

	// --- promotion codes -----------------------------------------------------------

	/// Codes looked up on Stripe lately, so a quote and the page that follows
	/// cost one outcall; and the lookups a minute, bounded for the processor
	/// and shared out by payer and by engine (`LookupBudget`). Transient: an
	/// upgrade only starts the minute's counts again.
	transient let promotionCache = Map.empty<Text, (Types.Timestamp, ?Stripe.PromotionCode)>();
	transient let lookupBudget = LookupBudget.Budget(LookupBudget.PER_MINUTE, LookupBudget.PER_CALLER_PER_MINUTE);
	transient let PROMOTION_CACHE_NANOS : Int = 60_000_000_000;
	transient let MAX_CACHED_CODES : Nat = 256;

	/// Every active code of the account by its lowercased code, as the
	/// processor API's last read of them left it (`refreshCatalogue`): `price`
	/// is a query, and a query can ask Stripe nothing. A lookup made for a page
	/// or a quote writes what it found here too, so `price` follows the newest
	/// read. Transient: rebuilt on the first pass after an upgrade.
	transient let catalogue = Map.empty<Text, Stripe.PromotionCode>();
	transient var catalogueReadAt : ?Types.Timestamp = null;

	func catalogued(code : Text, found : ?Stripe.PromotionCode) {
		switch (found) {
			case (?promo) Map.add(catalogue, Text.compare, Text.toLower(code), promo);
			case null Map.remove(catalogue, Text.compare, Text.toLower(code));
		};
	};

	/// The code as Stripe lists it on this processor's account, from the cache
	/// or one GET counted against `spender`'s share of the minute's lookups;
	/// `#ok null` for a code Stripe does not list as active.
	/// [lookupPromotionCode] past the cache: what Stripe says of the code now.
	func freshPromotion(code : Text, spender : LookupBudget.Spender) : async* Types.Result<?Stripe.PromotionCode> {
		Map.remove(promotionCache, Text.compare, code);
		await* lookupPromotionCode(code, spender);
	};

	func lookupPromotionCode(code : Text, spender : LookupBudget.Spender) : async* Types.Result<?Stripe.PromotionCode> {
		switch (Map.get(promotionCache, Text.compare, code)) {
			case (?(at, found)) if (Int64.toInt(now()) - Int64.toInt(at) <= PROMOTION_CACHE_NANOS) return #ok(found);
			case null {};
		};
		if (not lookupBudget.admit(spender, Int64.toInt(now()))) return #err(#Busy);
		let #ok config = stripeConfig() else return #err(#NotConfigured("stripe api key"));
		switch (await* Stripe.send(config, Stripe.listPromotionCodes(code))) {
			case (#ok json) {
				let found = Stripe.promotionCodeOf(json);
				if (Map.size(promotionCache) >= MAX_CACHED_CODES) Map.clear(promotionCache);
				Map.add(promotionCache, Text.compare, code, (now(), found));
				if (catalogueReadAt != null) catalogued(code, found);
				#ok(found);
			};
			case (#err f) #err(#Stripe(Stripe.failureText(f)));
		};
	};

	/// What Stripe checks of a code on its own page and cannot on a setup page,
	/// which never shows it the code (`Stripe.createSetupSession`): the one
	/// customer the code is restricted to, a first payment, and the products
	/// its coupon applies to. Checked here
	/// for every page a code makes free, so none delivers on a code Stripe
	/// would refuse; a paying page is Stripe's to judge. A first payment is
	/// one the payer has none before here, delivered or imported from the
	/// backend: the payments of the account the processor's customers pay on.
	func freeCodeProblem(promo : Stripe.PromotionCode, payer : Principal, customer : Text) : ?Text {
		switch (promo.customer) {
			case (?only) if (only != customer) return ?"the code is for another customer";
			case null {};
		};
		if (promo.first_time_only and hasPaid(payer)) return ?"the code is for a first payment only";
		if (promo.product_restricted) return ?"the code is for other products";
		null;
	};

	/// An order past its payment: delivering it, delivered, or settling what
	/// it could not deliver. A first-payment code is judged before, not after.
	func delivering(state : Types.OrderState) : Bool {
		switch (state) {
			case (#paid or #funded or #undeliverable or #refunded or #needsReview) true;
			case _ false;
		};
	};

	/// Whether the order's page applied a code.
	func hasCode(order : Types.OrderRecord) : Bool {
		let #page args = order.request else return false;
		trimmedCode(args.promotion_code) != null;
	};

	/// Whether the order's page used a first-payment code its payer has since
	/// paid past: an order of theirs funded after the page opened. Read off
	/// the codes the processor last listed; a code it no longer lists is not
	/// judged again.
	func firstPaymentTaken(order : Types.OrderRecord) : Bool {
		let ?id = order.promotion_code_id else return false;
		// By the promotion's id, not its text: Stripe lets promotions for
		// different customers share a code's text.
		for (promo in Map.values(catalogue)) {
			if (promo.id == id) return promo.first_time_only and hasPaid(order.payer);
		};
		false;
	};

	/// Whether the payer has a payment here: an order of theirs funded, or one
	/// the backend took before the processor, imported.
	func hasPaid(payer : Principal) : Bool {
		for (order in orderService.all()) {
			if (order.payer == payer and order.funded_at != null) return true;
		};
		for (imported in Map.values(importedPayments)) {
			if (imported.payer == payer) return true;
		};
		false;
	};

	/// Whether a listed code applies to a subtotal, and what it takes off:
	/// Stripe's own verdict on the coupon, its currency and minimum, read
	/// ahead of the payment. Coupons are Stripe's to grant, per processor.
	func judgeCode(promo : Stripe.PromotionCode, subtotalCents : Nat) : {
		#ok : Pricing.Discount;
		#refused : Text;
	} {
		if (not promo.coupon_valid) return #refused("the code is no longer valid");
		if (promo.used_up) return #refused("the code has been used up");
		switch (promo.minimum_amount_cents) {
			case (?minimum) if (subtotalCents < minimum) return #refused("the code needs a purchase of at least " # Pricing.dollars(minimum));
			case null {};
		};
		switch (promo.percent_bp, promo.amount_off_cents) {
			case (?bp, _) #ok(#percent_bp(bp));
			case (null, ?cents) {
				if (promo.currency != ?"usd") return #refused("the code is not in dollars");
				#ok(#amount_cents(cents));
			};
			case (null, null) #refused(if (promo.terms_known) "the code takes nothing off" else "the code's coupon could not be read");
		};
	};

	/// The money as the backend named it with this processor's fee on top and
	/// a discount already judged; what cannot be sold as one order is a bad
	/// request.
	///
	/// `can_fund` comes off the balance reading the canister already keeps, not
	/// off the ledger: a quote is asked of every processor on every pay step,
	/// and the balance timer refreshes the reading. It is advisory — `fund`
	/// and a top-up read the balance themselves before they promise anything.
	func quoteOf(money : Types.Money, discount : ?Pricing.Discount, allowsNano : Bool) : Types.Result<Types.Quote> = quoteAgainst(money, discount, allowsNano, statusFigures());

	/// `quoteOf` against figures read once: the forecast quotes every engine
	/// off one reading, rather than walk the journal and the orders again for
	/// each.
	func quoteAgainst(money : Types.Money, discount : ?Pricing.Discount, allowsNano : Bool, figures : Status.Figures) : Types.Result<Types.Quote> {
		switch (
			Pricing.quote({
				money;
				fee_bps = settings.fee_bps;
				fee_fixed_cents = settings.fee_fixed_cents;
				discount;
				code_allows_nano = allowsNano;
				can_fund = Status.canCover(figures, money.cycles);
			})
		) {
			case (#ok q) #ok(q);
			case (#err reason) #err(#BadRequest(reason));
		};
	};

	/// The quote of the money with its code judged: a code that does not
	/// apply is reported, not refused. The code as Stripe listed it comes
	/// back when it applies. A code looked up on Stripe counts against
	/// `spender`'s share of the minute's lookups.
	func priced(money : Types.Money, code : ?Text, spender : LookupBudget.Spender) : async* Types.Result<(Types.Quote, ?Stripe.PromotionCode)> {
		let ?c = code else return switch (quoteOf(money, null, false)) {
			case (#ok q) #ok((q, null));
			case (#err e) #err(e);
		};
		// What cannot be sold at all is refused before Stripe is asked about
		// the code; the total is held to Stripe's minimum once the code is
		// judged, since a code that takes everything off makes it 0.
		let base = switch (Pricing.priceAndFee({ money; fee_bps = settings.fee_bps; fee_fixed_cents = settings.fee_fixed_cents })) {
			case (#ok b) b;
			case (#err reason) return #err(#BadRequest(reason));
		};
		let promo = switch (await* lookupPromotionCode(c, spender)) {
			case (#err e) return #err(e);
			case (#ok null) return withoutCode(money, "no active promotion code " # c);
			case (#ok(?p)) p;
		};
		switch (judgeCode(promo, base.price_cents + base.fee_cents)) {
			case (#ok discount) switch (quoteOf(money, ?discount, promo.allows_nano)) {
				case (#ok q) #ok((q, ?promo));
				case (#err e) #err(e);
			};
			case (#refused reason) withoutCode(money, reason);
		};
	};

	/// The quote without a code that does not apply, saying why.
	func withoutCode(money : Types.Money, reason : Text) : Types.Result<(Types.Quote, ?Stripe.PromotionCode)> {
		switch (quoteOf(money, null, false)) {
			case (#ok q) #ok(({ q with code_valid = false; code_reason = ?reason }, null));
			case (#err e) #err(e);
		};
	};

	// --- orders ---------------------------------------------------------------------

	func newOrder(
		args : {
			request : Types.Request;
			kind : Types.OrderKind;
			target : Types.Target;
			payer : Principal;
			money : Types.Money;
			quote : Types.Quote;
			customer : ?Text;
			card : ?Types.CardHandle;
			coupon : ?Text;
			promotion_code_id : ?Text;
			page_expires_at : ?Types.Timestamp;
			order_id : Types.OrderId;
		}
	) : Types.OrderRecord = {
		id = args.order_id;
		kind = args.kind;
		target = args.target;
		payer = args.payer;
		request = args.request;
		price_cents = args.quote.price_cents;
		fee_cents = args.quote.fee_cents;
		discount_cents = args.quote.discount_cents;
		total_cents = args.quote.total_cents;
		cycles = args.money.cycles;
		cycles_per_usd = args.money.cycles_per_usd;
		memo = Orders.memo(args.order_id);
		state = #open;
		opened_at = now();
		updated_at = now();
		stripe = {
			customer = args.customer;
			session = null;
			invoice = null;
			payment_intent = null;
			payment_method = null;
		};
		promotion_code_id = args.promotion_code_id;
		code_allows_nano = args.quote.code_allows_nano;
		page_expires_at = args.page_expires_at;
		page_url = null;
		invoice_url = null;
		receipt_url = null;
		coupon = args.coupon;
		card = args.card;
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

	func put(order : Types.OrderRecord) = orderService.put(order);

	func transition(order : Types.OrderRecord, to : Types.OrderState) : ?Types.OrderRecord {
		let moved = orderService.transition(order, to, now());
		// A page that ends unpaid, or whose payment goes back, sets no top-up.
		switch (moved, to) {
			case (?_, #expired or #cancelled or #undeliverable or #refunded) Map.remove(fundTopups, Text.compare, order.id);
			case _ {};
		};
		// A top-up that ended without the money is a day failed, whichever
		// path ended it: the charge's answer, the signed event, a read, a void
		// Stripe made, or a person.
		switch (moved) {
			case (?m) if (m.kind == #topup and endedUnpaid(m.state)) {
				switch (Map.get(topups, Text.compare, m.target.engine_id)) {
					case (?r) Map.add(topups, Text.compare, r.engine_id, Topups.failed(r, m.id, m.opened_at));
					case null {};
				};
			};
			case null {};
		};
		moved;
	};

	func endedUnpaid(state : Types.OrderState) : Bool = switch (state) {
		case (#declined or #expired or #cancelled) true;
		case _ false;
	};

	/// Park an order for a person, with the reason; an order whose state
	/// review cannot hold keeps its state and carries the reason.
	func flagForReview(order : Types.OrderRecord, reason : Text) {
		switch (transition({ order with review_reason = ?reason }, #needsReview)) {
			case (?_) {};
			case null put({ order with review_reason = ?reason; updated_at = now() });
		};
	};

	// --- customers -------------------------------------------------------------------

	/// Rounds of a POST sent in a row while the failure is transient (a
	/// rejected call, a lock Stripe still holds for the key): the next, sent at
	/// once under the same key, finds Stripe's saved result.
	transient let SESSION_ROUNDS : Nat = 3;

	/// Send a write up to `SESSION_ROUNDS` times while the failure is
	/// transient; the last failure when every round was.
	func sendRounds(config : Stripe.Config, request : Stripe.Request) : async* Stripe.Outcome {
		var round = 0;
		var last : Stripe.Outcome = #err(#retry("not sent"));
		while (round < SESSION_ROUNDS) {
			round += 1;
			last := await* Stripe.send(config, request);
			switch (last) {
				case (#ok _) return last;
				case (#err f) if (not Stripe.isTransient(f)) return last;
			};
		};
		last;
	};

	/// The payer's customer on this processor's account, made on first use and
	/// kept by principal. Only customers made here or imported are ever used.
	func ensureCustomer(payer : Principal, email : ?Text) : async* Types.Result<Text> {
		switch (Map.get(payers, Principal.compare, payer)) {
			case (?p) return #ok(p.customer);
			case null {};
		};
		let #ok config = stripeConfig() else return #err(#NotConfigured("stripe api key"));
		let #ok processor = processorId() else return #err(#NotConfigured("processor_id"));
		let key = "payer:" # Principal.toText(payer);
		if (not claim(key)) return #err(#Busy);
		try {
			let emailTag = switch (email) {
				case (?e) Text.fromIter(Text.toArray(Hex.encode(Hmac.sha256(Text.encodeUtf8(e)))).sliceToArray(0, 16).vals());
				case null "none";
			};
			let idempotencyKey = "customer:" # processor # ":" # Principal.toText(payer) # ":" # emailTag;
			switch (await* sendRounds(config, Stripe.createCustomer(payer, email, processor, idempotencyKey))) {
				case (#ok json) {
					let ?id = Json.text(json, ["id"]) else return #err(#Stripe("customer without an id"));
					// Another call may have made one meanwhile: the first kept wins.
					switch (Map.get(payers, Principal.compare, payer)) {
						case (?p) return #ok(p.customer);
						case null {};
					};
					Map.add(payers, Principal.compare, payer, { customer = id; email; updated_at = now() });
					#ok(id);
				};
				case (#err f) #err(#Stripe(Stripe.failureText(f)));
			};
		} finally release(key);
	};

	/// Whether the order's page is a setup page: free, and saving the card
	/// (`Stripe.createSetupSession`). A page made before setup pages, free and
	/// saving, has the invoice Checkout made for it, which callers check.
	func setupPage(order : Types.OrderRecord) : Bool = switch (order.request) {
		case (#page args) args.save_card and order.total_cents == 0;
		case (#charge _) false;
	};

	/// The order with its page: the one made already, or asked of Stripe now
	/// under the order's own key. The caller holds the order's claim.
	func resumePage(order : Types.OrderRecord) : async* Types.Result<Types.OrderRecord> {
		if (order.page_url != null) return #ok(order);
		if (order.state != #open) return #err(#BadRequest("order " # order.id # " ended before its page was made"));
		let #ok config = stripeConfig() else return #err(#NotConfigured("stripe api key"));
		let #ok processor = processorId() else return #err(#NotConfigured("processor_id"));
		let #page args = order.request else return #err(#BadRequest("order " # order.id # " is a charge"));
		let ?customer = order.stripe.customer else return #err(#Internal("order " # order.id # " has no customer"));
		let feeNote = if (order.fee_cents == 0) null else ?("Includes " # (if (settings.name == "") "a fee" else settings.name # "'s fee") # " of " # Pricing.dollars(order.fee_cents));
		let sessionArgs : Stripe.SessionArgs = {
			success_url = args.success_url;
			cancel_url = args.cancel_url;
			customer;
			subtotal_cents = order.price_cents + order.fee_cents;
			name = args.description;
			detail = feeNote;
			promotion_code = order.promotion_code_id;
			save_card = args.save_card;
			free = order.total_cents == 0;
			expires_at = switch (order.page_expires_at) {
				case (?at) Int64.toInt(at) / Dates.NANOS_PER_SECOND;
				case null Pricing.expiresAt(nowSeconds(), null, settings.checkout_expiry_seconds);
			};
		};
		switch (await* sendRounds(config, Stripe.createSession(order, processor, sessionArgs))) {
			case (#ok json) {
				let ?session = Json.text(json, ["id"]) else return #err(#Stripe("session without an id"));
				let ?url = Json.text(json, ["url"]) else return #err(#Stripe("session without a url"));
				let ?current = orderService.get(order.id) else return #err(#NotFound(order.id));
				let updated = {
					current with stripe = { current.stripe with session = ?session };
					page_url = ?url;
					updated_at = now();
				};
				put(updated);
				orderService.refer(session, order.id);
				#ok(updated);
			};
			case (#err f) {
				if (Stripe.isTransient(f)) {
					log(#stripe_failed, order.id # ": no page yet: " # Stripe.failureText(f));
					return #err(#Stripe("Stripe did not answer (" # Stripe.failureText(f) # "); retry with the same order id"));
				};
				// Refused for good: nothing exists on Stripe for the order, so
				// it is forgotten, and a retry asks again.
				orderService.remove(order.id);
				log(#stripe_refused, order.id # ": Stripe refused the page: " # Stripe.failureText(f));
				#err(#Stripe(Stripe.failureText(f)));
			};
		};
	};

	type JobResult = { #done; #retry : Text; #failed : Text };

	/// What a charge is described as on Stripe: on its invoice and its line.
	func chargeDescription(order : Types.OrderRecord, args : Types.ChargeArgs) : Text = describedWithFee(order, args.description);

	func describedWithFee(order : Types.OrderRecord, description : Text) : Text = description # (if (order.fee_cents == 0) "" else " (includes a fee of " # Pricing.dollars(order.fee_cents) # ")");

	/// Charge the order through its invoice (slim payments §14): a draft, its
	/// line, finalized, then paid off-session on the card read for it, each
	/// step resuming where an earlier run stopped. The invoice is where a
	/// customer's coupon applies: a platform-paid customer's top-up comes to
	/// $0, which finalizing settles with no card at all. A retry sends the
	/// same request under the same key, which Stripe answers with what it
	/// did, so an answer lost on the way is found again rather than charged
	/// again.
	///
	/// No answer to these steps moves money: a paid invoice leaves the order
	/// waiting, and its cycles go on Stripe's signed `invoice.paid`
	/// (`acceptInvoiceEvent`), or on a read of the invoice once that is late
	/// (`confirmOne`). A decline of funds added ends the order and voids the
	/// invoice; a void Stripe refuses is read, and a payment found there is
	/// funded. A top-up's decline leaves its invoice open (`recordDecline`).
	/// The caller holds the order's claim.
	func collectClaimed(orderId : Types.OrderId) : async* JobResult {
		let #ok config = stripeConfig() else return #retry("stripe api key not configured");
		let #ok processor = processorId() else return #retry("processor_id not configured");
		let ?start = orderService.get(orderId) else return #done;
		if (start.state != #open or start.invoice_stage == #payAnswered) return #done;
		let #charge args = start.request else return #done;
		let ?customer = start.stripe.customer else return stuck(start, "the order has no customer to invoice");
		// No card named: a top-up of a payer with none, which only a $0
		// invoice pays.
		let paymentMethod : ?Text = if (args.card == NO_CARD_HANDLE) null else switch (cardService.get(args.card)) {
			case (?card) ?card.payment_method;
			case null return stuck(start, "no card " # args.card);
		};
		let description = chargeDescription(start, args);
		var order = start;
		label steps loop {
			let request = switch (order.invoice_stage, order.stripe.invoice) {
				case (#none, _) Stripe.createInvoice(order, processor, customer, description);
				case (#invoiceCreated, ?invoice) Stripe.createInvoiceItem(order, processor, invoice, customer, description);
				case (#itemAdded, ?invoice) Stripe.finalizeInvoice(order, invoice);
				case ((#finalized or #payAnswered), _) break steps;
				case (_, null) return stuck(order, "no invoice id");
			};
			switch (await* Stripe.send(config, request)) {
				case (#ok json) {
					let ?current = orderService.get(orderId) else return #done;
					order := switch (current.invoice_stage) {
						case (#none) {
							let ?id = Json.text(json, ["id"]) else return stuck(current, "invoice without an id");
							orderService.refer(id, orderId);
							{
								current with stripe = { current.stripe with invoice = ?id };
								invoice_stage = #invoiceCreated;
								updated_at = now();
							};
						};
						case (#invoiceCreated) ({ current with invoice_stage = #itemAdded; updated_at = now() });
						// Finalized, the invoice has its hosted page: where a top-up's
						// owner pays an attempt that failed.
						case _ ({
							current with invoice_stage = #finalized;
							invoice_url = Json.text(json, ["hosted_invoice_url"]);
							updated_at = now();
						});
					};
					put(order);
					// Finalized, its coupon is applied: a `once` one is used up.
					if (order.invoice_stage == #finalized) discountUsed(order, Stripe.discountIdsOf(json));
					// Finalizing settles a $0 invoice (a coupon took it all):
					// nothing left to charge, and its `invoice.paid` confirms it.
					if (order.invoice_stage == #finalized and Json.text(json, ["status"]) == ?"paid") {
						put({ order with invoice_stage = #payAnswered; updated_at = now() });
						log(#order, orderId # ": $0 after the coupon; waiting for Stripe's invoice.paid");
						return #done;
					};
				};
				case (#err f) {
					if (Stripe.isTransient(f)) return #retry(Stripe.failureText(f));
					// Stripe refused the invoice itself (the customer gone, say):
					// nothing was charged, and nothing will be.
					let code = switch (f) {
						case (#api e) switch (e.code) { case (?c) c; case null "invoice_refused" };
						case _ "invoice_refused";
					};
					endDeclined(order, Declines.decline(code, ?Declines.ADVICE_DO_NOT_TRY_AGAIN));
					return #failed(Stripe.failureText(f));
				};
			};
		};
		let ?invoice = order.stripe.invoice else return stuck(order, "no invoice id");
		// More than $0 and no card read that a charge takes: no `pay`, which
		// would let Stripe fall back to whatever default the customer has
		// (a kind this processor does not charge). Declined: a top-up's
		// invoice stays open on its page, which takes any card.
		let ?method = paymentMethod else {
			let answered = { order with invoice_stage = #payAnswered; updated_at = now() };
			put(answered);
			recordDecline(answered, "no_payment_method", null);
			return #done;
		};
		switch (await* Stripe.send(config, Stripe.payInvoice(order, invoice, ?method))) {
			case (#ok json) {
				let ?current = orderService.get(orderId) else return #done;
				put({ current with invoice_stage = #payAnswered; updated_at = now() });
				// One node's word: the order waits for Stripe's signed
				// `invoice.paid`, or the confirmation read after it.
				log(#order, orderId # ": pay answered " # (switch (Json.text(json, ["status"])) { case (?s) s; case null "?" }) # "; waiting for Stripe's invoice.paid");
				#done;
			};
			case (#err f) {
				if (Stripe.isTransient(f)) return #retry(Stripe.failureText(f));
				let ?current = orderService.get(orderId) else return #done;
				let attempted = switch (f) {
					case (#api { payment_intent = ?pi }) Stripe.attemptedMethod(pi);
					case _ null;
				};
				let answered = {
					current with invoice_stage = #payAnswered;
					stripe = triedOn(current.stripe, attempted);
					updated_at = now();
				};
				put(answered);
				let (code, advice) = switch (f) {
					case (#api e) Stripe.declineOfError(e);
					case _ ("payment_failed", null);
				};
				recordDecline(answered, code, advice);
				#done;
			};
		};
	};

	/// The card handle a charge names when the payer has no card: a top-up
	/// still goes through its invoice, which a coupon may bring to $0.
	transient let NO_CARD_HANDLE : Types.CardHandle = "";

	func triedOn(refs : Types.StripeRefs, attempted : ?Text) : Types.StripeRefs = switch (attempted) {
		case (?pm) ({ refs with payment_method = ?pm });
		case null refs;
	};

	/// A charge that cannot go on, left for a person: in review it is no
	/// longer open, so nothing resumes it.
	func stuck(order : Types.OrderRecord, reason : Text) : JobResult {
		flagForReview(order, reason);
		#failed(reason);
	};

	/// A declined charge of funds added ends, its invoice voided so it cannot
	/// be paid later; a bank that wants the cardholder
	/// (`authentication_required`) sends the payer to a page for the same
	/// amount. A top-up's invoice stays open (`awaitOwner`).
	func recordDecline(order : Types.OrderRecord, code : Text, advice : ?Text) {
		let decline = Declines.decline(code, advice);
		log(#decline, order.id # ": declined (" # code # "), next step " # debug_show (decline.next_step));
		if (not Orders.isOpen(order.state)) return;
		if (invoiceOpen(order)) awaitOwner(order, decline) else endDeclined(order, decline);
	};

	/// A top-up's charge whose invoice is finalized, so open on Stripe until
	/// it is paid or voided.
	func invoiceOpen(order : Types.OrderRecord) : Bool {
		if (order.kind != #topup or order.stripe.invoice == null) return false;
		switch (order.request, order.invoice_stage) {
			case (#charge _, (#finalized or #payAnswered)) true;
			case _ false;
		};
	};

	/// A top-up whose attempt failed waits on its owner (`#requiresAction`),
	/// its invoice left open: they pay it on its hosted page (any card, a
	/// wallet, the bank's challenge), or the next UTC day's attempt pays it
	/// again on their default (`retryTopup`). One failure an attempt: a later
	/// report of the same one (Stripe's event after the charge's answer, a
	/// read of the invoice) changes nothing. An attempt the settings no longer
	/// want (off, dropped, another owner, another attempt since) ends declined
	/// and voided, as funds added do.
	func awaitOwner(order : Types.OrderRecord, decline : Types.Decline) {
		let ?r = Map.get(topups, Text.compare, order.target.engine_id) else return endDeclined(order, decline);
		if (not r.enabled or r.owner != order.payer or r.last_order != ?order.id) return endDeclined(order, decline);
		if (order.state == #requiresAction and r.next_attempt_at != null) return;
		let withDecline = { order with decline = ?decline };
		switch (order.state) {
			case (#open) ignore transition(withDecline, #requiresAction);
			case _ put({ withDecline with updated_at = now() });
		};
		switch (Map.get(topups, Text.compare, r.engine_id)) {
			case (?current) Map.add(topups, Text.compare, r.engine_id, Topups.failed(current, order.id, order.opened_at));
			case null {};
		};
	};

	func endDeclined(order : Types.OrderRecord, decline : Types.Decline) {
		switch (transition({ order with decline = ?decline }, #declined)) {
			case (?moved) if (moved.invoice_stage == #finalized or moved.invoice_stage == #payAnswered) {
				ignore jobQueue.add(#voidInvoice({ order_id = moved.id }), now(), 0);
			};
			case null {};
		};
	};

	/// End an open order on Stripe's side first: the page expired. One Stripe
	/// refuses to end was paid (or ended) already: its own read says which,
	/// and the order follows it. A charge made nothing that can still take
	/// money, so it only ends here. The caller holds the order's claim.
	func closeClaimed(orderId : Types.OrderId, to : Types.OrderState) : async* Types.Result<()> {
		let ?order = orderService.get(orderId) else return #err(#NotFound(orderId));
		if (not Orders.isOpen(order.state)) return #ok(());
		let #ok config = stripeConfig() else return #err(#NotConfigured("stripe api key"));
		switch (order.request, order.stripe.session) {
			case (#page _, ?session) {
				switch (await* sendRounds(config, Stripe.expireSession(order, session))) {
					case (#ok _) ignore transition(order, to);
					case (#err f) {
						if (Stripe.isTransient(f)) return #err(#Stripe(Stripe.failureText(f)));
						switch (await* Stripe.send(config, Stripe.retrieveSession(session))) {
							case (#ok json) await* applySessionClaimed(orderId, json, false);
							case (#err g) return #err(#Stripe(Stripe.failureText(g)));
						};
					};
				};
			};
			// No page was made, or a charge: nothing to end on Stripe.
			case _ ignore transition(order, to);
		};
		#ok(());
	};

	/// A Customer Portal link for the payer's customer, back to `return_url`.
	func portalFor(args : Types.PortalArgs) : async* Types.Result<Text> {
		if (args.return_url.size() > MAX_RETURN_URL_BYTES or not Url.originAllowed(args.return_url, settings.return_origins)) return #err(#BadRequest("the return URL must point at an allowed origin"));
		let ?p = Map.get(payers, Principal.compare, args.payer) else return #err(#NotFound("no customer for " # Principal.toText(args.payer) # " yet: a page with the card saved makes one"));
		let #ok config = stripeConfig() else return #err(#NotConfigured("stripe api key"));
		let #ok processor = processorId() else return #err(#NotConfigured("processor_id"));
		let key = "portal:" # Principal.toText(args.payer);
		if (not claim(key)) return #err(#Busy);
		try {
			// One session a minute per payer and return: a retry within the
			// minute finds it under the same key.
			let idempotencyKey = "portal:" # processor # ":" # Principal.toText(args.payer) # ":" # Text.fromIter(Text.toArray(Hex.encode(Hmac.sha256(Text.encodeUtf8(args.return_url)))).sliceToArray(0, 16).vals()) # ":" # Int.toText(nowSeconds() / 60);
			switch (await* sendRounds(config, Stripe.createPortalSession(p.customer, args.return_url, idempotencyKey))) {
				case (#ok json) {
					let ?url = Json.text(json, ["url"]) else return #err(#Stripe("portal session without a url"));
					#ok(url);
				};
				case (#err f) #err(#Stripe(Stripe.failureText(f)));
			};
		} finally release(key);
	};

	// --- the processor API (slim payments §4): the console calls as the user ---------

	/// The rate to price with: the last fetched, while it is usable.
	func usableRate() : ?Rate.Reading {
		let ?r = rateReading else return null;
		if (Rate.usable(r, Time.now())) ?r else null;
	};

	/// Fetches of the rate under way: the timer starts none while one is.
	transient var rateReads = 0;

	/// Fetch the engine canister's rate into `rateReading`. A failed fetch, or
	/// no rate yet, keeps the reading there is, so a passing outage costs
	/// nothing until it ages out (`Rate.usable`). `alongside` fetches even
	/// while another fetch is under way: after a pause the rate timer and the
	/// top-up pass fire together, and the pass would otherwise find the old
	/// reading aged out and skip a due engine.
	func refreshRate({ alongside : Bool }) : async* ?Rate.Reading {
		let #ok engine = engineCanisterId() else return null;
		if (rateReads > 0 and not alongside) return usableRate();
		rateReads += 1;
		try {
			let answer = try {
				await EngineCanister.at(engine).rate();
			} catch (e) {
				log(#engine_canister_failed, "the engine canister's rate not read: " # Error.message(e));
				return usableRate();
			};
			// A controller named another engine canister while this one answered.
			if (settings.engine_canister != ?engine) return usableRate();
			switch (answer) {
				case (?rate) switch (Rate.reading(rate, now())) {
					case (?r) rateReading := ?r;
					case null log(#rate_unusable, "the engine canister's rate is zero; kept the last reading");
				};
				case null log(#rate_unusable, "the engine canister has no rate yet");
			};
			usableRate();
		} finally rateReads -= 1;
	};

	/// The rate an update prices with: the last fetched while that fetch is
	/// younger than a refresh period, else one fetched now.
	func currentRate() : async* ?Rate.Reading {
		switch (rateReading) {
			case (?r) if (Int64.toInt(now()) - Int64.toInt(r.fetched_at) < Rate.REFRESH_SECONDS * Dates.NANOS_PER_SECOND) return usableRate();
			case null {};
		};
		await* refreshRate({ alongside = true });
	};

	/// The money `cycles` are at the rate: the shape the order store keeps.
	func moneyAt(cycles : Nat, rate : Rate.Reading) : Types.Money = {
		cycles;
		price_cents = Pricing.centsForCycles(cycles, rate.cycles_per_usd);
		cycles_per_usd = rate.cycles_per_usd;
	};

	transient var catalogueRunning = false;
	/// Pages a catalogue read follows at most: two thousand codes.
	transient let MAX_CATALOGUE_PAGES : Nat = 80;

	/// Read every active promotion code off Stripe into `catalogue`, which
	/// `quote` answers from. A read that fails keeps the catalogue there is.
	func refreshCatalogue() : async* () {
		let #ok config = stripeConfig() else return;
		if (catalogueRunning) return;
		catalogueRunning := true;
		try {
			let read = Map.empty<Text, Stripe.PromotionCode>();
			var after : ?Text = null;
			var pages = 0;
			label paging loop {
				pages += 1;
				switch (await* Stripe.send(config, Stripe.listPromotionCatalogue(after))) {
					case (#ok json) {
						let page = Stripe.promotionCodesOf(json);
						for (code in page.codes.vals()) Map.add(read, Text.compare, Text.toLower(code.code), code);
						switch (page.next) {
							case (?next) if (pages < MAX_CATALOGUE_PAGES) after := ?next else break paging;
							case null break paging;
						};
					};
					case (#err f) {
						log(#stripe_failed, "promotion codes not read: " # Stripe.failureText(f));
						return;
					};
				};
			};
			Map.clear(catalogue);
			for ((code, promo) in Map.entries(read)) Map.add(catalogue, Text.compare, code, promo);
			catalogueReadAt := ?now();
		} finally catalogueRunning := false;
	};

	/// The quote of `money` with a code looked up already: its discount when
	/// Stripe's terms let it apply, else the price without it.
	func quoteWith(money : Types.Money, promo : ?Stripe.PromotionCode) : Api.Result<Api.Quote> {
		let base = switch (Pricing.priceAndFee({ money; fee_bps = settings.fee_bps; fee_fixed_cents = settings.fee_fixed_cents })) {
			case (#ok b) b;
			case (#err reason) return #err(#invalid(reason));
		};
		let (discount, nano) : (?Pricing.Discount, Bool) = switch (promo) {
			case (?p) switch (judgeCode(p, base.price_cents + base.fee_cents)) {
				case (#ok d) (?d, p.allows_nano);
				case (#refused _) (null, false);
			};
			case null (null, false);
		};
		switch (quoteOf(money, discount, nano)) {
			case (#ok q) #ok({
				charge = Api.chargeOfQuote(q, settings.fee_bps, settings.fee_fixed_cents);
				code_applied = discount != null;
				allows_nano = nano;
			});
			case (#err e) #err(Api.refusalOf(e));
		};
	};

	/// The agent-facing API guide (service-discoverability layer 3):
	/// the semantics the candid types cannot express, as markdown.
	/// Public on purpose — an agent reads it before it can prove a role.
	public query func getApiDoc() : async Text {
		ApiDoc.text();
	};

	public query func status() : async Api.Status {
		let rate = Rate.lastRate(rateReading);
		{
			name = settings.name;
			accepting = acceptingNow();
			features = {
				// The console sets top-ups here only once this processor
				// decides and charges them itself.
				automatic_topup = topupMode == #live;
				methods = [#card];
				currencies = [Api.USD];
				min_charge = ?Api.usd(Pricing.MIN_CHARGEABLE_CENTS);
				max_charge = ?Api.usd(Pricing.MAX_CHARGE_CENTS);
				invoices = true;
				payment_history = true;
				emails = settings.emails;
			};
			fee = {
				percent_bps = settings.fee_bps;
				fixed = if (settings.fee_fixed_cents == 0) null else ?Api.usd(settings.fee_fixed_cents);
			};
			cycles_per_usd = rate.cycles_per_usd;
			rate_read_at = rate.rate_read_at;
		};
	};

	/// The cycles at the processor's rate, its fee and a code's verdict. A
	/// query, so it reads the code off the catalogue the processor keeps; and
	/// advisory, like any quote: `fund` prices again, and looks the code up.
	public shared query ({ caller }) func quote(args : Api.QuoteArgs) : async Api.Result<Api.Quote> {
		switch (Pricing.cyclesProblem(args.cycles)) { case (?r) return #err(#invalid(r)); case null {} };
		switch (codeProblem(args.code)) { case (?r) return #err(#invalid(r)); case null {} };
		if (not acceptingPayments()) return #err(#not_accepting);
		let ?rate = usableRate() else return #err(#unavailable("no exchange rate"));
		let money = moneyAt(args.cycles, rate);
		// A signed-in caller's code stands for the replacement they were
		// issued, if any.
		let typed = trimmedCode(args.code);
		let code = if (Principal.isAnonymous(caller)) typed else codeFor(caller, typed);
		let promo = switch (code) {
			case null null;
			case (?c) {
				if (catalogueReadAt == null) return #err(#unavailable("the promotion codes have not been read yet"));
				Map.get(catalogue, Text.compare, Text.toLower(c));
			};
		};
		// What no charge may be (below Stripe's minimum, past the most one
		// charge may be) is invalid whatever the float. What the account
		// cannot deliver is not offered: the reading the canister keeps, as
		// `fund` checks it again against a balance read then.
		let quoted = quoteWith(money, promo);
		switch (quoted) { case (#err _) return quoted; case (#ok _) {} };
		if (not Status.canCover(statusFigures(), money.cycles)) return #err(#not_accepting);
		quoted;
	};

	func engineClaim(engineId : Types.EngineId) : Text = "engine:" # engineId;

	/// The engine as the engine canister answers for it, with `caller`'s role
	/// on it: what every update here that acts for an engine asks first
	/// (§3.3). A running engine takes only its `Owner` or an `Admin`. With
	/// `purchase`, a reservation takes only its `Owner`, the buyer the engine
	/// canister recorded: funding it ends the page left unpaid on it, which
	/// is the buyer's to replace and nobody else's. An engine being deleted,
	/// or ended, is not found.
	func managedEngine(engineId : Types.EngineId, caller : Principal, purchase : Bool) : async* Api.Result<EngineCanister.EngineFunding> {
		let f = switch (await* engineFunding(engineId, ?caller)) {
			case (#gone) return #err(#not_found);
			case (#unavailable reason) return #err(#unavailable(reason));
			case (#ok f) f;
		};
		let allowed = if (purchase and EngineCanister.reserved(f.state)) f.role == ?#Owner else f.role != null;
		if (not allowed) return #err(#not_owner);
		if (EngineCanister.ending(f.state)) return #err(#not_found);
		#ok(f);
	};

	/// Ids this API mints: `order-<uuid v4>` off the canister's own id, a
	/// counter and the time, so two processors on one Stripe account never
	/// mint the same one, and a funding is an order like any other — the same
	/// idempotency keys, metadata and memo `sha256(reference)` the dashboard
	/// matches transfers by.
	func newReference() : Types.OrderId {
		let n = apiCounters.reference;
		apiCounters.reference += 1;
		Orders.idOfDigest(Hmac.sha256(Text.encodeUtf8("payment-processor/reference:" # Principal.toText(Principal.fromActor(self)) # ":" # Nat.toText(n) # ":" # Int.toText(Time.now()))));
	};

	func fundingView(order : Types.OrderRecord) : Api.Funding = Api.fundingOf(order, order.kind == #topup, settings.fee_bps, settings.fee_fixed_cents);

	/// Whether an order is a funding still in progress, and how: waiting on
	/// its payer (a page, or a charge the bank wants confirmed), or paid and
	/// on its way — a charge Stripe is still settling counts as paid.
	func progressOf(order : Types.OrderRecord) : { #unpaid; #pending; #none } {
		switch (order.state, order.request) {
			case (#open, #page _) #unpaid;
			case (#requiresAction, _) #unpaid;
			case ((#open or #paid or #needsReview or #authorized), _) #pending;
			case _ #none;
		};
	};

	func latestFunding(engineId : Types.EngineId) : ?Types.OrderRecord {
		let ?id = Map.get(fundings, Text.compare, engineId) else return null;
		orderService.get(id);
	};

	/// One funding in progress per engine (§3.4): an unpaid one is ended on
	/// Stripe's side, so the page about to open replaces it — unless ending it
	/// finds it paid, which makes it the funding in progress. The caller holds
	/// the engine's claim.
	/// Funds added by hand stand in for the engine's declined top-up waiting
	/// on its owner: its invoice is voided on Stripe before their page or
	/// charge is made, so only one of the two can be paid and the float holds
	/// cycles for one. An invoice Stripe will not void was paid or ended
	/// since: read, a payment that got in first answers for the funds added
	/// (`#paid`), delivered by then or not. The automatic top-up stays on:
	/// the page abandoned, the next day's attempt invoices again while the
	/// engine is due.
	func supersedeOpenTopup(engineId : Types.EngineId) : async* {
		#none;
		#paid : Types.OrderRecord;
		#unavailable : Text;
	} {
		let ?r = Map.get(topups, Text.compare, engineId) else return #none;
		let ?order = openTopupOf(r) else return #none;
		let ?invoice = order.stripe.invoice else return #none;
		let #ok config = stripeConfig() else return #unavailable("stripe api key not configured");
		if (not claim(order.id)) return #unavailable("the engine's top-up is being confirmed; retry");
		try {
			switch (await* Stripe.send(config, Stripe.voidInvoice(order, invoice))) {
				case (#ok _) switch (orderService.get(order.id)) {
					case (?current) switch (transition(current, #cancelled)) {
						case (?_) {
							switch (Map.get(topups, Text.compare, engineId)) {
								case (?latest) Map.add(topups, Text.compare, engineId, Topups.closed(latest));
								case null {};
							};
							log(#topup, order.id # ": its open invoice is voided: funds are being added by hand instead");
						};
						case null {};
					};
					case null {};
				};
				case (#err f) {
					if (Stripe.isTransient(f)) return #unavailable("the declined top-up's invoice could not be voided: " # Stripe.failureText(f));
					switch (await* Stripe.send(config, Stripe.retrieveInvoice(invoice))) {
						case (#ok json) await* applyInvoiceClaimed(order.id, json, false);
						case (#err g) return #unavailable("the declined top-up's invoice could not be read: " # Stripe.failureText(g));
					};
				};
			};
		} finally release(order.id);
		let ?current = orderService.get(order.id) else return #none;
		switch (current.state) {
			case (#cancelled or #expired or #declined) #none;
			case (#open or #requiresAction or #authorized) #unavailable("the declined top-up's invoice is still open; retry");
			case (#paid or #funded or #needsReview or #undeliverable or #refunded) #paid(current);
		};
	};

	func replaceUnpaid(engineId : Types.EngineId) : async* {
		#none;
		#pending : Types.OrderRecord;
		#unavailable : Text;
	} {
		let ?order = latestFunding(engineId) else return #none;
		// A top-up's invoice open on its owner is no page to expire: funds
		// added by hand void it first (`supersedeOpenTopup`).
		if (awaitsOwner(order)) return #none;
		switch (progressOf(order)) {
			case (#none) return #none;
			case (#pending) return #pending(order);
			case (#unpaid) {};
		};
		if (not claim(order.id)) return #unavailable("the engine's last funding is being confirmed; retry");
		try {
			switch (await* closeClaimed(order.id, #cancelled)) {
				case (#err e) return #unavailable("the last funding could not be ended: " # debug_show (e));
				case (#ok) {};
			};
		} finally release(order.id);
		let ?current = orderService.get(order.id) else return #none;
		switch (progressOf(current)) {
			case (#pending) #pending(current);
			case _ #none;
		};
	};

	/// Who a funding is made for: the signed-in payer for themselves (`fund`),
	/// or the engine's automatic top-up, which the processor decides for the
	/// settings' owner (the pass, `runTopup`) under the day's reference
	/// `topup-<engine>-<day>`, so the same reference answers what it made.
	/// A top-up opens no Checkout page: no card, or a bank that wants the
	/// cardholder, is a decline, its invoice left open on its own hosted page.
	type Funder = {
		#owner;
		#topup : Types.OrderId;
	};

	public shared ({ caller }) func fund(args : Api.FundArgs) : async Api.Result<Api.Funding> {
		if (Principal.isAnonymous(caller)) return #err(#not_owner);
		switch (fundProblem(args)) { case (?r) return #err(#invalid(r)); case null {} };
		await* fundFor(caller, args, #owner);
	};

	func fundFor(payer : Principal, args : Api.FundArgs, funder : Funder) : async* Api.Result<Api.Funding> {
		if (not acceptingPayments()) return #err(#not_accepting);
		let (automatic, pageAllowed) = switch (funder) {
			case (#owner) (false, true);
			case (#topup _) (true, false);
		};
		let direct = args.use_saved_method == ?true;
		// The card a charge goes on, read off Stripe beside the engine's and the
		// balance's reads rather than after them.
		let cardRead : ?(async Types.Result<?Types.SavedMethod>) = if (direct) ?readSavedMethodApart(payer) else null;
		// The balance the cover is checked against, read on the ledger beside
		// them too: three reads at once, where they were one after another.
		let balanceRead : async ?Nat = refreshBalanceApart();
		let f = switch (await* managedEngine(args.engine_id, payer, funder == #owner)) {
			case (#ok f) f;
			case (#err e) return #err(e);
		};
		// A top-up of a payer with no customer here has nothing to invoice and
		// no card to read: it stops before any Stripe call (the card's read
		// started above makes none for them), rather than make a customer only
		// to decline its invoice.
		if (automatic and Map.get(payers, Principal.compare, payer) == null) return #err(#invalid("no_payment_method"));
		let reserved = EngineCanister.reserved(f.state);
		if (reserved and direct) return #err(#invalid("a purchase pays on its page"));
		// A running engine the canister does not bill (free, a voucher's) has
		// nothing for cycles to pay.
		if (not reserved and f.position == null) return #err(#invalid("the engine canister does not bill this engine"));
		// The engine canister's end, never the buyer's: a purchase is delivered
		// only before it (`deliverBy`), so a page left open past it would take
		// a payment only to refund it.
		let reservationEnd = if (reserved) f.reservation_expires_at else null;
		if (reserved and reservationEnd == null) return #err(#invalid("the engine's reservation has lapsed; reserve it again"));
		let pageExpiry = switch (Pricing.fundingPageExpiry(nowSeconds(), reservationEnd, settings.checkout_expiry_seconds)) {
			case (?at) at;
			case null return #err(#invalid("the reservation lapses too soon for a page Stripe keeps open 30 minutes"));
		};
		let key = engineClaim(args.engine_id);
		if (not claim(key)) return #err(#unavailable("another funding of this engine is being made; retry"));
		try {
			// One funding a reference, checked again under the engine's claim:
			// the pass and `runTopup` both name a day's top-up
			// `topup-<engine>-<day>`, and either may have made it while this
			// call read the engine.
			switch (funder) {
				case (#topup reference) switch (orderService.get(reference)) {
					case (?order) return if (order.payer == payer and order.target.engine_id == args.engine_id) #ok(fundingView(order)) else #err(#invalid("the reference names another funding"));
					case null {};
				};
				case (#owner) {};
			};
			// A top-up never ends a funding in progress, a page the owner is
			// paying on included: it waits for its next pass.
			if (automatic) switch (latestFunding(args.engine_id)) {
				case (?order) if (progressOf(order) != #none) return #err(#unavailable("a funding of this engine is in progress: " # order.id));
				case null {};
			};
			// Ended before the float's cover is checked: its invoice no longer
			// holds its cycles there.
			if (not automatic and not reserved) switch (await* supersedeOpenTopup(args.engine_id)) {
				case (#paid order) return #ok(fundingView(order));
				case (#unavailable reason) return #err(#unavailable(reason));
				case (#none) {};
			};
			switch (await* replaceUnpaid(args.engine_id)) {
				case (#pending order) return #ok(fundingView(order));
				case (#unavailable reason) return #err(#unavailable(reason));
				case (#none) {};
			};
			let ?rate = await* currentRate() else return #err(#unavailable("no exchange rate"));
			let money = moneyAt(args.cycles, rate);
			let typed = trimmedCode(args.code);
			await* replaceDueFor(payer, typed);
			let code = codeFor(payer, typed);
			let (q, promo) = switch (await* priced(money, code, { caller = payer; engine_id = args.engine_id })) {
				case (#ok result) result;
				case (#err e) return #err(Api.refusalOf(e));
			};
			if (not q.code_valid) return #err(#invalid(switch (q.code_reason) { case (?r) r; case null "the code does not apply" }));
			let balance = try { await balanceRead } catch (_) { null };
			if (balance == null) return #err(Api.refusalOf(#Ledger("balance unavailable")));
			switch (coversNow(money.cycles)) {
				case (#err e) return #err(Api.refusalOf(e));
				case (#ok) {};
			};
			let customer = switch (await* ensureCustomer(payer, null)) {
				case (#ok c) c;
				case (#err e) return #err(Api.refusalOf(e));
			};
			// A page a code makes free never shows Stripe the code, so the code
			// is read again now rather than off a cached read: one another
			// page used up a moment ago is refused here, not after delivery.
			switch (promo) {
				case (?p) if (q.total_cents == 0) {
					let fresh = switch (await* freshPromotion(p.code, { caller = payer; engine_id = args.engine_id })) {
						case (#err e) return #err(Api.refusalOf(e));
						case (#ok found) found;
					};
					switch (fresh) {
						case (?f) if (f.id != p.id or not f.coupon_valid or f.used_up) return #err(#invalid("the code is no longer valid"));
						case null return #err(#invalid("the code is no longer valid"));
					};
					switch (freeCodeProblem(p, payer, customer)) {
						case (?reason) return #err(#invalid(reason));
						case null {};
					};
				};
				case null {};
			};
			// A page a code makes free closes when the code does: Stripe, which
			// never sees the code there, could not refuse it once it lapsed.
			let pageEnd : Int = switch (promo) {
				case (?{ expires_at = ?codeEnd }) if (q.total_cents == 0) {
					if (codeEnd < nowSeconds() + Pricing.MIN_EXPIRY_SECONDS) return #err(#invalid("the code expires too soon to use"));
					Int.min(pageExpiry, codeEnd);
				} else pageExpiry;
				case _ pageExpiry;
			};
			// A payer with no card to charge pays on the page instead.
			let saved : ?(Types.SavedMethod, Text) = switch (cardRead) {
				case null null;
				case (?read) {
					let answer = try { await read } catch (e) {
						#err(#Stripe("the saved method could not be read: " # Error.message(e)));
					};
					switch (answer) {
						case (#ok(?method)) switch (method.payment_method) {
							case (?paymentMethod) ?(method, paymentMethod);
							case null null;
						};
						case (#ok null) null;
						case (#err e) return #err(Api.refusalOf(e));
					};
				};
			};
			// The awaits let other calls in: the cover is checked again here,
			// and the order put in this same message.
			if (paused) return #err(#not_accepting);
			switch (coversNow(money.cycles)) {
				case (#err e) return #err(Api.refusalOf(e));
				case (#ok) {};
			};
			let kind : Types.OrderKind = if (reserved) #purchase else if (automatic) #topup else #addFunds;
			let target = { engine_id = args.engine_id; subscription_id = f.subscription_id };
			let description = (if (reserved) "OpenCloud engine " else if (automatic) "Automatic top-up for OpenCloud engine " else "Funds for OpenCloud engine ") # args.engine_id;
			// A page for the funding. One that stands in for a charge on the saved
			// card (none there, or the bank wants the cardholder) saves the card
			// it takes, so the next one is charged with no page.
			func pageOrder(reference : Types.OrderId, saveCard : Bool) : Types.OrderRecord = newOrder({
				order_id = reference;
				request = #page({
					order_id = reference;
					kind;
					target;
					payer;
					email = null;
					money;
					description;
					promotion_code = code;
					save_card = saveCard;
					success_url = args.return_url;
					cancel_url = args.return_url;
					// A purchase's reservation end: what the delivery is held to.
					expires_at = reservationEnd;
				});
				kind;
				target;
				payer;
				money;
				quote = q;
				customer = ?customer;
				card = null;
				coupon = switch (promo) { case (?p) ?p.coupon; case null null };
				promotion_code_id = switch (promo) { case (?p) ?p.id; case null null };
				page_expires_at = ?Int.toInt64(pageEnd * Dates.NANOS_PER_SECOND);
			});
			// The order made the engine's funding in progress, as this call's
			// own; this call then holds its claim.
			func open(order : Types.OrderRecord) {
				put(order);
				switch (args.topup) {
					case (?settings) Map.add(fundTopups, Text.compare, order.id, settings);
					case null {};
				};
				Map.add(fundings, Text.compare, args.engine_id, order.id);
				// The engine's top-up shows this attempt, whoever decided it.
				if (order.kind == #topup) switch (Map.get(topups, Text.compare, args.engine_id)) {
					case (?r) Map.add(topups, Text.compare, r.engine_id, Topups.opened(r, order.id, order.opened_at));
					case null {};
				};
				log(#order, order.id # ": " # (switch (order.request) { case (#page _) "page"; case (#charge _) "charge" }) # " for " # args.engine_id # ", " # Nat.toText(order.total_cents) # " cents, " # Nat.toText(order.cycles) # " cycles");
				ignore claim(order.id);
			};
			func pageAnswer(order : Types.OrderRecord) : async* Api.Result<Api.Funding> {
				switch (await* resumePage(order)) {
					case (#ok withPage) #ok(fundingView(withPage));
					case (#err e) #err(Api.refusalOf(e));
				};
			};
			let savePage = args.save_method or args.topup != null or direct;
			// The card the charge goes on. A top-up of a payer with none still
			// goes through its invoice: a platform-paid customer's coupon brings
			// it to $0, and any other fails there as a charge with no card.
			let (chargeCustomer, handle) : (Text, ?Types.CardHandle) = switch (saved) {
				case (?(method, paymentMethod)) (method.customer, ?cardService.handleFor(payer, method.customer, paymentMethod, now()));
				case null {
					if (not automatic) {
						if (not pageAllowed) return #err(#invalid("no_payment_method"));
						let order = pageOrder(newReference(), savePage);
						open(order);
						return try { await* pageAnswer(order) } finally release(order.id);
					};
					(customer, null);
				};
			};
			let reference = switch (funder) {
				case (#topup r) r;
				case (#owner) newReference();
			};
			let order = newOrder({
				order_id = reference;
				request = #charge({
					order_id = reference;
					kind;
					target;
					payer;
					card = switch (handle) { case (?h) h; case null NO_CARD_HANDLE };
					money;
					description;
				});
				kind;
				target;
				payer;
				money;
				quote = q;
				customer = ?chargeCustomer;
				card = handle;
				coupon = null;
				promotion_code_id = null;
				page_expires_at = null;
			});
			open(order);
			let charged = try {
				switch (await* collectClaimed(reference)) {
					case (#retry reason) {
						log(#stripe_failed, reference # ": charge not answered yet (" # reason # "); resuming in a job");
						let job : Jobs.Kind = #collectInvoice({ order_id = reference });
						ignore jobQueue.add(job, now(), Jobs.backoffSeconds(job, 0));
					};
					case (#failed reason) log(#charge_failed, reference # ": charge failed: " # reason);
					case (#done) {};
				};
				switch (orderService.get(reference)) {
					case (?current) current;
					case null order;
				};
			} finally release(reference);
			// The bank wants the cardholder: a page for the same amount runs the
			// challenge.
			switch (charged.state, charged.decline) {
				case (#declined, ?d) if (pageAllowed and Declines.needsAuthentication(d.code)) {
					log(#order, reference # ": the bank asks for the cardholder; a page instead");
					let page = pageOrder(newReference(), savePage);
					open(page);
					return try { await* pageAnswer(page) } finally release(page.id);
				};
				case _ {};
			};
			#ok(fundingView(charged));
		} finally release(key);
	};

	public shared query ({ caller }) func fundingStatus(engineId : Types.EngineId) : async ?Api.Funding {
		let ?order = latestFunding(engineId) else return null;
		if (order.payer != caller and not isBackend(caller)) return null;
		?fundingView(order);
	};

	// --- saved methods ------------------------------------------------------------

	func rememberMethod(payer : Principal, customer : Text, paymentMethod : ?Text, label_ : ?Text) {
		Map.add(savedMethods, Principal.compare, payer, { customer; payment_method = paymentMethod; label_; read_at = now() });
	};

	/// The discount the payer's customer carries, as `read` of it
	/// (`retrieveCustomer`, its coupon expanded) says, kept
	/// (`Discounts.remember`): with what an invoice already used of it,
	/// forgotten when there is none — or none whose terms came with it, which
	/// is priced as none. Only a read of the customer the payer has here now
	/// counts, and only while no newer read of theirs of that customer started.
	func rememberDiscount(read : Discounts.Read, json : Json.Value) {
		let ?p = Map.get(payers, Principal.compare, read.payer) else return;
		if (p.customer != read.customer) return;
		let found = Stripe.customerDiscountOf(json, read.customer, now());
		if (found == null and Json.get(json, ["discount"]) != null) log(#discount_unread, "payer " # Principal.toText(read.payer) # ": a discount whose coupon terms were not read; priced as none");
		Discounts.remember(customerDiscounts, usedDiscounts, customerReads, read, found);
	};

	/// The payer's discount as last read, while it is on the customer they
	/// have here now.
	func knownDiscount(payer : Principal) : ?Types.CustomerDiscount {
		let ?p = Map.get(payers, Principal.compare, payer) else return null;
		Discounts.known(customerDiscounts, payer, p.customer);
	};

	/// A `once` coupon comes off one invoice: once one of the payer's
	/// (`order`'s) names their discount among those it took off — finalized
	/// with it, or paid — it is used up on the customer invoiced, for every
	/// payer on it (an import can give several payers one customer, or move
	/// the payer to another before the invoice is finalized), and their next
	/// top-up is priced without it (`Discounts.usedUp`). A read of the
	/// customer after that finds it gone, or the same discount still marked.
	func discountUsed(order : Types.OrderRecord, discountIds : [Text]) {
		let ?customer = order.stripe.customer else return;
		switch (Discounts.usedUp(customerDiscounts, usedDiscounts, customer, order.id, discountIds)) {
			case (?coupon) log(#order, order.id # ": used up the once coupon " # coupon # " of " # Principal.toText(order.payer));
			case null {};
		};
	};

	/// The payer's default method, read off Stripe now in one call (their
	/// customer, its default expanded) and remembered; `null` with no customer
	/// here, or none set. Only a default that sits on this customer counts, and
	/// only a kind an off-session charge takes (a card, Link).
	func readSavedMethod(payer : Principal) : async* Types.Result<?Types.SavedMethod> {
		let ?p = Map.get(payers, Principal.compare, payer) else return #ok(null);
		let #ok config = stripeConfig() else return #err(#NotConfigured("stripe api key"));
		// Counted before it goes out: coming back after a newer read of the
		// payer's of the customer started, it says nothing of the discount.
		let read = Discounts.startRead(customerReads, payer, p.customer);
		// One node: the card only names what a charge is tried on, and Stripe
		// refuses a method that is not on the customer.
		let customer = switch (await* Stripe.send(config, Stripe.retrieveCustomer(p.customer))) {
			case (#ok json) json;
			case (#err f) {
				if (Stripe.isTransient(f)) return #err(#Stripe(Stripe.failureText(f)));
				log(#stripe_refused, "payer " # Principal.toText(payer) # ": customer unreadable: " # Stripe.failureText(f));
				rememberMethod(payer, p.customer, null, null);
				// This customer's discount, not one read meanwhile on a
				// customer an import moved the payer to, nor what a newer read
				// of theirs of this customer kept.
				Discounts.forget(customerDiscounts, customerReads, read);
				return #ok(null);
			};
		};
		// The same read says what Stripe takes off the payer's top-ups.
		rememberDiscount(read, customer);
		let (paymentMethod, label_) : (?Text, ?Text) = switch (Stripe.defaultMethodObject(customer)) {
			case (?pm) switch (Stripe.methodSummary(pm)) {
				case (?summary) if (Stripe.customerOfMethod(pm) == ?p.customer) (?summary.id, ?Api.methodLabel(summary.brand, summary.last4, summary.wallet)) else (null, null);
				case null (null, null);
			};
			case null (null, null);
		};
		rememberMethod(payer, p.customer, paymentMethod, label_);
		#ok(if (paymentMethod == null) null else Map.get(savedMethods, Principal.compare, payer));
	};

	/// `refreshBalanceReading` as a call of its own, so a funding can start it
	/// beside the engine's and the card's reads.
	func refreshBalanceApart() : async ?Nat {
		await* refreshBalanceReading();
	};

	/// `readSavedMethod` as a call of its own, so a charge can start it before
	/// its other reads and await it after them.
	func readSavedMethodApart(payer : Principal) : async Types.Result<?Types.SavedMethod> {
		await* readSavedMethod(payer);
	};

	/// The payer's default method as last read, while it is on the customer
	/// they have here now.
	func knownMethod(payer : Principal) : ?Types.SavedMethod {
		let ?saved = Map.get(savedMethods, Principal.compare, payer) else return null;
		let ?p = Map.get(payers, Principal.compare, payer) else return null;
		if (saved.customer != p.customer or saved.payment_method == null) null else ?saved;
	};

	/// Whether the payer's default was ever read on the customer they have
	/// here now: until it is (a payer imported), nothing is known of it.
	func methodRead(payer : Principal) : Bool {
		let ?saved = Map.get(savedMethods, Principal.compare, payer) else return false;
		let ?p = Map.get(payers, Principal.compare, payer) else return false;
		saved.customer == p.customer;
	};

	/// What a card nothing has read yet is shown as.
	transient let UNREAD_METHOD_LABEL : Text = "Saved payment method";

	func methodLabelOf(saved : Types.SavedMethod) : Api.MethodLabel = {
		label_ = switch (saved.label_) { case (?l) l; case null UNREAD_METHOD_LABEL };
	};

	/// The payer's card as the console shows it, for display only: every
	/// charge reads it again. A payer whose card nothing has read yet (an
	/// import) is shown one, so add funds tries it; the charge's own read
	/// opens a page when there is none.
	func methodLabelFor(payer : Principal) : ?Api.MethodLabel {
		switch (knownMethod(payer)) {
			case (?saved) ?methodLabelOf(saved);
			case null if (Map.get(payers, Principal.compare, payer) != null and not methodRead(payer)) ?{
				label_ = UNREAD_METHOD_LABEL;
			} else null;
		};
	};

	public shared query ({ caller }) func savedMethod() : async ?Api.MethodLabel {
		methodLabelFor(caller);
	};

	/// When each payer last had `refreshSavedMethod` read their method. Only
	/// payers known here are kept, so it holds no more than `payers` does; an
	/// upgrade lets each read once more.
	transient let methodRefreshes = Map.empty<Principal, Int>();
	/// A payer's own reads, at most one a minute: each is a Stripe call.
	transient let METHOD_REFRESH_NANOS : Int = 60_000_000_000;

	/// The caller's default method, read off Stripe now and answered as
	/// `savedMethod` will answer it from then on. `savedMethod` is a query
	/// and answers the last read, so the console calls this when the payer
	/// comes back from `manage`, where they may have changed it.
	public shared ({ caller }) func refreshSavedMethod() : async Api.Result<?Api.MethodLabel> {
		if (Principal.isAnonymous(caller)) return #err(#invalid("the anonymous principal has nothing saved"));
		// No Stripe call for a principal the processor has never seen.
		if (Map.get(payers, Principal.compare, caller) == null) return #ok(null);
		let at = Time.now();
		switch (Map.get(methodRefreshes, Principal.compare, caller)) {
			case (?last) if (at - last < METHOD_REFRESH_NANOS) return #err(#unavailable("read less than a minute ago; retry in a minute"));
			case null {};
		};
		// Kept before the read, so calls that overlap it are refused too.
		Map.add(methodRefreshes, Principal.compare, caller, at);
		switch (await* readSavedMethod(caller)) {
			case (#ok(?saved)) #ok(?methodLabelOf(saved));
			case (#ok null) #ok(null);
			case (#err e) #err(Api.refusalOf(e));
		};
	};

	/// Payments a history lists at most, newest first.
	transient let MAX_PAYMENTS : Nat = 200;

	public shared query ({ caller }) func payments() : async [Api.Payment] {
		if (Principal.isAnonymous(caller)) return [];
		paymentsFor(caller);
	};

	func paymentsFor(payer : Principal) : [Api.Payment] {
		let out = List.empty<Api.Payment>();
		for (order in orderService.all()) {
			if (order.payer == payer) {
				switch (Api.paymentOf(order, order.kind == #topup, settings.fee_bps, settings.fee_fixed_cents)) {
					case (?p) List.add(out, p);
					case null {};
				};
			};
		};
		// What the backend took before the processor, imported.
		for (imported in Map.values(importedPayments)) {
			if (imported.payer == payer) List.add(out, Api.paymentOfImported(imported));
		};
		let sorted = List.toArray(out).sort(func(a : Api.Payment, b : Api.Payment) : Order.Order = Int64.compare(b.at, a.at));
		if (sorted.size() <= MAX_PAYMENTS) sorted else sorted.sliceToArray(0, MAX_PAYMENTS);
	};

	public shared ({ caller }) func manage(args : Api.ManageArgs) : async Api.Result<{ url : Text }> {
		if (Principal.isAnonymous(caller)) return #err(#invalid("the anonymous principal has nothing saved"));
		// Only a payer who paid here has a portal: no Stripe call is made for
		// a principal the processor has never seen.
		if (Map.get(payers, Principal.compare, caller) == null) return #err(#invalid("nothing is saved here yet: a payment with the method saved keeps one"));
		switch (await* portalFor({ payer = caller; return_url = args.return_url })) {
			case (#ok url) #ok({ url });
			case (#err e) #err(Api.refusalOf(e));
		};
	};

	// --- automatic top-ups ------------------------------------------------------------

	/// What the engine's automatic top-ups spent this UTC month: every top-up
	/// that took money, less what was refunded of it. A day's is the one
	/// under its reference, decided here or, until 2026-10-20, by the
	/// backend's `charge`; one the processor's pass made before 2026-10-19
	/// under a minted id is found in `topupDays`. An invoice an attempt of an
	/// earlier month left open counts in the month it paid.
	func spentThisMonth(engineId : Types.EngineId) : Nat {
		let at = Time.now();
		let counted = Map.empty<Types.OrderId, ()>();
		var spent = 0;
		func count(id : Types.OrderId) {
			if (Map.containsKey(counted, Text.compare, id)) return;
			Map.add(counted, Text.compare, id, ());
			switch (orderService.get(id)) {
				case (?order) if (Api.tookMoney(order.state)) {
					let refunded = Orders.refundedCents(order);
					if (order.total_cents > refunded) spent += order.total_cents - refunded;
				};
				case null {};
			};
		};
		for (day in Topups.daysOfMonthSoFar(at).vals()) {
			let reference = Topups.reference(engineId, day);
			count(reference);
			switch (orderService.topupOn(engineId, day)) {
				case (?id) count(id);
				case null {};
			};
		};
		switch (Map.get(topups, Text.compare, engineId)) {
			case (?r) for (id in [r.last_order, r.last_funded].vals()) {
				switch (id) {
					case (?i) switch (orderService.get(i)) {
						case (?order) if (Topups.paidInMonthOf(order, at)) count(i);
						case null {};
					};
					case null {};
				};
			};
			case null {};
		};
		spent;
	};

	func topupView(r : Topups.Record) : Api.Topup {
		let fromOrder = switch (r.last_order) {
			case (?id) switch (orderService.get(id)) {
				case (?order) Api.problemOfTopup(order);
				case null null;
			};
			case null null;
		};
		let blocked = switch (r.blocked) { case (?b) ?Topups.blockedProblem(b); case null null };
		{
			settings = Topups.settingsOf(r);
			owner = r.owner;
			method = methodLabelFor(r.owner);
			spent_this_month = Api.usd(spentThisMonth(r.engine_id));
			last = switch (r.last_funded) {
				case (?id) switch (orderService.get(id)) {
					case (?order) switch (order.funded_block, order.funded_at) {
						case (?block, ?at) ?{
							at;
							charge = Api.chargeOfOrder(order, settings.fee_bps, settings.fee_fixed_cents);
							block;
						};
						case _ null;
					};
					case null null;
				};
				case null null;
			};
			problem = Topups.newer(fromOrder, blocked);
			updated_at = r.updated_at;
			failed_days = r.failed_days;
			last_attempt_at = r.last_attempt_at;
			next_attempt_at = r.next_attempt_at;
		};
	};

	public shared ({ caller }) func setTopup(args : Api.SetTopupArgs) : async Api.Result<Api.Topup> {
		if (Principal.isAnonymous(caller)) return #err(#not_owner);
		switch (engineIdProblem(args.engine_id)) { case (?r) return #err(#invalid(r)); case null {} };
		switch (Topups.settingsProblem(args.settings)) {
			case (?r) return #err(#invalid(r));
			case null {};
		};
		let f = switch (await* managedEngine(args.engine_id, caller, false)) {
			case (#ok f) f;
			case (#err e) return #err(e);
		};
		if (args.settings.enabled) {
			if (not EngineCanister.reserved(f.state) and f.position == null) return #err(#invalid("the engine canister does not bill this engine"));
			// Something to charge (§4): the caller's default method, read now.
			switch (await* readSavedMethod(caller)) {
				case (#ok(?_)) {};
				case (#ok null) return #err(#invalid("no_payment_method"));
				case (#err e) return #err(Api.refusalOf(e));
			};
		};
		let previous = Map.get(topups, Text.compare, args.engine_id);
		let record = Topups.record(args.engine_id, caller, args.settings, previous, now());
		Map.add(topups, Text.compare, args.engine_id, record);
		closeUnwanted(previous, record);
		log(#topup, "top-up of " # args.engine_id # " set by " # Principal.toText(caller) # (if (record.enabled) ": on" else ": off"));
		#ok(topupView(switch (Map.get(topups, Text.compare, args.engine_id)) { case (?stored) stored; case null record }));
	};

	/// Settings replaced (`setTopup`, `importTopups`): an invoice the old ones
	/// left open is voided when the new ones are off, or another owner's.
	func closeUnwanted(previous : ?Topups.Record, record : Topups.Record) {
		let ?p = previous else return;
		if (not record.enabled) closeOpenTopup(p, "the top-up is turned off") else if (p.owner != record.owner) closeOpenTopup(p, "another owner holds the settings");
	};

	public shared query ({ caller }) func getTopup(engineId : Types.EngineId) : async ?Api.Topup {
		let ?r = Map.get(topups, Text.compare, engineId) else return null;
		if (r.owner != caller and not isBackend(caller)) return null;
		?topupView(r);
	};

	// --- the top-up pass ----------------------------------------------------------------

	/// The skip each engine was last recorded with, so a reason the pass
	/// meets again every five minutes is recorded once. Transient: an upgrade
	/// records each reason once more.
	transient let lastSkip = Map.empty<Types.EngineId, Text>();
	/// The UTC day shadow mode last recorded each engine's charge.
	transient let shadowCharged = Map.empty<Types.EngineId, Types.Day>();
	transient var topupRunning = false;

	/// The funding positions the last pass read, by engine, and when: what
	/// `forecast`, a query, reads. Transient: the next pass reads them again.
	transient var positionsRead = Map.empty<Types.EngineId, EngineCanister.FundingPosition>();
	transient var positionsReadAt : ?Types.Timestamp = null;

	func recordDecision(r : Topups.Record, subscriptionId : Types.SubscriptionId, runway : ?Nat, dailyCost : Nat, mode : Types.TopupMode, action : Topups.Action) {
		switch (action) {
			case (#skip reason) {
				if (Map.get(lastSkip, Text.compare, r.engine_id) == ?reason) return;
				Map.add(lastSkip, Text.compare, r.engine_id, reason);
			};
			case (#charge _) Map.remove(lastSkip, Text.compare, r.engine_id);
		};
		topupDecisionCounts.add(switch (action) { case (#charge _) "charge"; case (#skip _) "skip" }, 1);
		let id = apiCounters.decision;
		apiCounters.decision += 1;
		Topups.remember(
			topupDecisions,
			{
				id;
				at = now();
				engine_id = r.engine_id;
				subscription_id = subscriptionId;
				mode;
				owner = r.owner;
				runway_days = runway;
				daily_cost = dailyCost;
				action;
			}
		);
	};

	/// The settings an engine can no longer use (§3.6): gone, being deleted,
	/// or its owner no longer manages it. Dropped, and nothing is charged; an
	/// invoice left open for them is voided.
	func dropTopup(r : Topups.Record, subscriptionId : Types.SubscriptionId, mode : Types.TopupMode, reason : Text) {
		closeOpenTopup(r, "the settings are dropped: " # reason);
		Map.remove(topups, Text.compare, r.engine_id);
		Map.remove(lastSkip, Text.compare, r.engine_id);
		recordDecision(r, subscriptionId, null, 0, mode, #skip("settings dropped: " # reason));
		log(#topup, "top-up of " # r.engine_id # " dropped: " # reason);
	};

	/// A top-up whose attempt failed and whose invoice is open on its owner
	/// (`awaitOwner`).
	func awaitsOwner(order : Types.OrderRecord) : Bool = order.state == #requiresAction and invoiceOpen(order);

	/// The engine's top-up invoice open on its owner: its last attempt's, or
	/// one its latest funding left so before invoices stayed open. While there
	/// is one, nothing new is invoiced: the day's attempt pays it again.
	func openTopupOf(r : Topups.Record) : ?Types.OrderRecord {
		for (id in [r.last_order, Map.get(fundings, Text.compare, r.engine_id)].vals()) {
			switch (id) {
				case (?i) switch (orderService.get(i)) {
					case (?order) if (awaitsOwner(order) and order.target.engine_id == r.engine_id) return ?order;
					case null {};
				};
				case null {};
			};
		};
		null;
	};

	/// The cycles fundings of the engine hold now, as `committed` counts them:
	/// its last top-up's (an invoice waiting on its owner, say) and its latest
	/// funding's (funds added on the saved card, or paid on a page), until
	/// they are delivered. An unpaid page holds none: it only authorizes its
	/// card.
	func heldCycles(r : Topups.Record) : Nat {
		let latest = Map.get(fundings, Text.compare, r.engine_id);
		var held = 0;
		for (id in [r.last_order, if (latest == r.last_order) null else latest].vals()) {
			switch (id) {
				case (?i) switch (orderService.get(i)) {
					case (?order) if (Orders.holdsCycles(order)) held += order.cycles;
					case null {};
				};
				case null {};
			};
		};
		held;
	};

	/// Void the engine's open top-up invoice, which nothing wants any more:
	/// the engine is no longer due, gone or being deleted, its settings are
	/// off or dropped, or another owner holds them. The order ends here at
	/// once, so no read or attempt acts on it again, and a job voids the
	/// invoice on Stripe. One paid on its page meanwhile is refused the void,
	/// read, and funded, late. Nothing is failing after it.
	func closeOpenTopup(r : Topups.Record, reason : Text) {
		let ?order = openTopupOf(r) else return;
		switch (transition(order, #cancelled)) {
			case (?_) ignore jobQueue.add(#voidInvoice({ order_id = order.id }), now(), 0);
			case null {};
		};
		switch (Map.get(topups, Text.compare, r.engine_id)) {
			case (?current) Map.add(topups, Text.compare, r.engine_id, Topups.closed(current));
			case null {};
		};
		log(#topup, order.id # ": its open invoice is voided: " # reason);
	};

	/// What stopped a due engine's top-up before any charge, for its owner to
	/// see: kept until the engine is no longer due or an attempt is made.
	func blockTopup(r : Topups.Record, code : { #cap_reached; #no_payment_method; #other }, message : Text) {
		let ?current = Map.get(topups, Text.compare, r.engine_id) else return;
		switch (current.blocked) {
			case (?b) if (b.code == code and b.message == message) return;
			case null {};
		};
		Map.add(topups, Text.compare, r.engine_id, { current with blocked = ?{ code; message; since = now() } });
	};

	/// What a top-up of the engine buys at the rate: `amount_days` of its
	/// daily cost. Stripe charges nothing below its minimum, so a top-up
	/// worth less buys the least it takes.
	func topupMoney(r : Topups.Record, dailyCost : Nat, rate : Rate.Reading) : Types.Money {
		let money = moneyAt(Topups.cyclesFor(r, dailyCost), rate);
		if (money.price_cents >= Pricing.MIN_CHARGEABLE_CENTS) return money;
		moneyAt(Pricing.cyclesForCents(Pricing.MIN_CHARGEABLE_CENTS, rate.cycles_per_usd), rate);
	};

	func reasonOf(e : Types.Error) : Text = switch (e) {
		case (#BadRequest reason) reason;
		case other debug_show (other);
	};

	/// One pass over every engine whose top-up is on, off one read of the
	/// engine canister's funding positions. Off, it does nothing at all.
	/// Every pass that ends, with nothing to do or not, stamps
	/// `topupPassCompleted`; one whose read of the positions fails does not.
	func topupPass() : async* () {
		if (topupRunning) return;
		if (topupMode == #off or Map.size(topups) == 0) return passCompleted();
		let #ok engine = engineCanisterId() else return passCompleted();
		topupRunning := true;
		try {
			let positions = try {
				await EngineCanister.at(engine).listFundingPositions();
			} catch (e) {
				log(#engine_canister_failed, "top-ups: the funding positions could not be read: " # Error.message(e));
				return;
			};
			let byEngine = Map.empty<Types.EngineId, EngineCanister.FundingPosition>();
			for (p in positions.vals()) {
				switch (p.engine_id) {
					case (?id) Map.add(byEngine, Text.compare, id, p);
					case null {};
				};
			};
			positionsRead := byEngine;
			positionsReadAt := ?now();
			// The ids first: the pass awaits, and the store is not walked
			// across an await.
			let enabled = List.empty<Types.EngineId>();
			for (r in Map.values(topups)) if (r.enabled) List.add(enabled, r.engine_id);
			for (id in List.values(enabled)) {
				// Read again for every engine: switched off mid-pass (the
				// rollback), the pass charges no one after.
				if (topupMode == #off) return passCompleted();
				switch (Map.get(topups, Text.compare, id)) {
					case (?r) await* topupOne(r, Map.get(byEngine, Text.compare, id), topupMode);
					case null {};
				};
			};
			passCompleted();
		} finally topupRunning := false;
	};

	func passCompleted() = topupPassCompleted := Time.now();

	/// One engine's top-up, off its funding position: dropped when the engine
	/// is gone, skipped with the reason when it is due and something stands in
	/// the way, else charged (`live`) or recorded as it would be (`shadow`).
	/// The charge is `fundFor`'s, the one add funds on the saved card makes,
	/// under the day's reference: the payer's card read fresh, the invoice
	/// with their coupon, $0 settled by finalizing, and no card for more than
	/// $0 a decline. An invoice an earlier attempt left open is paid again
	/// instead (`retryTopup`), and voided once the engine is no longer due.
	func topupOne(r : Topups.Record, position : ?EngineCanister.FundingPosition, mode : Types.TopupMode) : async* () {
		if (not r.enabled) return;
		let ?pos = position else {
			// Not billed yet, or gone: only gone drops the settings.
			switch (await* engineFunding(r.engine_id, null)) {
				case (#gone) dropTopup(r, 0, mode, "the engine is gone");
				case (#ok f) if (EngineCanister.ending(f.state)) dropTopup(r, f.subscription_id, mode, "the engine is being deleted");
				case (#unavailable _) {};
			};
			return;
		};
		if (EngineCanister.ending(pos.state)) return dropTopup(r, pos.subscription_id, mode, "the engine is being deleted");
		let at = Time.now();
		if (not EngineCanister.toppedUp(pos.state) or pos.daily_cost == 0 or not Topups.isDue(r, at, pos.drains_at)) {
			// Not due: what blocked the last due pass is not a problem now, and
			// nothing is to be tried next. An invoice left open is not wanted
			// either: another funding lifted the engine past its trigger.
			if (openTopupOf(r) != null) return closeOpenTopup(r, "the engine is no longer due");
			if (r.blocked != null or r.next_attempt_at != null) Map.add(topups, Text.compare, r.engine_id, { r with blocked = null; next_attempt_at = null });
			return;
		};
		let runway = Topups.runwayDays(at, pos.drains_at);
		func skip(reason : Text) = recordDecision(r, pos.subscription_id, runway, pos.daily_cost, mode, #skip(reason));
		let day = Dates.utcDay(at);
		switch (openTopupOf(r)) {
			case (?open) return await* retryTopup(r, open, pos, mode, day, runway);
			case null {};
		};
		switch (gateOf(r, pos, day, null)) {
			case (?reason) return skip(reason);
			case null {};
		};
		// A payer with no customer here has nothing to invoice, and nothing is
		// asked of Stripe to find that out.
		if (Map.get(payers, Principal.compare, r.owner) == null) return skip("no customer");
		let ?rate = await* currentRate() else return skip("no exchange rate");
		let money = topupMoney(r, pos.daily_cost, rate);
		let q = switch (quoteOf(money, null, false)) {
			case (#ok q) q;
			case (#err e) {
				blockTopup(r, #other, reasonOf(e));
				return skip(reasonOf(e));
			};
		};
		if (not Topups.capAllows(r.cap_cents, spentThisMonth(r.engine_id), q.total_cents)) {
			blockTopup(r, #cap_reached, "the monthly cap leaves no room for the next top-up");
			return skip("the monthly cap is reached");
		};
		// The processor charges no one for cycles it cannot deliver. Its
		// operator refills the float: nothing for the owner to fix.
		if (not Status.canCover(statusFigures(), money.cycles)) return skip("float short");
		let charge = #charge({
			cycles = money.cycles;
			price_cents = q.price_cents;
			fee_cents = q.fee_cents;
			total_cents = q.total_cents;
			reference = null : ?Text;
		});
		switch (mode) {
			case (#off) return;
			case (#shadow) {
				// What live would charge, once a day as live would: nothing it
				// charges stops the next pass in shadow, so the day does.
				if (Map.get(shadowCharged, Text.compare, r.engine_id) == ?day) return;
				Map.add(shadowCharged, Text.compare, r.engine_id, day);
				return recordDecision(r, pos.subscription_id, runway, pos.daily_cost, mode, charge);
			};
			case (#live) {};
		};
		let ?current = Map.get(topups, Text.compare, r.engine_id) else return;
		if (not current.enabled or current.owner != r.owner) return skip("the settings changed during the pass");
		let reference = Topups.reference(r.engine_id, day);
		// The engine and the owner are checked again by the charge itself, on
		// the engine canister, as is the cover against a balance read then.
		let answer = await* fundFor(
			r.owner,
			{
				engine_id = r.engine_id;
				cycles = money.cycles;
				code = null;
				save_method = false;
				return_url = "";
				topup = null;
				use_saved_method = ?true;
			},
			#topup(reference)
		);
		switch (answer) {
			case (#ok funding) {
				recordDecision(r, pos.subscription_id, runway, pos.daily_cost, mode, #charge({ cycles = money.cycles; price_cents = q.price_cents; fee_cents = q.fee_cents; total_cents = q.total_cents; reference = ?reference }));
				log(#topup, reference # ": automatic top-up of " # r.engine_id # ", " # Nat.toText(q.total_cents) # " cents, " # Nat.toText(money.cycles) # " cycles: " # debug_show (funding.state));
			};
			case (#err(#not_owner)) dropTopup(r, pos.subscription_id, mode, "its owner no longer manages the engine");
			case (#err(#not_found)) dropTopup(r, pos.subscription_id, mode, "the engine is gone or being deleted");
			case (#err(#invalid reason)) {
				blockTopup(r, if (reason == "no_payment_method") #no_payment_method else #other, reason);
				skip(reason);
			};
			case (#err(#not_accepting)) skip(if (acceptingPayments()) "float short" else "not accepting payments");
			case (#err(#unavailable reason or #unsupported reason)) skip(reason);
		};
	};

	/// Why a due engine is not charged now (`Topups.gate`), off what the
	/// processor holds and the position's reading. A day is tried once,
	/// whoever decided it: its reference names one funding, and the record
	/// the day an open invoice was paid again. The engine's open invoice
	/// (`open`) is the attempt about to be made, not a funding in its way.
	func gateOf(r : Topups.Record, pos : EngineCanister.FundingPosition, day : Types.Day, open : ?Types.OrderId) : ?Text {
		Topups.gate({
			in_progress = switch (latestFunding(r.engine_id)) {
				case (?order) progressOf(order) != #none and ?order.id != open;
				case null false;
			};
			tried_today = orderService.get(Topups.reference(r.engine_id, day)) != null or orderService.topupOn(r.engine_id, day) != null or Topups.attemptedOn(r, day);
			reading_shows_delivery = not orderService.deliveryInFlight(pos.subscription_id) and EngineCanister.readingShows(pos.snapshot_at, Map.get(deliveries, Nat.compare, pos.subscription_id));
		});
	};

	/// A due engine whose last attempt left its invoice open (§3, step 5).
	/// When the gate would let it be paid again, the invoice is read first:
	/// paid, it funds as any paid top-up; voided on Stripe, it ends, and the
	/// next pass invoices anew. Between those reads a payment on its page is
	/// learnt from Stripe's event, or from the confirmation pass where events
	/// cannot reach the processor (a local stack whose clock runs ahead).
	/// Still open, it is paid again once a UTC day, under the same rules
	/// as a new top-up — the engine and the owner checked on the engine
	/// canister, the engine's claim held — on the owner's default method read
	/// now: no new invoice while one is open, so it keeps the cycles and the
	/// price of its first attempt, and the month's cap counts it once, when it
	/// pays. Its cycles were promised when it opened (`committedCycles`), so
	/// the float is not asked again.
	func retryTopup(r : Topups.Record, order : Types.OrderRecord, pos : EngineCanister.FundingPosition, mode : Types.TopupMode, day : Types.Day, runway : ?Nat) : async* () {
		func skip(reason : Text) = recordDecision(r, pos.subscription_id, runway, pos.daily_cost, mode, #skip(reason));
		// Made for another owner, whose customer it bills.
		if (order.payer != r.owner) return closeOpenTopup(r, "another owner holds the settings");
		let #ok config = stripeConfig() else return skip("stripe api key not configured");
		let ?invoice = order.stripe.invoice else return;
		// Nothing would be paid again this pass (tried today, most often): the
		// invoice is not read for it. Stripe's `invoice.paid`, and the
		// confirmation pass's read of an order waiting on its payer, still
		// learn a payment made on its page. Reading it every pass cost about a
		// fifth of the processor's cycles while one invoice stayed declined.
		switch (gateOf(r, pos, day, ?order.id)) {
			case (?reason) return skip(reason);
			case null {};
		};
		if (not claim(order.id)) return skip("a funding of this engine is in progress");
		try {
			switch (await* Stripe.send(config, Stripe.retrieveInvoice(invoice))) {
				case (#ok json) await* applyInvoiceClaimed(order.id, json, false);
				// Not knowing whether it was paid, it is not paid again.
				case (#err f) return skip("the open invoice could not be read: " # Stripe.failureText(f));
			};
			let ?read = orderService.get(order.id) else return;
			if (read.state != #requiresAction) return;
			// One funding of the engine at a time, as `fundFor` makes them: no
			// funds are added while the day's attempt is decided and made.
			let engineKey = engineClaim(r.engine_id);
			if (not claim(engineKey)) return skip("another funding of this engine is being made");
			try {
				// The settings as they are after the read: another attempt may
				// have been made meanwhile.
				let ?fresh = Map.get(topups, Text.compare, r.engine_id) else return;
				if (not fresh.enabled or fresh.owner != r.owner) return skip("the settings changed during the pass");
				switch (gateOf(fresh, pos, day, ?read.id)) {
					case (?reason) return skip(reason);
					case null {};
				};
				if (not acceptingPayments()) return skip("not accepting payments");
				if (not Topups.capAllows(fresh.cap_cents, spentThisMonth(r.engine_id), read.total_cents)) {
					blockTopup(r, #cap_reached, "the monthly cap leaves no room for the next top-up");
					return skip("the monthly cap is reached");
				};
				func charge(reference : ?Text) : Topups.Action = #charge({
					cycles = read.cycles;
					price_cents = read.price_cents;
					fee_cents = read.fee_cents;
					total_cents = read.total_cents;
					reference;
				});
				switch (mode) {
					case (#off) return;
					case (#shadow) {
						if (Map.get(shadowCharged, Text.compare, r.engine_id) == ?day) return;
						Map.add(shadowCharged, Text.compare, r.engine_id, day);
						return recordDecision(r, pos.subscription_id, runway, pos.daily_cost, mode, charge(null));
					};
					case (#live) {};
				};
				switch (await* managedEngine(r.engine_id, r.owner, false)) {
					case (#ok _) {};
					case (#err(#not_owner)) return dropTopup(r, pos.subscription_id, mode, "its owner no longer manages the engine");
					case (#err(#not_found)) return dropTopup(r, pos.subscription_id, mode, "the engine is gone or being deleted");
					case (#err(#unavailable reason)) return skip(reason);
					case (#err _) return skip("the engine canister refused to answer");
				};
				// The card the day's attempt goes on, read now: the owner may have
				// changed it since the invoice failed.
				let saved = switch (await* readSavedMethod(read.payer)) {
					case (#ok s) s;
					case (#err e) return skip("the saved method could not be read: " # reasonOf(e));
				};
				// The reads awaited: the settings and the order are taken as they
				// are now, and the attempt is made in this same message.
				let ?settingsNow = Map.get(topups, Text.compare, r.engine_id) else return;
				if (not settingsNow.enabled or settingsNow.owner != r.owner) return skip("the settings changed during the pass");
				let ?latest = orderService.get(read.id) else return;
				if (latest.state != #requiresAction) return;
				let method : ?(Text, Types.CardHandle) = switch (saved) {
					case (?s) switch (s.payment_method) {
						// Only a card on the customer the invoice bills can pay it.
						case (?pm) if (?s.customer == latest.stripe.customer) ?(pm, cardService.handleFor(latest.payer, s.customer, pm, now())) else {
							return closeOpenTopup(settingsNow, "the owner's customer is not the invoice's");
						};
						case null null;
					};
					case null null;
				};
				Map.add(topups, Text.compare, r.engine_id, Topups.retried(settingsNow, latest.id, now()));
				recordDecision(r, pos.subscription_id, runway, pos.daily_cost, mode, charge(?latest.id));
				let ?(pm, handle) = method else {
					log(#topup, latest.id # ": tried again with no card to charge; its invoice stays open");
					return recordDecline(latest, "no_payment_method", null);
				};
				let tried = {
					latest with card = ?handle;
					request = switch (latest.request) {
						case (#charge args) #charge({ args with card = handle });
						case other other;
					};
					stripe = { latest.stripe with payment_method = ?pm };
					updated_at = now();
				};
				put(tried);
				switch (await* sendRounds(config, Stripe.payInvoiceAgain(tried, invoice, pm, day))) {
					// One node's word, as a first attempt's is: Stripe's signed
					// `invoice.paid`, or a read, funds it.
					case (#ok json) log(#topup, tried.id # ": paid again, " # (switch (Json.text(json, ["status"])) { case (?s) s; case null "?" }) # "; waiting for Stripe's invoice.paid");
					case (#err f) {
						// Not answered: the next read decides.
						if (Stripe.isTransient(f)) return log(#stripe_failed, tried.id # ": paying again not answered: " # Stripe.failureText(f));
						let ?answered = orderService.get(tried.id) else return;
						let (code, advice) = switch (f) {
							case (#api e) Stripe.declineOfError(e);
							case _ ("payment_failed", null);
						};
						recordDecline(answered, code, advice);
					};
				};
			} finally release(engineKey);
		} finally release(order.id);
	};

	func runTopupTimer() : async () {
		await* topupPass();
	};

	/// The rate and the codes `quote` answers from, read again: only while
	/// the processor prices at all, with an engine canister named.
	func refreshApiCaches() : async* () {
		if (settings.engine_canister == null) return;
		ignore await* refreshRate({ alongside = false });
		await* refreshCatalogue();
	};

	func runApiTimer() : async () {
		await* refreshApiCaches();
	};

	func runCatalogueTimer() : async () {
		if (settings.engine_canister == null) return;
		await* refreshCatalogue();
	};

	func runRateTimer() : async () {
		if (settings.engine_canister == null) return;
		ignore await* refreshRate({ alongside = false });
	};

	// --- admins -----------------------------------------------------------------------

	transient let MAX_IMPORT : Nat = 500;
	transient let MAX_IMPORTED_METHODS : Nat = 50;

	func isCustomerId(id : Text) : Bool {
		if (not Text.startsWith(id, #text "cus_") or id.size() > 255) return false;
		for (c in id.chars()) {
			if (not ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_')) return false;
		};
		true;
	};

	/// The backend's customers and cards, when this processor's Stripe account
	/// is the one the backend used: each payer's customer becomes theirs here
	/// (the last record of a payer wins), and each method gets its handle.
	public shared ({ caller }) func importPayers(imported : [Types.ImportedPayer]) : async Types.Result<[Types.ImportedCard]> {
		switch (requireAdmin(caller)) { case (#err e) return #err(e); case (#ok) {} };
		if (imported.size() > MAX_IMPORT) return #err(#BadRequest("at most " # Nat.toText(MAX_IMPORT) # " payers a call"));
		for (p in imported.vals()) {
			if (Principal.isAnonymous(p.payer)) return #err(#BadRequest("the anonymous principal pays for nothing"));
			if (not isCustomerId(p.customer)) return #err(#BadRequest("not a customer id: " # p.customer));
			if (p.payment_methods.size() > MAX_IMPORTED_METHODS) return #err(#BadRequest("at most " # Nat.toText(MAX_IMPORTED_METHODS) # " methods a payer"));
			for (pm in p.payment_methods.vals()) {
				if (not Cards.isPaymentMethodId(pm)) return #err(#BadRequest("not a payment method id: " # pm));
			};
		};
		let out = List.empty<Types.ImportedCard>();
		for (p in imported.vals()) {
			let email = switch (p.email) {
				case (?e) ?e;
				case null switch (Map.get(payers, Principal.compare, p.payer)) {
					case (?known) known.email;
					case null null;
				};
			};
			Map.add(payers, Principal.compare, p.payer, { customer = p.customer; email; updated_at = now() });
			for (pm in p.payment_methods.vals()) {
				List.add(out, { payer = p.payer; payment_method = pm; handle = cardService.handleFor(p.payer, p.customer, pm, now()) });
			};
		};
		log(#admin, "imported " # Nat.toText(imported.size()) # " payers by " # Principal.toText(caller));
		#ok(List.toArray(out));
	};

	public shared ({ caller }) func setTopupMode(mode : Types.TopupMode) : async Api.Result<()> {
		if (not admitted(caller, isAdmin)) return #err(#not_owner);
		topupMode := mode;
		log(#admin, "top-ups " # debug_show (mode) # ", by " # Principal.toText(caller));
		#ok(());
	};

	/// One engine's top-up decided now, as the pass decides it in `live`,
	/// whatever the mode: an operator trying one engine is their own
	/// decision. The same rules and the same reference, so the engine is
	/// still charged at most once a UTC day, whoever asks. Answers the
	/// funding of the day's attempt when there is one (a new invoice, or the
	/// open one paid again), `null` when nothing was due or something stood
	/// in the way (`listTopupDecisions` says what).
	public shared ({ caller }) func runTopup(engineId : Types.EngineId) : async Api.Result<?Api.Funding> {
		if (not admitted(caller, isAdmin)) return #err(#not_owner);
		switch (engineIdProblem(engineId)) { case (?r) return #err(#invalid(r)); case null {} };
		let ?r = Map.get(topups, Text.compare, engineId) else return #err(#not_found);
		let position = switch (await* engineFunding(engineId, null)) {
			case (#ok f) f.position;
			case (#gone) null;
			case (#unavailable reason) return #err(#unavailable(reason));
		};
		switch (position) {
			case (?p) Map.add(positionsRead, Text.compare, engineId, p);
			case null {};
		};
		let day = Dates.utcDay(Time.now());
		await* topupOne(r, position, #live);
		let attempt = switch (orderService.get(Topups.reference(engineId, day))) {
			case (?order) ?order;
			case null switch (Map.get(topups, Text.compare, engineId)) {
				case (?stored) if (Topups.attemptedOn(stored, day)) switch (stored.last_order) {
					case (?id) orderService.get(id);
					case null null;
				} else null;
				case null null;
			};
		};
		#ok(switch (attempt) { case (?order) ?fundingView(order); case null null });
	};

	/// The backend's top-up settings, for the migration: each engine's set as
	/// given, owned by the payer whose card the backend charged, and that
	/// payer's customer — on the Stripe account the backend shares with this
	/// processor — made theirs here, as `importPayers` makes it. Nothing is
	/// checked with the engine canister now: every charge checks the engine
	/// and the owner first, and drops what fails (§3.6).
	public shared ({ caller }) func importTopups(imported : [Topups.Imported]) : async Api.Result<Nat> {
		if (not admitted(caller, isAdmin)) return #err(#not_owner);
		if (imported.size() > Topups.MAX_IMPORT) return #err(#invalid("at most " # Nat.toText(Topups.MAX_IMPORT) # " settings a call"));
		for (t in imported.vals()) {
			if (Principal.isAnonymous(t.owner)) return #err(#invalid("the anonymous principal owns nothing"));
			switch (engineIdProblem(t.engine_id)) { case (?r) return #err(#invalid(r)); case null {} };
			switch (Topups.settingsProblem(t.settings)) {
				case (?r) return #err(#invalid(t.engine_id # ": " # r));
				case null {};
			};
			if (not isCustomerId(t.customer)) return #err(#invalid("not a customer id: " # t.customer));
		};
		for (t in imported.vals()) {
			let email = switch (Map.get(payers, Principal.compare, t.owner)) {
				case (?known) known.email;
				case null null;
			};
			Map.add(payers, Principal.compare, t.owner, { customer = t.customer; email; updated_at = now() });
			let previous = Map.get(topups, Text.compare, t.engine_id);
			let record = Topups.record(t.engine_id, t.owner, t.settings, previous, now());
			Map.add(topups, Text.compare, t.engine_id, record);
			closeUnwanted(previous, record);
		};
		log(#admin, "imported " # Nat.toText(imported.size()) # " top-up settings by " # Principal.toText(caller));
		#ok(imported.size());
	};

	/// Payments imported a call at most: well under a message's 2 MiB.
	transient let MAX_IMPORTED_PAYMENTS : Nat = 2_000;

	/// Import the payments the backend's own Stripe path took before the
	/// processor (slim payments §9), so `payments` answers an account's whole
	/// history and the backend's can go. Admins. Read-only history: no Stripe
	/// call and no transfer is made for one. Kept by `source_id`, so a run
	/// again replaces what it imported. Answers how many are held in all.
	public shared ({ caller }) func importPayments(imported : [Api.ImportedPayment]) : async Api.Result<Nat> {
		if (not admitted(caller, isAdmin)) return #err(#not_owner);
		if (imported.size() > MAX_IMPORTED_PAYMENTS) return #err(#invalid("at most " # Nat.toText(MAX_IMPORTED_PAYMENTS) # " payments a call"));
		for (p in imported.vals()) {
			switch (Api.importedPaymentProblem(p)) { case (?r) return #err(#invalid(r)); case null {} };
		};
		for (p in imported.vals()) Map.add(importedPayments, Text.compare, p.source_id, p);
		log(#admin, "imported " # Nat.toText(imported.size()) # " payments by " # Principal.toText(caller));
		#ok(Map.size(importedPayments));
	};

	/// Forget what the processor knows of a payer's email: theirs, and the
	/// `payer_email` of every order of theirs. The erasure path. It clears
	/// the live state only — the records are replicated across the subnet's
	/// nodes and kept in snapshots taken before this call.
	public shared ({ caller }) func forgetPayerEmail(payer : Principal) : async Types.Result<()> {
		switch (requireAdmin(caller)) { case (#err e) return #err(e); case (#ok) {} };
		let ?known = Map.get(payers, Principal.compare, payer) else return #err(#NotFound("no payer " # Principal.toText(payer)));
		Map.add(payers, Principal.compare, payer, { known with email = null; updated_at = now() });
		// The ids first, then the writes: the store is not written while it is
		// walked, and only the ids are held, not every record.
		let theirs = List.empty<Types.OrderId>();
		for (order in orderService.all()) {
			if (order.payer == payer and order.payer_email != null) List.add(theirs, order.id);
		};
		for (id in List.values(theirs)) {
			switch (orderService.get(id)) {
				case (?order) put({ order with payer_email = null; updated_at = now() });
				case null {};
			};
		};
		log(#admin, "forgot the email of " # Principal.toText(payer) # " on " # Nat.toText(List.size(theirs)) # " orders, by " # Principal.toText(caller));
		#ok(());
	};

	/// An admin's decision on an order in review.
	public shared ({ caller }) func reviewOrder(orderId : Types.OrderId, decision : Types.ReviewDecision) : async Types.Result<Types.Order> {
		switch (requireAdmin(caller)) { case (#err e) return #err(e); case (#ok) {} };
		let ?order = orderService.get(orderId) else return #err(#NotFound(orderId));
		// An authorized purchase whose engine was bought and whose payment was
		// not taken stays authorized (an authorization is not a payment), left
		// for a person by its reason ([refuseOrReview]).
		let boughtUncharged = order.state == #authorized and order.review_reason != null and (boughtBlock(orderId) != null or Map.containsKey(buysInDoubt, Text.compare, orderId));
		if (order.state != #needsReview and not boughtUncharged) return #err(#BadRequest("the order is not in review"));
		if (not claim(orderId)) return #err(#Busy);
		if (boughtUncharged) {
			try { return await* reviewBought(order, decision) } finally release(orderId);
		};
		try {
			switch (decision) {
				case (#cancel) {
					let ?moved = transition({ order with review_reason = null }, #cancelled) else return #err(#BadRequest("cannot cancel"));
					#ok(Orders.view(moved));
				};
				case (#fund) {
					let ?paid = transition({ order with review_reason = null }, #paid) else return #err(#BadRequest("cannot fund"));
					await* fundOrDefer(paid);
					switch (orderService.get(orderId)) {
						case (?o) #ok(Orders.view(o));
						case null #err(#NotFound(orderId));
					};
				};
			};
		} finally release(orderId);
	};

	/// A person's decision on a purchase bought and not charged: `fund`, the
	/// payment taken another way (Stripe's dashboard, say), records it paid,
	/// and its funding is the purchase's journaled transfer, sent nothing
	/// again; `cancel` writes it off, the engine kept on the processor's
	/// cycles, and releases a card still authorized. One whose purchase is
	/// in doubt is asked again first for `fund`, which goes on only once it
	/// reads bought. The caller holds the order's claim.
	func reviewBought(order : Types.OrderRecord, decision : Types.ReviewDecision) : async* Types.Result<Types.Order> {
		switch (decision) {
			case (#cancel) {
				let ?moved = transition({ order with review_reason = null }, #cancelled) else return #err(#BadRequest("cannot cancel"));
				releaseAuthorization(moved, null);
				log(#order, order.id # ": bought and not charged; written off by a person");
				#ok(Orders.view(moved));
			};
			case (#fund) {
				if (boughtBlock(order.id) == null) {
					let read = await* readEngineFunding(order.target.engine_id, null, ?EngineCanister.TICK_TIMEOUT_SECONDS);
					// Asked again only as [askAgain] allows: an engine reserved
					// again since would be bought anew by a first request that
					// never ran.
					switch (askAgain(order, read)) {
						case (#ask) {};
						case (#wait reason) return #err(#BadRequest(reason # "; ask again"));
						case (#review reason) return #err(#BadRequest(reason # "; settle it another way, or cancel it"));
					};
					let to = switch (read) {
						case (#ok f) ?EngineCanister.ledgerAccount(f.billing_account);
						// Bought before it went, its purchase still answers so.
						case _ null;
					};
					switch (await* buyFor(order, to)) {
						case (#bought _) {};
						case (#unavailable reason) return #err(#BadRequest("the purchase is still in doubt (" # reason # "); ask again"));
						// Decided with nothing bought, so no longer in doubt:
						// left as it was, it would be neither in review nor
						// captured, its card held. Refused as any purchase that
						// bought nothing, its card released.
						case other {
							let reason = "its purchase reads nothing bought: " # debug_show (other);
							let ?current = orderService.get(order.id) else return #err(#NotFound(order.id));
							if (current.state == #authorized) ignore refuseAuthorized({ current with review_reason = null }, null, reason);
							return #err(#BadRequest(reason # "; its card is released"));
						};
					};
				};
				let ?current = orderService.get(order.id) else return #err(#NotFound(order.id));
				let ?paid = transition({ current with review_reason = null }, #paid) else return #err(#BadRequest("cannot fund"));
				log(#order, order.id # ": bought and not charged; recorded paid by a person");
				await* fundOrDefer(paid);
				switch (orderService.get(order.id)) {
					case (?o) #ok(Orders.view(o));
					case null #err(#NotFound(order.id));
				};
			};
		};
	};

	public shared ({ caller }) func runWorker() : async Types.Result<Nat> {
		switch (requireAdmin(caller)) { case (#err e) return #err(e); case (#ok) {} };
		// The rate and the codes too: an operator who just minted codes need
		// not wait out the timer for `quote` to know them.
		await* refreshApiCaches();
		let confirmed = await* confirmPass();
		let ran = await* runJobs();
		await* recordsPass();
		await* replacementsPass();
		#ok(confirmed + ran);
	};

	/// Send cycles back to the account a controller nominated, so funding this
	/// canister is not a one-way door; `null` sends everything it may. That
	/// account is the only destination — a stolen admin key cannot name
	/// another — and the amount is bounded by `Status.withdrawable`: the
	/// balance less the journaled transfers, the orders promised and the
	/// pages still open, less the ledger fee each of those still owes and the
	/// one this transfer owes.
	/// So **cycles promised to an order can never be withdrawn**: an order
	/// admitted is still delivered afterwards. Pausing does not stop a
	/// withdrawal — a processor being wound down is paused first.
	///
	/// The transfer goes through the journal like a funding: written before it
	/// is sent, replayed as written, and counted as pending while it is in
	/// flight. An answer of `Ledger` means it is journaled and the worker
	/// keeps sending it; its cycles stay reserved meanwhile, so asking again
	/// cannot send them twice.
	public shared ({ caller }) func withdraw(amount : ?Types.Cycles) : async Types.Result<Types.Cycles> {
		switch (requireAdmin(caller)) { case (#err e) return #err(e); case (#ok) {} };
		let ?to = settings.withdraw_account else return #err(#NotConfigured("withdraw_account"));
		switch (ledger()) { case (#err e) return #err(e); case (#ok _) {} };
		let key = "withdraw";
		if (not claim(key)) return #err(#Busy);
		try {
			switch (await* refreshBalanceReading()) {
				case null return #err(#Ledger("balance unavailable"));
				case (?_) {};
			};
			let cycles = switch (amount) {
				case (?asked) asked;
				case null Status.withdrawable(statusFigures());
			};
			if (cycles == 0) return #err(#BadRequest("nothing to withdraw"));
			switch (covers(Status.forWithdrawal(statusFigures()), cycles)) {
				case (#err e) return #err(e);
				case (#ok) {};
			};
			let intent = journal.createWithdrawal(to, cycles, now());
			log(#withdrawal, "withdrawing " # Nat.toText(cycles) # " cycles to " # Principal.toText(to.owner) # ", by " # Principal.toText(caller));
			switch (await* settle(intent)) {
				case (#settled _) #ok(cycles);
				case (#retryNow or #retryLater _) #err(#Ledger("the transfer is journaled; the worker sends it again"));
				case (#held reason) #err(#Ledger("the transfer is journaled and held: " # reason));
				case (#needsReview reason) #err(#Ledger("the transfer is journaled and needs a person: " # reason));
			};
		} finally release(key);
	};

	// --- auditors (reconciliation; records carry Stripe ids) ----------------------------

	public shared ({ caller }) func refreshBalance() : async Types.Result<Nat> {
		switch (requireAuditor(caller)) { case (#err e) return #err(e); case (#ok) {} };
		switch (await* refreshBalanceReading()) {
			case (?balance) #ok(balance);
			case null #err(#Ledger("balance unavailable"));
		};
	};

	public shared query ({ caller }) func getOrder(orderId : Types.OrderId) : async Types.Result<Types.Order> {
		switch (requireAuditor(caller)) { case (#err e) return #err(e); case (#ok) {} };
		switch (orderService.get(orderId)) {
			case (?o) #ok(Orders.view(o));
			case null #err(#NotFound(orderId));
		};
	};

	public shared query ({ caller }) func listOrders(args : Types.OrdersArgs) : async Types.Result<Types.OrdersPage> {
		switch (requireAuditor(caller)) { case (#err e) return #err(e); case (#ok) {} };
		#ok(orderService.page(args.start, args.limit, args.flagged_only));
	};

	public shared query ({ caller }) func processorStatus() : async Types.Result<Types.ProcessorStatus> {
		switch (requireAuditor(caller)) { case (#err e) return #err(e); case (#ok) {} };
		let figures = statusFigures();
		let rate = Rate.lastRate(rateReading);
		#ok({
			paused;
			account = selfAccount();
			balance = switch (balanceReading) { case (?r) ?r.balance; case null null };
			balance_read_at = switch (balanceReading) { case (?r) ?r.at; case null null };
			pending = figures.pending;
			committed = figures.committed;
			stripe_api_key_set = stripeApiKey != null;
			stripe_api_key_prefix = switch (stripeApiKey) {
				case (?key) ?Text.fromIter(Text.toArray(key).sliceToArray(0, 7).vals());
				case null null;
			};
			webhook_secrets = webhookSecrets.size();
			payers = Map.size(payers);
			imported_payments = Map.size(importedPayments);
			record_invoices_due = recordsDue();
			settings;
			topup_mode = topupMode;
			cycles_per_usd = rate.cycles_per_usd;
			rate_read_at = rate.rate_read_at;
		});
	};

	/// Whether `caller` holds the role `holds` names, never as the anonymous
	/// principal: the operator calls answer with the API's refusals.
	func admitted(caller : Principal, holds : Principal -> Bool) : Bool = not Principal.isAnonymous(caller) and holds(caller);

	public shared query ({ caller }) func listTopupDecisions(args : Topups.DecisionsArgs) : async Api.Result<Topups.DecisionsPage> {
		if (not admitted(caller, isAuditor)) return #err(#not_owner);
		let (decisions, next) = Topups.page(topupDecisions, args.after, args.limit);
		#ok({
			decisions = decisions.map<Topups.Decision, Topups.DecisionView>(func d = Topups.view(d, settings.fee_bps, settings.fee_fixed_cents));
			next;
		});
	};

	/// Every engine's top-up as its owner reads it, by engine id.
	public shared query ({ caller }) func listTopups(args : Topups.RowsArgs) : async Api.Result<Topups.RowsPage> {
		if (not admitted(caller, isAuditor)) return #err(#not_owner);
		let max = Topups.pageSize(args.limit, Topups.MAX_ROWS_PAGE);
		let rows = List.empty<Topups.Row>();
		var next : ?Types.EngineId = null;
		var last : ?Types.EngineId = null;
		let iter = switch (args.after) {
			case (?from) Map.entriesFrom(topups, Text.compare, from);
			case null Map.entries(topups);
		};
		label walk for ((id, r) in iter) {
			if (args.after == ?id) continue walk;
			if (List.size(rows) == max) {
				next := last;
				break walk;
			};
			List.add(rows, { engine_id = id; topup = topupView(r) });
			last := ?id;
		};
		#ok({ rows = List.toArray(rows); next });
	};

	/// Every payer kept here, by principal, with their stored email.
	public shared query ({ caller }) func listPayers(args : Types.PayersArgs) : async Api.Result<Types.PayersPage> {
		if (not admitted(caller, isAuditor)) return #err(#not_owner);
		let max = Topups.pageSize(args.limit, Topups.MAX_ROWS_PAGE);
		let rows = List.empty<Types.PayerRow>();
		var next : ?Principal = null;
		var last : ?Principal = null;
		let iter = switch (args.after) {
			case (?from) Map.entriesFrom(payers, Principal.compare, from);
			case null Map.entries(payers);
		};
		label walk for ((payer, p) in iter) {
			if (args.after == ?payer) continue walk;
			if (List.size(rows) == max) {
				next := last;
				break walk;
			};
			List.add(rows, { payer; email = p.email });
			last := ?payer;
		};
		#ok({ rows = List.toArray(rows); next });
	};

	/// The top-ups due within `Topups.FORECAST_DAYS`, off the settings and the
	/// funding positions the last pass read: each engine's next top-ups as its
	/// runway would run, each covered or not by the processor's free cycles
	/// after the ones before it, and when those stop covering the next.
	public shared query ({ caller }) func forecast() : async Api.Result<Topups.Forecast> {
		if (not admitted(caller, isAuditor)) return #err(#not_owner);
		#ok(forecastNow());
	};

	func forecastNow() : Topups.Forecast {
		let at = Time.now();
		let horizon = at + Topups.FORECAST_DAYS * Dates.NANOS_PER_DAY;
		let rate = usableRate();
		let figures = statusFigures();
		let items = List.empty<Topups.ForecastItem>();
		for (r in Map.values(topups)) {
			switch (Map.get(positionsRead, Text.compare, r.engine_id), r.enabled) {
				case (?pos, true) if (pos.daily_cost > 0 and EngineCanister.toppedUp(pos.state)) {
					switch (pos.drains_at) {
						case (?drains) forecastEngine(items, r, pos.daily_cost, Int64.toInt(drains), at, horizon, rate, figures);
						case null {};
					};
				};
				case _ {};
			};
		};
		let free = Status.available(figures);
		let (covered, short) = Topups.cover(List.toArray(items), free, ledgerFee);
		{
			horizon_days = Topups.FORECAST_DAYS;
			items = Topups.discounted(covered, ownerDiscount);
			runs_short_at = short;
			positions_read_at = positionsReadAt;
			free_cycles = free;
		};
	};

	/// One engine's top-ups within the horizon: each moves its drain by
	/// `amount_days`, and the month's spend carries from one to the next. A
	/// payer with no card is not counted out: a platform-paid customer's
	/// coupon pays their top-ups, and their cycles leave the float all the
	/// same.
	func forecastEngine(items : List.List<Topups.ForecastItem>, r : Topups.Record, dailyCost : Nat, drains : Int, at : Int, horizon : Int, rate : ?Rate.Reading, figures : Status.Figures) {
		let (cycles, quoted, unchargeable) : (Nat, ?Types.Quote, ?Text) = switch (rate) {
			case (?rt) {
				let money = topupMoney(r, dailyCost, rt);
				switch (quoteAgainst(money, null, false, figures)) {
					case (#ok q) (money.cycles, ?q, null);
					case (#err e) (money.cycles, null, ?reasonOf(e));
				};
			};
			case null (Topups.cyclesFor(r, dailyCost), null, null);
		};
		let total = switch (quoted) { case (?q) q.total_cents; case null 0 };
		let noCustomer = Map.get(payers, Principal.compare, r.owner) == null;
		var dueAt = drains - r.trigger_days * Dates.NANOS_PER_DAY;
		// Fundings of the engine in progress (its top-up's invoice waiting on
		// its owner, funds being added) hold their cycles in `committed`:
		// counted there, they move its drain here by the days they buy.
		if (dailyCost > 0) dueAt += heldCycles(r) * Dates.NANOS_PER_DAY / dailyCost;
		var spent = spentThisMonth(r.engine_id);
		var month = Dates.utcMonth(at);
		while (dueAt <= horizon) {
			let due = if (dueAt < at) at else dueAt;
			if (Dates.utcMonth(due) != month) {
				month := Dates.utcMonth(due);
				spent := 0;
			};
			let blocked : ?Text = if (noCustomer) ?"no customer" else if (unchargeable != null) unchargeable else if (not Topups.capAllows(r.cap_cents, spent, total)) ?"cap reached" else null;
			if (blocked == null) spent += total;
			List.add(
				items,
				{
					engine_id = r.engine_id;
					due_at = Int.toInt64(due);
					cycles;
					charge = switch (quoted) {
						case (?q) ?Api.chargeOfQuote(q, settings.fee_bps, settings.fee_fixed_cents);
						case null null;
					};
					covered = false;
					blocked;
					discount = null;
				}
			);
			dueAt := due + r.amount_days * Dates.NANOS_PER_DAY;
		};
	};

	/// The discount known for the payer of an engine's top-ups.
	func ownerDiscount(engineId : Types.EngineId) : ?Types.CustomerDiscount {
		let ?r = Map.get(topups, Text.compare, engineId) else return null;
		knownDiscount(r.owner);
	};

	// --- public -----------------------------------------------------------------------------------

	func publicStatus() : Types.PublicStatus = {
		name = settings.name;
		paused;
		configured = configured();
		webhook_ready = webhookSecrets.size() > 0;
		accepting_payments = acceptingPayments();
		fee_bps = settings.fee_bps;
		fee_fixed_cents = settings.fee_fixed_cents;
	};

	/// The transform every Stripe outcall names: see `Http.canonical`. Its
	/// name is `Http.TRANSFORM_METHOD_NAME`, counted in each request's cost,
	/// and its context is the shape the request asked for — which fields of
	/// Stripe's answer the nodes compare.
	public shared query func transformStripe(args : Http.TransformArgs) : async Http.ResponsePayload {
		Http.canonical(Http.shapeOf(args.context), args.response);
	};

	// --- metrics ---------------------------------------------------------------------------------

	/// What `/metrics` serves: the names the OpenCloud alert rules of the IC
	/// monitoring stack read, so none is renamed. Aggregates only: no
	/// principal, engine id or Stripe id is a label.
	func metricsText() : Text {
		let p = "opencloud_payment_processor_";
		func nat(n : Nat) : [Metrics.Sample] = Metrics.one(Nat.toText(n));
		func at(nanos : Int) : [Metrics.Sample] = Metrics.one(Metrics.epochSeconds(nanos));
		func flag(b : Bool) : [Metrics.Sample] = Metrics.one(Metrics.flag(b));
		let figures = statusFigures();
		var held = 0;
		var withdrawalsForAPerson = 0;
		for (intent in Map.values(intents)) {
			switch (intent.kind, intent.state) {
				case (_, #held _) held += 1;
				case (#withdrawal, #needsReview _) withdrawalsForAPerson += 1;
				case _ {};
			};
		};
		var failing = 0;
		for (r in Map.values(topups)) if (r.failed_days > 0) failing += 1;
		let calls = List.empty<Metrics.Sample>();
		for (m in Stripe.METHODS.vals()) {
			let method = Stripe.methodText(m);
			for (c in Stripe.STATUS_CLASSES.vals()) {
				List.add(calls, { labels = [("method", method), ("status_class", c)]; value = Nat.toText(stripeCalls.get(method # " " # c)) });
			};
		};
		let methods = Stripe.METHODS.map<Stripe.Method, Text>(Stripe.methodText);
		Metrics.gauge(p # "cycles_balance", "Cycles the canister holds.", nat(Cycles.balance())) #
		Metrics.gauge(p # "memory_bytes", "Wasm memory the canister uses (rts_memory_size).", nat(Prim.rts_memory_size())) #
		Metrics.gauge(p # "heap_bytes", "Heap the canister uses (rts_heap_size).", nat(Prim.rts_heap_size())) #
		Metrics.gauge(p # "upgraded_at_timestamp_seconds", "When the canister was installed or last upgraded.", at(startedAt)) #
		Metrics.gauge(p # "accepting", "1 while status().accepting: payments taken, at a usable rate.", flag(acceptingNow())) #
		Metrics.gauge(p # "paused", "1 while a controller has paused the processor.", flag(paused)) #
		Metrics.gauge(p # "configured", "1 once the ledger, the engine canister, the processor id and the Stripe key are set.", flag(configured())) #
		Metrics.gauge(p # "webhook_ready", "1 once a webhook signing secret is set.", flag(webhookSecrets.size() > 0)) #
		Metrics.gauge(
			p # "rate_fetched_at_timestamp_seconds",
			"When the processor last fetched the engine canister's rate; 0 when never.",
			switch (rateReading) { case (?r) at(Int64.toInt(r.fetched_at)); case null nat(0) }
		) #
		Metrics.gauge(
			p # "rate_read_at_timestamp_seconds",
			"When the engine canister read the rate the processor holds; 0 when none.",
			switch (rateReading) { case (?r) at(Int64.toInt(r.read_at)); case null nat(0) }
		) #
		Metrics.gauge(
			p # "rate_cycles_per_usd",
			"The rate the processor holds, usable or not; absent when none.",
			switch (rateReading) { case (?r) nat(r.cycles_per_usd); case null [] }
		) #
		Metrics.gauge(
			p # "float_balance_cycles",
			"The processor's cycles on the ledger as last read; absent before the first read.",
			switch (balanceReading) { case (?r) nat(r.balance); case null [] }
		) #
		Metrics.gauge(
			p # "float_balance_read_at_timestamp_seconds",
			"When the balance was last read; 0 before the first read.",
			switch (balanceReading) { case (?r) at(Int64.toInt(r.at)); case null nat(0) }
		) #
		Metrics.gauge(p # "float_pending_cycles", "Cycles journaled to transfers not yet settled, fees in.", nat(figures.pending)) #
		Metrics.gauge(p # "float_committed_cycles", "Cycles promised to fundings not yet sent, fees in: paid or being charged, and pages open unless payments are authorized first.", nat(figures.committed)) #
		Metrics.gauge(
			p # "forecast_runs_short_at_timestamp_seconds",
			"When the free cycles stop covering the top-ups forecast; absent when they cover them all.",
			switch (forecastNow().runs_short_at) { case (?t) at(Int64.toInt(t)); case null [] }
		) #
		Metrics.gauge(
			p # "topup_mode",
			"1 for the automatic top-up mode in force.",
			Metrics.by("mode", [("off", Metrics.flag(topupMode == #off)), ("shadow", Metrics.flag(topupMode == #shadow)), ("live", Metrics.flag(topupMode == #live))])
		) #
		Metrics.gauge(p # "topup_pass_last_completed_timestamp_seconds", "End of the last top-up pass, whatever the mode; the install or upgrade time before the first.", at(topupPassCompleted)) #
		Metrics.counter(
			p # "topup_decisions_total",
			"Top-up decisions recorded.",
			Metrics.by("action", [("charge", Nat.toText(topupDecisionCounts.get("charge"))), ("skip", Nat.toText(topupDecisionCounts.get("skip")))])
		) #
		Metrics.gauge(p # "topups_failing", "Top-up settings whose last attempt failed (failed_days > 0).", nat(failing)) #
		Metrics.gauge(p # "worker_last_run_timestamp_seconds", "End of the job worker's last run; the install or upgrade time before the first.", at(workerLastRun)) #
		Metrics.gauge(p # "confirm_last_run_timestamp_seconds", "End of the confirmation pass's last run; the install or upgrade time before the first.", at(confirmLastRun)) #
		Metrics.gauge(p # "jobs_queued", "Jobs waiting in the queue.", nat(jobQueue.size())) #
		Metrics.counter(p # "jobs_failed_total", "Jobs that failed for good.", nat(jobsFailed)) #
		Metrics.counter(p # "jobs_given_up_total", "Jobs given up after their attempts.", nat(jobsGivenUp)) #
		Metrics.counter(p # "stripe_calls_total", "Stripe calls, by method and status class.", List.toArray(calls)) #
		Metrics.counter(
			p # "stripe_call_duration_seconds_sum",
			"Block time the Stripe calls took, by method.",
			Metrics.by("method", methods.map<Text, (Text, Text)>(func m = (m, Metrics.seconds(stripeNanos.get(m)))))
		) #
		Metrics.counter(
			p # "stripe_call_duration_seconds_count",
			"Stripe calls timed, by method.",
			Metrics.by("method", methods.map<Text, (Text, Text)>(func m = (m, Nat.toText(stripeCallsByMethod.get(m)))))
		) #
		Metrics.counter(
			p # "webhooks_total",
			"Webhook deliveries answered, by what became of them.",
			Metrics.by("result", ["applied", "confirming", "ignored", "rejected"].map<Text, (Text, Text)>(func r = (r, Nat.toText(webhookResults.get(r)))))
		) #
		Metrics.gauge(p # "intents_held", "Journaled transfers held until the account covers them.", nat(held)) #
		Metrics.gauge(p # "withdrawals_needing_person", "Withdrawal transfers the journal left for a person.", nat(withdrawalsForAPerson)) #
		Metrics.gauge(p # "record_invoices_due", "Charges whose invoice is still to be made as a record.", nat(recordsDue())) #
		Metrics.counter(p # "disputes_total", "Disputes recorded on an order.", nat(disputesRecorded)) #
		Metrics.counter(p # "refunds_total", "Refunds recorded on an order.", nat(refundsRecorded)) #
		Metrics.counter(p # "orders_undeliverable_total", "Paid orders whose cycles could not be delivered, refunded instead.", nat(ordersUndeliverable)) #
		Metrics.counter(
			p # "log_lines_total",
			"Lines the processor logged, by kind and its priority.",
			Log.KINDS.map<Log.Kind, Metrics.Sample>(func k = { labels = [("kind", Log.kindText(k)), ("priority", Log.priorityText(Log.priority(k)))]; value = Nat.toText(logBook.count(k)) })
		) #
		Metrics.gauge(p # "log_buffer_entries", "Entries held for /logs.", nat(logBook.size()));
	};

	// --- HTTP ------------------------------------------------------------------------------------

	func headerValue(headers : [Types.HttpHeader], name : Text) : ?Text {
		let wanted = Text.toLower(name);
		for ((k, v) in headers.vals()) {
			if (Text.toLower(k) == wanted) return ?v;
		};
		null;
	};

	func jsonResponse(status : Nat16, body : Text) : Types.HttpUpdateResponse = {
		status_code = status;
		headers = [("content-type", "application/json")];
		body = Text.encodeUtf8(body);
	};

	type Route = {
		#status;
		#webhook;
		#metrics;
		#logs;
		#none;
	};

	/// The routes: `/metrics` and `/logs` the query answers itself, `/status`
	/// and the webhook the update below; everything else is 404.
	func route(method : Text, path : Text) : Route {
		let parts = Url.segments(path);
		let n = parts.size();
		if (method == "GET") {
			if (n == 1 and parts[0] == "status") return #status;
			if (n == 1 and parts[0] == "metrics") return #metrics;
			if (n == 1 and parts[0] == "logs") return #logs;
		} else if (method == "POST") {
			if (n == 2 and parts[0] == "stripe" and parts[1] == "webhook") return #webhook;
		};
		#none;
	};

	public query func http_request(req : Types.HttpRequest) : async Types.HttpResponse {
		let (path, queryText) = Url.split(req.url);
		switch (if (req.url.size() <= Url.MAX_URL_BYTES) route(req.method, path) else #none) {
			// Read off the state as it stands and answered here, uncertified:
			// the IC's scrapers and log fetcher read the raw gateway.
			case (#metrics) ({
				status_code = 200;
				headers = [("content-type", Metrics.CONTENT_TYPE)];
				body = Text.encodeUtf8(metricsText());
				upgrade = ?false;
			});
			case (#logs) {
				let (status_code, body) = logsAnswer(queryText);
				{ status_code; headers = [("content-type", "application/json")]; body; upgrade = ?false };
			};
			// Answered by the update below, which runs through consensus and
			// needs no certification.
			case (#status or #webhook) ({
				status_code = 200;
				headers = [("content-type", "application/json")];
				body = "";
				upgrade = ?true;
			});
			case (#none) ({
				status_code = 404;
				headers = [("content-type", "application/json")];
				body = Text.encodeUtf8("{\"error\":\"not found\"}");
				upgrade = ?false;
			});
		};
	};

	/// `/logs[?time=<ns>]`: the oldest entries at or after `time`, at most
	/// `Log.MAX_ANSWER`, as DRE's canister-log-fetcher polls them.
	func logsAnswer(queryText : Text) : (Nat16, Blob) {
		switch (Log.timeParam(queryText)) {
			case (#ok since) (200, Text.encodeUtf8(Log.json(logBook.since(since, Log.MAX_ANSWER), "payment-processor")));
			case (#err) (400, Text.encodeUtf8("{\"error\":\"time is nanoseconds since the epoch\"}"));
		};
	};

	public func http_request_update(req : Types.HttpUpdateRequest) : async Types.HttpUpdateResponse {
		if (req.url.size() > Url.MAX_URL_BYTES) return jsonResponse(414, "{\"error\":\"address too long\"}");
		let (path, queryText) = Url.split(req.url);
		switch (route(req.method, path)) {
			// The query answers these; asked here, the same.
			case (#metrics) ({
				status_code = 200;
				headers = [("content-type", Metrics.CONTENT_TYPE)];
				body = Text.encodeUtf8(metricsText());
			});
			case (#logs) {
				let (status_code, body) = logsAnswer(queryText);
				{ status_code; headers = [("content-type", "application/json")]; body };
			};
			case (#status) {
				let s = publicStatus();
				jsonResponse(200, Json.stringify(#obj([("name", #str(s.name)), ("paused", #bool(s.paused)), ("configured", #bool(s.configured)), ("webhook_ready", #bool(s.webhook_ready)), ("accepting_payments", #bool(s.accepting_payments)), ("fee_bps", #num(Nat.toText(s.fee_bps))), ("fee_fixed_cents", #num(Nat.toText(s.fee_fixed_cents)))])));
			};
			case (#webhook) webhook<system>(req);
			case (#none) jsonResponse(404, "{\"error\":\"not found\"}");
		};
	};

	// --- the webhook ----------------------------------------------------------------------------

	type WebhookResult = { #applied; #confirming; #ignored; #rejected };

	/// The answer to a webhook delivery, counted by what became of it.
	func webhookAnswer(result : WebhookResult, status : Nat16, body : Text) : Types.HttpUpdateResponse {
		webhookResults.add(webhookResultText(result), 1);
		jsonResponse(status, body);
	};

	func webhookResultText(result : WebhookResult) : Text = switch (result) {
		case (#applied) "applied";
		case (#confirming) "confirming";
		case (#ignored) "ignored";
		case (#rejected) "rejected";
	};

	func webhook<system>(req : Types.HttpUpdateRequest) : Types.HttpUpdateResponse {
		if (req.body.size() > Webhooks.MAX_BODY_BYTES) return webhookAnswer(#rejected, 413, "{\"error\":\"body too large\"}");
		if (webhookSecrets.size() == 0) return webhookAnswer(#rejected, 503, "{\"error\":\"no webhook secret configured\"}");
		let ?header = headerValue(req.headers, "stripe-signature") else return webhookAnswer(#rejected, 400, "{\"error\":\"missing Stripe-Signature\"}");
		switch (Signature.verify({ header; body = req.body; secrets = webhookSecrets; now_seconds = nowSeconds(); tolerance_seconds = settings.webhook_tolerance_seconds })) {
			case (#valid) {};
			case (#noSecret) return webhookAnswer(#rejected, 503, "{\"error\":\"no webhook secret configured\"}");
			case (#malformedHeader) return webhookAnswer(#rejected, 400, "{\"error\":\"malformed Stripe-Signature\"}");
			case (#badSignature) return webhookAnswer(#rejected, 400, "{\"error\":\"bad signature\"}");
			case (#outsideTolerance _) return webhookAnswer(#rejected, 400, "{\"error\":\"timestamp outside tolerance\"}");
		};
		let ?text = Text.decodeUtf8(req.body) else return webhookAnswer(#rejected, 400, "{\"error\":\"body is not UTF-8\"}");
		let ?json = Json.parse(text) else return webhookAnswer(#rejected, 400, "{\"error\":\"body is not JSON\"}");
		let ?env = Webhooks.envelope(json) else return webhookAnswer(#rejected, 400, "{\"error\":\"not a Stripe event\"}");
		let ?handled = Webhooks.classify(env.event_type) else return webhookAnswer(#ignored, 200, "{\"received\":true}");
		// The account may be shared: an event that names no order of this
		// processor's is someone else's, acknowledged and left alone.
		let ours = switch (settings.processor_id) {
			case (?processor) Webhooks.mentionsOurs(json, handled, processor, func(id) = orderService.get(id) != null, orderService.referred);
			case null false;
		};
		if (not ours) return webhookAnswer(#ignored, 200, "{\"received\":true,\"ignored\":true}");
		if (not dedup.firstSeen(env.id, now())) return webhookAnswer(#ignored, 200, "{\"received\":true,\"duplicate\":true}");
		// A charge's invoice is confirmed by the signed event itself, here and
		// now, and its cycles queued: the delivery is answered without
		// waiting on them (slim payments §14).
		switch (handled) {
			case (#invoicePaid or #invoicePaymentFailed) {
				switch (Json.get(json, ["data", "object"])) {
					case (?invoice) acceptInvoiceEvent<system>(env.id, env.object_id, invoice, handled == #invoicePaymentFailed);
					case null {};
				};
				log(#webhook, "webhook " # env.id # " " # env.event_type # " for " # env.object_id # ": applied");
				return webhookAnswer(#applied, 200, "{\"received\":true}");
			};
			case _ {};
		};
		ignore jobQueue.add(#confirmEvent({ event_id = env.id; event_type = env.event_type; object_id = env.object_id; handled }), now(), 0);
		kick<system>();
		log(#webhook, "webhook " # env.id # " " # env.event_type # " for " # env.object_id # ": confirming");
		webhookAnswer(#confirming, 200, "{\"received\":true}");
	};

	// --- confirming a payment ---------------------------------------------------------

	type Payment = {
		object_id : Text;
		paid : Bool;
		/// A page's card authorized and not taken yet (its payment intent
		/// `requires_capture`): not paid, whatever the session's status says.
		authorized : Bool;
		/// What Stripe refunded of the payment, as a payment intent's charge
		/// says it; 0 where the read does not say.
		refunded_cents : Nat;
		status : Text;
		gross_cents : Nat;
		total_cents : Nat;
		discount_cents : Nat;
		currency : Text;
		customer : ?Text;
		payment_intent : ?Text;
		payment_method : ?Text;
		/// The customer the payment method is attached to: the payer's when
		/// the page saved it (or it was saved before).
		method_customer : ?Text;
		coupon : ?Text;
		/// The discounts an invoice took off, by id: a customer's `once`
		/// coupon among them is used up (`discountUsed`).
		discounts : [Text];
		invoice : ?Text;
		invoice_url : ?Text;
		receipt_url : ?Text;
		/// Who Stripe says paid, and the card it was taken on, both as read
		/// here: `null` where Stripe does not say, never a guess.
		payer_email : ?Text;
		card : Stripe.CardDetails;
	};

	func readSession(json : Json.Value) : Payment {
		let status = switch (Json.text(json, ["payment_status"])) { case (?s) s; case null "unknown" };
		let authorized = Json.text(json, ["payment_intent", "status"]) == ?"requires_capture";
		// A setup page took no payment: it is done once its card is saved.
		let setup = Stripe.isSetupSession(json);
		let setupDone = setup and Json.text(json, ["status"]) == ?"complete" and Json.text(json, ["setup_intent", "status"]) == ?"succeeded";
		{
			object_id = switch (Json.text(json, ["id"])) { case (?id) id; case null "" };
			paid = setupDone or (Json.text(json, ["mode"]) == ?"payment" and (status == "paid" or status == "no_payment_required") and not authorized);
			authorized;
			refunded_cents = 0;
			status;
			gross_cents = switch (Json.nat(json, ["amount_subtotal"])) { case (?n) n; case null 0 };
			total_cents = switch (Json.nat(json, ["amount_total"])) { case (?n) n; case null 0 };
			discount_cents = switch (Json.nat(json, ["total_details", "amount_discount"])) {
				case (?n) n;
				case null 0;
			};
			currency = switch (Json.text(json, ["currency"])) { case (?c) c; case null "usd" };
			customer = Json.idOrObjectId(json, ["customer"]);
			payment_intent = Json.idOrObjectId(json, ["payment_intent"]);
			payment_method = Json.idOrObjectId(json, [if (setup) "setup_intent" else "payment_intent", "payment_method"]);
			method_customer = Json.idOrObjectId(json, [if (setup) "setup_intent" else "payment_intent", "payment_method", "customer"]);
			coupon = Stripe.couponOf(json);
			// A page's code is its own, never the customer's discount.
			discounts = [];
			invoice = Json.idOrObjectId(json, ["invoice"]);
			invoice_url = Json.text(json, ["invoice", "hosted_invoice_url"]);
			receipt_url = Json.text(json, ["payment_intent", "latest_charge", "receipt_url"]);
			payer_email = Stripe.sessionEmail(json);
			card = if (setup) Stripe.setupCard(json) else Stripe.sessionCard(json);
		};
	};

	/// A charge's payment intent as a payment: what it took, on which card,
	/// with its charge's receipt. No discount: a code applies on a page only.
	func readIntent(json : Json.Value) : Payment {
		let status = switch (Json.text(json, ["status"])) { case (?s) s; case null "unknown" };
		let amount = switch (Json.nat(json, ["amount"])) { case (?n) n; case null 0 };
		let cardPath = ["latest_charge", "payment_method_details", "card"];
		{
			object_id = switch (Json.text(json, ["id"])) { case (?id) id; case null "" };
			paid = status == "succeeded";
			authorized = false;
			refunded_cents = switch (Json.nat(json, ["latest_charge", "amount_refunded"])) {
				case (?n) n;
				case null 0;
			};
			status;
			gross_cents = amount;
			total_cents = switch (Json.nat(json, ["amount_received"])) { case (?n) n; case null 0 };
			discount_cents = 0;
			currency = switch (Json.text(json, ["currency"])) { case (?c) c; case null "usd" };
			customer = Json.idOrObjectId(json, ["customer"]);
			payment_intent = Json.text(json, ["id"]);
			payment_method = Json.idOrObjectId(json, ["payment_method"]);
			method_customer = null;
			coupon = null;
			discounts = [];
			invoice = null;
			invoice_url = null;
			receipt_url = Json.text(json, ["latest_charge", "receipt_url"]);
			payer_email = null;
			card = {
				brand = Json.text(json, cardPath.concat(["brand"]));
				last4 = Json.text(json, cardPath.concat(["last4"]));
				country = Json.text(json, cardPath.concat(["country"]));
			};
		};
	};

	/// A session read off Stripe, applied to its order: paid, it is checked
	/// and funded; its card only authorized, the processor secures what it
	/// pays for before it takes it (`authorizeClaimed`); expired, the order
	/// expires; an async payment that failed declines it. Acts only when the
	/// session is stamped as this processor's and names `orderId`. The caller
	/// holds the order's claim.
	func applySessionClaimed(orderId : Types.OrderId, json : Json.Value, asyncFailed : Bool) : async* () {
		let ?order = ownedOrder(orderId, json) else return;
		let read = readSession(json);
		// A setup page states no amounts. It is made only for an order its code
		// makes free, so it took the whole subtotal off; any other order keeps
		// the read's zeros, which the checks refuse.
		let subtotal = order.price_cents + order.fee_cents;
		let p = if (Stripe.isSetupSession(json) and order.total_cents == 0) ({
			read with gross_cents = subtotal;
			discount_cents = subtotal;
			total_cents = 0;
		}) else read;
		if (order.stripe.session != null and order.stripe.session != ?p.object_id) {
			log(#mismatch, orderId # ": session " # p.object_id # " is not the order's; ignored");
			return;
		};
		// Authorized, the order is its capture job's alone: the job reads the
		// payment intent, whose `amount_received` says what was taken, where a
		// session only repeats the total the page asked for.
		if (order.state == #authorized) return;
		if (p.authorized) return await* authorizeClaimed(order, p);
		// A setup page's code was judged when the page opened, and Stripe never
		// sees it: a first-payment code whose payer has paid since, for another
		// engine or on another page, delivers nothing, however often the page
		// is read again, cancelled first by the confirmation pass included.
		// Until the codes are listed after an upgrade, its eligibility is not
		// known: the page waits for the pass that lists them.
		if (p.paid and Stripe.isSetupSession(json) and not delivering(order.state)) {
			if (hasCode(order) and catalogueReadAt == null) return;
			if (firstPaymentTaken(order)) {
				if (Orders.isOpen(order.state)) ignore transition(order, #cancelled);
				log(#order, orderId # ": its code is for a first payment, and the payer paid since the page opened; nothing delivered");
				return;
			};
		};
		if (p.paid) {
			// A free purchase takes no payment, but is bought before it is
			// delivered, as an authorized one is; one refused stays refused,
			// however often its session is read again.
			if (order.kind == #purchase and p.total_cents == 0) return await* authorizeClaimed(order, p);
			return await* applyPaymentClaimed(order, p);
		};
		if (not Orders.isOpen(order.state)) return;
		if (Json.text(json, ["status"]) == ?"expired") {
			ignore transition(order, #expired);
			log(#order, orderId # ": the page expired unpaid");
			return;
		};
		if (asyncFailed) {
			let (code, advice) = switch (Json.get(json, ["payment_intent"])) {
				case (?pi) switch (Stripe.declineOf(pi)) { case (?d) d; case null ("payment_failed", null) };
				case null ("payment_failed", null);
			};
			endDeclined(order, Declines.decline(code, advice));
		};
	};

	/// A charge's payment intent — the charge's own answer, or a read of it —
	/// applied to its order: succeeded, it is checked and funded; failed, a
	/// decline; still processing, left to the confirmation pass. Acts only on
	/// this processor's own charge of the order. The caller holds the order's
	/// claim.
	func applyIntentClaimed(orderId : Types.OrderId, json : Json.Value) : async* () {
		let ?order = ownedOrder(orderId, json) else return;
		let #charge _ = order.request else return;
		let p = readIntent(json);
		switch (order.stripe.payment_intent) {
			case (?known) if (known != p.object_id) {
				log(#mismatch, orderId # ": payment intent " # p.object_id # " is not the order's; ignored");
				return;
			};
			case null {};
		};
		if (p.paid) return await* applyPaymentClaimed(order, p);
		if (order.stripe.payment_intent == null and p.object_id != "") {
			put({
				order with stripe = { order.stripe with payment_intent = ?p.object_id };
				updated_at = now();
			});
			orderService.refer(p.object_id, orderId);
		};
		let ?current = orderService.get(orderId) else return;
		if (not Orders.isOpen(current.state)) return;
		switch (p.status) {
			case ("processing") {};
			// An off-session charge answers `authentication_required` rather than
			// waiting on the cardholder; a read that still finds it waiting is
			// that same answer.
			case ("requires_action") recordDecline(current, "authentication_required", null);
			case ("canceled") recordDecline(current, "canceled", null);
			case _ {
				let (code, advice) = switch (Stripe.declineOf(json)) {
					case (?d) d;
					case null ("payment_failed", null);
				};
				recordDecline(current, code, advice);
			};
		};
	};

	/// A charge's invoice as a payment: its subtotal, what the coupon took
	/// and the total paid, and the intent that paid it.
	func readInvoice(json : Json.Value) : Payment {
		let status = switch (Json.text(json, ["status"])) { case (?s) s; case null "unknown" };
		let total = switch (Json.nat(json, ["total"])) { case (?n) n; case null 0 };
		let subtotal = switch (Json.nat(json, ["subtotal"])) { case (?n) n; case null total };
		{
			object_id = switch (Json.text(json, ["id"])) { case (?id) id; case null "" };
			paid = status == "paid";
			authorized = false;
			refunded_cents = 0;
			status;
			gross_cents = subtotal;
			total_cents = total;
			discount_cents = if (subtotal > total) subtotal - total else 0;
			currency = switch (Json.text(json, ["currency"])) { case (?c) c; case null "usd" };
			customer = Json.idOrObjectId(json, ["customer"]);
			payment_intent = switch (Stripe.invoicePaymentIntent(json)) {
				case (?pi) Json.idOrObjectId(pi, []);
				case null null;
			};
			payment_method = null;
			method_customer = null;
			coupon = Stripe.couponOf(json);
			discounts = Stripe.discountIdsOf(json);
			invoice = Json.text(json, ["id"]);
			invoice_url = Json.text(json, ["hosted_invoice_url"]);
			receipt_url = null;
			payer_email = Stripe.invoiceEmail(json);
			// An invoice read cannot reach its charge: Stripe expands at most
			// four levels, and `payments.data.payment.payment_intent` is
			// already four. Nothing is recorded rather than guessed.
			card = Stripe.NO_CARD;
		};
	};

	/// A charge's invoice, as `pay` answered it or a read of it, applied to
	/// its order: paid, checked and funded; voided or uncollectible on
	/// Stripe's side, ended; a failed payment recorded. Acts only on this
	/// processor's own invoice of the order. The caller holds the order's
	/// claim.
	func applyInvoiceClaimed(orderId : Types.OrderId, json : Json.Value, paymentFailed : Bool) : async* () {
		let ?order = ownedOrder(orderId, json) else return;
		let p = readInvoice(json);
		if (order.stripe.invoice != ?p.object_id) {
			log(#mismatch, orderId # ": invoice " # p.object_id # " is not the order's; ignored");
			return;
		};
		if (p.paid) return await* applyPaymentClaimed(order, p);
		switch (p.payment_intent, order.stripe.payment_intent) {
			case (?pi, null) {
				put({ order with stripe = { order.stripe with payment_intent = ?pi }; updated_at = now() });
				orderService.refer(pi, orderId);
			};
			case _ {};
		};
		// The hosted page of an invoice finalized before it was recorded there.
		switch (p.invoice_url, orderService.get(orderId)) {
			case (?url, ?known) if (known.invoice_url == null) put({ known with invoice_url = ?url });
			case _ {};
		};
		let ?current = orderService.get(orderId) else return;
		if (not Orders.isOpen(current.state)) return;
		// An attempt still processing is left to the next read; one that ended
		// without the money carries its error on the intent (its `status`
		// moves under a read, and is not kept) and is a decline
		// (`recordDecline`).
		let attemptFailed = paymentFailed or (
			switch (Stripe.invoicePaymentIntent(json)) {
				case (?pi) switch (Json.get(pi, ["last_payment_error"])) {
					case (?_) true;
					case null false;
				};
				case null false;
			}
		);
		switch (p.status) {
			case ("void") ignore transition(current, #expired);
			case ("uncollectible") endDeclined(current, Declines.decline("uncollectible", null));
			case _ if (attemptFailed) {
				let (code, advice) = switch (Stripe.invoicePaymentIntent(json)) {
					case (?pi) switch (Stripe.declineOf(pi)) {
						case (?d) d;
						case null ("payment_failed", null);
					};
					case null ("payment_failed", null);
				};
				recordDecline(current, code, advice);
			};
		};
	};

	/// A charge's invoice as Stripe's signed event states it (slim payments
	/// §14): the confirmation, off the verified delivery rather than a read. Paid, it is checked against the order as any
	/// payment is (the customer, the subtotal, what the coupon took) and its
	/// cycles queued in a job; failed, a decline (`recordDecline`).
	/// Only this processor's own charge of the order, by the invoice the
	/// order made: a record invoice, a page's, or one of no order here is
	/// left alone, and an order ended already is only learnt from.
	func acceptInvoiceEvent<system>(event_id : Text, invoiceId : Text, json : Json.Value, failed : Bool) {
		if (Stripe.metadataValue(json, Stripe.META_RECORD) == ?"true") return;
		let ?processor = settings.processor_id else return;
		let ?orderId = Stripe.ownOrderId(json, processor) else return;
		let ?order = orderService.get(orderId) else return;
		let #charge _ = order.request else return;
		if (order.stripe.invoice != ?invoiceId) {
			log(#mismatch, orderId # ": invoice " # invoiceId # " is not the order's; ignored");
			return;
		};
		let p = readInvoice(json);
		if (p.paid) {
			switch (acceptPayment<system>(order, p)) {
				case (?paid) {
					ignore jobQueue.add(#fundOrder({ order_id = paid.id }), now(), 0);
					// The event names no payment intent, which a refund or a
					// dispute is found by: a read of the invoice learns it, after
					// the delivery is answered.
					ignore jobQueue.add(#confirmEvent({ event_id; event_type = "invoice.paid"; object_id = invoiceId; handled = #invoicePaid }), now(), 0);
					kick<system>();
				};
				case null {};
			};
			return;
		};
		// A failure while the charge is still being made (its `pay` not yet
		// answered, the order's claim held) is left to that answer, which says
		// which failure: a bank that wants the cardholder has a page of its own.
		if (not failed or not Orders.isOpen(order.state) or order.invoice_stage != #payAnswered) return;
		if (not claim(orderId)) return;
		recordDecline(order, "payment_failed", null);
		release(orderId);
	};

	/// The order a Stripe object read here names, when it is stamped as this
	/// processor's (`metadata.processor`) and its `metadata.order_id` is `orderId`.
	func ownedOrder(orderId : Types.OrderId, json : Json.Value) : ?Types.OrderRecord {
		let ?processor = settings.processor_id else return null;
		if (Stripe.ownOrderId(json, processor) != ?orderId) {
			log(#foreign, orderId # ": a Stripe object not stamped as this processor's order; ignored");
			return null;
		};
		orderService.get(orderId);
	};

	/// A payment Stripe confirmed on our own read: checked against the order,
	/// then the cycles go. The caller holds the order's claim.
	func applyPaymentClaimed(existing : Types.OrderRecord, p : Payment) : async* () {
		switch (acceptPayment<system>(existing, p)) {
			case (?paid) await* fundOrDefer(paid);
			case null {};
		};
	};

	/// A payment Stripe confirmed — on a read of the order's own object, or
	/// in its signed event — checked against the order and recorded: the order paid,
	/// answered for the cycles to go. `null` when it was confirmed already,
	/// or fails a check (left for a person).
	func acceptPayment<system>(existing : Types.OrderRecord, p : Payment) : ?Types.OrderRecord {
		switch (existing.state) {
			case (#open or #requiresAction or #expired or #cancelled or #declined) {};
			case _ {
				// Confirmed already: a refund or a dispute of the charge is
				// found by its payment intent, learnt here if it was not.
				switch (p.payment_intent, existing.stripe.payment_intent) {
					case (?pi, null) {
						put({
							existing with stripe = { existing.stripe with payment_intent = ?pi };
							updated_at = now();
						});
						orderService.refer(pi, existing.id);
					};
					case _ {};
				};
				return null;
			};
		};
		let (withRefs, refusal) = withPayment(existing, p);
		// Paid on Stripe whatever the checks find: its coupon is spent.
		discountUsed(existing, p.discounts);
		switch (refusal) {
			case (?reason) {
				log(#needs_review, existing.id # " needs review: " # reason);
				flagForReview(withRefs, reason);
				return null;
			};
			case null {};
		};
		// What is delivered is the cycles the order was opened for: the fee is
		// the processor's, the discount its cost.
		let ?paid = transition(withRefs, #paid) else return null;
		log(#order, paid.id # ": paid " # Nat.toText(p.total_cents) # " cents");
		if (paid.card_saved) {
			ignore jobQueue.add(#setDefaultIfNone({ order_id = paid.id }), now(), 0);
			kick<system>();
		};
		?paid;
	};

	/// The order with what a confirming read says of its payment — who paid
	/// and with what, its Stripe ids, what Stripe took off and what it
	/// charges — and what the processor checks before anything moves: the
	/// currency, the subtotal and total against the order's, and the payer's
	/// own customer. The reason it refuses the payment for, if any.
	func withPayment(existing : Types.OrderRecord, p : Payment) : (Types.OrderRecord, ?Text) {
		let card : ?Types.CardHandle = switch (existing.request, existing.stripe.customer, p.payment_method) {
			// A page's card is the payer's only once it sits on their customer:
			// saved by this page, or saved before.
			case (#page _, ?customer, ?pm) if (p.method_customer == ?customer) ?cardService.handleFor(existing.payer, customer, pm, now()) else null;
			case (#page _, _, _) null;
			case (#charge _, _, _) existing.card;
		};
		let saving = switch (existing.request) {
			case (#page args) args.save_card;
			case (#charge _) false;
		};
		// Who paid and what with, for this processor's own reconciliation:
		// the page's own email first, then what this read says; a field
		// Stripe is silent on keeps what is recorded already.
		let payerEmail = Orders.payerEmail(existing, p.payer_email);
		rememberPayerEmail(existing.payer, payerEmail);
		let withRefs = {
			existing with
			payer_email = payerEmail;
			card_brand = switch (p.card.brand) { case (?b) ?b; case null existing.card_brand };
			card_last4 = switch (p.card.last4) { case (?l) ?l; case null existing.card_last4 };
			card_country = switch (p.card.country) { case (?c) ?c; case null existing.card_country };
			stripe = {
				existing.stripe with
				payment_intent = switch (p.payment_intent) {
					case (?pi) ?pi;
					case null existing.stripe.payment_intent;
				};
				payment_method = switch (p.payment_method) {
					case (?pm) ?pm;
					case null existing.stripe.payment_method;
				};
				invoice = switch (p.invoice) { case (?i) ?i; case null existing.stripe.invoice };
			};
			coupon = switch (p.coupon) { case (?c) ?c; case null existing.coupon };
			discount_cents = p.discount_cents;
			total_cents = p.total_cents;
			card;
			card_saved = saving and card != null;
			invoice_url = switch (p.invoice_url) { case (?u) ?u; case null existing.invoice_url };
			receipt_url = switch (p.receipt_url) { case (?u) ?u; case null existing.receipt_url };
			updated_at = now();
		};
		switch (p.payment_intent) { case (?pi) orderService.refer(pi, existing.id); case null {} };
		var refusal : ?Text = null;
		if (p.currency != "usd") refusal := ?("currency " # p.currency);
		if (p.gross_cents != existing.price_cents + existing.fee_cents) refusal := ?("subtotal " # Nat.toText(p.gross_cents) # " cents, expected " # Nat.toText(existing.price_cents + existing.fee_cents));
		if (p.total_cents + p.discount_cents != p.gross_cents) refusal := ?"total, discount and subtotal do not add up";
		if (p.customer != existing.stripe.customer) refusal := ?"paid by a customer that is not the payer's";
		(withRefs, refusal);
	};

	// --- authorized payments -----------------------------------------------------------

	/// A page's card authorized, on the processor's own read of its session:
	/// checked as a payment is, then the order waits on the processor
	/// (`#authorized`) while it secures what the payment buys, and the
	/// payment is taken at once when it can be (`captureClaimed`), else by its
	/// job. A free purchase page comes here too, with nothing to take: its
	/// nodes are held before it is delivered. A payment that fails the checks
	/// is released, never taken, and left for a person to see; an
	/// authorization on an order that ended is released. The caller holds
	/// the order's claim.
	func authorizeClaimed(existing : Types.OrderRecord, p : Payment) : async* () {
		switch (existing.state) {
			case (#open) {};
			case (#authorized) return;
			case _ {
				if (p.authorized and endedUnpaid(existing.state)) releaseAuthorization(existing, p.payment_intent);
				return;
			};
		};
		let (withRefs, refusal) = withPayment(existing, p);
		switch (refusal) {
			case (?reason) {
				log(#needs_review, existing.id # " needs review: " # reason # "; its card is released");
				ignore refuseAuthorized({ withRefs with review_reason = ?reason }, null, reason);
				return;
			};
			case null {};
		};
		let ?authorized = transition(withRefs, #authorized) else return;
		log(#order, authorized.id # ": " # (if (p.authorized) "card authorized for " # Nat.toText(p.total_cents) # " cents" else "free") # "; securing what it pays for");
		switch (await* captureClaimed(authorized.id, 0)) {
			case (#retry reason) {
				log(#funding_deferred, authorized.id # ": payment not taken yet (" # reason # "); retrying in a job");
				let job : Jobs.Kind = #capture({ order_id = authorized.id });
				ignore jobQueue.add(job, now(), Jobs.backoffSeconds(job, 0));
			};
			case (#failed reason) log(#job_failed, authorized.id # ": " # reason);
			case (#done) {};
		};
	};

	/// Take an authorized order's payment once what it pays for is secured:
	/// the engine still there to take the cycles (a purchase's reservation
	/// not ended), the account able to send them past what is promised
	/// already, and a purchase's engine bought with them on the engine
	/// canister ([buyFor]: its cycles landed and its nodes free, none held
	/// meanwhile). Taken, the order is paid, and its cycles go as any
	/// payment's — a purchase's went already. Refused before the buy, its
	/// card is released (`refuseAuthorized`) and never taken after; after it,
	/// a person settles it ([refuseOrReview]). What could not be asked is asked again (`#retry`),
	/// each time from the top; the job's last retry releases the card
	/// (`giveUp`), days before Stripe's authorization would lapse. `attempt`
	/// keys the capture; a retry reads the payment intent first, so a capture
	/// whose answer was lost is found taken rather than released. The caller
	/// holds the order's claim.
	func captureClaimed(orderId : Types.OrderId, attempt : Nat) : async* JobResult {
		let ?order = orderService.get(orderId) else return #done;
		if (order.state != #authorized or releasing(order)) return #done;
		let read = await* readEngineFunding(order.target.engine_id, null, ?EngineCanister.TICK_TIMEOUT_SECONDS);
		// What changed across the read (a refund recorded, an email forgotten)
		// is kept: every step below works on the order as stored now.
		let ?afterRead = orderService.get(orderId) else return #done;
		if (afterRead.state != #authorized) return #done;
		// A purchase asked with no answer may be bought, its cycles gone
		// whatever its engine reads now (started, deleted, gone) and whatever
		// Stripe says of its card: the same request is asked again before
		// either is acted on, and bought, it is charged or left for a person.
		if (afterRead.kind == #purchase and boughtBlock(orderId) == null and Map.containsKey(buysInDoubt, Text.compare, orderId)) {
			switch (askAgain(afterRead, read)) {
				case (#ask) {};
				case (#wait reason) return #retry(reason);
				case (#review reason) {
					log(#needs_review, orderId # " needs review: " # reason);
					flagForReview(afterRead, reason);
					return #done;
				};
			};
			Map.add(capturing, Text.compare, orderId, afterRead.cycles);
			let buy = try { await* buyFor(afterRead, null) } finally Map.remove(capturing, Text.compare, orderId);
			switch (purchaseRefused(orderId, buy)) {
				case (?result) return result;
				case null {};
			};
		};
		// Read again: asking the purchase again awaited.
		let ?current = orderService.get(orderId) else return #done;
		if (current.state != #authorized) return #done;
		let f = switch (read) {
			case (#unavailable reason) return #retry(reason);
			case (#gone) return refuseOrReview(current, null, "the engine is gone from the engine canister");
			case (#ok f) f;
		};
		// A retry: the last capture may have taken the payment with its answer
		// lost on the way. What Stripe says of it comes before any check that
		// would release it.
		if (attempt > 0 and current.total_cents > 0) {
			let #ok config = stripeConfig() else return #retry("stripe api key not configured");
			let ?intent = current.stripe.payment_intent else return refuseOrReview(current, null, "no payment intent to take");
			switch (await* Stripe.send(config, Stripe.retrievePaymentIntent(intent))) {
				case (#ok json) {
					let intentRead = readIntent(json);
					if (intentRead.paid) return await* captured(orderId, ?intentRead);
					if (intentRead.status == "canceled") {
						let ?latest = orderService.get(orderId) else return #done;
						if (boughtBlock(orderId) != null) return refuseOrReview(latest, null, "its authorization was released on Stripe");
						log(#order, orderId # ": its authorization was released on Stripe; nothing taken");
						// The page completed: a single-use code it applied is used up.
						switch (transition(latest, #cancelled)) {
							case (?ended) codeSpent(ended);
							case null {};
						};
						return #done;
					};
				};
				case (#err f) return #retry(Stripe.failureText(f));
			};
		};
		let ?checked = orderService.get(orderId) else return #done;
		if (checked.state != #authorized) return #done;
		// A purchase whose cycles were bought on an earlier attempt is only
		// left to charge: the engine is built on them.
		let bought = boughtBlock(orderId);
		let free = checked.total_cents == 0;
		// A purchase asked with no answer may be bought: its cycles may have
		// left, and the engine canister reads it as built. Only the same
		// request asked again decides it, before anything is refused.
		let inDoubt = Map.containsKey(buysInDoubt, Text.compare, orderId);
		if (bought == null and not inDoubt) {
			if (EngineCanister.ending(f.state)) return refuseAuthorized(checked, null, "the engine is being deleted");
			if (f.subscription_id != checked.target.subscription_id) return refuseAuthorized(checked, null, "the engine canister names subscription " # Nat.toText(f.subscription_id) # " for " # checked.target.engine_id # ", not " # Nat.toText(checked.target.subscription_id));
			// A reservation its buyer moved to other nodes while the page was open
			// stands on a new quote (its end moves with it), whose amount this
			// payment was not made for: released, so the buyer pays the new quote
			// on a new page.
			if (checked.kind == #purchase and EngineCanister.reserved(f.state) and f.reservation_expires_at != deliverBy(checked)) {
				return refuseAuthorized(checked, ?Api.NOT_ACCEPTING, "the reservation was moved to other nodes since its page opened");
			};
			switch (deliverBy(checked)) {
				case (?deadline) if (EngineCanister.reserved(f.state) and now() >= deadline) return refuseAuthorized(checked, null, "the reservation lapsed before the payment was taken");
				case null {};
			};
			// Buying the engine spends an approval's fee besides the transfer's
			// ([buyFor]): both are covered before anything is approved, or the
			// approval would spend what the purchase then lacks. A free page
			// takes nothing: it is bought as any payment, and waits for a
			// refill should the account be short.
			let needed = checked.cycles + (if (checked.kind == #purchase) purchaseApprovalFee() else 0);
			if (not Status.canCover(floatFiguresExcept(?orderId), needed)) {
				if (free) return #retry("the account cannot pay its cycles yet");
				log(#float_short, orderId # ": authorized, and the account cannot send its " # Nat.toText(checked.cycles) # " cycles; releasing the card");
				return refuseAuthorized(checked, ?Api.NOT_ACCEPTING, "the account cannot send its cycles");
			};
		};
		Map.add(capturing, Text.compare, orderId, checked.cycles);
		try {
			// The engine is bought before the card is charged: the cycles go
			// only to an engine whose nodes are free, and the card is charged
			// only for cycles that went.
			if (checked.kind == #purchase and bought == null) {
				let buy = await* buyFor(checked, ?EngineCanister.ledgerAccount(f.billing_account));
				switch (purchaseRefused(orderId, buy)) {
					case (?result) return result;
					case null {};
				};
			};
			let ?secured = orderService.get(orderId) else return #done;
			if (secured.state != #authorized) return #done;
			if (free) return await* captured(orderId, null);
			let #ok config = stripeConfig() else return #retry("stripe api key not configured");
			let ?intent = secured.stripe.payment_intent else return refuseOrReview(secured, null, "no payment intent to take");
			switch (await* Stripe.send(config, Stripe.capturePaymentIntent(secured, intent, attempt))) {
				case (#ok json) {
					let taken = readIntent(json);
					if (taken.paid) return await* captured(orderId, ?taken);
					#retry("the capture answered " # taken.status);
				};
				case (#err f) {
					if (Stripe.isTransient(f)) return #retry(Stripe.failureText(f));
					// Refused for its state: taken already (an answer lost on the
					// way), released, or lapsed. The intent says which.
					log(#stripe_refused, orderId # ": capture refused (" # Stripe.failureText(f) # "); reading the payment intent");
					switch (await* Stripe.send(config, Stripe.retrievePaymentIntent(intent))) {
						case (#ok json) {
							let read = readIntent(json);
							if (read.paid) return await* captured(orderId, ?read);
							let ?latest = orderService.get(orderId) else return #done;
							if (latest.state != #authorized) return #done;
							if (read.status == "canceled") {
								if (boughtBlock(orderId) != null) return refuseOrReview(latest, null, "its authorization was released on Stripe");
								log(#order, orderId # ": its authorization was released on Stripe; nothing taken");
								switch (transition(latest, #cancelled)) {
									case (?ended) codeSpent(ended);
									case null {};
								};
								return #done;
							};
							refuseOrReview(latest, null, "Stripe refused the capture: " # Stripe.failureText(f));
						};
						case (#err g) #retry(Stripe.failureText(g));
					};
				};
			};
		} finally Map.remove(capturing, Text.compare, orderId);
	};

	/// Whether a purchase in doubt is asked again, off `read`, the engine
	/// canister's answer for its engine just before: not while it cannot be
	/// read (`#wait`), nor once it names another subscription for the engine
	/// — reserved again since, a first request that never ran would buy the
	/// new reservation if asked again, so what the first did is left for a
	/// person (`#review`). Gone, it is asked: a request that never ran buys
	/// nothing there, and one that bought is answered so.
	func askAgain(order : Types.OrderRecord, read : EngineRead) : {
		#ask;
		#wait : Text;
		#review : Text;
	} {
		switch (read) {
			case (#unavailable reason) #wait(reason);
			case (#gone) #ask;
			case (#ok f) {
				if (f.subscription_id == order.target.subscription_id) return #ask;
				#review("its purchase was asked and never answered, and the engine canister now names subscription " # Nat.toText(f.subscription_id) # " for " # order.target.engine_id # ", not " # Nat.toText(order.target.subscription_id));
			};
		};
	};

	/// What an authorized purchase does with its engine canister's answer
	/// ([buyFor]): `null` when bought, its payment to be taken; else what the
	/// capture ends on — its card released when nothing was bought (its nodes
	/// another's, no reservation to buy, the account short), or asked again
	/// when nothing was answered. A free page has no card to release: it waits
	/// for a refill, until its reservation lapses.
	func purchaseRefused(orderId : Types.OrderId, buy : EngineCanister.Buy) : ?JobResult {
		let ?latest = orderService.get(orderId) else return ?#done;
		if (latest.state != #authorized) return ?#done;
		switch (buy) {
			case (#bought _) null;
			case (#taken nodes) ?refuseAuthorized(latest, ?Api.NODES_TAKEN, Nat.toText(nodes.size()) # " of its nodes are held for another");
			case (#ended reason) ?refuseAuthorized(latest, null, "the engine canister would not sell it: " # reason);
			case (#short reason) {
				if (latest.total_cents == 0) return ?#retry("the account cannot pay its cycles yet: " # reason);
				log(#float_short, orderId # ": authorized, and the account cannot pay its " # Nat.toText(latest.cycles) # " cycles (" # reason # "); releasing the card");
				?refuseAuthorized(latest, ?Api.NOT_ACCEPTING, "the account cannot send its cycles");
			};
			case (#unavailable reason) ?#retry(reason);
		};
	};

	/// An authorized order whose payment Stripe took (`p`), or a free one
	/// with nothing to take (`null`): paid, and its cycles sent as any
	/// payment's. One taken for another amount than its total is left for a
	/// person. The caller holds the order's claim.
	func captured(orderId : Types.OrderId, p : ?Payment) : async* JobResult {
		let ?current = orderService.get(orderId) else return #done;
		let withReceipt = switch (p) {
			case (?taken) ({
				current with receipt_url = switch (taken.receipt_url) {
					case (?u) ?u;
					case null current.receipt_url;
				};
				updated_at = now();
			});
			case null current;
		};
		let ?paid = transition(withReceipt, #paid) else return #done;
		log(#order, orderId # ": paid " # Nat.toText(switch (p) { case (?taken) taken.total_cents; case null 0 }) # " cents");
		// Refunded on Stripe before the processor knew it had the payment (a
		// capture whose answer was lost), its refund event handled or not yet:
		// nothing is sent, a person decides.
		let refundedOnStripe = switch (p) { case (?taken) taken.refunded_cents; case null 0 };
		if (Orders.refundedCents(paid) > 0 or refundedOnStripe > 0) {
			let reason = if (boughtBlock(orderId) != null) "refunded on Stripe after its engine was bought with its cycles" else "refunded on Stripe before its cycles were sent";
			log(#needs_review, orderId # " needs review: " # reason);
			flagForReview(paid, reason);
			return #done;
		};
		switch (p) {
			case (?taken) if (taken.total_cents != paid.total_cents) {
				let reason = "taken " # Nat.toText(taken.total_cents) # " cents, expected " # Nat.toText(paid.total_cents);
				log(#needs_review, orderId # " needs review: " # reason);
				flagForReview(paid, reason);
				return #done;
			};
			case null {};
		};
		if (paid.card_saved) ignore jobQueue.add(#setDefaultIfNone({ order_id = paid.id }), now(), 0);
		// Stripe makes no invoice for a payment it did not take at once: the
		// processor makes it now that it took it, as a record.
		let taken = switch (p) { case (?_) true; case null false };
		if ((taken or setupPage(paid)) and paid.stripe.invoice == null and Map.get(records, Text.compare, orderId) == null) {
			Map.add(records, Text.compare, orderId, { invoice = null; stage = #due; attempts = 0; updated_at = now() });
		};
		await* fundOrDefer(paid);
		#done;
	};

	/// An authorized order that will not take its payment: ended
	/// (`#cancelled`), its card released, its funding failed with `code`
	/// where the payer has something to do about it (`nodes_taken`,
	/// `not_accepting`). Nothing was charged.
	func refuseAuthorized(order : Types.OrderRecord, code : ?Text, reason : Text) : JobResult {
		log(#order, order.id # ": payment not taken: " # reason);
		let decline = switch (code) {
			case (?c) ?Declines.decline(c, null);
			case null order.decline;
		};
		switch (transition({ order with decline }, #cancelled)) {
			case (?ended) {
				releaseAuthorization(ended, null);
				codeSpent(ended);
			};
			case null {};
		};
		#done;
	};

	/// An authorized order that is no longer to be captured: its card is being
	/// released after its capture gave up (the release job is in the stable
	/// queue), or a person was left to settle it. Nothing captures it.
	func releasing(order : Types.OrderRecord) : Bool {
		order.review_reason != null or jobQueue.queuedFor(order.id, func k = switch (k) { case (#releaseAuthorization _) true; case _ false });
	};

	/// Release, in a job, the card authorized for an order that will not
	/// take it: on the payment intent the order records, or `intent`, read
	/// off its session. A free order authorized nothing.
	func releaseAuthorization(order : Types.OrderRecord, intent : ?Text) {
		if (order.stripe.payment_intent == null) switch (intent) {
			case (?pi) {
				put({
					order with stripe = { order.stripe with payment_intent = ?pi };
					updated_at = now();
				});
				orderService.refer(pi, order.id);
			};
			case null return;
		};
		if (jobQueue.queuedFor(order.id, func k = switch (k) { case (#releaseAuthorization _) true; case _ false })) return;
		ignore jobQueue.add(#releaseAuthorization({ order_id = order.id }), now(), 0);
	};

	/// How long the allowance a purchase gives the engine canister stands:
	/// long past the call it is given for, and no longer.
	transient let APPROVAL_NS : Nat = 3_600_000_000_000;

	/// The cycles ledger's fee when the processor has not read it yet.
	transient let FALLBACK_LEDGER_FEE : Nat = 100_000_000;

	/// Pay for an authorized purchase's engine before its card is charged:
	/// let the engine canister take the order's cycles and the ledger's fee
	/// (`icrc2_approve`, the spender's subaccount the order's memo), then
	/// `buyEngine`, which takes them into the engine's billing account and
	/// starts the engine only if its nodes are free, holding none meanwhile.
	/// The transfer carries the order's memo and its opening as its
	/// deduplication time, so a retry after a lost answer is answered what
	/// the first did. Bounded-wait: an engine canister that never answers
	/// holds nothing of the processor's. Bought, the funding is journaled
	/// settled at its block, so the delivery after the charge sends nothing
	/// again ([fundOrder]).
	/// What the approval [buyFor] gives the engine canister costs the
	/// account, on top of the purchase's cycles and its transfer's fee.
	func purchaseApprovalFee() : Nat = Nat.max(ledgerFee, FALLBACK_LEDGER_FEE);

	/// `to` is the engine's billing account as the engine canister names it;
	/// `null` when it may not name one any more (a purchase in doubt asked
	/// again, its engine perhaps gone), the account is derived from the
	/// subscription the answer names.
	func buyFor(order : Types.OrderRecord, to : ?Types.LedgerAccount) : async* EngineCanister.Buy {
		let #ok engine = engineCanisterId() else return #unavailable("engine canister not configured");
		let #ok l = ledger() else return #unavailable("cycles ledger not configured");
		let fee = purchaseApprovalFee();
		// A purchase in doubt is asked again before anything else: its first
		// request may have spent the allowance and the account, so a fresh
		// approval could be refused for an engine already bought. A first
		// request that never ran is answered `transfer_failed` (its allowance
		// lapsed) at worst, which settles the doubt; the next attempt
		// approves again.
		let inDoubt = Map.containsKey(buysInDoubt, Text.compare, order.id);
		if (not inDoubt) {
			let approved = try {
				await l.icrc2_approve({
					from_subaccount = null;
					spender = { owner = engine; subaccount = ?order.memo };
					amount = order.cycles + fee;
					expected_allowance = null;
					expires_at = ?Nat.toNat64(Int.abs(Time.now()) + APPROVAL_NS);
					fee = null;
					memo = null;
					created_at_time = null;
				});
			} catch (e) {
				return #unavailable("the cycles ledger could not be asked for the approval: " # Error.message(e));
			};
			switch (approved) {
				case (#Ok _) spentFromReading(fee);
				case (#Err(#InsufficientFunds { balance })) return #short("the account holds " # Nat.toText(balance) # " cycles");
				case (#Err e) return #unavailable("the cycles ledger refused the approval: " # debug_show (e));
			};
		};
		let args : EngineCanister.BuyEngineArgs = {
			engine_id = order.target.engine_id;
			amount = order.cycles;
			from_subaccount = null;
			spender_subaccount = ?order.memo;
			fee = null;
			memo = ?order.memo;
			created_at_time = ?Int64.toNat64(order.opened_at);
		};
		// Written before the call: an answer that never comes leaves it, so
		// the order is decided by the same request asked again, never refused
		// or released while its engine may be bought.
		if (not Map.containsKey(buysInDoubt, Text.compare, order.id)) Map.add(buysInDoubt, Text.compare, order.id, now());
		let answer = try {
			await (with timeout = EngineCanister.TICK_TIMEOUT_SECONDS) EngineCanister.at(engine).buyEngine(args);
		} catch (e) {
			log(#engine_canister_failed, order.id # ": the purchase of " # order.target.engine_id # " was not answered: " # Error.message(e));
			return #unavailable("the engine canister could not be asked to sell the engine: " # Error.message(e));
		};
		// Answered for good: no longer in doubt. Anything else is asked again
		// as it was.
		if (EngineCanister.decided(answer)) Map.remove(buysInDoubt, Text.compare, order.id);
		switch (answer) {
			case (#bought { subscription_id; block }) {
				if (journal.forOrder(order.id) == null) {
					let account = switch (to) {
						case (?a) a;
						case null EngineCanister.ledgerAccount(EngineCanister.billingAccount(engine, subscription_id));
					};
					let intent = journal.create(#funding({ order_id = order.id }), account, order.cycles, order.memo, now());
					journal.put({ intent with attempts = 1; fee = ?fee; state = #settled({ block }) });
				};
				log(#order, order.id # ": bought " # order.target.engine_id # " with " # Nat.toText(order.cycles) # " cycles at block " # Nat.toText(block));
			};
			case _ {};
		};
		EngineCanister.buyOf(answer);
	};

	/// The block an authorized purchase's cycles landed at, bought from the
	/// engine canister before its payment was taken ([buyFor]).
	func boughtBlock(orderId : Types.OrderId) : ?Nat {
		switch (journal.forOrder(orderId)) {
			case (?{ state = #settled { block } }) ?block;
			case _ null;
		};
	};

	/// [refuseAuthorized], unless the order's cycles were bought already: the
	/// engine is built on them, so a payment then not taken is left for a
	/// person, who takes it another way or ends the engine.
	func refuseOrReview(order : Types.OrderRecord, code : ?Text, reason : Text) : JobResult {
		switch (boughtBlock(order.id)) {
			case (?block) {
				let why = "its cycles were delivered at block " # Nat.toText(block) # " and its payment was not taken: " # reason;
				log(#needs_review, order.id # " needs review: " # why);
				flagForReview(order, why);
				#done;
			};
			case null refuseAuthorized(order, code, reason);
		};
	};

	/// Take what left the processor's account off its balance reading, until
	/// the next read.
	func spentFromReading(cycles : Nat) {
		switch (balanceReading) {
			case (?r) balanceReading := ?{
				r with balance = if (r.balance > cycles) Nat.sub(r.balance, cycles) else 0
			};
			case null {};
		};
	};

	/// Release the card authorized for an order that ended without taking
	/// it (`releaseAuthorization`): Stripe cancels the payment intent, and
	/// the payer's bank lets the hold go. A cancel refused is read back:
	/// released already is done; taken already is a payment that landed
	/// late; anything else is read again while the order is authorized, and
	/// left for a person once it ended. The caller holds the order's claim.
	func releaseClaimed(orderId : Types.OrderId, attempt : Nat) : async* JobResult {
		let ?order = orderService.get(orderId) else return #done;
		// An authorized order whose capture gave up is released before it is
		// ended: it ends refused once Stripe confirms the release.
		let pending = order.state == #authorized;
		if (not endedUnpaid(order.state) and not pending) return #done;
		let ?intent = order.stripe.payment_intent else return #done;
		let #ok config = stripeConfig() else return #retry("stripe api key not configured");
		let released = func() {
			let ?current = orderService.get(orderId) else return;
			if (current.state == #authorized) ignore refuseAuthorized(current, ?Api.NOT_ACCEPTING, "its payment could not be taken, and its card is released");
		};
		switch (await* Stripe.send(config, Stripe.cancelPaymentIntent(order, intent, attempt))) {
			case (#ok _) {
				log(#order, orderId # ": its card authorization is released");
				released();
				#done;
			};
			case (#err f) {
				if (Stripe.isTransient(f)) return #retry(Stripe.failureText(f));
				switch (await* Stripe.send(config, Stripe.retrievePaymentIntent(intent))) {
					case (#ok json) {
						let read = readIntent(json);
						if (read.status == "canceled") {
							released();
							return #done;
						};
						// Taken after all while the order still waited on it.
						if (read.paid and pending) return await* captured(orderId, ?read);
						// Taken before the processor released it (a capture whose
						// answer was lost): a payment on an ended order, delivered or
						// refunded as any is.
						if (read.paid) {
							let ?current = orderService.get(orderId) else return #done;
							if (Orders.refundedCents(current) > 0 or read.refunded_cents > 0) {
								let reason = "taken although released, and refunded on Stripe since";
								log(#needs_review, orderId # " needs review: " # reason);
								// Through paid, as `captured` does: review takes a paid
								// order, and the funding reads it as on its way.
								switch (transition(current, #paid)) {
									case (?paid) flagForReview(paid, reason);
									case null flagForReview(current, reason);
								};
								return #failed(reason);
							};
							// The intent's amount is the page's total after its code:
							// checked against the subtotal and discount the
							// authorization was checked on.
							await* applyPaymentClaimed(current, { read with gross_cents = current.price_cents + current.fee_cents; discount_cents = current.discount_cents });
							return #done;
						};
						let reason = "Stripe did not release the authorization (" # Stripe.failureText(f) # "); its payment intent reads " # read.status;
						log(#stripe_refused, orderId # ": " # reason);
						// Still authorized, review cannot hold it and nothing else
						// would end it: read again until Stripe cancels it (the
						// authorization lapses) or takes it.
						if (pending) return #retry(reason);
						switch (orderService.get(orderId)) {
							case (?current) flagForReview(current, reason);
							case null {};
						};
						#failed(reason);
					};
					case (#err g) #retry(Stripe.failureText(g));
				};
			};
		};
	};

	/// Keep the payer's email in step with the latest seen, so a payer with
	/// several orders reads the same on each and `forgetPayerEmail` has one
	/// place to clear. Never unset by a read that says nothing.
	func rememberPayerEmail(payer : Principal, email : ?Text) {
		let ?e = email else return;
		let ?known = Map.get(payers, Principal.compare, payer) else return;
		if (known.email == ?e) return;
		Map.add(payers, Principal.compare, payer, { known with email = ?e; updated_at = now() });
	};

	// --- funding ---------------------------------------------------------------------------

	/// The engine as the engine canister answers for it now. `#unavailable`
	/// is not `#gone`: the canister could not be asked, so nothing is known.
	type EngineRead = {
		#ok : EngineCanister.EngineFunding;
		/// Never made, or ended: what a payment landing late is refunded for.
		#gone;
		#unavailable : Text;
	};

	/// The engine as the engine canister answers for it, with `who`'s role on
	/// it when one is named.
	func engineFunding(engineId : Types.EngineId, who : ?Principal) : async* EngineRead {
		await* readEngineFunding(engineId, who, null);
	};

	/// The engine as `engineFunding` reads it, waiting at most `timeout`
	/// seconds when one is named: a capture holds its order's claim across
	/// the read, so an engine canister that does not answer must leave it to
	/// a retry rather than hold the claim.
	func readEngineFunding(engineId : Types.EngineId, who : ?Principal, timeout : ?Nat32) : async* EngineRead {
		let #ok engine = engineCanisterId() else return #unavailable("engine canister not configured");
		let args = { engine_id = engineId; principal = who };
		try {
			let answer = switch (timeout) {
				case (?seconds) await (with timeout = seconds) EngineCanister.at(engine).getEngineFunding(args);
				case null await EngineCanister.at(engine).getEngineFunding(args);
			};
			switch (answer) {
				case (#ok f) #ok(f);
				case (#err(?#NotFound)) #gone;
				case (#err _) #unavailable("the engine canister refused to answer for " # engineId);
			};
		} catch (e) {
			#unavailable("the engine canister could not be asked: " # Error.message(e));
		};
	};

	func fundOrDefer(order : Types.OrderRecord) : async* () {
		switch (await* fundOrder(order)) {
			case (#done) {};
			case (#deferred reason) {
				log(#funding_deferred, order.id # ": funding deferred: " # reason);
				let kind : Jobs.Kind = #fundOrder({ order_id = order.id });
				ignore jobQueue.add(kind, now(), Jobs.backoffSeconds(kind, 0));
			};
		};
	};

	type Funding = { #done; #deferred : Text };

	/// When a purchase's reservation lapses: past it, its cycles can no longer
	/// make the engine, and the payment is refunded instead (§3.5).
	func deliverBy(order : Types.OrderRecord) : ?Types.Timestamp {
		switch (order.kind, order.request) {
			case (#purchase, #page args) args.expires_at;
			case _ null;
		};
	};

	/// Whether the reservation a purchase was opened for has ended: the engine
	/// canister knows its subscription no more (lapsed or cancelled, `#gone`),
	/// is deleting it, or names another under the engine's id. `false` when
	/// the engine canister cannot be asked (`#unavailable`).
	func reservationEnded(order : Types.OrderRecord) : async* Bool {
		// Bounded: the confirmation pass waits on it, and every other open
		// order, the balance and the capture sweep wait on the pass.
		switch (await* readEngineFunding(order.target.engine_id, null, ?EngineCanister.TICK_TIMEOUT_SECONDS)) {
			case (#gone) true;
			case (#unavailable _) false;
			case (#ok f) EngineCanister.ending(f.state) or f.subscription_id != order.target.subscription_id;
		};
	};

	/// Journal the order's transfer and send it, to the billing account the
	/// engine canister names for the engine now — never to one anyone passed
	/// in (§3.2) — and only while the engine can still take the cycles: one
	/// gone, being deleted, or a reservation that lapsed before the cycles
	/// could land is refunded instead. The caller holds the claim.
	func fundOrder(order : Types.OrderRecord) : async* Funding {
		if (order.cycles == 0) {
			ignore transition(order, #funded);
			return #done;
		};
		switch (journal.forOrder(order.id)) {
			case (?intent) {
				switch (intent.state) {
					// Bought before its payment was taken ([buyFor]): the cycles
					// are on the engine's account already, and are not sent again.
					case (#settled { block }) {
						switch (onSettled(intent, block)) {
							case (?subscriptionId) ignore tickEngine<system>(subscriptionId, { again = true });
							case null {};
						};
					};
					case _ ignore await* settle(intent);
				};
				return #done;
			};
			case null {};
		};
		let read = await* engineFunding(order.target.engine_id, null);
		// Read again: the engine's read awaited, and a refund recorded or an
		// email forgotten meanwhile is kept. Every step below works on the
		// order as stored now, and only while it is paid.
		let ?stored = orderService.get(order.id) else return #done;
		if (stored.state != #paid) return #done;
		await* fundRead(stored, read);
	};

	/// The rest of [fundOrder], off `read`, the engine canister's answer for
	/// the paid `order`'s engine, the order as stored after it.
	func fundRead(order : Types.OrderRecord, read : EngineRead) : async* Funding {
		// A purchase asked with no answer may be bought, its cycles on the
		// engine's account whatever the engine reads now: the same request is
		// asked again before anything is sent or refunded off the read.
		// Bought, it is funded at the purchase's block; decided with nothing
		// bought, it goes on as one never asked.
		if (order.kind == #purchase and Map.containsKey(buysInDoubt, Text.compare, order.id)) {
			switch (askAgain(order, read)) {
				case (#ask) {};
				case (#wait reason) return #deferred(reason);
				case (#review reason) {
					log(#needs_review, order.id # " needs review: " # reason);
					flagForReview(order, reason);
					return #done;
				};
			};
			let buy = await* buyFor(order, null);
			let ?latest = orderService.get(order.id) else return #done;
			let paid = latest.state == #paid;
			switch (buy) {
				case (#bought block) {
					let ?intent = journal.forOrder(order.id) else return #done;
					if (paid) switch (onSettled(intent, block)) {
						case (?subscriptionId) ignore tickEngine<system>(subscriptionId, { again = true });
						case null {};
					} else {
						let reason = "its engine was bought with its cycles at block " # Nat.toText(block) # " while it was " # debug_show (latest.state);
						log(#needs_review, order.id # " needs review: " # reason);
						flagForReview(latest, reason);
					};
					return #done;
				};
				case (#unavailable reason) return #deferred(reason);
				case (#taken _) {
					// A refund recorded meanwhile ends it here: nothing is sent.
					if (not paid) return #done;
					return undeliverable(latest, "its nodes were taken before its cycles could be delivered");
				};
				case (#ended _ or #short _) {
					if (not paid) return #done;
					// Decided with nothing bought, so no longer in doubt: funded
					// from the top as one never asked, off the order as stored now
					// and a read of the engine taken after the ask.
					if (Map.containsKey(buysInDoubt, Text.compare, order.id)) return #deferred("its purchase is still in doubt");
					return await* fundOrder(latest);
				};
			};
		};
		let f = switch (read) {
			case (#unavailable reason) return #deferred(reason);
			case (#gone) return undeliverable(order, "the engine is gone from the engine canister");
			case (#ok f) f;
		};
		if (EngineCanister.ending(f.state)) return undeliverable(order, "the engine is being deleted");
		if (f.subscription_id != order.target.subscription_id) {
			flagForReview(order, "the engine canister names subscription " # Nat.toText(f.subscription_id) # " for " # order.target.engine_id # ", not " # Nat.toText(order.target.subscription_id));
			return #done;
		};
		switch (deliverBy(order)) {
			case (?deadline) if (EngineCanister.reserved(f.state) and now() >= deadline) return undeliverable(order, "the reservation lapsed before the cycles could be delivered");
			case null {};
		};
		// A page held nothing of the float while it was unpaid, so its payment
		// can find the account short. It waits for a refill, sent again by its
		// job, and a purchase whose reservation lapses meanwhile is refunded by
		// the check above. A purchase bought here pays an approval's fee too,
		// unless one in doubt is asked again on the allowance it already gave.
		let buying = order.kind == #purchase and EngineCanister.reserved(f.state);
		let approval = if (buying and not Map.containsKey(buysInDoubt, Text.compare, order.id)) purchaseApprovalFee() else 0;
		if (not Status.canSend(statusFigures(), order.cycles + approval)) {
			log(#float_short, order.id # ": paid, and the account cannot send its " # Nat.toText(order.cycles) # " cycles yet; waiting for a refill");
			return #deferred("the account is short of the order's cycles");
		};
		// A purchase whose payment was taken before it was bought (a page that
		// took the money at once, opened before pages only authorized) is
		// bought as an authorized one is ([buyFor]), since quotes hold no
		// node: its cycles go only to an engine whose nodes are free, and the
		// payment goes back otherwise.
		if (buying) {
			let buy = await* buyFor(order, ?EngineCanister.ledgerAccount(f.billing_account));
			let ?latest = orderService.get(order.id) else return #done;
			switch (buy) {
				case (#bought block) {
					let ?intent = journal.forOrder(order.id) else return #done;
					if (latest.state == #paid) switch (onSettled(intent, block)) {
						case (?subscriptionId) ignore tickEngine<system>(subscriptionId, { again = true });
						case null {};
					};
					return #done;
				};
				case (#taken _) {
					if (latest.state != #paid) return #done;
					return undeliverable(latest, "its nodes were taken before its cycles could be delivered");
				};
				// No reservation to buy any more, since the read above: the next
				// attempt reads the engine again, refunding one gone and funding
				// one that started.
				case (#ended reason) return #deferred(reason);
				case (#short reason) return #deferred(reason);
				case (#unavailable reason) return #deferred(reason);
			};
		};
		let intent = journal.create(#funding({ order_id = order.id }), EngineCanister.ledgerAccount(f.billing_account), order.cycles, order.memo, now());
		ignore await* settle(intent);
		#done;
	};

	/// A paid order whose cycles cannot be delivered: refunded.
	func undeliverable(order : Types.OrderRecord, reason : Text) : Funding {
		log(#undeliverable, order.id # ": " # reason # "; refunding");
		switch (transition(order, #undeliverable)) {
			case (?ended) {
				ordersUndeliverable += 1;
				// A page a code made free charged nothing to refund.
				if (order.total_cents > 0) ignore jobQueue.add(#refund({ order_id = order.id }), now(), 0);
				codeSpent(ended);
			};
			case null {};
		};
		#done;
	};

	/// Send a journaled transfer and fold the ledger's answer back. The
	/// transfer is sent as written, every time; `BadFee` gets one more send
	/// with the fee the ledger named.
	func settle(intentValue : Types.Intent) : async* Journal.Effect {
		let #ok l = ledger() else return #needsReview("cycles ledger not configured");
		var intent : Types.Intent = { intentValue with state = #inFlight };
		journal.put(intent);
		var rounds = 0;
		loop {
			rounds += 1;
			let outcome : Journal.Outcome = try {
				switch (await l.icrc1_transfer(Journal.transferArgs(intent))) {
					case (#Ok block) #ok(block);
					case (#Err e) #err(e);
				};
			} catch (e) {
				#rejected(Error.message(e));
			};
			let (next, effect) = Journal.apply(intent, outcome);
			intent := next;
			journal.put(intent);
			switch (effect) {
				case (#settled block) {
					switch (onSettled(intent, block)) {
						case (?subscriptionId) ignore tickEngine<system>(subscriptionId, { again = true });
						case null {};
					};
					return effect;
				};
				case (#retryNow) if (rounds < 2) {} else return #needsReview("BadFee twice");
				case (#retryLater reason) {
					let kind : Jobs.Kind = #transfer({ intent_id = intent.id });
					ignore jobQueue.add(kind, now(), Jobs.backoffSeconds(kind, intent.attempts));
					return #retryLater(reason);
				};
				case (#held reason) {
					log(#transfer_held, "intent " # Nat.toText(intent.id) # " held: " # reason);
					return #held(reason);
				};
				case (#needsReview reason) {
					markIntentOrderForReview(intent, reason);
					return #needsReview(reason);
				};
			};
		};
	};

	/// A transfer the journal gave up on: the order it was funding goes to
	/// review, so a person sees it beside the money. A withdrawal funds no
	/// order — the intent itself is left in `needsReview` for the log.
	func markIntentOrderForReview(intent : Types.Intent, reason : Text) {
		switch (intent.kind) {
			case (#funding { order_id }) switch (orderService.get(order_id)) {
				case (?order) flagForReview(order, reason);
				case null {};
			};
			case (#withdrawal) log(#needs_review, "withdrawal intent " # Nat.toText(intent.id) # " needs a person: " # reason);
		};
	};

	/// A transfer landed: the balance reading moves by what left, and a
	/// funding's order is funded and its delivery stamped for the top-up
	/// guard. A withdrawal has only the money to record. Answers the
	/// subscription a funding's cycles landed on, for its tick.
	func onSettled(intent : Types.Intent, block : Nat) : ?Types.SubscriptionId {
		switch (balanceReading) {
			case (?r) {
				// A transfer sent without a fee paid the ledger's: leaving it out
				// would let the reading over-promise one fee per transfer until
				// the next read, and `canSend` would pass a payment it cannot send.
				let spent = intent.amount + (switch (intent.fee) { case (?f) f; case null ledgerFee });
				balanceReading := ?{ r with balance = if (r.balance > spent) r.balance - spent else 0 };
			};
			case null {};
		};
		let #funding { order_id } = intent.kind else {
			log(#withdrawal, "withdrew " # Nat.toText(intent.amount) # " cycles at block " # Nat.toText(block));
			return null;
		};
		let ?order = orderService.get(order_id) else return null;
		Map.add(deliveries, Nat.compare, order.target.subscription_id, now());
		let ?funded = transition({ order with funded_block = ?block; funded_at = ?now() }, #funded) else return ?order.target.subscription_id;
		log(#order, order_id # " funded subscription " # Nat.toText(funded.target.subscription_id) # " with " # Nat.toText(funded.cycles) # " cycles at block " # Nat.toText(block));
		// The top-up the page asked for, set as `setTopup` would for its payer.
		switch (Map.get(fundTopups, Text.compare, order_id)) {
			case (?settings) {
				Map.remove(fundTopups, Text.compare, order_id);
				let engineId = funded.target.engine_id;
				let previous = Map.get(topups, Text.compare, engineId);
				let record = Topups.record(engineId, funded.payer, settings, previous, now());
				Map.add(topups, Text.compare, engineId, record);
				closeUnwanted(previous, record);
				log(#topup, "top-up of " # engineId # " set by " # order_id # (if (record.enabled) ": on" else ": off"));
			};
			case null {};
		};
		// Nothing of the engine's top-up is failing once a funding of it paid:
		// a top-up, or funds its owner added, unless another attempt is still
		// open (a charge under way, an invoice waiting on its owner), whose
		// outcome is still to show.
		switch (Map.get(topups, Text.compare, funded.target.engine_id)) {
			case (?r) {
				let attemptInProgress = switch (r.last_order) {
					case (?id) id != order_id and (
						switch (orderService.get(id)) {
							case (?o) progressOf(o) != #none;
							case null false;
						}
					);
					case null false;
				};
				Map.add(topups, Text.compare, r.engine_id, { Topups.paid(r, order_id, funded.kind == #topup, attemptInProgress) with updated_at = now() });
			};
			case null {};
		};
		// A charge paid by a payment intent alone, before invoices, gets its
		// invoice after it, as a record; a page's and an invoice charge's
		// Stripe made, but for a page whose card was only authorized, queued
		// when its payment was taken (`captured`).
		switch (funded.request) {
			case (#charge _) if (funded.stripe.invoice == null and Map.get(records, Text.compare, order_id) == null) {
				Map.add(records, Text.compare, order_id, { invoice = null; stage = #due; attempts = 0; updated_at = now() });
			};
			// A setup page made no invoice: its record applies its code.
			case (#page _) if (setupPage(funded) and funded.stripe.invoice == null and Map.get(records, Text.compare, order_id) == null) {
				Map.add(records, Text.compare, order_id, { invoice = null; stage = #due; attempts = 0; updated_at = now() });
			};
		};
		?funded.target.subscription_id;
	};

	/// Ask the engine canister to step the subscription a delivery just landed
	/// on (`tickSubscription`), so a reserved engine starts and a deposit
	/// shows at once rather than at its next pass, which picks it up all the
	/// same: the backend reads the engine canister by query only. Best effort,
	/// once a delivery: a bounded-wait call, whose refusal (an engine canister
	/// that does not take ticks from the processor) or failure is only logged.
	/// Two deliveries to an engine less than a minute apart (a purchase, then
	/// funds added at once) meet the engine canister's once-a-minute limit for
	/// a caller that does not manage the engine: that tick is asked again once
	/// the minute is up (`again`), so the deposit shows within a minute rather
	/// than at the canister's next pass.
	func tickEngine<system>(subscriptionId : Types.SubscriptionId, { again : Bool }) : async () {
		let #ok engine = engineCanisterId() else return;
		let what = "subscription " # Nat.toText(subscriptionId) # ": ";
		try {
			switch (await (with timeout = EngineCanister.TICK_TIMEOUT_SECONDS) EngineCanister.at(engine).tickSubscription(subscriptionId)) {
				case (#ok _) {};
				case (#err e) {
					if (again and EngineCanister.tooSoon(e)) {
						ignore Timer.setTimer<system>(
							#seconds(EngineCanister.TICK_RETRY_SECONDS),
							func() : async () { await tickEngine(subscriptionId, { again = false }) }
						);
					} else log(#tick_refused, what # "the engine canister refused the tick: " # debug_show (e));
				};
			};
		} catch (e) {
			log(#engine_canister_failed, what # "the tick failed: " # Error.message(e));
		};
	};

	// --- record invoices -------------------------------------------------------------------

	/// Record invoices worked on a worker tick, at most: three calls each.
	transient let RECORDS_A_TICK : Nat = 5;
	/// Failed tries of one record before it is left, with Stripe's answer.
	transient let RECORD_ATTEMPTS : Nat = 10;
	transient var recordsRunning = false;

	func recordsDue() : Nat {
		var due = 0;
		for (r in Map.values(records)) {
			switch (r.stage) {
				case (#paid or #failed _) {};
				case _ due += 1;
			};
		};
		due;
	};

	/// Make the invoice of each charge whose cycles were sent, and of each
	/// authorized page whose payment was taken, as a record (slim payments
	/// §12): a draft, its line (and a page's discount below it), marked paid
	/// out of band. It never takes money, so a failure only leaves the
	/// document late, and the next tick goes on where this one stopped.
	func recordsPass() : async* () {
		if (recordsRunning) return;
		let #ok config = stripeConfig() else return;
		let #ok processor = processorId() else return;
		recordsRunning := true;
		try {
			// The ids first: the pass awaits, and the store is not walked
			// across an await.
			let due = List.empty<Types.OrderId>();
			label pick for ((id, r) in Map.entries(records)) {
				if (List.size(due) >= RECORDS_A_TICK) break pick;
				switch (r.stage) {
					case (#paid or #failed _) {};
					case _ List.add(due, id);
				};
			};
			for (id in List.values(due)) await* recordOne(config, processor, id);
		} finally recordsRunning := false;
	};

	func recordOne(config : Stripe.Config, processor : Text, orderId : Types.OrderId) : async* () {
		let ?order = orderService.get(orderId) else {
			Map.remove(records, Text.compare, orderId);
			return;
		};
		// Refunded in full before its record was made (a purchase whose
		// cycles could not be sent): there is no payment left to invoice.
		if (order.total_cents > 0 and Orders.refundedCents(order) >= order.total_cents) {
			Map.remove(records, Text.compare, orderId);
			return;
		};
		let description = switch (order.request) {
			case (#charge args) chargeDescription(order, args);
			case (#page args) describedWithFee(order, args.description);
		};
		// A page's code: what it took off is a line of its own, so the record
		// comes to what the payment took.
		let subtotal = order.price_cents + order.fee_cents;
		// A setup page's record applies the code itself instead, so that
		// Stripe counts its redemption; Checkout in setup mode applied none.
		let setupCode = if (setupPage(order)) order.promotion_code_id else null;
		let discount : Nat = if (setupCode != null) 0 else if (subtotal > order.total_cents) subtotal - order.total_cents else 0;
		let ?customer = order.stripe.customer else return leaveRecord(orderId, "the order has no customer");
		if (not claim(orderId)) return;
		try {
			label steps loop {
				let ?r = Map.get(records, Text.compare, orderId) else return;
				let request = switch (r.stage, r.invoice) {
					case (#due, _) Stripe.createRecordInvoice(order, processor, customer, description, setupCode);
					case (#created, ?invoice) Stripe.createRecordLine(order, processor, invoice, customer, description);
					case (#lined, ?invoice) Stripe.payRecordOutOfBand(order, invoice);
					case ((#paid or #failed _), _) return;
					case (_, null) return leaveRecord(orderId, "no invoice id");
				};
				var answer = await* sendRounds(config, request);
				switch (answer, r.stage, r.invoice) {
					case (#ok _, #created, ?invoice) if (discount > 0) {
						answer := await* sendRounds(config, Stripe.createRecordDiscountLine(order, processor, invoice, customer, discount));
					};
					case _ {};
				};
				switch (answer) {
					case (#ok json) {
						let next = switch (r.stage) {
							case (#due) {
								let ?id = Json.text(json, ["id"]) else return leaveRecord(orderId, "an invoice without an id");
								{ r with invoice = ?id; stage = #created; attempts = 0; updated_at = now() };
							};
							case (#created) ({ r with stage = #lined; attempts = 0; updated_at = now() });
							case _ {
								switch (orderService.get(orderId)) {
									case (?current) put({
										current with invoice_url = Json.text(json, ["hosted_invoice_url"]);
										updated_at = now();
									});
									case null {};
								};
								log(#order, orderId # ": its invoice is made, paid out of band");
								{ r with stage = #paid; attempts = 0; updated_at = now() };
							};
						};
						Map.add(records, Text.compare, orderId, next);
					};
					case (#err f) {
						let attempts = r.attempts + 1;
						if (attempts >= RECORD_ATTEMPTS) return leaveRecord(orderId, Stripe.failureText(f));
						Map.add(records, Text.compare, orderId, { r with attempts; updated_at = now() });
						return;
					};
				};
			};
		} finally release(orderId);
	};

	/// A record invoice that will not be made: left, with why, for the log.
	func leaveRecord(orderId : Types.OrderId, reason : Text) {
		let ?r = Map.get(records, Text.compare, orderId) else return;
		Map.add(records, Text.compare, orderId, { r with stage = #failed(reason); updated_at = now() });
		log(#record_invoice_failed, orderId # ": its invoice was not made: " # reason);
	};

	// --- promotion codes used up by orders that did not deliver ------------------------------

	/// Replacements worked on a worker tick, at most: two calls each.
	transient let REPLACEMENTS_A_TICK : Nat = 5;
	/// Failed tries of one replacement before it is left, with Stripe's answer.
	transient let REPLACEMENT_ATTEMPTS : Nat = 10;
	transient var replacementsRunning = false;

	/// An order that applied a promotion code and then delivered nothing
	/// (refused before its payment was taken, or refunded after): Stripe
	/// redeemed the code when the page completed and will not again if it was
	/// single-use. Queued for `replacementsPass`, which reads the code and,
	/// used up, issues the payer one of their own; the code they typed then
	/// stands for it (`replacementFor`). A page that never completed redeemed
	/// nothing and never comes here, nor does a setup page.
	func codeSpent(order : Types.OrderRecord) {
		// A setup page redeems its code only on the record its delivery makes,
		// and a free order is never refunded: one that delivered nothing used
		// nothing up. A free page made before setup pages was a payment page
		// that redeemed its code at Checkout, and has Checkout's invoice.
		if (setupPage(order) and order.stripe.invoice == null) return;
		let ?replaced = order.promotion_code_id else return;
		let #page args = order.request else return;
		let ?typed = trimmedCode(args.promotion_code) else return;
		let ?customer = order.stripe.customer else return;
		if (Map.get(codeReplacements, Text.compare, order.id) != null) return;
		Map.add(
			codeReplacements,
			Text.compare,
			order.id,
			{
				order_id = order.id;
				payer = order.payer;
				customer;
				code = originalCode(order.payer, typed);
				replaced;
				stage = #due;
				attempts = 0;
				created_at = now();
				updated_at = now();
			}
		);
		log(#order, order.id # ": its promotion code is checked for a replacement");
	};

	/// The code a payer first typed, when `typed` is a replacement issued to
	/// them: a replacement used up in turn is replaced under the same code.
	func originalCode(payer : Principal, typed : Text) : Text {
		let upper = Text.toUpper(typed);
		for (r in Map.values(codeReplacements)) {
			if (r.payer == payer) switch (r.stage) {
				case (#issued { promotion_code }) if (Text.toUpper(promotion_code) == upper) return r.code;
				case _ {};
			};
		};
		upper;
	};

	/// The newest replacement issued to `payer` for the code they typed, if
	/// any: what a quote or a page for them prices and applies instead.
	func replacementFor(payer : Principal, typed : Text) : ?(Text, AuthorizePaymentsAgain.V1CodeReplacement) {
		let upper = Text.toUpper(typed);
		var found : ?(Text, AuthorizePaymentsAgain.V1CodeReplacement) = null;
		for (r in Map.values(codeReplacements)) {
			if (r.payer == payer and r.code == upper) switch (r.stage, found) {
				case (#issued { promotion_code }, null) found := ?(promotion_code, r);
				case (#issued { promotion_code }, ?(_, best)) if (r.created_at > best.created_at) found := ?(promotion_code, r);
				case _ {};
			};
		};
		found;
	};

	/// The code to price and apply for what `payer` typed: their replacement
	/// when there is one, else what they typed.
	func codeFor(payer : Principal, code : ?Text) : ?Text {
		let ?typed = code else return null;
		switch (replacementFor(payer, typed)) {
			case (?(replacement, _)) ?replacement;
			case null ?typed;
		};
	};

	/// A replacement still due for what `payer` typed, issued now rather than
	/// at the next tick: they may be back on the builder within seconds.
	func replaceDueFor(payer : Principal, code : ?Text) : async* () {
		let ?typed = code else return;
		let upper = Text.toUpper(typed);
		let #ok config = stripeConfig() else return;
		let #ok processor = processorId() else return;
		let due = List.empty<Types.OrderId>();
		for (r in Map.values(codeReplacements)) {
			if (r.payer == payer and r.code == upper and r.stage == #due) List.add(due, r.order_id);
		};
		for (id in List.values(due)) await* replaceOne(config, processor, id);
	};

	func replacementsPass() : async* () {
		if (replacementsRunning) return;
		let #ok config = stripeConfig() else return;
		let #ok processor = processorId() else return;
		replacementsRunning := true;
		try {
			let due = List.empty<Types.OrderId>();
			label pick for ((id, r) in Map.entries(codeReplacements)) {
				if (List.size(due) >= REPLACEMENTS_A_TICK) break pick;
				if (r.stage == #due) List.add(due, id);
			};
			for (id in List.values(due)) await* replaceOne(config, processor, id);
		} finally replacementsRunning := false;
	};

	/// Read the used code; still redeemable, nothing to do; used up, issue
	/// the payer one of their own for its coupon, priced at once from the
	/// answer. Each step is keyed by the order, so a retry is the same code.
	func replaceOne(config : Stripe.Config, processor : Text, orderId : Types.OrderId) : async* () {
		let ?r = Map.get(codeReplacements, Text.compare, orderId) else return;
		if (r.stage != #due) return;
		let ?order = orderService.get(orderId) else return leaveReplacement(orderId, "the order is gone");
		let key = "replace:" # orderId;
		if (not claim(key)) return;
		try {
			let read = await* sendRounds(config, Stripe.retrievePromotionCode(r.replaced));
			let json = switch (read) {
				case (#ok json) json;
				case (#err f) return failedReplacement(orderId, f);
			};
			if (Stripe.promotionCodeActive(json)) {
				Map.add(codeReplacements, Text.compare, orderId, { r with stage = #notNeeded; attempts = 0; updated_at = now() });
				log(#order, orderId # ": its promotion code can still be redeemed; nothing to replace");
				return;
			};
			let ?coupon = Stripe.promotionCodeCoupon(json) else return leaveReplacement(orderId, "the code names no coupon");
			let restrictions = Stripe.promotionCodeRestrictions(json);
			// A code past its own expiry could not have been used again: its
			// replacement would not be either.
			switch (restrictions.expires_at) {
				case (?at) if (at <= nowSeconds()) {
					Map.add(codeReplacements, Text.compare, orderId, { r with stage = #notNeeded; attempts = 0; updated_at = now() });
					log(#order, orderId # ": its promotion code has expired since; nothing to replace");
					return;
				};
				case _ {};
			};
			let made = switch (await* sendRounds(config, Stripe.createReplacementCode(order, processor, r.customer, coupon, r.replaced, restrictions))) {
				case (#ok made) made;
				case (#err f) return failedReplacement(orderId, f);
			};
			let ?id = Json.text(made, ["id"]) else return leaveReplacement(orderId, "a code without an id");
			let ?text = Json.text(made, ["code"]) else return leaveReplacement(orderId, "a code without its text");
			Map.add(codeReplacements, Text.compare, orderId, { r with stage = #issued({ promotion_code_id = id; promotion_code = text }); attempts = 0; updated_at = now() });
			// Priced at once: the page asks Stripe nothing more about it, and
			// `quote` reads it off the catalogue.
			let found = Stripe.promotionCodeOfObject(made);
			Map.add(promotionCache, Text.compare, text, (now(), found));
			if (catalogueReadAt != null) catalogued(text, found);
			log(#order, orderId # ": its used promotion code is replaced by " # id # " for the payer");
		} finally release(key);
	};

	func failedReplacement(orderId : Types.OrderId, f : Stripe.Failure) {
		let ?r = Map.get(codeReplacements, Text.compare, orderId) else return;
		let attempts = r.attempts + 1;
		if (not Stripe.isTransient(f) or attempts >= REPLACEMENT_ATTEMPTS) return leaveReplacement(orderId, Stripe.failureText(f));
		Map.add(codeReplacements, Text.compare, orderId, { r with attempts; updated_at = now() });
	};

	/// A replacement that will not be issued: left, with why, for a person to
	/// issue by hand.
	func leaveReplacement(orderId : Types.OrderId, reason : Text) {
		let ?r = Map.get(codeReplacements, Text.compare, orderId) else return;
		Map.add(codeReplacements, Text.compare, orderId, { r with stage = #failed(reason); updated_at = now() });
		log(#needs_review, orderId # ": its used promotion code was not replaced: " # reason);
	};

	// --- refunds and disputes --------------------------------------------------------------

	/// The order a charge or a dispute (read here, its payment intent
	/// expanded) belongs to: by the payment intent this processor learnt, else
	/// by this processor's stamp on the object or its payment intent.
	func orderOfCharge(obj : Json.Value) : ?Types.OrderRecord {
		switch (Json.idOrObjectId(obj, ["payment_intent"])) {
			case (?pi) switch (orderService.byRef(pi)) {
				case (?o) return ?o;
				case null {};
			};
			case null {};
		};
		let ?processor = settings.processor_id else return null;
		let stamped = switch (Stripe.ownOrderId(obj, processor)) {
			case (?id) ?id;
			case null switch (Json.get(obj, ["payment_intent"])) {
				case (?#obj fields) Stripe.ownOrderId(#obj fields, processor);
				case _ null;
			};
		};
		switch (stamped) {
			case (?id) orderService.get(id);
			case null null;
		};
	};

	/// Records a refund made on Stripe on the order it belongs to: what was
	/// refunded beyond what the order records already.
	func onRefunded(eventId : Text, charge : Json.Value) {
		let ?o = orderOfCharge(charge) else {
			log(#foreign, "event " # eventId # ": a refund of no order of this processor's; ignored");
			return;
		};
		let refunded = switch (Json.nat(charge, ["amount_refunded"])) { case (?n) n; case null 0 };
		let recorded = Orders.refundedCents(o);
		if (refunded <= recorded) return;
		let refundId = switch (Json.array(charge, ["refunds", "data"])) {
			case (?items) if (items.size() > 0) Json.text(items[0], ["id"]) else null;
			case null null;
		};
		let updated = {
			o with refunds = Array.concat(o.refunds, [{ id = switch (refundId) { case (?id) id; case null eventId }; amount_cents = Int.abs(refunded - recorded); at = now() }]);
			updated_at = now();
		};
		put(updated);
		refundsRecorded += 1;
		switch (updated.state, journal.forOrder(o.id)) {
			// Paid, its transfer journaled and not landed: the transfer must
			// not follow a refund. A pending one is stopped; one in flight has
			// an answer still to come. A person decides the rest.
			case (#paid, ?intent) if (Journal.isOutstanding(intent)) {
				let reason = "refunded on Stripe while the funding transfer was " # debug_show (intent.state);
				if (intent.state != #inFlight) journal.put({ intent with state = #needsReview(reason) });
				flagForReview(updated, reason);
			} else {
				ignore transition(updated, #refunded);
			};
			case (#undeliverable or #paid or #funded, _) ignore transition(updated, #refunded);
			case _ {};
		};
		log(#refund, o.id # " refunded " # Nat.toText(refunded) # " cents on Stripe's side");
	};

	func onDisputed(eventId : Text, dispute : Json.Value) {
		let ?o = orderOfCharge(dispute) else {
			log(#foreign, "event " # eventId # ": a dispute of no order of this processor's; ignored");
			return;
		};
		let amount = switch (Json.nat(dispute, ["amount"])) { case (?n) n; case null 0 };
		let disputeId = switch (Json.text(dispute, ["id"])) { case (?id) id; case null eventId };
		put({
			o with dispute = ?{ id = disputeId; amount_cents = amount; at = now() };
			updated_at = now();
		});
		disputesRecorded += 1;
		log(#dispute, o.id # " disputed: " # disputeId # " over " # Nat.toText(amount) # " cents");
	};

	// --- jobs --------------------------------------------------------------------------------

	type Confirmed = { #done; #retry : Text };

	func confirmEvent(args : { event_id : Text; event_type : Text; object_id : Text; handled : Webhooks.Handled }) : async* Confirmed {
		let #ok config = stripeConfig() else return #retry("stripe api key not configured");
		let #ok processor = processorId() else return #retry("processor_id not configured");
		let request = switch (args.handled) {
			case (#sessionCompleted or #sessionAsyncSucceeded or #sessionAsyncFailed or #sessionExpired) Stripe.retrieveSession(args.object_id);
			// A charge's invoice its signed event confirmed: read to learn the
			// payment intent it does not name.
			case (#invoicePaid or #invoicePaymentFailed) Stripe.retrieveInvoice(args.object_id);
			case (#chargeRefunded) Stripe.retrieveCharge(args.object_id);
			case (#disputeCreated) Stripe.retrieveDispute(args.object_id);
		};
		let json = switch (await* Stripe.send(config, request)) {
			case (#ok json) json;
			case (#err f) {
				if (Stripe.isTransient(f)) return #retry(Stripe.failureText(f));
				log(#stripe_refused, "event " # args.event_id # ": GET refused for good: " # Stripe.failureText(f));
				return #done;
			};
		};
		switch (args.handled) {
			case (#chargeRefunded) { onRefunded(args.event_id, json); return #done };
			case (#disputeCreated) { onDisputed(args.event_id, json); return #done };
			case _ {};
		};
		let ?orderId = Stripe.ownOrderId(json, processor) else {
			log(#foreign, "event " # args.event_id # ": " # args.event_type # " on an object not this processor's; ignored");
			return #done;
		};
		if (orderService.get(orderId) == null) return #done;
		if (not claim(orderId)) return #retry("order " # orderId # " is busy");
		try {
			switch (args.handled) {
				case (#invoicePaid or #invoicePaymentFailed) await* applyInvoiceClaimed(orderId, json, false);
				case _ await* applySessionClaimed(orderId, json, args.handled == #sessionAsyncFailed);
			};
			#done;
		} finally release(orderId);
	};

	func runJob(job : Jobs.Job) : async* JobResult {
		switch (job.kind) {
			case (#confirmEvent args) {
				switch (await* confirmEvent(args)) {
					case (#done) #done;
					case (#retry reason) #retry(reason);
				};
			};
			case (#collectInvoice { order_id }) {
				if (not claim(order_id)) return #retry("order busy");
				try { await* collectClaimed(order_id) } finally release(order_id);
			};
			case (#voidInvoice { order_id }) await* voidInvoice(order_id);
			case (#transfer { intent_id }) {
				let ?intent = journal.get(intent_id) else return #done;
				if (not Journal.isOutstanding(intent)) return #done;
				switch (await* settle({ intent with state = #pending })) {
					case (#settled _) #done;
					case (#retryLater _) #done; // rescheduled by settle itself
					case (#held reason) #failed(reason);
					case (#needsReview reason) #failed(reason);
					case (#retryNow) #done;
				};
			};
			case (#refund { order_id }) await* refund(order_id);
			case (#setDefaultIfNone { order_id }) await* setDefaultIfNone(order_id);
			case (#fundOrder { order_id }) {
				let ?order = orderService.get(order_id) else return #done;
				if (order.state != #paid or journal.forOrder(order_id) != null) return #done;
				if (not claim(order_id)) return #retry("order busy");
				try {
					switch (await* fundOrder(order)) {
						case (#done) #done;
						case (#deferred reason) #retry(reason);
					};
				} finally release(order_id);
			};
			// Attempt 0 was the capture tried as the authorization was read.
			case (#capture { order_id }) {
				if (not claim(order_id)) return #retry("order busy");
				try { await* captureClaimed(order_id, job.attempts + 1) } finally release(order_id);
			};
			case (#releaseAuthorization { order_id }) {
				if (not claim(order_id)) return #retry("order busy");
				try { await* releaseClaimed(order_id, job.attempts) } finally release(order_id);
			};
		};
	};

	func runJobs() : async* Nat {
		if (workerRunning) return 0;
		workerRunning := true;
		var ran = 0;
		try {
			for (job in jobQueue.due(now(), 10).vals()) {
				let result = try { await* runJob(job) } catch (e) { #retry(Error.message(e)) };
				switch (result) {
					case (#done) jobQueue.done(job.id);
					case (#failed reason) {
						log(#job_failed, "job " # Jobs.describe(job.kind) # " failed: " # reason);
						jobsFailed += 1;
						jobQueue.done(job.id);
					};
					case (#retry reason) {
						if (not jobQueue.retry(job, now(), reason)) {
							log(#job_given_up, "job " # Jobs.describe(job.kind) # " given up: " # reason);
							jobsGivenUp += 1;
							giveUp(job.kind, reason);
						};
					};
				};
				ran += 1;
			};
		} finally {
			workerRunning := false;
			workerLastRun := Time.now();
		};
		ran;
	};

	/// A job that will never succeed leaves its order for a person. An
	/// authorization its capture could not secure in the job's retries is
	/// released instead, not left on the payer's card until Stripe lets it
	/// lapse. The release is durable (`Jobs.isDurable`): never given up.
	func giveUp(kind : Jobs.Kind, reason : Text) {
		let ?id = Jobs.orderOf(kind) else return;
		let ?order = orderService.get(id) else return;
		switch (kind, order.state) {
			// The capture may have landed with every answer lost: the order
			// stays authorized (its funding pending) while its card is released,
			// and ends refused only once Stripe confirms the release
			// (`releaseClaimed`); taken after all, it is a payment like any.
			case (#capture _, #authorized) {
				// Its engine bought already, or maybe: the card is not released
				// under it.
				if (Map.containsKey(buysInDoubt, Text.compare, id) and boughtBlock(id) == null) {
					let why = "its purchase was asked and never answered, so its engine may be built: " # reason;
					log(#needs_review, id # " needs review: " # why);
					flagForReview(order, why);
					return;
				};
				if (boughtBlock(id) != null) {
					ignore refuseOrReview(order, null, "its payment was not taken after its retries (" # reason # ")");
					return;
				};
				// A free page authorized no card: there is nothing to release
				// and no payment that may have landed, so it ends refused now.
				if (order.total_cents == 0) {
					ignore refuseAuthorized(order, ?Api.NOT_ACCEPTING, "not bought after its retries (" # reason # ")");
					return;
				};
				log(#funding_deferred, id # ": payment not taken after its retries (" # reason # "); releasing the card");
				releaseAuthorization(order, null);
				return;
			};
			case _ {};
		};
		flagForReview(order, reason);
	};

	func runWorkerTimer() : async () {
		ignore await* runJobs();
		await* recordsPass();
		await* replacementsPass();
	};

	/// Void a declined charge's invoice, or a top-up's open one nothing wants
	/// any more, so nothing can pay it later. One Stripe will not void was
	/// paid or ended since: the invoice is read, and a payment that got in
	/// first is funded, late, as any is.
	func voidInvoice(orderId : Types.OrderId) : async* JobResult {
		let #ok config = stripeConfig() else return #retry("stripe api key not configured");
		let ?order = orderService.get(orderId) else return #done;
		let ?invoice = order.stripe.invoice else return #done;
		switch (await* Stripe.send(config, Stripe.voidInvoice(order, invoice))) {
			case (#ok _) #done;
			case (#err f) {
				if (Stripe.isTransient(f)) return #retry(Stripe.failureText(f));
				log(#stripe_failed, orderId # ": void refused (" # Stripe.failureText(f) # "); reading the invoice");
				if (not claim(orderId)) return #retry("order busy");
				try {
					switch (await* Stripe.send(config, Stripe.retrieveInvoice(invoice))) {
						case (#ok json) {
							await* applyInvoiceClaimed(orderId, json, false);
							#done;
						};
						case (#err g) {
							if (Stripe.isTransient(g)) return #retry(Stripe.failureText(g));
							log(#stripe_refused, orderId # ": invoice not read after a refused void: " # Stripe.failureText(g));
							#failed(Stripe.failureText(g));
						};
					};
				} finally release(orderId);
			};
		};
	};

	func refund(orderId : Types.OrderId) : async* JobResult {
		let #ok config = stripeConfig() else return #retry("stripe api key not configured");
		let #ok processor = processorId() else return #retry("processor_id not configured");
		let ?order = orderService.get(orderId) else return #done;
		if (order.state != #undeliverable) return #done;
		// An invoice its signed event confirmed learns its intent from a read
		// queued after: the refund waits for it.
		let ?paymentIntent = order.stripe.payment_intent else return #retry("no payment intent to refund yet");
		if (not claim(orderId)) return #retry("order busy");
		try {
			switch (await* Stripe.send(config, Stripe.createRefund(order, processor, paymentIntent))) {
				case (#ok json) {
					let ?current = orderService.get(orderId) else return #done;
					let amount = switch (Json.nat(json, ["amount"])) {
						case (?n) n;
						case null current.total_cents;
					};
					let id = switch (Json.text(json, ["id"])) { case (?id) id; case null "refund" };
					let recorded = {
						current with refunds = Array.concat(current.refunds, [{ id; amount_cents = amount; at = now() }])
					};
					switch (transition(recorded, #refunded)) {
						case (?_) {
							refundsRecorded += 1;
							log(#refund, orderId # " refunded " # Nat.toText(amount) # " cents: the subscription was gone");
						};
						case null {};
					};
					#done;
				};
				case (#err f) {
					if (Stripe.isTransient(f)) return #retry(Stripe.failureText(f));
					#failed(Stripe.failureText(f));
				};
			};
		} finally release(orderId);
	};

	/// After a page saved a card: it becomes the customer's default only when
	/// the customer has none, so the payer's own choice is never overridden.
	func setDefaultIfNone(orderId : Types.OrderId) : async* JobResult {
		let #ok config = stripeConfig() else return #retry("stripe api key not configured");
		let ?order = orderService.get(orderId) else return #done;
		let (?customer, ?paymentMethod) = (order.stripe.customer, order.stripe.payment_method) else return #done;
		let read = Discounts.startRead(customerReads, order.payer, customer);
		switch (await* Stripe.send(config, Stripe.retrieveCustomer(customer))) {
			case (#ok json) {
				rememberDiscount(read, json);
				if (not Stripe.hasNoDefault(json)) {
					// The payer's own choice stands; which one it is, a read of
					// their methods says when nothing has read them yet.
					if (Map.get(savedMethods, Principal.compare, order.payer) == null) ignore await* readSavedMethod(order.payer);
					return #done;
				};
			};
			case (#err f) {
				if (Stripe.isTransient(f)) return #retry(Stripe.failureText(f));
				// Unreadable for good: this customer's discount goes, as on
				// `readSavedMethod` — this read is the payer's latest of the
				// customer, so none older could forget it.
				Discounts.forget(customerDiscounts, customerReads, read);
				return #failed(Stripe.failureText(f));
			};
		};
		switch (await* Stripe.send(config, Stripe.setDefaultPaymentMethod(order, customer, paymentMethod))) {
			case (#ok _) {
				rememberMethod(order.payer, customer, ?paymentMethod, Api.orderMethod(order));
				#done;
			};
			case (#err f) {
				if (Stripe.isTransient(f)) return #retry(Stripe.failureText(f));
				#failed(Stripe.failureText(f));
			};
		};
	};

	// --- the confirmation pass -----------------------------------------------------------

	/// Orders read off Stripe a pass, at most.
	transient let CONFIRM_BATCH : Nat = 10;
	transient let MINUTE_NANOS : Int = 60_000_000_000;
	/// A page with no session this long after it opened was never handed
	/// out: it is cancelled.
	transient let PAGE_WITHOUT_SESSION_NANOS : Int = 3_600_000_000_000;
	/// Passes between the hourly chore: held transfers sent again.
	transient let HOURLY_PASSES : Nat = 60;

	/// How long a charge's invoice waits for Stripe's signed event before the
	/// confirmation pass reads it: the event comes in seconds.
	transient let CHARGE_EVENT_GRACE_NANOS : Int = 2 * MINUTE_NANOS;

	/// How long an open order waits between two reads: a minute while the
	/// buyer is still watching the spinner, two until half an hour has
	/// passed, ten after, thirty while it waits on the payer.
	func checkInterval(order : Types.OrderRecord, at : Int) : Int {
		if (order.state == #requiresAction) return 30 * MINUTE_NANOS;
		let age = at - Int64.toInt(order.opened_at);
		if (age < 5 * MINUTE_NANOS) MINUTE_NANOS else if (age < 30 * MINUTE_NANOS) 2 * MINUTE_NANOS else 10 * MINUTE_NANOS;
	};

	/// Read the open orders off Stripe, so an order progresses when its
	/// webhook is missed: a page paid or expired, a charge paid, voided or
	/// left waiting too long. Answers the orders read.
	func confirmPass() : async* Nat {
		if (confirmRunning) return 0;
		confirmRunning := true;
		var read = 0;
		try {
			confirmPasses += 1;
			label scan for (order in orderService.openOrders().vals()) {
				if (read >= CONFIRM_BATCH) break scan;
				let at = Int64.toInt(now());
				switch (Map.get(lastChecked, Text.compare, order.id)) {
					case (?last) if (at - Int64.toInt(last) < checkInterval(order, at)) continue scan;
					case null {};
				};
				if (not claim(order.id)) continue scan;
				try {
					Map.add(lastChecked, Text.compare, order.id, now());
					if (await* confirmOne(order.id, at)) read += 1;
				} finally release(order.id);
			};
			// An authorized order whose capture was cut short (a trap, an
			// upgrade) before its job was queued gets one; one being captured
			// now holds its claim. Not one whose card is being released after
			// its capture gave up, nor one left for a person (`releasing`).
			for (order in orderService.authorizedOrders().vals()) {
				if (not Map.containsKey(claims, Text.compare, order.id) and not releasing(order) and not jobQueue.queuedFor(order.id, func k = switch (k) { case (#capture _) true; case _ false })) {
					log(#funding_deferred, order.id # ": authorized with no capture under way; retrying in a job");
					ignore jobQueue.add(#capture({ order_id = order.id }), now(), 0);
				};
			};
			// Forget the reads of orders no longer open.
			for (id in Map.keys(Map.clone(lastChecked))) {
				switch (orderService.get(id)) {
					case (?o) if (not Orders.isOpen(o.state)) Map.remove(lastChecked, Text.compare, id);
					case null Map.remove(lastChecked, Text.compare, id);
				};
			};
			// The balance every pass: a float refilled shows within a minute, in
			// the quotes and the top-ups' cover, not an hour later.
			ignore await* refreshBalanceReading();
			if (confirmPasses % HOURLY_PASSES == 1) {
				for (intent in journal.waiting().vals()) {
					switch (intent.state) {
						case (#held _) ignore jobQueue.add(#transfer({ intent_id = intent.id }), now(), 0);
						case _ {};
					};
				};
			};
		} finally {
			confirmRunning := false;
			confirmLastRun := Time.now();
		};
		read;
	};

	/// One open order, read off Stripe and applied; `true` when Stripe was
	/// asked. The caller holds the order's claim.
	func confirmOne(orderId : Types.OrderId, at : Int) : async* Bool {
		let ?order = orderService.get(orderId) else return false;
		if (not Orders.isOpen(order.state)) return false;
		let #ok config = stripeConfig() else return false;
		switch (order.request, order.stripe.session, order.stripe.invoice) {
			case (#page _, null, _) {
				if (at - Int64.toInt(order.opened_at) >= PAGE_WITHOUT_SESSION_NANOS) {
					ignore transition(order, #cancelled);
					log(#order, orderId # ": no page was ever made; cancelled");
				};
				false;
			};
			case (#page _, ?session, _) {
				// A purchase's page outlives its reservation when that is
				// cancelled or lapses, and nothing could deliver it then: it is
				// ended, not left holding its cycles until Stripe expires it.
				if (order.kind == #purchase and (await* reservationEnded(order))) {
					log(#order, orderId # ": its reservation ended; closing its page");
					switch (await* closeClaimed(orderId, #cancelled)) {
						case (#ok) {};
						case (#err e) log(#stripe_failed, orderId # ": page not closed: " # debug_show (e));
					};
					return true;
				};
				switch (await* Stripe.send(config, Stripe.retrieveSession(session))) {
					case (#ok json) await* applySessionClaimed(orderId, json, false);
					case (#err f) log(#stripe_failed, orderId # ": session not read: " # Stripe.failureText(f));
				};
				true;
			};
			case (#charge _, _, _) {
				if (order.invoice_stage != #payAnswered) {
					// The charge's call ended before Stripe answered it: it is sent
					// again in a job, under the same key, unless one is queued.
					if (not jobQueue.queuedFor(orderId, func k = switch (k) { case (#collectInvoice _) true; case _ false })) {
						ignore jobQueue.add(#collectInvoice({ order_id = orderId }), now(), 0);
					};
					return false;
				};
				// Answered and still open: Stripe's `invoice.paid` is late, or a
				// payment is still processing. Read once the event has had its
				// time.
				switch (order.stripe.invoice) {
					case (?invoice) {
						if (at - Int64.toInt(order.updated_at) < CHARGE_EVENT_GRACE_NANOS) return false;
						switch (await* Stripe.send(config, Stripe.retrieveInvoice(invoice))) {
							case (#ok json) await* applyInvoiceClaimed(orderId, json, false);
							case (#err f) log(#stripe_failed, orderId # ": invoice not read: " # Stripe.failureText(f));
						};
						return true;
					};
					case null {};
				};
				// One charged by a payment intent alone, before invoices.
				let ?intent = order.stripe.payment_intent else return false;
				switch (await* Stripe.send(config, Stripe.retrievePaymentIntent(intent))) {
					case (#ok json) await* applyIntentClaimed(orderId, json);
					case (#err f) log(#stripe_failed, orderId # ": payment intent not read: " # Stripe.failureText(f));
				};
				true;
			};
		};
	};

	func runConfirmTimer() : async () {
		ignore await* confirmPass();
	};

	// A transfer the last upgrade interrupted mid-flight is sent again: the
	// same journaled transfer, which the ledger deduplicates if it landed.
	for (intent in Map.values(intents)) {
		switch (intent.state) {
			case (#inFlight) ignore jobQueue.add(#transfer({ intent_id = intent.id }), now(), 0);
			case _ {};
		};
	};

	// --- timers --------------------------------------------------------------------------------

	transient let _workTimer = Timer.recurringTimer<system>(#seconds(Jobs.WORKER_SECONDS), runWorkerTimer);
	transient let _confirmTimer = Timer.recurringTimer<system>(#seconds 60, runConfirmTimer);
	// The rate and the codes `quote` answers from: read at once after an
	// install or an upgrade, then each on its own period.
	transient let _apiStart = Timer.setTimer<system>(#seconds 0, runApiTimer);
	transient let _rateTimer = Timer.recurringTimer<system>(#seconds(Rate.REFRESH_SECONDS), runRateTimer);
	transient let _catalogueTimer = Timer.recurringTimer<system>(#seconds(Rate.CATALOGUE_REFRESH_SECONDS), runCatalogueTimer);
	// The processor decides each engine's top-up itself, as `topupMode`
	// says.
	transient let _topupTimer = Timer.recurringTimer<system>(#seconds(Topups.PASS_SECONDS), runTopupTimer);

	// --- ingress inspection ---------------------------------------------------------------

	/// The largest argument the processor API takes: a return URL, an engine
	/// id and a code, or a page of top-up settings to import.
	transient let MAX_API_ARG_BYTES : Nat = 8_192;
	transient let MAX_IMPORT_ARG_BYTES : Nat = 1_048_576;

	/// Drops ingress from callers who may not make the call before it costs
	/// a cycle. Not the access check — inspection runs on one replica and
	/// never for inter-canister calls — so every method checks again.
	system func inspect({
		caller : Principal;
		arg : Blob;
		msg : {
			#getApiDoc : () -> ();
			#status : () -> ();
			#quote : () -> Api.QuoteArgs;
			#fund : () -> Api.FundArgs;
			#fundingStatus : () -> Types.EngineId;
			#setTopup : () -> Api.SetTopupArgs;
			#getTopup : () -> Types.EngineId;
			#savedMethod : () -> ();
			#refreshSavedMethod : () -> ();
			#payments : () -> ();
			#manage : () -> Api.ManageArgs;
			#setPaused : () -> Bool;
			#setRoles : () -> Types.RolesArgs;
			#getRoles : () -> ();
			#setSettings : () -> Types.SettingsArgs;
			#setStripeSecrets : () -> Types.StripeSecretsArgs;
			#setTopupMode : () -> Types.TopupMode;
			#runTopup : () -> Types.EngineId;
			#importTopups : () -> [Topups.Imported];
			#importPayments : () -> [Api.ImportedPayment];
			#importPayers : () -> [Types.ImportedPayer];
			#forgetPayerEmail : () -> Principal;
			#reviewOrder : () -> (Types.OrderId, Types.ReviewDecision);
			#runWorker : () -> ();
			#withdraw : () -> ?Types.Cycles;
			#refreshBalance : () -> ();
			#getOrder : () -> Types.OrderId;
			#listOrders : () -> Types.OrdersArgs;
			#processorStatus : () -> ();
			#listTopupDecisions : () -> Topups.DecisionsArgs;
			#listTopups : () -> Topups.RowsArgs;
			#listPayers : () -> Types.PayersArgs;
			#forecast : () -> ();
			#transformStripe : () -> Http.TransformArgs;
			#http_request : () -> Types.HttpRequest;
			#http_request_update : () -> Types.HttpUpdateRequest;
		};
	}) : Bool {
		switch (msg) {
			// The calls a signed-in user makes for themselves: a principal, and
			// an argument the size of one.
			case (#fund _ or #setTopup _ or #manage _ or #refreshSavedMethod _) not Principal.isAnonymous(caller) and arg.size() <= MAX_API_ARG_BYTES;
			case (#getApiDoc _ or #status _ or #quote _ or #fundingStatus _ or #getTopup _ or #savedMethod _ or #payments _) arg.size() <= MAX_API_ARG_BYTES;
			case (#setPaused _ or #setRoles _ or #getRoles _ or #setSettings _ or #setStripeSecrets _) isController(caller);
			case (#setTopupMode _ or #runTopup _ or #importPayers _ or #forgetPayerEmail _ or #reviewOrder _ or #runWorker _ or #withdraw _) isAdmin(caller);
			case (#importTopups _) isAdmin(caller) and arg.size() <= MAX_IMPORT_ARG_BYTES;
			case (#importPayments _) isAdmin(caller) and arg.size() <= MAX_IMPORT_ARG_BYTES;
			case (#refreshBalance _ or #getOrder _ or #listOrders _ or #processorStatus _ or #listTopupDecisions _ or #listTopups _ or #listPayers _ or #forecast _) isAuditor(caller);
			case (#http_request _) true;
			case (#transformStripe _) false;
			// The gateway calls as the anonymous principal; a body past the
			// limit is refused before it is decoded.
			case (#http_request_update _) arg.size() <= Webhooks.MAX_BODY_BYTES + Url.MAX_URL_BYTES + 4_096;
		};
	};
};
