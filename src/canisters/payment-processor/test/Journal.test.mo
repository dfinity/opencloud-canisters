/// Pins what the journal does with the ledger's answers: a transfer is
/// replayed as written, Duplicate is the earlier send that landed, BadFee
/// is one more send with the fee named, TooOld is for a person,
/// InsufficientFunds holds, a transient refusal backs off and gives up
/// after enough of them — and that a withdrawal is one of those transfers,
/// belonging to no order. Driven by `payment_processor_rules_tests` through
/// `moc -r`.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";

import Journal "../src/Journal";
import Orders "../src/Orders";
import Types "../src/Types";

var nextId = 1;
let service = Journal.Service(Map.empty<Nat, Types.Intent>(), func() = nextId, func() { nextId += 1 });

let to : Types.LedgerAccount = {
	owner = Principal.fromText("q6cfj-fyaaa-aaaar-qb77q-cai");
	subaccount = ?Orders.memo("sub");
};
let memo = Orders.memo("order-1");

let intent = service.create(#funding({ order_id = "order-1" }), to, 5_000, memo, 1_000);
assert intent.id == 1;
assert intent.state == #pending;
assert intent.created_at_time == 1_000;
assert intent.fee == null;
assert service.pendingCycles(0) == 5_000;
// The ledger has not named a fee for this intent yet, so the account reserves
// the one it last read: the transfer will cost the amount plus that.
assert service.pendingCycles(10) == 5_010;

// The transfer sent is the intent as written: memo and created_at_time are
// the ledger's deduplication key, the fee is left to the ledger at first.
do {
	let args = Journal.transferArgs(intent);
	assert args.to == to;
	assert args.amount == 5_000;
	assert args.memo == ?memo;
	assert args.created_at_time == ?1_000;
	assert args.fee == null;
	assert args.from_subaccount == null;
};

// A block: settled at it.
do {
	let (next, effect) = Journal.apply(intent, #ok(42));
	assert effect == #settled(42);
	assert next.state == #settled({ block = 42 });
	assert next.attempts == 1;
};

// A duplicate: the earlier send landed, at that block.
do {
	let (next, effect) = Journal.apply(intent, #err(#Duplicate({ duplicate_of = 41 })));
	assert effect == #settled(41);
	assert next.state == #settled({ block = 41 });
};

// BadFee: once more with the fee named; twice is for a person.
do {
	let (withFee, effect) = Journal.apply(intent, #err(#BadFee({ expected_fee = 100 })));
	assert effect == #retryNow;
	assert withFee.fee == ?100;
	assert withFee.state == #pending;
	assert Journal.transferArgs(withFee).fee == ?100;
	let (again, second) = Journal.apply(withFee, #err(#BadFee({ expected_fee = 200 })));
	switch (second) { case (#needsReview _) {}; case _ assert false };
	switch (again.state) { case (#needsReview _) {}; case _ assert false };
};

// TooOld: nothing re-stamped; a person settles it against the index.
do {
	let (next, effect) = Journal.apply(intent, #err(#TooOld));
	switch (effect) { case (#needsReview _) {}; case _ assert false };
	switch (next.state) { case (#needsReview _) {}; case _ assert false };
	assert Journal.transferArgs(next).created_at_time == ?1_000;
};

// InsufficientFunds: held until the account is refilled; still pending cycles.
do {
	let (next, effect) = Journal.apply(intent, #err(#InsufficientFunds({ balance = 10 })));
	switch (effect) { case (#held _) {}; case _ assert false };
	switch (next.state) { case (#held _) {}; case _ assert false };
	assert Journal.isOutstanding(next);
	service.put(next);
	assert service.pendingCycles(0) == 5_000;
	assert service.waiting().size() == 1;
};

// Transient refusals back off, identical each time, and give up at the bound.
do {
	var current = intent;
	var i = 0;
	while (i + 1 < Journal.MAX_ATTEMPTS) {
		let (next, effect) = Journal.apply(current, #err(#TemporarilyUnavailable));
		switch (effect) { case (#retryLater _) {}; case _ assert false };
		assert next.state == #pending;
		assert Journal.transferArgs(next) == Journal.transferArgs(intent);
		current := next;
		i += 1;
	};
	let (last, effect) = Journal.apply(current, #rejected("canister busy"));
	switch (effect) { case (#needsReview _) {}; case _ assert false };
	switch (last.state) { case (#needsReview _) {}; case _ assert false };
	assert not Journal.isOutstanding(last);
};

// A rejected call settles nothing and is tried again.
do {
	let (next, effect) = Journal.apply(intent, #rejected("timeout"));
	switch (effect) { case (#retryLater _) {}; case _ assert false };
	assert next.state == #pending;
};

// The pending sum counts the fee once it is known, and drops settled ones.
do {
	let second = service.create(#funding({ order_id = "order-2" }), to, 1_000, Orders.memo("order-2"), 2_000);
	assert second.id == 2;
	service.put({ second with fee = ?100 });
	assert service.pendingCycles(0) == 6_100;
	service.put({ second with state = #settled({ block = 7 }) });
	assert service.pendingCycles(0) == 5_000;
	switch (service.forOrder("order-1")) { case (?i) assert i.id == 1; case null assert false };
	switch (service.forOrder("order-2")) { case (?i) assert i.id == 2; case null assert false };
	assert service.forOrder("order-none") == null;
};

// A withdrawal is a transfer like any other: journaled before it is sent,
// counted while it is outstanding, retried as written. It funds no order, so
// no order's lookup finds it — and its memo names the intent, not an order,
// so two alike withdrawals are two transfers and not one the ledger
// deduplicates.
do {
	let treasury : Types.LedgerAccount = {
		owner = Principal.fromText("q6cfj-fyaaa-aaaar-qb77q-cai");
		subaccount = null;
	};
	let before = service.pendingCycles(0);
	let first = service.createWithdrawal(treasury, 2_000, 3_000);
	assert first.kind == #withdrawal;
	assert first.to == treasury;
	assert first.memo == Journal.withdrawalMemo(first.id);
	assert service.pendingCycles(0) == before + 2_000;
	assert service.forOrder("order-1") != null;

	let second = service.createWithdrawal(treasury, 2_000, 3_000);
	assert second.id != first.id;
	assert second.memo != first.memo;
	assert Journal.transferArgs(second).memo == ?second.memo;

	// Settled, it stops counting; the order lookups are untouched by it.
	service.put({ first with state = #settled({ block = 9 }) });
	service.put({ second with state = #settled({ block = 10 }) });
	assert service.pendingCycles(0) == before;
	switch (service.forOrder("order-1")) { case (?i) assert i.id == 1; case null assert false };
};

Debug.print("PAYMENT PROCESSOR JOURNAL OK");
