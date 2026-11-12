/// Pins the account arithmetic behind the money rule: what the processor may
/// still promise is its balance less the journaled transfers, the orders'
/// promised cycles, and a ledger fee for every transfer each of those owes.
/// Driven by `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";

import Status "../src/Status";

let T : Nat = 1_000_000_000_000;

let figures : Status.Figures = {
	balance = 2_900 * T;
	pending = 100 * T;
	committed = 50 * T;
	unpaid = 0;
	fee = 0;
};

assert Status.available(figures) == 2_750 * T;
assert Status.canCover(figures, 2_750 * T);
assert not Status.canCover(figures, 2_750 * T + 1);

// A balance already spoken for promises nothing.
do {
	let short : Status.Figures = { balance = 100; pending = 80; committed = 30; unpaid = 0; fee = 0 };
	assert Status.available(short) == 0;
	assert not Status.canCover(short, 1);
	assert Status.canCover(short, 0);
};

// What a quote's `can_fund` answers, at the boundary: covered, covered to the
// cycle, a cycle short — and short only because of what is already committed,
// which is what a balance alone would miss.
do {
	let free : Status.Figures = {
		balance = 1_000 * T;
		pending = 0;
		committed = 0;
		unpaid = 0;
		fee = 0;
	};
	assert Status.canCover(free, 400 * T);
	assert Status.canCover(free, 1_000 * T);
	assert not Status.canCover(free, 1_000 * T + 1);

	// The same balance, 700 T of it promised to open orders already.
	let promised : Status.Figures = { free with committed = 700 * T };
	assert not Status.canCover(promised, 400 * T);
	assert Status.canCover(promised, 300 * T);
};

// The ledger takes its fee on top of the amount, so an account holding exactly
// the cycles an order delivers cannot settle it: admitting such an order would
// take the money and leave the transfer short. One fee is reserved for the
// order being admitted, and `pending` and `committed` carry one apiece for the
// transfers they already owe.
do {
	let fee = 100_000_000;
	let exact : Status.Figures = { balance = 500 * T; pending = 0; committed = 0; unpaid = 0; fee };
	assert not Status.canCover(exact, 500 * T);
	assert Status.canCover(exact, 500 * T - fee);
	assert not Status.canCover(exact, 500 * T - fee + 1);

	// With no fee the same account would have said yes, which is the hole.
	let feeless : Status.Figures = { exact with fee = 0 };
	assert Status.canCover(feeless, 500 * T);
};

// What a withdrawal may take: the same free cycles, less the fee its own
// transfer owes the ledger. Nothing promised to an order is ever in it.
do {
	let fee = 100_000_000;
	let idle : Status.Figures = { balance = 500 * T; pending = 0; committed = 0; unpaid = 0; fee };
	let allButTheFee : Nat = 500 * T - fee;
	assert Status.withdrawable(idle) == allButTheFee;
	assert Status.canCover(idle, Status.withdrawable(idle));
	assert not Status.canCover(idle, Status.withdrawable(idle) + 1);

	// Everything committed: an open order's cycles, and the fee its transfer
	// owes, are the account's to deliver, so there is nothing to withdraw.
	let promised : Status.Figures = { idle with committed = 500 * T };
	assert Status.available(promised) == 0;
	assert Status.withdrawable(promised) == 0;

	// 71 T promised of 500 T: what is left, less both fees — the one the
	// order's transfer owes (counted in `committed`) and the one this
	// withdrawal owes. Withdrawing it leaves the order exactly fundable.
	let part : Status.Figures = { idle with committed = 71 * T + fee };
	let rest : Nat = 429 * T - 2 * fee;
	assert Status.withdrawable(part) == rest;
	let afterwards : Status.Figures = {
		part with balance = part.balance - (Status.withdrawable(part) + fee)
	};
	assert afterwards.balance == 71 * T + fee;
	assert Status.canCover({ afterwards with committed = 0 }, 71 * T);

	// A fee larger than what is free leaves nothing: a withdrawal that cannot
	// pay for itself is not one.
	let dust : Status.Figures = { balance = fee; pending = 0; committed = 0; unpaid = 0; fee };
	assert Status.available(dust) == fee;
	assert Status.withdrawable(dust) == 0;
};

// An unpaid page is promised to nobody: buyers are admitted past it, and a
// paid order is sent past it, but a withdrawal leaves it.
do {
	let fee = 100_000_000;
	let open : Status.Figures = {
		balance = 500 * T;
		pending = 0;
		committed = 0;
		unpaid = 400 * T + fee;
		fee;
	};
	assert Status.available(open) == 500 * T;
	assert Status.canCover(open, 500 * T - fee);
	let kept : Nat = 100 * T - fee;
	let withdrawn : Nat = kept - fee;
	assert Status.withdrawable(open) == withdrawn;
	assert Status.available(Status.forWithdrawal(open)) == kept;
	assert Status.forWithdrawal(open).unpaid == 0;
};

// What a paid order's delivery asks: the balance past the transfers already
// journaled, and the fee its own transfer costs. What is promised to other
// orders does not come first, nor do the pages.
do {
	let fee = 100_000_000;
	let paid : Status.Figures = {
		balance = 300 * T;
		pending = 100 * T + fee;
		committed = 500 * T;
		unpaid = 50 * T;
		fee;
	};
	assert Status.canSend(paid, 200 * T - 2 * fee);
	assert not Status.canSend(paid, 200 * T - 2 * fee + 1);
	assert not Status.canCover(paid, 1);
	assert not Status.canSend({ paid with balance = 0; pending = 0 }, 1);
};

Debug.print("PAYMENT PROCESSOR STATUS OK");
