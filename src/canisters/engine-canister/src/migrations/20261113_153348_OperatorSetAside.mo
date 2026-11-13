/// Migration 33 — the operator roll-out sets aside an operator whose upgrade
/// failed and goes on to the others, rather than halting for it.
///
/// Adds `operatorSetAsides`, empty: no operator is set aside yet.
///
/// Output-only, so existing state carries through unchanged. The shape is
/// spelled out rather than read off `OperatorUpgrades` so this step keeps
/// type-checking against what it wrote should the live type ever change.

import Map "mo:core/Map";

module {
	public type V1SetAside = {
		operator : Principal;
		target : Blob;
		failures : Nat;
		error : Text;
		failed_at : Int64;
		retry_at : Int64;
		counted : Bool;
	};

	public func migration(_ : {}) : {
		var operatorSetAsides : Map.Map<Text, V1SetAside>;
	} {
		{ var operatorSetAsides = Map.empty<Text, V1SetAside>() };
	};
};
