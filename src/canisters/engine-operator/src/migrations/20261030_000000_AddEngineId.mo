/// Migration 9 — record which engine this operator serves.
///
/// One new stable field, empty on introduction:
///   * `engineId` — the engine canister's id for this operator's engine,
///     which `reportMembers` takes. Seeded from `InitArgs.engine_id` on
///     install and upgrade; an operator whose install did not say asks the
///     engine canister by its subnet and keeps the answer, so it survives an
///     upgrade that does not say either.
///
/// Output-only, so existing state carries through unchanged.

module {
	public func migration(_ : {}) : { var engineId : ?Text } {
		{ var engineId = null };
	};
};
