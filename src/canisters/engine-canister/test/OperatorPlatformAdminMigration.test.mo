/// Runs `20261111_000000_OperatorPlatformAdmin` and traps on the first
/// mismatch: the uploader in place stays new operators' platform admin, and
/// with no wasm uploaded there is none. Driven by the backend integration test
/// `engine_canister_migration_tests` through `moc -r`; not part of the
/// canister build.

import Debug "mo:core/Debug";
import Principal "mo:core/Principal";

import Migration "../src/migrations/20261111_000000_OperatorPlatformAdmin";

let backend = Principal.fromText("aaaaa-aa");

let uploaded = Migration.migration({
	var operatorWasm = ?{ wasm = "\00asm" : Blob; platform_admin = backend };
});
assert uploaded.operatorWasm == ?("\00asm" : Blob);
assert uploaded.operatorPlatformAdmin == ?backend;

let none = Migration.migration({
	var operatorWasm : ?{ wasm : Blob; platform_admin : Principal } = null;
});
assert none.operatorWasm == null;
assert none.operatorPlatformAdmin == null;

Debug.print("OPERATOR PLATFORM ADMIN MIGRATION OK");
