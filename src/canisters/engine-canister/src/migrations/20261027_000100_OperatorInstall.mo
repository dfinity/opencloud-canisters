/// Migration 18 — the canister installs its engines' operators.
///
/// Two new stores: `operatorWasm`, `null`, the engine-operator wasm a platform
/// admin uploads (`setOperatorWasm`) together with that admin; and
/// `operatorCreations`, empty, each engine's operator canister, with the
/// platform admin it was created for, from its creation until it is a subnet
/// admin. No operator is installed until a wasm is uploaded.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";

module {
	public func migration(_ : {}) : {
		var operatorWasm : ?{ wasm : Blob; platform_admin : Principal };
		var operatorCreations : Map.Map<Text, { canister_id : Principal; platform_admin : Principal }>;
	} {
		{
			var operatorWasm = null;
			var operatorCreations = Map.empty<Text, { canister_id : Principal; platform_admin : Principal }>();
		};
	};
};
