/// Migration 1 — drop the stored `permissions` map.
///
/// Permissions were previously persisted as a `role -> [permission]`
/// `Map`. They are now derived on the fly from the static
/// `Acl.permissionsFor` table (see `Acl.mo`), so the stored map is dead
/// weight — and keeping the permission variant in stable memory means
/// every extension of it is a stable-memory incompatibility.
///
/// This migration consumes (removes) the `permissions` field. Its input
/// spells the OLD stored type inline — a `Map` keyed by `Role` with a
/// permission-variant value that still includes `#CreateCanister` — so
/// the chain stays consistent with what deployed canisters hold, without
/// depending on the current `Types` module (whose `Permission` type has
/// since been renamed to the wire-only `OpsPermission`).

import Map "mo:core/Map";

import Types "../Types";

module {
	/// The persisted permission variant as it existed before this
	/// migration — the four original permissions, WITHOUT
	/// `#CreateCanister`. That variant was only ever added to the wire
	/// type and never reached stable memory (adding it was
	/// memory-incompatible, which is exactly why we're dropping the
	/// stored map). Spelled inline so the migration input matches the
	/// deployed stable shape regardless of later `Types` changes.
	type StoredPermission = {
		#ManageEngine;
		#ManageMembers;
		#Deploy;
		#ViewEngine;
	};

	public func migration(
		_ : { var permissions : Map.Map<Types.Role, [StoredPermission]> }
	) : {} {
		{};
	};
};
