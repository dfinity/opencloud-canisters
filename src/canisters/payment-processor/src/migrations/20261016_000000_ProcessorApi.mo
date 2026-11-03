/// Migration 3 — the processor API (`docs/ai/backend/slim-payments.md`), which
/// replaces the thin calls the backend made.
///
/// The console calls the processor as the signed-in user: it prices cycles at
/// its own rate, opens the funding page, keeps the payment methods and runs
/// automatic top-ups. What that needs stored, all new and empty but for the
/// settings:
///
/// - `settings` gains `exchange_rate_canister` (null: the processor prices
///   nothing until a controller names one) and `emails` (false);
/// - `rateReading`: the last USD/XDR rate read, so `quote`, a query, answers
///   off a rate right after an upgrade;
/// - `fundings`: each engine's latest funding, by page or by top-up;
/// - `topups`, `topupMode` (off) and `topupDecisions`: the automatic top-ups;
/// - `savedMethods`: each payer's default payment method as last read;
/// - `apiCounters`: the ids the API mints.
///
/// Everything a processor already holds is carried as it is, which is what
/// an upgrade of prod's processor needs: its payers, the card handles
/// imported for them, its orders, its journal and its Stripe secrets. A
/// funding is an order at the order store's first shape — `purchase`,
/// `addFunds` (a deposit) or `topup` — so the webhook, the confirmation pass,
/// the journal and the refunds are the ones the orders already had.
///
/// Every type is written out in full and **frozen**, as the chain's earlier
/// steps are: widen one in `Types`, `Api` or `Topups` and the actor no longer
/// matches what this step produces, so the build fails here.

import Map "mo:core/Map";

import WithdrawAccount "20261015_000000_WithdrawAccount";

module {

	public type V3Settings = {
		name : Text;
		processor_id : ?Text;
		cycles_ledger : ?Principal;
		engine_canister : ?Principal;
		withdraw_account : ?{ owner : Principal; subaccount : ?Blob };
		stripe_api_base : Text;
		stripe_version : Text;
		fee_bps : Nat;
		fee_fixed_cents : Nat;
		return_origins : [Text];
		checkout_expiry_seconds : Nat;
		webhook_tolerance_seconds : Nat;
		exchange_rate_canister : ?Principal;
		emails : Bool;
	};

	public type V1RateReading = {
		rate : Nat64;
		decimals : Nat32;
		cycles_per_usd : Nat;
		at : Int64;
	};

	public type V1TopupRecord = {
		engine_id : Text;
		owner : Principal;
		enabled : Bool;
		trigger_days : Nat;
		amount_days : Nat;
		cap_cents : ?Nat;
		last_order : ?Text;
		last_funded : ?Text;
		blocked : ?{
			code : { #cap_reached; #no_payment_method; #other };
			message : Text;
			since : Int64;
		};
		created_at : Int64;
		updated_at : Int64;
	};

	public type V1TopupMode = { #off; #shadow; #live };

	public type V1TopupDecision = {
		id : Nat;
		at : Int64;
		engine_id : Text;
		subscription_id : Nat;
		mode : V1TopupMode;
		owner : Principal;
		runway_days : ?Nat;
		daily_cost : Nat;
		action : {
			#charge : {
				cycles : Nat;
				price_cents : Nat;
				fee_cents : Nat;
				total_cents : Nat;
				reference : ?Text;
			};
			#skip : Text;
		};
	};

	public type V1SavedMethod = {
		customer : Text;
		payment_method : ?Text;
		label_ : ?Text;
		read_at : Int64;
	};

	public type ApiCounters = {
		var reference : Nat;
		var decision : Nat;
	};

	public func migration(old : { var settings : WithdrawAccount.V2Settings }) : {
		var settings : V3Settings;
		var rateReading : ?V1RateReading;
		var fundings : Map.Map<Text, Text>;
		var topups : Map.Map<Text, V1TopupRecord>;
		var topupMode : V1TopupMode;
		var topupDecisions : Map.Map<Nat, V1TopupDecision>;
		var savedMethods : Map.Map<Principal, V1SavedMethod>;
		var apiCounters : ApiCounters;
	} {
		{
			var settings = {
				old.settings with exchange_rate_canister = null : ?Principal;
				emails = false;
			};
			var rateReading = null : ?V1RateReading;
			var fundings = Map.empty<Text, Text>();
			var topups = Map.empty<Text, V1TopupRecord>();
			var topupMode = #off : V1TopupMode;
			var topupDecisions = Map.empty<Nat, V1TopupDecision>();
			var savedMethods = Map.empty<Principal, V1SavedMethod>();
			var apiCounters = { var reference = 1; var decision = 1 };
		};
	};
};
