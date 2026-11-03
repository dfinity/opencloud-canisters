/// Pins when a balance reading may be written. A read made under the write
/// claim is recorded as it is. An answer the refresh pass got without the
/// claim is kept only if nothing wrote the reading after the read went out —
/// a read under the claim, a payout, a duplicate — since a payout settled in
/// between may be in that answer or not. A payout moves the reading by what
/// it took and keeps its date, a duplicate drops it, and the readings of
/// accounts no longer tracked go. Each case is the interleaving the canister
/// meets: the version taken as the read goes out, the competing write, then
/// the answer. Driven by the backend integration test
/// `engine_canister_readings_rules_tests` through `moc -r`; not part of the
/// canister build.

import Debug "mo:core/Debug";

import Readings "../src/Readings";

func reads(r : Readings.Service, id : Nat, balance : Nat, at : Int64) : Bool {
	switch (r.get(id)) {
		case (?reading) reading.balance == balance and reading.read_at == at;
		case null false;
	};
};

// An answer nothing overtook is kept, dated when it came back.
do {
	let r = Readings.Service();
	r.record(7, 1_000, 10);
	let sent = r.version(7);
	assert r.recordIfUnmoved(7, sent, 1_300, 20);
	assert reads(r, 7, 1_300, 20);
};

// A payout settled while the read was out: the answer may predate it or not,
// so it is dropped, and the reading is the one the payout moved.
do {
	let r = Readings.Service();
	r.record(7, 1_000, 10);
	let sent = r.version(7);
	r.debit(7, 400);
	assert not r.recordIfUnmoved(7, sent, 1_000, 20);
	assert reads(r, 7, 600, 10);
};

// A read under the claim landed first: it is the newer one, and it stands.
do {
	let r = Readings.Service();
	let sent = r.version(7);
	r.record(7, 900, 15);
	assert not r.recordIfUnmoved(7, sent, 1_000, 20);
	assert reads(r, 7, 900, 15);
};

// A duplicate settled while the read was out: the reading goes, the answer
// with it, and only a read sent after the duplicate is kept.
do {
	let r = Readings.Service();
	r.record(7, 1_000, 10);
	let sent = r.version(7);
	r.drop(7);
	assert r.get(7) == null;
	assert not r.recordIfUnmoved(7, sent, 1_000, 20);
	assert r.get(7) == null;
	let later = r.version(7);
	assert r.recordIfUnmoved(7, later, 600, 30);
	assert reads(r, 7, 600, 30);
};

// A payout never takes a reading below zero, and one with no reading to move
// still turns away an answer it may have overtaken.
do {
	let r = Readings.Service();
	r.record(7, 100, 10);
	r.debit(7, 400);
	assert reads(r, 7, 0, 10);
	let sent = r.version(8);
	r.debit(8, 50);
	assert r.get(8) == null;
	assert not r.recordIfUnmoved(8, sent, 500, 20);
};

// Accounts no longer tracked lose their readings; the others keep theirs and
// their versions, so an answer still out for them is judged as before.
do {
	let r = Readings.Service();
	r.record(7, 100, 10);
	r.record(8, 200, 10);
	let sent = r.version(8);
	r.retain(func(id) = id == 8);
	assert r.get(7) == null;
	assert reads(r, 8, 200, 10);
	assert r.recordIfUnmoved(8, sent, 250, 20);
	assert reads(r, 8, 250, 20);
};

Debug.print("READINGS RULES OK");
