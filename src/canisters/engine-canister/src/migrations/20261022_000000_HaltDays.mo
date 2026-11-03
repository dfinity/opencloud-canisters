/// Migration 14 — engines' halt lines.
///
/// One new store, empty: `haltDays`, engine → the days before its drain at
/// which the canister halts it for non-payment (`setHaltDays`). Empty, so no
/// engine is halted by the canister until its owner, or a platform admin,
/// draws a line.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";

module {
	public func migration(_ : {}) : { var haltDays : Map.Map<Text, Nat> } {
		{ var haltDays = Map.empty<Text, Nat>() };
	};
};
