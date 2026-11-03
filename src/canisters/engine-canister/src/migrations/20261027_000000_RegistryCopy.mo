/// Migration 17 — the canister's registry copy.
///
/// One new store, empty at version 0: `registryCopy`, registry key → its
/// latest value, for the node, node-operator, subnet, API boundary node and
/// datacenter records and the subnet list (`RegistryMirror.mo`). The
/// registry sync fills it from the registry's whole history, and until it
/// has caught up `listAvailableNodes` answers nothing.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";

module {
	public func migration(_ : {}) : {
		var registryCopy : {
			var version : Nat64;
			var latest : Nat64;
			values : Map.Map<Text, { value : Blob; version : Nat64 }>;
		};
	} {
		{
			var registryCopy = {
				var version : Nat64 = 0;
				var latest : Nat64 = 0;
				values = Map.empty<Text, { value : Blob; version : Nat64 }>();
			};
		};
	};
};
