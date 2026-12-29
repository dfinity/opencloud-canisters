/// Pins the audit log (`AuditLog.mo`): what an entry holds, that a read never
/// gives more than `MAX_LIMIT`, that a full log drops its oldest entries and
/// says so, that a large batch is recorded whole, and that a run of refusals is
/// one entry. Driven by the backend integration test
/// `engine_operator_audit_log_tests` through `moc -r`; not part of the canister
/// build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import VarArray "mo:core/VarArray";

import ActivityLog "../src/ActivityLog";
import AuditLog "../src/AuditLog";
import Ring "../src/Ring";

let owner = Principal.fromBlob("\01\01");
let developer = Principal.fromBlob("\02\01");

func added(detail : ?Text) : AuditLog.Event = {
	kind = AuditLog.MEMBER_ADDED;
	actor_id = ?owner;
	subject = ?developer;
	canister_ids = [];
	role = ?#EngineDeveloper;
	detail;
};

func fill(log : AuditLog.Log, count : Nat) {
	for (i in Nat.range(0, count)) AuditLog.record(log, i, added(null));
};

do {
	let log : AuditLog.Log = Ring.empty(3);
	assert AuditLog.page(log, null, null) == [];
	assert Ring.oldest(log) == 0;

	AuditLog.record(log, 10, added(?AuditLog.VIA_INVITE));
	assert AuditLog.page(log, null, null) == [{
		seq = 0;
		at = 10;
		kind = "member.added";
		actor_id = ?owner;
		subject = ?developer;
		canister_ids = [];
		role = ?#EngineDeveloper;
		detail = ?"invite";
		count = 1;
	}];
};

// A long detail is cut, not refused: the entry is what matters.
do {
	let log : AuditLog.Log = Ring.empty(1);
	AuditLog.record(log, 0, added(?Text.join(VarArray.repeat<Text>("x", 1_000).values(), "")));
	switch (AuditLog.page(log, null, null)[0].detail) {
		case (?d) assert d.size() == ActivityLog.MAX_DETAIL_CHARS;
		case null assert false;
	};
};

// A read gives `MAX_LIMIT` entries at most, whatever it asks for, and the
// cursor reaches the rest.
do {
	let log : AuditLog.Log = Ring.empty(AuditLog.MAX_LIMIT + 20);
	fill(log, AuditLog.MAX_LIMIT + 10);
	for (limit in [null, ?0, ?1_000].values()) {
		assert AuditLog.page(log, null, limit).size() == AuditLog.MAX_LIMIT;
	};
	assert AuditLog.page(log, ?10, null).size() == 10;
	assert AuditLog.page(log, ?10, ?1)[0].seq == 9;
};

// A full log drops its oldest entries, says where it starts, and keeps
// counting.
do {
	let log : AuditLog.Log = Ring.empty(3);
	fill(log, 5);
	assert Ring.oldest(log) == 2;
	assert AuditLog.page(log, null, null).size() == 3;
	assert AuditLog.page(log, null, ?1)[0].seq == 4;
	assert AuditLog.page(log, ?2, null) == [];
};

func canisters(count : Nat) : [Principal] = Array.tabulate<Principal>(count, func(i) = Principal.fromBlob(([Nat.toNat8(i), 1] : [Nat8]).toBlob()));

// A batch larger than one entry holds is recorded whole, over several.
do {
	let log : AuditLog.Log = Ring.empty(10);
	let ids = canisters(AuditLog.MAX_CANISTERS + 1);
	AuditLog.record(log, 0, { added(null) with kind = AuditLog.CANISTER_DELETED; canister_ids = ids });
	let entries = AuditLog.page(log, null, null);
	assert entries.size() == 2;
	assert entries[1].canister_ids.concat(entries[0].canister_ids) == ids;
};

// A run of refusals of one call is one entry, in the place of the first, and
// names each canister once. Another call, another member and a later hour get
// their own.
do {
	let log : AuditLog.Log = Ring.empty(10);
	let ids = canisters(3);
	AuditLog.recordRefusal(log, 0, developer, "deleteCanisters", [ids[0]], "unauthorized");
	AuditLog.record(log, 1, added(null));
	AuditLog.recordRefusal(log, 2, developer, "deleteCanisters", [ids[0], ids[1]], "other");
	let entries = AuditLog.page(log, null, null);
	assert entries.size() == 2;
	let refusal = entries[1];
	assert refusal.at == 0 and refusal.count == 2;
	assert refusal.canister_ids == [ids[0], ids[1]];
	assert refusal.detail == ?"deleteCanisters: unauthorized";

	AuditLog.recordRefusal(log, 3, developer, "deleteCanistersNow", [], "unauthorized");
	AuditLog.recordRefusal(log, 4, owner, "deleteCanisters", [], "unauthorized");
	AuditLog.recordRefusal(log, AuditLog.REFUSAL_WINDOW_NS, developer, "deleteCanisters", [], "unauthorized");
	assert AuditLog.page(log, null, null).size() == 5;

	// However many entries came in between.
	let busy : AuditLog.Log = Ring.empty(AuditLog.CAPACITY);
	AuditLog.recordRefusal(busy, 0, developer, "deleteCanisters", [], "unauthorized");
	fill(busy, AuditLog.CAPACITY - 1);
	AuditLog.recordRefusal(busy, AuditLog.CAPACITY, developer, "deleteCanisters", [], "unauthorized");
	assert busy.next == AuditLog.CAPACITY;
	assert AuditLog.page(busy, ?1, null)[0].count == 2;

	// It never names more canisters than one entry holds.
	AuditLog.recordRefusal(log, 5, owner, "deleteCanisters", canisters(100), "unauthorized");
	assert AuditLog.page(log, ?4, ?1)[0].canister_ids.size() == AuditLog.MAX_CANISTERS;

	// An id that the caller repeats takes one place, on a new entry and on a
	// counted one.
	let repeated : AuditLog.Log = Ring.empty(10);
	let twenty = Array.tabulate<Principal>(AuditLog.MAX_CANISTERS, func(_) = ids[0]);
	AuditLog.recordRefusal(repeated, 0, developer, "deleteCanisters", twenty.concat([ids[1]]), "unauthorized");
	assert AuditLog.page(repeated, null, null)[0].canister_ids == [ids[0], ids[1]];
	AuditLog.recordRefusal(repeated, 1, developer, "deleteCanisters", twenty.concat([ids[2]]), "unauthorized");
	assert AuditLog.page(repeated, null, null)[0].canister_ids == ids;
};

Debug.print("AUDIT LOG OK");
