/// Caffeine integration — a drop-in replacement for the `create_canister`
/// entry point of the cycles-ledger on a `SubnetType::CloudEngine`
/// (Free cost schedule) subnet.
///
/// Mirrors `src/canisters/caffeine-integration-canister/src/lib.rs`
/// (Rust → Motoko). The candid surface is byte-compatible with
/// cycles-ledger so callers switch by only changing the target
/// principal. Fields that don't apply on a Free-schedule subnet
/// (`amount`, `from_subaccount`, `creation_args.subnet_selection`) are
/// accepted and ignored.
///
/// Authorization is a hard-coded allow-list (see `ALLOWED_CALLERS`).
/// Non-allow-listed callers receive `GenericError { error_code = 401 }`,
/// the cycles-ledger-compatible spelling for "not authorized".

import Array "mo:core/Array";
import Principal "mo:core/Principal";

module {

	// --- Allow-list --------------------------------------------------------
	//
	// The Caffeine principals never change, so they're hard-coded here
	// (bumped via a wasm upgrade).

	/// Caffeine account PROD.
	public let ALLOWED_CALLER_PROD : Text = "t64is-qmxox-4kgtp-xwtsg-ssvbl-coqwp-7jvbh-yqhqi-2gjvt-4k7l4-nqe";
	/// Caffeine account DEV.
	public let ALLOWED_CALLER_DEV : Text = "kpdpo-auulj-ibxuk-jdmd7-tlcb3-mdbqo-mckz6-qfevj-6kg4i-tg3uh-uae";

	public let ALLOWED_CALLERS : [Text] = [
		ALLOWED_CALLER_PROD,
		ALLOWED_CALLER_DEV
	];

	public func isAuthorized(caller : Principal) : Bool {
		for (p in ALLOWED_CALLERS.vals()) {
			if (Principal.equal(Principal.fromText(p), caller)) return true;
		};
		false;
	};

	// --- Stable settings ---------------------------------------------------
	//
	// Persistent Caffeine configuration. Every field is optional so the
	// record can grow without breaking the stable layout; a `null` field
	// means "unset / use the default". Currently only `enabled`.

	public type Settings = {
		enabled : ?Bool;
	};

	/// `getCaffeineSettings` result wrapper. Field is `opt` so the
	/// public interface stays non-breaking as the settings surface
	/// grows (see the wrapper convention in `Types.mo`).
	public type GetSettingsResult = {
		settings : ?Settings;
	};

	/// The initial settings minted by the `Init` migration.
	public func initialSettings() : Settings = { enabled = null };

	/// Whether the integration is enabled — `enabled` defaulting to
	/// `false` when unset.
	public func isEnabled(s : Settings) : Bool {
		switch (s.enabled) {
			case (?e) e;
			case null false;
		};
	};

	/// Return a copy of `s` with `enabled` set. Preserves any other
	/// (future) fields via record spread.
	public func withEnabled(s : Settings, enabled : Bool) : Settings {
		{ s with enabled = ?enabled };
	};

	// --- Candid surface ----------------------------------------------------
	//
	// Types mirror cycles-ledger's `create_canister` argument and result
	// shapes verbatim. Variants and fields this canister never uses
	// (`InsufficientFunds`, `from_subaccount`, …) are kept for
	// binary/textual compatibility with existing client bindings.

	public type CanisterSettings = {
		controllers : ?[Principal];
		compute_allocation : ?Nat;
		memory_allocation : ?Nat;
		freezing_threshold : ?Nat;
		reserved_cycles_limit : ?Nat;
	};

	public type SubnetFilter = {
		subnet_type : ?Text;
	};

	public type SubnetSelection = {
		#Subnet : { subnet : Principal };
		#Filter : SubnetFilter;
	};

	public type CmcCreateCanisterArgs = {
		settings : ?CanisterSettings;
		/// Accepted, ignored — CloudEngine subnets only create on themselves.
		subnet_selection : ?SubnetSelection;
	};

	public type CreateCanisterArgs = {
		/// Accepted, ignored — no balances on a Free-schedule subnet.
		from_subaccount : ?[Nat8];
		/// Accepted, ignored — no dedup log.
		created_at_time : ?Nat64;
		/// Accepted, ignored — creation fee is structurally zero on Free schedule.
		amount : Nat;
		creation_args : ?CmcCreateCanisterArgs;
	};

	public type CreateCanisterSuccess = {
		/// No block log; always `0`.
		block_id : Nat;
		canister_id : Principal;
	};

	public type Duplicate = {
		duplicate_of : Nat;
		canister_id : ?Principal;
	};

	public type FailedToCreate = {
		/// No block log; always `null`.
		fee_block : ?Nat;
		/// No block log; always `null`.
		refund_block : ?Nat;
		error : Text;
	};

	public type GenericErrorPayload = {
		message : Text;
		error_code : Nat;
	};

	public type CreateCanisterError = {
		#InsufficientFunds : { balance : Nat };
		#TooOld;
		#CreatedInFuture : { ledger_time : Nat64 };
		#TemporarilyUnavailable;
		#Duplicate : Duplicate;
		#FailedToCreate : FailedToCreate;
		#GenericError : GenericErrorPayload;
	};

	public type CreateCanisterResult = {
		#Ok : CreateCanisterSuccess;
		#Err : CreateCanisterError;
	};

	// --- Management canister ----------------------------------------------
	//
	// Only the `create_canister` shape we use. The real
	// `canister_settings` record has more `opt` fields; candid decodes
	// the omitted ones as `null` (field-name-by-hash matching).

	public type MgmtCanisterSettings = {
		controllers : ?[Principal];
		compute_allocation : ?Nat;
		memory_allocation : ?Nat;
		freezing_threshold : ?Nat;
		reserved_cycles_limit : ?Nat;
	};

	public type MgmtCreateCanisterArgs = {
		settings : ?MgmtCanisterSettings;
	};

	public type MgmtCreateCanisterResult = {
		canister_id : Principal;
	};

	public type Management = actor {
		create_canister : MgmtCreateCanisterArgs -> async MgmtCreateCanisterResult;
	};

	public let management : Management = actor ("aaaaa-aa");

	/// Translate the cycles-ledger-shaped settings to the management
	/// canister's settings, guaranteeing `caller` appears in
	/// `controllers`. The operator canister itself is intentionally NOT
	/// added: once the new canister is handed off, the management
	/// canister has no further role.
	public func toMgmtSettings(s : CanisterSettings, caller : Principal) : MgmtCanisterSettings {
		let controllers = switch (s.controllers) {
			case null ?[caller];
			case (?list) {
				if (Array.find<Principal>(list, func(p) = Principal.equal(p, caller)) == null) {
					?Array.concat<Principal>(list, [caller]);
				} else {
					?list;
				};
			};
		};
		{
			controllers;
			compute_allocation = s.compute_allocation;
			memory_allocation = s.memory_allocation;
			freezing_threshold = s.freezing_threshold;
			reserved_cycles_limit = s.reserved_cycles_limit;
		};
	};

	public func defaultSettings() : CanisterSettings {
		{
			controllers = null;
			compute_allocation = null;
			memory_allocation = null;
			freezing_threshold = null;
			reserved_cycles_limit = null;
		};
	};
};
