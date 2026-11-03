/// Migration 5 — add protected-canister storage.
///
/// One new stable field, empty on introduction:
///   * `protectedCanisters` — the `Set<Principal>` of protected canister
///     ids whose sole controller is this operator (see `Protected.mo`).
///
/// Output-only, so existing state carries through unchanged.

import Protected "../Protected";

module {
	public func migration(_ : {}) : { protectedCanisters : Protected.Protected } {
		{ protectedCanisters = Protected.Api().empty() };
	};
};
