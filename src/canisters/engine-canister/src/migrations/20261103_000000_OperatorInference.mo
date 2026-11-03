/// Migration 23 — the inference settings new engine operators are installed
/// with.
///
/// One new stable field: `operatorInference`, the operator's
/// `InitArgs.iig_canister` and `inference_providers`. Minted with neither, so
/// operators are installed without them until the backend sets them
/// (`setOperatorInference`).
///
/// Output-only, so existing state carries through unchanged.

module {
	public func migration(_ : {}) : {
		var operatorInference : {
			iig_canister : ?Principal;
			providers : [{ id : Text; name : Text; base_url : Text }];
		};
	} {
		{ var operatorInference = { iig_canister = null; providers = [] } };
	};
};
