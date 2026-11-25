/// Management-canister proxy, so an agent on ICP MCP — which may not call
/// the management canister directly — creates canisters on the engine and
/// installs wasm into them through the operator.
///
/// Speaks the interface of `src/canisters/proxy-canister`, so
/// `icp deploy --proxy <operator>` works too. It is no blind relay: it
/// forwards only the management-canister methods a deploy needs
/// (`RELAYED_METHODS`), and `main.mo` lets a caller act only on canisters
/// it controls.

import Array "mo:core/Array";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Result "mo:core/Result";

import Management "./Management";

module {

	// --- Candid surface ------------------------------------------------------
	//
	// Byte-compatible with icp-cli's `icp_canister_interfaces::proxy`, which
	// decodes the result as a closed enum: never add an error case.

	public type ProxyArgs = {
		canister_id : Principal;
		method : Text;
		args : Blob;
		/// Ignored: a Free-schedule engine charges nothing.
		cycles : Nat;
	};

	public type ProxyError = {
		/// Never returned; kept for icp-cli's decoder.
		#InsufficientCycles : { available : Nat; required : Nat };
		#CallFailed : { reason : Text };
		#UnauthorizedUser;
	};

	public type ProxyResult = {
		#Ok : { result : Blob };
		#Err : ProxyError;
	};

	// --- create_canister -----------------------------------------------------
	//
	// Decoded and re-encoded to add controllers, so every settings field must
	// be declared here or it is dropped. Mirrors `canister_settings` of
	// `ic-management-canister-types` 0.8, plus the replica's
	// `minimum_incoming_canister_call_cycles`, which that crate lacks.

	public type Visibility = {
		#controllers;
		#public_;
		#allowed_viewers : [Principal];
	};

	public type CanisterSettings = {
		controllers : ?[Principal];
		compute_allocation : ?Nat;
		memory_allocation : ?Nat;
		freezing_threshold : ?Nat;
		reserved_cycles_limit : ?Nat;
		log_visibility : ?Visibility;
		log_memory_limit : ?Nat;
		snapshot_visibility : ?Visibility;
		wasm_memory_limit : ?Nat;
		wasm_memory_threshold : ?Nat;
		environment_variables : ?[Management.EnvironmentVariable];
		minimum_incoming_canister_call_cycles : ?Nat;
	};

	public type CreateCanisterArgs = {
		settings : ?CanisterSettings;
		sender_canister_version : ?Nat64;
	};

	public let management : actor {
		create_canister : CreateCanisterArgs -> async Management.CanisterIdRecord;
	} = actor ("aaaaa-aa");

	/// `settings` with each of `required` among its controllers. Unset
	/// controllers would default to the operator alone.
	public func withControllers(settings : ?CanisterSettings, required : [Principal]) : CanisterSettings {
		let s : CanisterSettings = switch (settings) {
			case (?s) s;
			case null {
				{
					controllers = null;
					compute_allocation = null;
					memory_allocation = null;
					freezing_threshold = null;
					reserved_cycles_limit = null;
					log_visibility = null;
					log_memory_limit = null;
					snapshot_visibility = null;
					wasm_memory_limit = null;
					wasm_memory_threshold = null;
					environment_variables = null;
					minimum_incoming_canister_call_cycles = null;
				};
			};
		};
		let current = switch (s.controllers) {
			case (?cs) cs;
			case null [];
		};
		let missing = Array.filter<Principal>(
			required,
			func(p) = Array.find<Principal>(current, func(c) = Principal.equal(c, p)) == null
		);
		{ s with controllers = ?Array.concat<Principal>(current, missing) };
	};

	// --- Relayed methods -----------------------------------------------------

	/// Relayed unchanged once the caller controls their `canister_id`.
	/// `create_canister` and `install_chunked_code` are handled apart.
	/// Deleting and snapshots keep their own endpoints and rules.
	public let RELAYED_METHODS : [Text] = [
		"canister_status",
		"update_settings",
		"install_code",
		"upload_chunk",
		"clear_chunk_store",
		"start_canister",
		"stop_canister"
	];

	/// Whether `method` can change who controls its target. Such a call runs
	/// alone on its canister: a call in flight with it would otherwise
	/// authorize against the controllers it replaces.
	public func changesControllers(method : Text) : Bool = method == "update_settings";

	/// Relayed calls in flight per canister, held from the controller check
	/// until the management canister answers. Shared holds stack; an
	/// exclusive one (`-1`) excludes every other. Released in a `finally`, so
	/// a trap never wedges a canister. Serializes `proxy` calls and the
	/// operator's own controller changes for domain files and protection: a
	/// controller change made straight on the management canister still
	/// races them.
	public class Locks() {

		let held = Map.empty<Principal, Int>();

		/// Hold all of `targets`, or none and answer the busy one.
		public func hold(targets : [Principal], exclusive : Bool) : ?Principal {
			for (t in targets.values()) {
				switch (Map.get(held, Principal.compare, t)) {
					case (?n) if (exclusive or n < 0) return ?t;
					case null ();
				};
			};
			for (t in targets.values()) {
				let n = switch (Map.get(held, Principal.compare, t)) {
					case (?n) n;
					case null 0;
				};
				Map.add(held, Principal.compare, t, if (exclusive) -1 else n + 1);
			};
			null;
		};

		/// Release what `hold(targets, _)` took.
		public func release(targets : [Principal]) {
			for (t in targets.values()) {
				switch (Map.get(held, Principal.compare, t)) {
					case (?n) if (n > 1) Map.add(held, Principal.compare, t, n - 1) else Map.remove(held, Principal.compare, t);
					case null ();
				};
			};
		};
	};

	/// The canisters a relayed `method` acts on, read from its `args`: the
	/// target, plus the chunk store for `install_chunked_code`.
	public func targets(method : Text, args : Blob) : Result.Result<[Principal], Text> {
		if (method == "install_chunked_code") {
			switch (from_candid (args) : ?{ target_canister : Principal; store_canister : ?Principal }) {
				case (?{ target_canister; store_canister = ?store }) #ok([target_canister, store]);
				case (?{ target_canister; store_canister = null }) #ok([target_canister]);
				case null #err("cannot decode the install_chunked_code args");
			};
		} else if (Array.find<Text>(RELAYED_METHODS, func(m) = m == method) != null) {
			switch (from_candid (args) : ?Management.CanisterIdRecord) {
				case (?{ canister_id }) #ok([canister_id]);
				case null #err("cannot decode the " # method # " args");
			};
		} else {
			#err("the operator does not relay " # method);
		};
	};
};
