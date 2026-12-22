/// Migration 35 — console principals linked to node providers.
///
/// One new store, empty: `providerLinks`, the principals a node provider
/// links to itself (`linkProviderPrincipal`), keyed by the linked principal.
/// Empty, so only a provider's own principal acts for it until it links one.
///
/// Output-only, so existing state carries through unchanged. The shape is
/// spelled out rather than read off `Types` so this step keeps type-checking
/// against what it wrote should the live type ever change.

import Map "mo:core/Map";

module {
	type ProviderLink = {
		principal : Principal;
		provider : Principal;
		linked_at : Int64;
	};

	public func migration(_ : {}) : {
		var providerLinks : Map.Map<Principal, ProviderLink>;
	} {
		{ var providerLinks = Map.empty<Principal, ProviderLink>() };
	};
};
