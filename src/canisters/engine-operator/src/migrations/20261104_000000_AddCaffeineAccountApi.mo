/// Migration 12 — where the operator calls Caffeine's account API.
///
/// One new stable field, unset on introduction (see `Caffeine.mo`):
///   * `caffeineAccountApi` — the origin of Caffeine's account API, which the
///     platform admin sets with `setCaffeineAccountApi`.
///
/// Output-only, so existing state carries through unchanged.

module {
	public func migration(_ : {}) : {
		var caffeineAccountApi : ?Text;
	} {
		{ var caffeineAccountApi = null };
	};
};
