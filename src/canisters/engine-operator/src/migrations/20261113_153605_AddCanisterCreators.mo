/// Migration 15 — who asked for each canister the operator creates.
///
/// One new stable field, empty on introduction:
///   * `canisterCreators` — canister id → the principal whose
///     `create_canister` or `proxy` call created it. A canister created
///     before this step, or not through the operator, has no entry.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";

module {
	public func migration(_ : {}) : {
		canisterCreators : Map.Map<Principal, Principal>;
	} {
		{ canisterCreators = Map.empty<Principal, Principal>() };
	};
};
