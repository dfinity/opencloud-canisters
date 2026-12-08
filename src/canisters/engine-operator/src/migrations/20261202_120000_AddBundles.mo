/// Migration 21: bundles.
///
/// One new stable field, empty on introduction:
///   * `bundles`: named lists of canisters that trust each other, with the
///     domains asked for each, and the bundle each canister is in (see
///     `Bundles.mo`). The types are spelled
///     out here, so a later change to them arrives as a migration of its
///     own.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";

module {
	type Canister = { name : Text; canister_id : Principal; domains : [Text] };

	type Bundle = {
		name : Text;
		sign_in : ?Text;
		canisters : [Canister];
		updated_by : Principal;
		updated_at : Nat64;
	};

	public func migration(_ : {}) : {
		bundles : {
			byName : Map.Map<Text, Bundle>;
			byCanister : Map.Map<Principal, Text>;
		};
	} {
		{
			bundles = {
				byName = Map.empty<Text, Bundle>();
				byCanister = Map.empty<Principal, Text>();
			};
		};
	};
};
