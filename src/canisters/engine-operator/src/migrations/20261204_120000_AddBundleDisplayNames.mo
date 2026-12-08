/// Migration 22: a display name and an icon per bundle canister.
///
/// Reshapes `bundles`: each canister of a bundle gains `display_name` and
/// `icon`, what people see for it, which the operator passes on in
/// `on_config_update`. Every canister already in a bundle carries over with
/// neither. The types are spelled out here, as `AddBundles` spelled out the
/// shape this step reads.

import Array "mo:core/Array";
import Map "mo:core/Map";

module {
	type OldCanister = { name : Text; canister_id : Principal; domains : [Text] };

	type OldBundle = {
		name : Text;
		sign_in : ?Text;
		canisters : [OldCanister];
		updated_by : Principal;
		updated_at : Nat64;
	};

	type Canister = {
		name : Text;
		canister_id : Principal;
		domains : [Text];
		display_name : ?Text;
		icon : ?Text;
	};

	type Bundle = {
		name : Text;
		sign_in : ?Text;
		canisters : [Canister];
		updated_by : Principal;
		updated_at : Nat64;
	};

	public func migration(
		old : {
			bundles : {
				byName : Map.Map<Text, OldBundle>;
				byCanister : Map.Map<Principal, Text>;
			};
		}
	) : {
		bundles : {
			byName : Map.Map<Text, Bundle>;
			byCanister : Map.Map<Principal, Text>;
		};
	} {
		let byName = Map.map<Text, OldBundle, Bundle>(
			old.bundles.byName,
			func(_, b) = {
				b with canisters = Array.map<OldCanister, Canister>(b.canisters, func(c) = { c with display_name = null; icon = null })
			}
		);
		{ bundles = { byName; byCanister = old.bundles.byCanister } };
	};
};
