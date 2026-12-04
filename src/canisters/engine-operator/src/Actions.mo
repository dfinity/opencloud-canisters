/// engine-operator governance — the action registry.
///
/// This module is the ONLY place a new governed action touches. It owns,
/// per action kind:
///   * the stable `kind : Text` discriminator (the registry key and the
///     `ActionEnvelope.kind` written to stable memory — see `Governance.mo`);
///   * the mapping between the wire variant `Types.ProposalAction` and the
///     `{ kind; payload }` envelope (`to_candid` / `from_candid` of the
///     action's dedicated args record);
///   * submission-time `validate`;
///   * the code `defaultPolicy`.
///
/// Executors are NOT owned here: an action's effect (mutating the ACL,
/// awaiting the management canister) needs the actor's capabilities and is
/// wired in `main.mo`, which decodes the envelope and dispatches on `kind`.
/// Keeping the registry free of `async`/actor state is what keeps it a
/// pure, testable dispatch + config table.
///
/// UPGRADE SAFETY: `kind` is a plain `Text` and
/// every payload is the candid encoding of an all-`opt` args record, so:
///   * adding an action = new `Text` constant + wire tag + args record —
///     no stored-type change, no migration;
///   * retiring an action = deleting its code — any still-stored proposal
///     of that kind fails execution gracefully (`from_candid` returns
///     `null` for the unknown kind, surfaced as `#failed`), never a trap;
///   * evolving a payload = adding/removing `opt` fields — old stored blobs
///     keep decoding (candid treats an absent `opt` field as `null`).

import Blob "mo:core/Blob";
import Principal "mo:core/Principal";

import Sha256 "mo:sha2/Sha256";

import Types "./Types";

module {

	/// The gzip magic header (`1f 8b 08`): the first bytes of a gzip stream
	/// with the DEFLATE compression method. An upgrade wasm MUST be gzip
	/// compressed (see `validate`), so its bytes start with these.
	let GZIP_MAGIC : [Nat8] = [0x1f, 0x8b, 0x08];

	/// Max combined size of an upgrade's gzip `wasm_module` + `arg`, in bytes.
	/// 3 MiB (3 * 1024 * 1024) — comfortably above the largest IC protocol
	/// canister (the governance canister at ~2.3 MiB gzipped), so any real
	/// wasm is accepted while an absurd payload is rejected cleanly instead of
	/// trapping the ingress message.
	public let MAX_UPGRADE_WASM_AND_ARG_BYTES : Nat = 3_145_728;

	/// The frozen stored form of an action: a `Text` discriminator plus the
	/// candid encoding of the per-action args record. This record NEVER
	/// changes shape — it is the only action
	/// representation that crosses the upgrade boundary.
	public type ActionEnvelope = {
		kind : Text;
		payload : Blob;
	};

	// --- kind constants ----------------------------------------------------
	//
	// The stable registry keys. Changing one of these strings is a breaking
	// change for any already-stored proposal of that kind, so they are
	// append-only in practice — treat them as frozen.

	public let KIND_ADD_MEMBER : Text = "add_member";
	public let KIND_REMOVE_MEMBER : Text = "remove_member";
	public let KIND_DELETE_CANISTERS : Text = "delete_canisters";
	public let KIND_PROTECT_CANISTERS : Text = "protect_canisters";
	public let KIND_UNPROTECT_CANISTERS : Text = "unprotect_canisters";
	public let KIND_UPGRADE_CANISTER : Text = "upgrade_canister";
	public let KIND_RESTORE_CANISTER_SNAPSHOT : Text = "restore_canister_snapshot";
	public let KIND_DELETE_CANISTER_SNAPSHOT : Text = "delete_canister_snapshot";

	/// Every registered action kind, in a stable order. Drives
	/// `getGovernanceSettings` and the "is this action governed?" check
	/// that gates the direct endpoints (see `main.mo`).
	public let KINDS : [Text] = [
		KIND_ADD_MEMBER,
		KIND_REMOVE_MEMBER,
		KIND_DELETE_CANISTERS,
		KIND_PROTECT_CANISTERS,
		KIND_UNPROTECT_CANISTERS,
		KIND_UPGRADE_CANISTER,
		KIND_RESTORE_CANISTER_SNAPSHOT,
		KIND_DELETE_CANISTER_SNAPSHOT
	];

	/// Whether `kind` is a registered governed action.
	public func isRegistered(kind : Text) : Bool {
		for (k in KINDS.vals()) {
			if (k == kind) return true;
		};
		false;
	};

	// --- wire variant <-> kind --------------------------------------------

	/// The registry key for a wire action.
	public func kindOf(action : Types.ProposalAction) : Text {
		switch (action) {
			case (#AddMember(_)) KIND_ADD_MEMBER;
			case (#RemoveMember(_)) KIND_REMOVE_MEMBER;
			case (#DeleteCanisters(_)) KIND_DELETE_CANISTERS;
			case (#ProtectCanisters(_)) KIND_PROTECT_CANISTERS;
			case (#UnprotectCanisters(_)) KIND_UNPROTECT_CANISTERS;
			case (#UpgradeCanister(_)) KIND_UPGRADE_CANISTER;
			case (#RestoreCanisterSnapshot(_)) KIND_RESTORE_CANISTER_SNAPSHOT;
			case (#DeleteCanisterSnapshot(_)) KIND_DELETE_CANISTER_SNAPSHOT;
		};
	};

	/// Encode a wire action into its frozen envelope: `kind` from the static
	/// per-tag mapping, `payload = to_candid(<args record>)`. Total and
	/// trap-free (pure candid encoding of a shared record).
	public func encode(action : Types.ProposalAction) : ActionEnvelope {
		switch (action) {
			case (#AddMember(args)) { { kind = KIND_ADD_MEMBER; payload = to_candid (args) } };
			case (#RemoveMember(args)) { { kind = KIND_REMOVE_MEMBER; payload = to_candid (args) } };
			case (#DeleteCanisters(args)) { { kind = KIND_DELETE_CANISTERS; payload = to_candid (args) } };
			case (#ProtectCanisters(args)) {
				{ kind = KIND_PROTECT_CANISTERS; payload = to_candid (args) };
			};
			case (#UnprotectCanisters(args)) {
				{ kind = KIND_UNPROTECT_CANISTERS; payload = to_candid (args) };
			};
			case (#UpgradeCanister(args)) {
				{ kind = KIND_UPGRADE_CANISTER; payload = to_candid (args) };
			};
			case (#RestoreCanisterSnapshot(args)) {
				{ kind = KIND_RESTORE_CANISTER_SNAPSHOT; payload = to_candid (args) };
			};
			case (#DeleteCanisterSnapshot(args)) {
				{ kind = KIND_DELETE_CANISTER_SNAPSHOT; payload = to_candid (args) };
			};
		};
	};

	/// Decode a frozen envelope back into a wire action. Returns `null` for
	/// an unknown `kind` (a retired action) or a payload that fails to
	/// decode — the caller surfaces that as `#failed("unsupported action")`
	///. Never traps on stored data.
	public func decode(envelope : ActionEnvelope) : ?Types.ProposalAction {
		if (envelope.kind == KIND_ADD_MEMBER) {
			switch (from_candid (envelope.payload) : ?Types.AddMemberArgs) {
				case (?args) ?#AddMember(args);
				case null null;
			};
		} else if (envelope.kind == KIND_REMOVE_MEMBER) {
			switch (from_candid (envelope.payload) : ?Types.RemoveMemberArgs) {
				case (?args) ?#RemoveMember(args);
				case null null;
			};
		} else if (envelope.kind == KIND_DELETE_CANISTERS) {
			switch (from_candid (envelope.payload) : ?Types.DeleteCanistersArgs) {
				case (?args) ?#DeleteCanisters(args);
				case null null;
			};
		} else if (envelope.kind == KIND_PROTECT_CANISTERS) {
			switch (from_candid (envelope.payload) : ?Types.ProtectCanistersArgs) {
				case (?args) ?#ProtectCanisters(args);
				case null null;
			};
		} else if (envelope.kind == KIND_UNPROTECT_CANISTERS) {
			switch (from_candid (envelope.payload) : ?Types.ProtectCanistersArgs) {
				case (?args) ?#UnprotectCanisters(args);
				case null null;
			};
		} else if (envelope.kind == KIND_UPGRADE_CANISTER) {
			switch (from_candid (envelope.payload) : ?Types.UpgradeCanisterArgs) {
				case (?args) ?#UpgradeCanister(args);
				case null null;
			};
		} else if (envelope.kind == KIND_RESTORE_CANISTER_SNAPSHOT) {
			switch (from_candid (envelope.payload) : ?Types.RestoreCanisterSnapshotArgs) {
				case (?args) ?#RestoreCanisterSnapshot(args);
				case null null;
			};
		} else if (envelope.kind == KIND_DELETE_CANISTER_SNAPSHOT) {
			switch (from_candid (envelope.payload) : ?Types.DeleteCanisterSnapshotArgs) {
				case (?args) ?#DeleteCanisterSnapshot(args);
				case null null;
			};
		} else {
			null;
		};
	};

	// --- redaction of large payload fields ---------------------------------
	//
	// The `upgrade_canister` wasm / arg are only needed while the proposal is
	// open; the hashes describe them for audit. Redaction nulls those blobs
	// so a settled proposal reclaims memory and the read views never ship the
	// wasm. Other kinds carry no such blobs and pass through unchanged.

	/// Copy `action` with any large blob payloads (the upgrade wasm / arg)
	/// nulled, keeping the hashes. A no-op for kinds without such blobs.
	public func redactWire(action : Types.ProposalAction) : Types.ProposalAction {
		switch (action) {
			case (#UpgradeCanister(args)) {
				#UpgradeCanister({ args with wasm_module = null; arg = null });
			};
			case (other) other;
		};
	};

	/// The stored form of `redactWire`: decode, redact, re-encode. A payload
	/// that fails to decode (a retired kind) is returned unchanged.
	public func redactEnvelope(envelope : ActionEnvelope) : ActionEnvelope {
		switch (decode(envelope)) {
			case (?action) encode(redactWire(action));
			case null envelope;
		};
	};

	// --- default policies (code table) -------------------------------------
	//
	// One policy value per kind. Changing a default is a normal wasm
	// upgrade; per-engine overrides are stored (see `Governance.mo`).
	// These default values are provisional and tunable via a wasm upgrade.

	public func defaultPolicy(kind : Text) : Types.Policy {
		if (kind == KIND_ADD_MEMBER) {
			#Approvals({ count = ?1 });
		} else if (kind == KIND_REMOVE_MEMBER) {
			#Majority({ percent = ?66 });
		} else if (kind == KIND_DELETE_CANISTERS) {
			// delete_canisters is the governed path for deleting canisters —
			// notably protected ones (deleting non-protected canisters can also
			// go through the direct endpoint). Destructive, so one other
			// admin's approval is the default.
			#Approvals({ count = ?1 });
		} else if (kind == KIND_PROTECT_CANISTERS) {
			// Protecting removes every other controller, so one admin must not
			// lock the others out alone: one other admin's approval by default.
			#Approvals({ count = ?1 });
		} else if (kind == KIND_UNPROTECT_CANISTERS) {
			// Unprotecting hands control BACK to a principal — a weakening move —
			// so it needs one other admin's approval by default.
			#Approvals({ count = ?1 });
		} else if (kind == KIND_UPGRADE_CANISTER) {
			// Upgrading a protected canister replaces its code — the most
			// consequential change to a canister the engine chose to protect —
			// so it needs one other admin's approval by default.
			#Approvals({ count = ?1 });
		} else if (kind == KIND_RESTORE_CANISTER_SNAPSHOT) {
			// Restoring rolls a protected canister back to a snapshot —
			// destructive to current state — so one other admin's approval.
			#Approvals({ count = ?1 });
		} else if (kind == KIND_DELETE_CANISTER_SNAPSHOT) {
			// Deleting a snapshot removes a rollback point for good, so one
			// other admin's approval.
			#Approvals({ count = ?1 });
		} else {
			// Unknown kind — most conservative default. Unreachable for
			// registered kinds; a safety net only.
			#Unanimous;
		};
	};

	// --- validation --------------------------------------------------------
	//
	// Pure/structural submission-time preflight; ACL-hierarchy and
	// world-state checks run in the executor (see `main.mo`).

	/// `selfId` is the operator's own canister id, used to reject a
	/// self-delete.
	public func validate(action : Types.ProposalAction, selfId : Principal) : Types.Result<()> {
		switch (action) {
			case (#AddMember(args)) {
				switch (args.principal_id, args.role) {
					case (?_, ?role) {
						// Singleton roles can never be added through governance
						// (mirrors `Acl.addMember`).
						switch (role) {
							case (#EngineOwner or #PlatformAdmin) #err(#BadRequest("owner and platform admin roles cannot be added"));
							case _ #ok(());
						};
					};
					case (null, _) #err(#BadRequest("principal_id is required"));
					case (_, null) #err(#BadRequest("role is required"));
				};
			};
			case (#RemoveMember(args)) {
				switch (args.principal_id) {
					case (?_) #ok(());
					case null #err(#BadRequest("principal_id is required"));
				};
			};
			// delete_canisters may delete any canisters (protected or not) via
			// governance. Structural preflight only (non-null, non-empty,
			// not-self).
			case (#DeleteCanisters(args)) {
				switch (args.canister_ids) {
					case (?ids) {
						if (ids.size() == 0) return #err(#BadRequest("canister_ids must not be empty"));
						// The operator refuses to delete itself.
						for (id in ids.vals()) {
							if (Principal.equal(id, selfId)) {
								return #err(#BadRequest("refusing to delete the operator's own canister"));
							};
						};
						#ok(());
					};
					case null #err(#BadRequest("canister_ids is required"));
				};
			};
			// Protect / unprotect: structural preflight only (non-null,
			// non-empty; protect also not-self). The controller change
			// (protect) and the protected-set membership (unprotect) are
			// world-state steps that run in the executor (see `main.mo`).
			case (#ProtectCanisters(args)) {
				switch (args.canister_ids) {
					case (?ids) {
						if (ids.size() == 0) return #err(#BadRequest("canister_ids must not be empty"));
						// Protecting the operator would replace its own controllers.
						for (id in ids.vals()) {
							if (Principal.equal(id, selfId)) {
								return #err(#BadRequest("refusing to protect the operator's own canister"));
							};
						};
						#ok(());
					};
					case null #err(#BadRequest("canister_ids is required"));
				};
			};
			case (#UnprotectCanisters(args)) {
				switch (args.canister_ids) {
					case (?ids) {
						if (ids.size() == 0) return #err(#BadRequest("canister_ids must not be empty"));
						#ok(());
					};
					case null #err(#BadRequest("canister_ids is required"));
				};
			};
			// Structural + integrity preflight; protected-set membership is a
			// world-state check that runs in the executor (see `main.mo`).
			case (#UpgradeCanister(args)) validateUpgrade(args, selfId);
			// Structural preflight (required fields, not-self); protected-set
			// membership runs in the executor.
			case (#RestoreCanisterSnapshot(args)) {
				switch (args.canister_id, args.snapshot_id) {
					case (?canisterId, ?_) {
						if (Principal.equal(canisterId, selfId)) {
							return #err(#BadRequest("refusing to restore the operator's own canister"));
						};
						#ok(());
					};
					case (null, _) #err(#BadRequest("canister_id is required"));
					case (_, null) #err(#BadRequest("snapshot_id is required"));
				};
			};
			case (#DeleteCanisterSnapshot(args)) {
				switch (args.canister_id, args.snapshot_id) {
					case (?canisterId, ?_) {
						if (Principal.equal(canisterId, selfId)) {
							return #err(#BadRequest("refusing to delete a snapshot of the operator's own canister"));
						};
						#ok(());
					};
					case (null, _) #err(#BadRequest("canister_id is required"));
					case (_, null) #err(#BadRequest("snapshot_id is required"));
				};
			};
		};
	};

	/// Preflight an `#UpgradeCanister` payload: require the target / mode /
	/// wasm, refuse the operator itself, require the wasm to be gzip, and
	/// verify the SHA-256 of the wasm and arg match the bytes (an absent arg
	/// hashes the empty blob).
	func validateUpgrade(args : Types.UpgradeCanisterArgs, selfId : Principal) : Types.Result<()> {
		let canisterId = switch (args.canister_id) {
			case (?c) c;
			case null return #err(#BadRequest("canister_id is required"));
		};
		if (Principal.equal(canisterId, selfId)) {
			return #err(#BadRequest("refusing to upgrade the operator's own canister"));
		};
		switch (args.mode) {
			case (?_) ();
			case null return #err(#BadRequest("mode is required"));
		};
		let wasm = switch (args.wasm_module) {
			case (?w) w;
			case null return #err(#BadRequest("wasm_module is required"));
		};
		if (wasm.size() == 0) return #err(#BadRequest("wasm_module must not be empty"));
		if (not isGzip(wasm)) {
			return #err(#BadRequest("wasm_module must be gzip compressed"));
		};
		let argSize = switch (args.arg) { case (?a) a.size(); case null 0 };
		if (wasm.size() + argSize > MAX_UPGRADE_WASM_AND_ARG_BYTES) {
			return #err(#BadRequest("wasm_module and arg exceed the maximum allowed size"));
		};
		switch (args.wasm_sha256) {
			case null return #err(#BadRequest("wasm_sha256 is required"));
			case (?claimed) {
				if (not Blob.equal(claimed, Sha256.fromBlob(#sha256, wasm))) {
					return #err(#BadRequest("wasm_sha256 does not match wasm_module"));
				};
			};
		};
		let arg = switch (args.arg) { case (?a) a; case null "" : Blob };
		switch (args.arg_sha256) {
			case null return #err(#BadRequest("arg_sha256 is required"));
			case (?claimed) {
				if (not Blob.equal(claimed, Sha256.fromBlob(#sha256, arg))) {
					return #err(#BadRequest("arg_sha256 does not match arg"));
				};
			};
		};
		#ok(());
	};

	/// Whether `wasm` begins with the gzip magic header (`1f 8b 08`). Reads
	/// only the first `GZIP_MAGIC.size()` bytes via the blob iterator — it
	/// never materializes the whole (multi-MB) blob into an array.
	func isGzip(wasm : Blob) : Bool {
		if (wasm.size() < GZIP_MAGIC.size()) return false;
		var i = 0;
		label scan for (b in wasm.values()) {
			if (i >= GZIP_MAGIC.size()) break scan;
			if (b != GZIP_MAGIC[i]) return false;
			i += 1;
		};
		true;
	};
};
