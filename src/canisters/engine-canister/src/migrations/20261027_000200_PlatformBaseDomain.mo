/// Migration 19 — record the base domain of the engines' platform domains.
///
/// One new stable field, empty on introduction:
///   * `platformBaseDomain` — the zone the platform issues each engine's
///     domain under (`<slugify(name)>--<slug>.<base-domain>`).
///     `listVisibleEngines` builds each engine's `platform_domain` from it.
///     The backend keeps it in sync with `setPlatformBaseDomain`.
///
/// Minted `null`: an environment that registers no platform domains
/// (local, staging) then reports none.
///
/// Output-only, so existing state carries through unchanged.

module {
	public func migration(_ : {}) : { var platformBaseDomain : ?Text } {
		{ var platformBaseDomain = null };
	};
};
