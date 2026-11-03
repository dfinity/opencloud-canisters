/// The account arithmetic behind the money rule: what the processor can still
/// promise is its balance less what is already spoken for, and it never
/// charges for cycles it cannot fund. The same figure bounds a withdrawal,
/// which may take only what no order is owed.

module {

	public type Figures = {
		balance : Nat;
		/// Journaled transfers not yet settled, each with the fee it will cost.
		pending : Nat;
		/// Orders open or paid and not yet funded: their cycles are promised,
		/// and so is a fee apiece.
		committed : Nat;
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

	/// What a withdrawal may take: what is not promised, less the fee the
	/// ledger takes for the withdrawal's own transfer. Cycles promised to an
	/// order can never be withdrawn — an order admitted is delivered — so a
	/// withdrawal is admitted exactly as an order is, against what is free.
	public func withdrawable(f : Figures) : Nat {
		let free = available(f);
		if (free > f.fee) free - f.fee else 0;
	};
};
