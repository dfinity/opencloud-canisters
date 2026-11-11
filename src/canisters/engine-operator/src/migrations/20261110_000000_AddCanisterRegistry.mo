/// Migration 14 — adds `canisterRegistry`; its type is spelled out so a later change to the entry comes as its own migration.

import Map "mo:core/Map";

module {
	public func migration(_ : {}) : {
		canisterRegistry : Map.Map<Principal, { domains : Map.Map<Text, { #platform; #owner }> }>;
	} {
		{
			canisterRegistry = Map.empty<Principal, { domains : Map.Map<Text, { #platform; #owner }> }>();
		};
	};
};
