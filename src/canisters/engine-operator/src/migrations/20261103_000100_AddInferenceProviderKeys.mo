/// Migration 11 — the keys of the inference providers other than IIG.
///
/// One new stable field, empty on introduction (see `Inference.mo`):
///   * `inferenceProviderKeys` — provider id → its inference key, which the
///     operator sends to the provider, and its account key, which manages
///     the provider account.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";

module {
	public type V1Keys = { inferenceKey : ?Text; accountKey : ?Text };

	public func migration(_ : {}) : {
		inferenceProviderKeys : Map.Map<Text, V1Keys>;
	} {
		{ inferenceProviderKeys = Map.empty<Text, V1Keys>() };
	};
};
