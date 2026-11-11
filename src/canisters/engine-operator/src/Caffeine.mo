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
import Text "mo:core/Text";

import Inference "./Inference";
import Json "./Json";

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

	// --- The account API ---------------------------------------------------
	//
	// The engine's Caffeine account, called with its `cek_` (the provider's
	// account key, see `Inference.mo`). The paths are fixed here, so a caller
	// never chooses one. See the README, "Caffeine account".

	/// The provider id, as in `APP__INTEGRATIONS__INFERENCE_PROVIDERS`.
	public let PROVIDER : Text = "caffeine";

	public let ACCOUNT_PATH : Text = "/cloud-engines/v1/account";
	public let CANISTER_KEYS_PATH : Text = "/cloud-engines/v1/canister-keys";

	/// The header Caffeine's inference router reads usage tags (`key=value`)
	/// from.
	public let TAGS_HEADER : Text = "x-caffeine-tags";

	let MAX_RESPONSE_BYTES : Nat64 = 8192;

	let CANISTER_KEY_PREFIX : Text = "cic_";

	/// A GET without a body, a JSON POST with one. Non-replicated, so Caffeine
	/// gets each request once: a second `canister-keys` would revoke the key
	/// the first one minted.
	public func accountRequest(api : Text, accountKey : Text, path : Text, body : ?Blob) : Inference.OutcallArgs {
		let auth = { name = "Authorization"; value = "Bearer " # accountKey };
		let (method, headers) = switch (body) {
			case null (#get, [auth]);
			case (?_) (#post, [auth, { name = "content-type"; value = "application/json" }]);
		};
		{
			url = api # path;
			max_response_bytes = ?MAX_RESPONSE_BYTES;
			method;
			headers;
			body;
			is_replicated = ?false;
		};
	};

	public func canisterKeysBody(canister : Principal) : Blob {
		Text.encodeUtf8("{\"canisterId\":" # Json.quote(Principal.toText(canister)) # "}");
	};

	/// The `cic_` in a `canister-keys` answer, if it is one the operator can
	/// store.
	public func canisterKey(body : Blob) : ?Text {
		let ?json = Text.decodeUtf8(body) else return null;
		let ?key = Json.plainStringField(json, "key") else return null;
		if (key.startsWith(#text CANISTER_KEY_PREFIX) and Inference.isValidKey(key)) ?key else null;
	};

	/// Whether the `cic_` stands refused after an inference reply with
	/// `status`: a 401 refuses it, a 2xx clears that, and any other status says
	/// nothing about the key. A 402 is an account without credit.
	public func keyRefused(refused : Bool, status : Nat) : Bool {
		if (status == 401) return true;
		if (status >= 200 and status < 300) return false;
		refused;
	};

	/// Whether the timer should mint a `cic_`: it can, with a `cek_` and the
	/// account API, and the operator holds none. A refused key does not count:
	/// a revoke on caffeine.ai is a deliberate stop, and Caffeine has no other
	/// stop for a canister key.
	public func keyNeeded(accountKey : ?Text, api : ?Text, inferenceKey : ?Text) : Bool {
		accountKey != null and api != null and inferenceKey == null;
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
