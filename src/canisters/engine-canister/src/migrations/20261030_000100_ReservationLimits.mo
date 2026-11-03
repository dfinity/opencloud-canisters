/// Migration 21 — the limits on a user's own reservations.
///
/// One new stable field: `reservationLimits`, what one owner's own
/// reservations may hold and how often they may cancel one and reserve again
/// (`reserveEngine`), a platform admin's setting (`setReservationLimits`).
/// Minted so that no purchase the console makes is refused: it sells engines
/// of 4 nodes today, and 13 — a standard application subnet — leaves room for
/// larger ones without one call taking the marketplace; two may wait on
/// their funding at once, as before, and so 26 nodes. Ten cancels an hour is
/// more than a buyer going back and forth at the pay step makes: the console
/// cancels the reservation it holds each time the order changes, then
/// reserves the new one.
///
/// Output-only, so existing state carries through unchanged. The shape is
/// spelled out rather than read off `Types` so this step keeps type-checking
/// against what it wrote should the live type ever change.

module {
	public func migration(_ : {}) : {
		var reservationLimits : {
			max_nodes : Nat;
			max_open_reservations : Nat;
			max_open_nodes : Nat;
			cancel_allowance : Nat;
			cancel_window_seconds : Nat;
		};
	} {
		{
			var reservationLimits = {
				max_nodes = 13;
				max_open_reservations = 2;
				max_open_nodes = 26;
				cancel_allowance = 10;
				cancel_window_seconds = 3_600;
			};
		};
	};
};
