/// Migration 31 — an unpaid reservation never holds its nodes.
///
/// Drops `reservationsHoldNodes`, the switch
/// `20261111_000100_EnginePurchases` minted on and dev and prod turned off
/// once `buyEngine` and the processor's card authorization ran there: an
/// engine's quote now holds its nodes only once its account covers it, and
/// the first buyer to pay gets them. A canister that still had it on drops
/// it all the same: its unpaid reservations stop holding their nodes from
/// this upgrade.

module {
	public func migration(_ : { var reservationsHoldNodes : Bool }) : {} {
		{};
	};
};
