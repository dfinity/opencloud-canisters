/// Migration 34 — what all users together reserve in an hour becomes a
/// platform admin's setting.
///
/// Adds `usersReservationCap`, minted at 120, the constant it replaces
/// (`ReservationLimits.USERS_PER_WINDOW`): nothing reserves differently
/// until a platform admin sets another (`setUsersReservationCap`), or lifts
/// it with `null`.
///
/// Output-only, so existing state carries through unchanged.

module {
	public func migration(_ : {}) : { var usersReservationCap : ?Nat } {
		{ var usersReservationCap = ?120 };
	};
};
