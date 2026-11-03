/// Migration 11 — the processor prices at the engine canister's rate.
///
/// Every processor sells at OpenCloud's peg, so the cycles/USD rate is the
/// platform's: the engine canister reads it off the exchange-rate canister and
/// answers it (`rate`), and the processor no longer reads XRC itself.
///
/// - `settings` loses `exchange_rate_canister`; every other field is carried
///   as it was.
/// - `rateReading` becomes the engine canister's answer as last fetched. The
///   processor's own last XRC reading is carried as one, read and fetched
///   when it was read: the timer fetches the engine canister's at once after
///   the upgrade, and until it lands the processor prices on as it did.
///
/// Reads `ProcessorApi.V3Settings` and `ProcessorApi.V1RateReading`, the
/// shapes every release since the processor API stored, and writes
/// `V4Settings` and `V2RateReading`, **frozen** here as every step of the
/// chain is: change `Types.Settings` or `Rate.Reading` again and the actor no
/// longer matches what this step produces, so the build fails here.

import ProcessorApi "20261016_000000_ProcessorApi";

module {

	public type V4Settings = {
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
		emails : Bool;
	};

	public type V2RateReading = {
		cycles_per_usd : Nat;
		read_at : Int64;
		source : ?{ #xrc; #set };
		fetched_at : Int64;
	};

	public func migration(
		old : {
			var settings : ProcessorApi.V3Settings;
			var rateReading : ?ProcessorApi.V1RateReading;
		}
	) : {
		var settings : V4Settings;
		var rateReading : ?V2RateReading;
	} {
		let s = old.settings;
		{
			var settings = {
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
			var rateReading = switch (old.rateReading) {
				case (?r) ?{
					cycles_per_usd = r.cycles_per_usd;
					read_at = r.at;
					source = ?#xrc;
					fetched_at = r.at;
				};
				case null null;
			};
		};
	};
};
