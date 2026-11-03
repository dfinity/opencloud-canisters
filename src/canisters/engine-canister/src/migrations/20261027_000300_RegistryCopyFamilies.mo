/// Migration 20 — the registry copy keeps more of the registry.
///
/// The copy (`registryCopy`, `RegistryMirror.mo`) now also keeps the routing
/// table's shards (`canister_ranges_`), the NNS subnet's id
/// (`nns_subnet_id`) and the elected replica versions (`replica_version_`,
/// `standard_engine_replica_version`). Their history is not in it, and the
/// registry's change log is the only way to list a key family, so the copy is
/// emptied back to version 0: the registry sync replays the whole history
/// again, and until it has caught up `listAvailableNodes` and the registry
/// reads answer nothing.
///
/// Reads `registryCopy` at the shape `20261027_000000_RegistryCopy` wrote and
/// writes it back empty at the same shape.

import Map "mo:core/Map";

module {
	type Copy = {
		var version : Nat64;
		var latest : Nat64;
		values : Map.Map<Text, { value : Blob; version : Nat64 }>;
	};

	public func migration(_ : { var registryCopy : Copy }) : { var registryCopy : Copy } {
		{
			var registryCopy = {
				var version : Nat64 = 0;
				var latest : Nat64 = 0;
				values = Map.empty<Text, { value : Blob; version : Nat64 }>();
			};
		};
	};
};
