/// Migration 25 — the canister upgrades the operators it did not install
/// with the wasm in place.
///
/// Two new stores: `operatorRollout`, off, with no canary, no halt and no
/// wasm to upgrade from, so no operator is upgraded until a platform admin
/// turns it on (`setOperatorRollout`) and a wasm replaces the one in place
/// (`setOperatorWasm`); and `operatorChecks`, empty, what each engine's
/// operator was last found running.
///
/// Output-only, so existing state carries through unchanged. The shapes are
/// spelled out rather than read off `OperatorUpgrades` so this step keeps
/// type-checking against what it wrote should the live types ever change.

import Map "mo:core/Map";

module {
	public func migration(_ : {}) : {
		var operatorRollout : {
			settings : { enabled : Bool; canaries : [Text] };
			halted : ?Text;
			upgrade_from : [Blob];
		};
		var operatorChecks : Map.Map<Text, { operator : Principal; module_hash : ?Blob; checked_at : Int64; upgraded_at : ?Int64; error : ?Text }>;
	} {
		{
			var operatorRollout = {
				settings = { enabled = false; canaries = [] };
				halted = null;
				upgrade_from = [];
			};
			var operatorChecks = Map.empty<Text, { operator : Principal; module_hash : ?Blob; checked_at : Int64; upgraded_at : ?Int64; error : ?Text }>();
		};
	};
};
