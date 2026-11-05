/// Migration 10 — IIG registration and inference providers.
///
/// Four new stable fields, all empty on introduction (see `Iig.mo` and
/// `Inference.mo`):
///   * `iigCanister` — the IIG orchestrator canister to register with;
///   * `iigRegistration` — the successful registration;
///   * `iigApiKey` — the engine account's API key;
///   * `inferenceProviders` — provider id → name, base URL and on/off switch.
///
/// Folds in #4300's unreleased `AddIigRegistration`, `AddInference` and
/// `InferenceProviderNames` steps; an operator that applied them is
/// reinstalled.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";

module {
	public type V1IigRegistration = {
		iigCanister : Principal;
		accountId : Text;
		registeredAt : Int;
	};

	public type V1Provider = { name : Text; baseUrl : Text; enabled : Bool };

	public func migration(_ : {}) : {
		var iigCanister : ?Principal;
		var iigRegistration : ?V1IigRegistration;
		var iigApiKey : ?Text;
		inferenceProviders : Map.Map<Text, V1Provider>;
	} {
		{
			var iigCanister = null;
			var iigRegistration = null;
			var iigApiKey = null;
			inferenceProviders = Map.empty<Text, V1Provider>();
		};
	};
};
