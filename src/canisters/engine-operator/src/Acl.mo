/// engine-operator access control.
///
/// Members are a single `Map<Principal, Role>` — every principal has
/// exactly one role. There must always be exactly one `#PlatformAdmin`
/// and one `#EngineOwner`; `#EngineAdmin`/`#EngineDeveloper` are capped
/// by [`MAX_ENGINE_ADMINS`] / [`MAX_ENGINE_DEVELOPERS`].
///
/// User management (`addMember` / `removeMember`) is gated by a strict
/// hierarchy — a higher tier manages every lower tier (see `canManage`).
/// The `#EngineOwner` / `#PlatformAdmin` singletons are seeded
/// install-only and cannot be granted or revoked through this API.
///
/// Permissions are NOT stored: a role's operational permissions are
/// derived on the fly from the static `permissionsFor` table. This keeps
/// `OpsPermission` a pure wire type — extending it is never a
/// stable-memory incompatibility.
///
/// `mo:core/Map` is mutable; mutating helpers mutate the passed map in
/// place. The `Api` is stateless and instantiated once in `main.mo`.

import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Principal "mo:core/Principal";

import Types "./Types";

module {

	/// `principal -> role`. One role per principal.
	public type Members = Map.Map<Principal, Types.Role>;

	// --- role caps ---
	// Sanity limits per managed role, enforced by `addMember`. The
	// singleton roles are seeded install-only, so they need no cap.

	public let MAX_ENGINE_DEVELOPERS : Nat = 50;
	public let MAX_ENGINE_ADMINS : Nat = 25;
	public let MAX_ENGINE_OWNERS : Nat = 1;

	/// Outcome of a user-management mutation, mapped to a candid `Error`
	/// in `main.mo`.
	public type ManageResult = {
		#Ok;
		#Unauthorized;
		#CapExceeded;
		#ImmutableRole;
		#NoSuchMember;
		#AlreadyMember;
	};

	public class Api() {

		public func emptyMembers() : Members = Map.empty<Principal, Types.Role>();

		// --- members (seed + reads) ---

		/// Assign `role` to `p` only if `p` has no role yet. Returns
		/// whether it was set. Used for install-time seeding.
		public func seedMember(m : Members, p : Principal, role : Types.Role) : Bool {
			switch (Map.get(m, Principal.compare, p)) {
				case (?_) false;
				case null { Map.add(m, Principal.compare, p, role); true };
			};
		};

		/// The role held by `p`, if any.
		public func roleOf(m : Members, p : Principal) : ?Types.Role = Map.get(m, Principal.compare, p);

		/// Whether `p` is the platform admin or the engine owner.
		public func isPlatformAdminOrEngineOwner(m : Members, p : Principal) : Bool {
			switch (roleOf(m, p)) {
				case (?#PlatformAdmin or ?#EngineOwner) true;
				case _ false;
			};
		};

		/// Whether `p` is the platform admin specifically — strictly narrower
		/// than [`isPlatformAdminOrEngineOwner`], for the platform-level
		/// settings a tenant has no business changing (recording the
		/// engine-canister trust edge).
		public func isPlatformAdmin(m : Members, p : Principal) : Bool {
			switch (roleOf(m, p)) {
				case (?#PlatformAdmin) true;
				case _ false;
			};
		};

		/// Whether `p` holds any role — i.e. is a member of this engine's
		/// operator ACL. Gates the read-only fleet-inspection methods.
		public func isMember(m : Members, p : Principal) : Bool {
			roleOf(m, p) != null;
		};

		/// All members as `(principal, role)` records.
		public func members(m : Members) : [Types.Member] {
			Iter.toArray(
				Iter.map<(Principal, Types.Role), Types.Member>(
					Map.entries(m),
					func((principal_id, role)) = { principal_id; role }
				)
			);
		};

		/// The single principal holding `role`, if present. For the
		/// singleton roles (`#PlatformAdmin`, `#EngineOwner`) this is
		/// the owner/admin; for the multi-member roles it returns the
		/// first match and is not meaningful.
		public func principalWithRole(m : Members, role : Types.Role) : ?Principal {
			for ((p, r) in Map.entries(m)) {
				if (r == role) return ?p;
			};
			null;
		};

		/// Every principal holding `role`.
		public func principalsWithRole(m : Members, role : Types.Role) : [Principal] {
			let out = Iter.filter<(Principal, Types.Role)>(Map.entries(m), func((_, r)) = r == role);
			Iter.toArray(Iter.map<(Principal, Types.Role), Principal>(out, func((p, _)) = p));
		};

		/// How many members currently hold `role`.
		public func countRole(m : Members, role : Types.Role) : Nat {
			var n = 0;
			for ((_, r) in Map.entries(m)) {
				if (r == role) n += 1;
			};
			n;
		};

		// --- user management (hierarchy + caps) ---

		/// The configured cap for a role.
		public func capFor(role : Types.Role) : Nat {
			switch (role) {
				case (#EngineDeveloper) MAX_ENGINE_DEVELOPERS;
				case (#EngineAdmin) MAX_ENGINE_ADMINS;
				case (#EngineOwner) MAX_ENGINE_OWNERS;
				case (#PlatformAdmin) 1;
			};
		};

		/// Whether `role` is a seeded singleton this API must not add/remove.
		public func isSingletonRole(role : Types.Role) : Bool {
			switch (role) {
				case (#EngineOwner or #PlatformAdmin) true;
				case _ false;
			};
		};

		/// Whether `managerRole` may add/remove a member with `targetRole`
		/// (strict hierarchy, higher tiers inherit). Singleton targets
		/// return `false`; the mutations also guard them explicitly.
		public func canManage(managerRole : Types.Role, targetRole : Types.Role) : Bool {
			switch (managerRole, targetRole) {
				case (#PlatformAdmin, #EngineAdmin or #EngineDeveloper) true;
				case (#EngineOwner, #EngineAdmin or #EngineDeveloper) true;
				case (#EngineAdmin, #EngineDeveloper) true;
				case _ false;
			};
		};

		/// Whether a caller with `callerRole` may write the name of a target
		/// with `targetRole` (`null`: not a member). A name can pass for
		/// another principal, so nobody names a peer or a higher role: the
		/// owner names anyone, itself too, as nobody outranks it; an admin
		/// names developers and non-members only. The platform admin names
		/// nobody: it is one principal on every engine, and the console writes
		/// names as the signed-in user.
		public func canName(callerRole : ?Types.Role, targetRole : ?Types.Role) : Bool {
			switch (callerRole, targetRole) {
				case (?#EngineOwner, _) true;
				case (?#EngineAdmin, null or ?#EngineDeveloper) true;
				case _ false;
			};
		};

		/// Grant `role` to `target`, authorized by `caller`. Enforces the
		/// hierarchy, singleton guard, per-role cap, and one role per
		/// principal.
		public func addMember(
			m : Members,
			caller : Principal,
			target : Principal,
			role : Types.Role
		) : ManageResult {
			if (isSingletonRole(role)) return #ImmutableRole;
			let callerRole = switch (roleOf(m, caller)) {
				case (?r) r;
				case null return #Unauthorized;
			};
			if (not canManage(callerRole, role)) return #Unauthorized;
			if (roleOf(m, target) != null) return #AlreadyMember;
			if (countRole(m, role) >= capFor(role)) return #CapExceeded;
			Map.add(m, Principal.compare, target, role);
			#Ok;
		};

		/// Revoke `target`'s role, authorized by `caller`. Enforces the
		/// management hierarchy and the singleton-role guard.
		public func removeMember(
			m : Members,
			caller : Principal,
			target : Principal
		) : ManageResult {
			let targetRole = switch (roleOf(m, target)) {
				case (?r) r;
				case null return #NoSuchMember;
			};
			// The owner / platform-admin singletons cannot be revoked here.
			if (isSingletonRole(targetRole)) return #ImmutableRole;
			let callerRole = switch (roleOf(m, caller)) {
				case (?r) r;
				case null return #Unauthorized;
			};
			if (not canManage(callerRole, targetRole)) return #Unauthorized;
			Map.remove(m, Principal.compare, target);
			#Ok;
		};

		// --- permissions ---

		/// The operational permission set granted by `role`.
		///
		/// Mirrors the backend's role→permission table
		/// (`src/backend/src/services/rbac.rs`, `EngineRole::permissions`):
		/// handlers check permissions, never role identity, so the matrix
		/// lives in one place. This static table is the sole source of
		/// truth — permissions are NOT persisted, so `OpsPermission` stays
		/// a pure wire type.
		public func permissionsFor(role : Types.Role) : [Types.OpsPermission] {
			switch (role) {
				// Platform admin + engine owner: create canisters, manage
				// protected canisters, delete non-protected canisters, refresh
				// the subnet node set, and manage inference (providers on/off,
				// the IIG API key); and, as the singleton owners, everything
				// else added here later.
				case (#PlatformAdmin or #EngineOwner) [#CreateCanister, #ManageProtectedCanisters, #DeleteCanisters, #RefreshSubnetNodes, #ManageInference];
				// Engine admin: same operational set.
				case (#EngineAdmin) [#CreateCanister, #ManageProtectedCanisters, #DeleteCanisters, #RefreshSubnetNodes, #ManageInference];
				// Engine developer: canister creation only.
				case (#EngineDeveloper) [#CreateCanister];
			};
		};

		/// Whether `caller`'s role grants `perm`.
		public func hasPermission(
			m : Members,
			caller : Principal,
			perm : Types.OpsPermission
		) : Bool {
			switch (roleOf(m, caller)) {
				case null false;
				case (?role) {
					for (granted in permissionsFor(role).vals()) {
						if (granted == perm) return true;
					};
					false;
				};
			};
		};
	};
};
