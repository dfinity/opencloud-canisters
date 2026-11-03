/// Migration 0 — mints the initial state: an empty `principal -> role`
/// members map (seeded from install args in the actor body), an empty
/// `role -> [permission]` map, and the default Caffeine settings. Each
/// future schema change is a NEW dated file under `migrations/`.
///
/// NOTE: the `permissions` map minted here is dropped again by the later
/// `DropPermissions` migration. It is kept in this file (spelled inline,
/// not via `Types`/`Acl`) because migrations are immutable — a lagging
/// canister replays the whole chain, so this step must keep producing the
/// exact stored shape deployed canisters were installed with, regardless
/// of later `Types`/`Acl` changes.

import Map "mo:core/Map";

import Caffeine "../Caffeine";
import Types "../Types";

module {
	/// The persisted permission variant as it existed at install time.
	///
	/// This is exactly the shape deployed canisters hold in stable
	/// memory: the four original permissions, WITHOUT `#CreateCanister`
	/// (that variant was only ever added to the wire type — it never
	/// shipped to stable memory, since adding it was memory-incompatible,
	/// which is what motivated dropping the stored map entirely).
	type StoredPermission = {
		#ManageEngine;
		#ManageMembers;
		#Deploy;
		#ViewEngine;
	};

	public func migration(_ : {}) : {
		var members : Map.Map<Principal, Types.Role>;
		var permissions : Map.Map<Types.Role, [StoredPermission]>;
		var caffeineSettings : Caffeine.Settings;
	} {
		{
			var members = Map.empty<Principal, Types.Role>();
			var permissions = Map.empty<Types.Role, [StoredPermission]>();
			var caffeineSettings = Caffeine.initialSettings();
		};
	};
};
