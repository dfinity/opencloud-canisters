/// Migration 1 — the account a withdrawal goes to.
///
/// `Settings` gains `withdraw_account`: the only destination `withdraw` may
/// send cycles to, nominated by a controller through `setSettings`. It is
/// null on introduction, so a processor that upgrades into this release
/// withdraws nowhere until its controller names the account.
///
/// Reads `Init.V1Settings`, the shape the first release stored, and writes
/// `V2Settings` with every other field as it was. `V2Settings` was written
/// as the live `Types.Settings` when this step shipped, which it equalled
/// then; it is frozen here since `20261016_000000_ProcessorApi` widened the
/// live type, so this step still says exactly what it wrote.

import Init "20261014_000000_Init";

module {

	/// The settings with the withdrawal account. **Frozen** —
	/// `20261016_000000_ProcessorApi` consumes this shape.
	public type V2Settings = {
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
	};

	public func migration(old : { var settings : Init.V1Settings }) : {
		var settings : V2Settings;
	} {
		{
			var settings = {
				old.settings with withdraw_account = null : ?{
					owner : Principal;
					subaccount : ?Blob;
				};
			};
		};
	};
};
