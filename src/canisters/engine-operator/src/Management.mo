/// Management-canister (`aaaaa-aa`) actor reference for the operator's
/// read-only fleet-inspection methods.
///
/// The read-only inspection endpoints (`list_canisters`, `canister_status`,
/// `canister_metrics`) are declared as `composite query` methods: the
/// management canister now exports these as query methods reachable from a
/// composite query (see `handle_ic00_request` in the IC replica), so the
/// operator can forward them from its own `composite query` methods without
/// paying the round-trip cost of an update. The mutating/lifecycle endpoints
/// (`stop_canister`, `delete_canister`, `update_settings`, `install_code`,
/// snapshots, `raw_rand`) stay `shared` (update) — they are only reachable on
/// the update path.
///
/// Only the fields the operator consumes are declared; candid decodes any
/// omitted `opt` field as `null`, so the real endpoints' extra fields are
/// tolerated.

import Error "mo:core/Error";
import List "mo:core/List";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Types "./Types";

module {

	/// An inclusive canister-id range `[start, end]`.
	public type CanisterIdRange = {
		start : Principal;
		end : Principal;
	};

	public type ListCanistersResult = {
		canisters : [CanisterIdRange];
	};

	// --- canister_status ---------------------------------------------------
	//
	// Only the fields the operator forwards are declared. Candid decodes a
	// record by field name, so omitting the many fields we don't need is
	// fine; the reply still decodes.

	public type CanisterStatusArgs = { canister_id : Principal };

	public type CanisterStatus = { #running; #stopping; #stopped };

	public type EnvironmentVariable = { name : Text; value : Text };

	public type DefiniteCanisterSettings = {
		controllers : [Principal];
		compute_allocation : Nat;
		memory_allocation : Nat;
		freezing_threshold : Nat;
		reserved_cycles_limit : Nat;
		wasm_memory_limit : Nat;
		environment_variables : [EnvironmentVariable];
	};

	public type MemoryMetrics = {
		wasm_memory_size : Nat;
		stable_memory_size : Nat;
		global_memory_size : Nat;
		wasm_binary_size : Nat;
		custom_sections_size : Nat;
		canister_history_size : Nat;
		wasm_chunk_store_size : Nat;
		snapshots_size : Nat;
	};

	public type QueryStats = {
		num_calls_total : Nat;
		num_instructions_total : Nat;
		request_payload_bytes_total : Nat;
		response_payload_bytes_total : Nat;
	};

	public type CanisterStatusResult = {
		status : CanisterStatus;
		settings : DefiniteCanisterSettings;
		module_hash : ?Blob;
		memory_size : Nat;
		cycles : Nat;
		idle_cycles_burned_per_day : Nat;
		memory_metrics : MemoryMetrics;
		query_stats : QueryStats;
	};

	// --- canister_metrics --------------------------------------------------

	public type CanisterMetricsArgs = { canister_id : Principal };

	public type CyclesConsumed = {
		memory : Nat;
		compute_allocation : Nat;
		ingress_induction : Nat;
		instructions : Nat;
		request_and_response_transmission : Nat;
		uninstall : Nat;
		canister_creation : Nat;
		http_outcalls : Nat;
		burned_cycles : Nat;
	};

	public type CanisterMetricsResult = { cycles_consumed : CyclesConsumed };

	// --- fetch_canister_logs -----------------------------------------------
	//
	// The optional `filter` is not declared: the replica reads its absence
	// as no filter and returns the newest entries that fit its reply size
	// limit.

	public type FetchCanisterLogsArgs = { canister_id : Principal };

	public type CanisterLogRecord = {
		idx : Nat64;
		timestamp_nanos : Nat64;
		content : Blob;
	};

	public type FetchCanisterLogsResult = {
		canister_log_records : [CanisterLogRecord];
	};

	// --- stop_canister / delete_canister -----------------------------------
	//
	// Backing the `delete_canisters` governed action. A canister must be
	// stopped before it can be deleted, so each target is stopped then
	// deleted in turn.

	public type CanisterIdRecord = { canister_id : Principal };

	// --- update_settings ---------------------------------------------------
	//
	// Backs the unprotect flow: hand control back by REPLACING the
	// controller list. Only `controllers` is declared; an omitted `opt`
	// settings field decodes as "leave unchanged".

	public type CanisterSettings = {
		controllers : ?[Principal];
	};

	public type UpdateSettingsArgs = {
		canister_id : Principal;
		settings : CanisterSettings;
	};

	// --- install_code ------------------------------------------------------
	//
	// Backs the `upgrade_canister` governed action. No `#install`: the target
	// is always an existing protected canister.

	public type WasmMemoryPersistence = {
		#keep;
		#replace;
	};

	public type CanisterInstallMode = {
		#reinstall;
		#upgrade : ?{
			skip_pre_upgrade : ?Bool;
			wasm_memory_persistence : ?WasmMemoryPersistence;
		};
	};

	public type InstallCodeArgs = {
		mode : CanisterInstallMode;
		canister_id : Principal;
		wasm_module : Blob;
		arg : Blob;
	};

	// --- canister snapshots ------------------------------------------------
	//
	// take: pre-upgrade safety net + the direct `takeCanisterSnapshot`
	// endpoint (`replace_snapshot` left null — always a fresh snapshot).
	// list: backs `listCanisterSnapshots`. load: backs the
	// `restore_canister_snapshot` governed action. delete: backs the
	// `delete_canister_snapshot` governed action.

	public type TakeCanisterSnapshotArgs = {
		canister_id : Principal;
		replace_snapshot : ?Blob;
	};

	public type Snapshot = {
		id : Blob;
		taken_at_timestamp : Nat64;
		total_size : Nat64;
	};

	public type ListCanisterSnapshotsArgs = { canister_id : Principal };

	public type LoadCanisterSnapshotArgs = {
		canister_id : Principal;
		snapshot_id : Blob;
		sender_canister_version : ?Nat64;
	};

	public type DeleteCanisterSnapshotArgs = {
		canister_id : Principal;
		snapshot_id : Blob;
	};

	// --- canister_info -----------------------------------------------------
	//
	// The canister's history, to tell whether a controller change landed
	// between the operator's read of the controllers and its own write.

	public type CanisterInfoArgs = {
		canister_id : Principal;
		num_requested_changes : ?Nat64;
	};

	public type ChangeOrigin = {
		#from_user : { user_id : Principal };
		#from_canister : { canister_id : Principal; canister_version : ?Nat64 };
	};

	/// Only the kinds that can set the controllers are declared (a
	/// `settings_change` does when its `controllers` is set): under `opt`, any
	/// other kind of change (code, snapshots, ones the IC adds later) decodes
	/// as `null`.
	public type ChangeDetails = {
		#controllers_change : { controllers : [Principal] };
		#settings_change : { controllers : ?[Principal] };
	};

	public type Change = {
		origin : ChangeOrigin;
		details : ?ChangeDetails;
	};

	public type CanisterInfoResult = {
		total_num_changes : Nat64;
		recent_changes : [Change];
		controllers : [Principal];
	};

	public type Management = actor {
		stop_canister : CanisterIdRecord -> async ();
		delete_canister : CanisterIdRecord -> async ();
		update_settings : UpdateSettingsArgs -> async ();
		install_code : InstallCodeArgs -> async ();
		take_canister_snapshot : TakeCanisterSnapshotArgs -> async Snapshot;
		list_canister_snapshots : ListCanisterSnapshotsArgs -> async [Snapshot];
		load_canister_snapshot : LoadCanisterSnapshotArgs -> async ();
		delete_canister_snapshot : DeleteCanisterSnapshotArgs -> async ();
		/// `canister_status` on the UPDATE path. The management canister
		/// exports it on both paths; `controllersOf` (invoked from the
		/// operator's update-only protect/unprotect flows) needs the update
		/// binding, since a `shared` function cannot call a `composite query`
		/// method. The read-only `canisterStatus` endpoint uses the composite
		/// binding below instead.
		canister_status : CanisterStatusArgs -> async CanisterStatusResult;
		canister_info : CanisterInfoArgs -> async CanisterInfoResult;
		/// 32 bytes of subnet-generated randomness. The only source of
		/// entropy available to a canister — there is no `Math.random`.
		raw_rand : () -> async Blob;
	};

	public let management : Management = actor ("aaaaa-aa");

	/// The management canister's read-only inspection methods, bound as
	/// `composite query` so the operator can forward them from its own
	/// `composite query` endpoints (`list_canisters` / `canisterStatus` /
	/// `canisterMetrics`) without an update round-trip. Separate from
	/// `Management` above because the same `canister_status` method is also
	/// needed on the update path (see `controllersOf`), and a single actor
	/// type cannot bind one method with two different call kinds.
	public type ManagementQuery = actor {
		list_canisters : composite query () -> async ListCanistersResult;
		canister_status : composite query CanisterStatusArgs -> async CanisterStatusResult;
		canister_metrics : composite query CanisterMetricsArgs -> async CanisterMetricsResult;
		fetch_canister_logs : composite query FetchCanisterLogsArgs -> async FetchCanisterLogsResult;
	};

	public let managementQuery : ManagementQuery = actor ("aaaaa-aa");

	/// The outcome of a batch delete: the coarse `#ok`/`#err` result plus the
	/// ids that were ACTUALLY deleted, so the caller can prune exactly those
	/// from any bookkeeping (e.g. the protected-canister set).
	public type DeleteCanistersOutcome = {
		result : Types.Result<()>;
		deleted : [Principal];
	};

	/// Stop + delete each canister in `ids`, sequentially, skipping `selfId`
	/// (the operator refuses to delete itself). Per-target failures are
	/// collected; if any target failed the whole batch is `#err(#Internal)`
	/// with a message listing the successes and rejects. Partial completion
	/// is possible and reported, not rolled back — canister deletion is not
	/// transactional. `deleted` lists exactly the ids that were removed.
	public func deleteCanisters(ids : [Principal], selfId : Principal) : async DeleteCanistersOutcome {
		var succeeded : Text = "";
		var failed : Text = "";
		var anyFailure = false;
		let deleted = List.empty<Principal>();
		for (id in ids.vals()) {
			if (Principal.equal(id, selfId)) {
				anyFailure := true;
				failed #= " " # Principal.toText(id) # "(refused: self)";
			} else {
				try {
					await management.stop_canister({ canister_id = id });
					await management.delete_canister({ canister_id = id });
					succeeded #= " " # Principal.toText(id);
					List.add(deleted, id);
				} catch (e) {
					anyFailure := true;
					failed #= " " # Principal.toText(id) # "(" # Error.message(e) # ")";
				};
			};
		};
		let result : Types.Result<()> = if (anyFailure) {
			#err(#Internal("deleted:" # succeeded # "; failed:" # failed));
		} else {
			#ok(());
		};
		{ result; deleted = List.toArray(deleted) };
	};

	// --- protected canisters -----------------------------------------------

	/// Read `canisterId`'s controller list. Fails (`#err(#Internal)`)
	/// rather than trapping if the call rejects.
	public func controllersOf(canisterId : Principal) : async Types.Result<[Principal]> {
		try {
			let s = await management.canister_status({ canister_id = canisterId });
			#ok(s.settings.controllers);
		} catch (e) {
			#err(#Internal(Error.message(e)));
		};
	};

	/// `canisterId`'s controllers, change count and last `changes` changes.
	/// Fails (`#err(#Internal)`) rather than trapping if the call rejects.
	///
	/// `async*`, like `setControllers`: the caller acts on the answer in the
	/// message that receives it, with no extra hop for a change to land in.
	public func canisterInfo(canisterId : Principal, changes : Nat64) : async* Types.Result<CanisterInfoResult> {
		try {
			#ok(await management.canister_info({ canister_id = canisterId; num_requested_changes = ?changes }));
		} catch (e) {
			#err(#Internal(Error.message(e)));
		};
	};

	/// Whether `canisterId` still exists, as the management canister answers
	/// `canister_info`, which any canister may ask of any other. `#gone` only for
	/// its "not found": a direct call to a deleted canister is rejected as
	/// `canister_reject`, like a refusal, so its code cannot tell. Anything
	/// else that fails is `#unknown`, which must never count as gone.
	public func presence(canisterId : Principal) : async* { #exists; #gone; #unknown } {
		try {
			ignore await management.canister_info({ canister_id = canisterId; num_requested_changes = ?0 });
			#exists;
		} catch (e) {
			let notFound = "Canister " # Principal.toText(canisterId) # " not found";
			if (Error.code(e) == #destination_invalid or Text.contains(Error.message(e), #text notFound)) #gone else #unknown;
		};
	};

	/// Replace `canisterId`'s full controller list. Fails (`#err(#Internal)`)
	/// rather than trapping on a management reject.
	///
	/// `async*`, so `update_settings` leaves in the caller's own message:
	/// whatever the caller checked just before still holds when it is sent.
	public func setControllers(canisterId : Principal, controllers : [Principal]) : async* Types.Result<()> {
		try {
			await management.update_settings({
				canister_id = canisterId;
				settings = { controllers = ?controllers };
			});
			#ok(());
		} catch (e) {
			#err(#Internal(Error.message(e)));
		};
	};

	// --- upgrade canister --------------------------------------------------

	/// Map the operator's install mode onto the management canister's,
	/// threading the `#upgrade` options through.
	public func toMgmtMode(
		mode : Types.CanisterInstallMode,
		skipPreUpgrade : Bool,
		wasmMemoryPersistence : ?Types.WasmMemoryPersistence
	) : CanisterInstallMode {
		switch (mode) {
			case (#reinstall) #reinstall;
			case (#upgrade) #upgrade(
				?{
					skip_pre_upgrade = ?skipPreUpgrade;
					wasm_memory_persistence = mapPersistence(wasmMemoryPersistence);
				}
			);
		};
	};

	func mapPersistence(p : ?Types.WasmMemoryPersistence) : ?WasmMemoryPersistence {
		switch (p) {
			case (?#keep) ?#keep;
			case (?#replace) ?#replace;
			case null null;
		};
	};

	/// Take a fresh snapshot of `canisterId`, returning its metadata. Fails
	/// (`#err(#Internal)`) rather than trapping on a management reject.
	public func takeSnapshot(canisterId : Principal) : async Types.Result<Snapshot> {
		try {
			let snapshot = await management.take_canister_snapshot({
				canister_id = canisterId;
				replace_snapshot = null;
			});
			#ok(snapshot);
		} catch (e) {
			#err(#Internal(Error.message(e)));
		};
	};

	/// List `canisterId`'s snapshots. Fails (`#err(#Internal)`) rather than
	/// trapping on a management reject.
	public func listSnapshots(canisterId : Principal) : async Types.Result<[Snapshot]> {
		try {
			#ok(await management.list_canister_snapshots({ canister_id = canisterId }));
		} catch (e) {
			#err(#Internal(Error.message(e)));
		};
	};

	/// Restore `canisterId` to snapshot `snapshotId`. Fails (`#err(#Internal)`)
	/// rather than trapping on a management reject.
	public func loadSnapshot(canisterId : Principal, snapshotId : Blob) : async Types.Result<()> {
		try {
			await management.load_canister_snapshot({
				canister_id = canisterId;
				snapshot_id = snapshotId;
				sender_canister_version = null;
			});
			#ok(());
		} catch (e) {
			#err(#Internal(Error.message(e)));
		};
	};

	/// Delete snapshot `snapshotId` of `canisterId`. Fails (`#err(#Internal)`)
	/// rather than trapping on a management reject.
	public func deleteSnapshot(canisterId : Principal, snapshotId : Blob) : async Types.Result<()> {
		try {
			await management.delete_canister_snapshot({
				canister_id = canisterId;
				snapshot_id = snapshotId;
			});
			#ok(());
		} catch (e) {
			#err(#Internal(Error.message(e)));
		};
	};

	/// Reinstall / upgrade `canisterId`'s code. Fails (`#err(#Internal)`)
	/// rather than trapping on a management reject.
	public func installCode(
		canisterId : Principal,
		mode : CanisterInstallMode,
		wasmModule : Blob,
		arg : Blob
	) : async Types.Result<()> {
		try {
			await management.install_code({
				mode;
				canister_id = canisterId;
				wasm_module = wasmModule;
				arg;
			});
			#ok(());
		} catch (e) {
			#err(#Internal(Error.message(e)));
		};
	};

	/// 32 bytes of subnet randomness. Fails (`#err(#Internal)`) rather than
	/// trapping on a management reject, like the other helpers here.
	public func rawRand() : async Types.Result<Blob> {
		try {
			#ok(await management.raw_rand());
		} catch (e) {
			#err(#Internal(Error.message(e)));
		};
	};
};
