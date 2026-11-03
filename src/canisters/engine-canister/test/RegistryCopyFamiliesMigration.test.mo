/// Runs `20261027_000300_RegistryCopyFamilies` on a registry copy that has
/// caught up and traps on the first mismatch: the copy comes out empty at
/// version 0, so the sync replays the whole history into it with the
/// families it now keeps. Driven by the backend integration test
/// `engine_canister_migration_tests` through `moc -r`; not part of the
/// canister build.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Text "mo:core/Text";

import RegistryMirror "../src/RegistryMirror";
import Migration "../src/migrations/20261027_000300_RegistryCopyFamilies";

let values = Map.empty<Text, { value : Blob; version : Nat64 }>();
Map.add(values, Text.compare, "subnet_list", { value = "\12\01\00" : Blob; version = 3 : Nat64 });
Map.add(values, Text.compare, "node_record_n1", { value = "\32\00" : Blob; version = 65_124 : Nat64 });

let migrated = Migration.migration({
	var registryCopy = { var version : Nat64 = 65_124; var latest : Nat64 = 65_124; values };
}).registryCopy;

assert migrated.version == 0;
assert migrated.latest == 0;
assert Map.size(migrated.values) == 0;
// Empty, it is not caught up, so nothing is read off it until it has replayed.
assert not RegistryMirror.Service(migrated).caughtUp();

Debug.print("REGISTRY COPY FAMILIES MIGRATION OK");
