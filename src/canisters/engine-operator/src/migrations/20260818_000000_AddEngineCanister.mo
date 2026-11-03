/// Migration 7 — record the engine-canister principal.
///
/// One new stable field, empty on introduction:
///   * `engineCanister` — the engine management canister, trusted to read
///     `getHttpGatewayConfig` so it can serve the base domains + DNS API key
///     to the DNS load balancer (which knows an engine only by subnet id).
///     Seeded from `InitArgs.engine_canister` on install; `setEngineCanister`
///     backfills operators installed before that field existed.
///
/// Output-only, so existing state carries through unchanged.

module {
	public func migration(_ : {}) : { var engineCanister : ?Principal } {
		{ var engineCanister = null };
	};
};
