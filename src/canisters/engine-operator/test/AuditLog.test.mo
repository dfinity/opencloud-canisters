/// Pins the audit log (`AuditLog.mo`): what an entry holds, that a read never
/// gives more than `MAX_LIMIT`, and that a full log drops its oldest entries
/// and says so. Driven by the backend integration test
/// `engine_operator_audit_log_tests` through `moc -r`; not part of the canister
/// build.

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

Debug.print("AUDIT LOG OK");
