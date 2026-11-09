/// The account arithmetic behind the money rule: what the processor can still
/// promise is its balance less what is already spoken for, and it never
/// charges for cycles it cannot fund. The same figure bounds a withdrawal,
/// which may take only what no order is owed, nor any page open.

module {

	public type Figures = {
		balance : Nat;
		/// Journaled transfers not yet settled, each with the fee it will cost.
		pending : Nat;
		/// Orders paid and not yet funded, or a charge under way, and the
		/// unpaid pages while pages hold the float: their cycles are promised,
		/// and so is a fee apiece.
		committed : Nat;
		/// Pages not paid yet, a fee apiece, when the processor authorizes
		/// payments first: promised to nobody, so no buyer is refused for
		/// them, but a withdrawal leaves them. 0 while pages hold the float.
		unpaid : Nat;
		/// What the ledger charges to send one transfer, as last read. The
		/// ledger takes it on top of the amount, so every obligation costs its
		/// cycles plus this, and so does the next one admitted.
		fee : Nat;
	};

	/// What the processor can still promise.
	public func available(f : Figures) : Nat {
		let spoken = f.pending + f.committed;
		if (f.balance > spoken) f.balance - spoken else 0;
	};

	public func canCover(f : Figures, needed : Nat) : Bool = available(f) >= needed + f.fee;

	/// Whether the account can send a paid order's `cycles` now. Only the
	/// transfers already journaled come first: the order is among those
	/// `committed` counts, and a page paid while the float was short competes
	/// with the others for what is there.
	public func canSend(f : Figures, cycles : Nat) : Bool = f.balance >= f.pending + cycles + f.fee;

	/// The figures a withdrawal is admitted against: the unpaid pages kept as
	/// if promised. A page may be paid until it closes, and a withdrawal
	/// should never be what makes its buyer wait for a refill.
	public func forWithdrawal(f : Figures) : Figures = {
		f with committed = f.committed + f.unpaid;
		unpaid = 0;
	};

	/// What a withdrawal may take: what is not promised nor held for an
	/// unpaid page, less the fee the ledger takes for the withdrawal's own
	/// transfer. Cycles promised to an order can never be withdrawn — an
	/// order admitted is delivered — so a withdrawal is admitted exactly as
	/// an order is, against what is free.
	public func withdrawable(f : Figures) : Nat {
		let free = available(forWithdrawal(f));
		if (free > f.fee) free - f.fee else 0;
	};
};
