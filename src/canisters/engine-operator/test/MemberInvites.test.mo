/// Pins the member-invite rules (`MemberInvites.mo`) and the name check the
/// invites share with `setPrincipalName` (`Names.check`). Driven by the
/// backend integration test `engine_operator_member_invites_tests` through
/// `moc -r`; not part of the canister build.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import MemberInvites "../src/MemberInvites";
import Names "../src/Names";

let owner = Principal.fromBlob("\01\01");
let admin = Principal.fromBlob("\01\02");
let guest = Principal.fromBlob("\01\03");

let day : Int = 86_400_000_000_000;

func fresh() : MemberInvites.State = {
	invites = Map.empty<Nat, MemberInvites.Invite>();
	var nextId = 0;
};

// A token is the hex of the 32 random bytes: 64 lowercase digits.
do {
	let bytes : Blob = "\00\01\ab\ff\10\20\30\40\50\60\70\80\90\a0\b0\c0\d0\e0\f0\0f\1f\2f\3f\4f\5f\6f\7f\8f\9f\af\bf\cf";
	let ?token = MemberInvites.tokenFromEntropy(bytes) else Runtime.trap("a token from 32 bytes");
	assert token.size() == 64;
	assert Text.startsWith(token, #text "0001abff");
	assert MemberInvites.tokenFromEntropy("\01\02") == null;
	// Only the hash is kept, and it is the SHA-256 of the token text.
	assert MemberInvites.hashToken(token).size() == 32;
	assert MemberInvites.hashToken(token) != MemberInvites.hashToken("other");
};

// An invite works until it expires, for its token only, and once.
do {
	let s = fresh();
	let id = MemberInvites.add(s, "token-a", "Alice", #EngineDeveloper, ?"Prod", owner, 0);
	assert id == 0;
	assert MemberInvites.countOpen(s, 0) == 1;
	assert MemberInvites.countHoldingOfRole(s, #EngineDeveloper, 0) == 1;
	assert MemberInvites.countHoldingOfRole(s, #EngineAdmin, 0) == 0;
	let ?(foundId, found) = MemberInvites.findByToken(s, "token-a", day) else Runtime.trap("the invite by its token");
	assert foundId == id;
	assert found.name == "Alice";
	assert found.engineName == ?"Prod";
	assert found.tokenHash != Text.encodeUtf8("token-a");
	assert MemberInvites.findByToken(s, "token-b", day) == null;

	// Expired at 7 days: not found, not open, and purged.
	assert MemberInvites.findByToken(s, "token-a", 7 * day) == null;
	assert MemberInvites.countOpen(s, 7 * day) == 0;
	MemberInvites.purge(s, 7 * day - 1);
	assert MemberInvites.get(s, id) != null;
	MemberInvites.purge(s, 7 * day);
	assert MemberInvites.get(s, id) == null;
	// Ids are not reused.
	assert MemberInvites.add(s, "token-c", "Carol", #EngineDeveloper, null, owner, 0) == 1;
};

// A redeemed invite is no longer open but is still found by its token, so
// its redeemer can see how it went. While its proposal waits it holds the
// name and stays until the vote's deadline; clearing the redeem opens it
// again.
do {
	let s = fresh();
	let id = MemberInvites.add(s, "token-a", "Alice", #EngineDeveloper, null, admin, 0);
	MemberInvites.setRedeemed(s, id, ?{ by = guest; at = 1; proposalId = ?4 }, 10 * day);
	assert MemberInvites.countOpen(s, 1) == 0;
	assert MemberInvites.countHolding(s, 1) == 1;
	assert MemberInvites.countHoldingOfRole(s, #EngineDeveloper, 1) == 1;
	assert MemberInvites.nameHeld(s, "Alice", 1);
	// A pending proposal keeps the hold.
	MemberInvites.releaseSettled(s, func(p) = p == 4, 0);
	assert MemberInvites.nameHeld(s, "Alice", 1);
	let ?(_, redeemed) = MemberInvites.findByToken(s, "token-a", 8 * day) else Runtime.trap("a redeemed invite stays until the deadline");
	assert redeemed.redeemed == ?{ by = guest; at = 1; proposalId = ?4 };
	assert redeemed.expiresAt == 10 * day;
	let ?(byProposal, _) = MemberInvites.findByProposal(s, 4) else Runtime.trap("the invite by its proposal");
	assert byProposal == id;
	assert MemberInvites.findByProposal(s, 5) == null;
	// The name is written: the invite stops holding it, and keeps its deadline.
	MemberInvites.setRedeemed(s, id, ?{ by = guest; at = 1; proposalId = null }, 2);
	assert not MemberInvites.nameHeld(s, "Alice", 2);
	assert MemberInvites.countHolding(s, 2) == 0;
	assert MemberInvites.countHolding(s, 20 * day) == 0;
	assert MemberInvites.findByProposal(s, 4) == null;
	let ?(_, kept) = MemberInvites.findByToken(s, "token-a", 8 * day) else Runtime.trap("the deadline stays");
	assert kept.expiresAt == 10 * day;
	MemberInvites.setRedeemed(s, id, null, 2);
	assert MemberInvites.countOpen(s, 2) == 1;
};

// A pending proposal keeps its invite, name and slot past the expiry: the
// vote may still adopt it at its deadline, or be running.
do {
	let s = fresh();
	let id = MemberInvites.add(s, "token-a", "Alice", #EngineDeveloper, null, admin, 0);
	MemberInvites.setRedeemed(s, id, ?{ by = guest; at = 1; proposalId = ?3 }, 8 * day);
	MemberInvites.purge(s, 9 * day);
	assert MemberInvites.get(s, id) != null;
	assert MemberInvites.nameHeld(s, "Alice", 9 * day);
	assert MemberInvites.countHoldingOfRole(s, #EngineDeveloper, 9 * day) == 1;
	// Once settled, it goes at the next purge.
	MemberInvites.releaseSettled(s, func(_) = false, 0);
	MemberInvites.purge(s, 9 * day);
	assert MemberInvites.get(s, id) == null;
};

// A proposal that settled without adding the redeemer releases the name and
// the slot; the invite stays redeemed, so its token works only once.
do {
	let s = fresh();
	let a = MemberInvites.add(s, "token-a", "Alice", #EngineDeveloper, null, admin, 0);
	let b = MemberInvites.add(s, "token-b", "Bob", #EngineDeveloper, null, admin, 0);
	MemberInvites.setRedeemed(s, a, ?{ by = guest; at = 1; proposalId = ?1 }, 10 * day);
	MemberInvites.setRedeemed(s, b, ?{ by = owner; at = 1; proposalId = ?2 }, 10 * day);
	MemberInvites.releaseSettled(s, func(p) = p == 2, 0);
	assert not MemberInvites.nameHeld(s, "Alice", 2);
	assert MemberInvites.nameHeld(s, "Bob", 2);
	assert MemberInvites.countHoldingOfRole(s, #EngineDeveloper, 2) == 1;
	let ?(_, released) = MemberInvites.findByToken(s, "token-a", 2) else Runtime.trap("a released invite stays");
	assert released.redeemed == ?{ by = guest; at = 1; proposalId = null };
	assert MemberInvites.countOpen(s, 2) == 0;
};

// The map keeps at most `MAX_STORED_INVITES`: the oldest settled invites
// make room, and open or pending ones never do.
do {
	let s = fresh();
	var i = 0;
	while (i < MemberInvites.MAX_STORED_INVITES) {
		let id = MemberInvites.add(s, "token-" # Nat.toText(i), "N" # Nat.toText(i), #EngineDeveloper, null, admin, 0);
		if (i < 2) MemberInvites.setRedeemed(s, id, ?{ by = guest; at = 1; proposalId = null }, 0);
		if (i == 2) MemberInvites.setRedeemed(s, id, ?{ by = guest; at = 1; proposalId = ?9 }, 0);
		i += 1;
	};
	assert MemberInvites.makeRoom(s);
	assert MemberInvites.get(s, 0) == null;
	assert MemberInvites.get(s, 1) != null;
	assert MemberInvites.findByToken(s, "token-0", 1) == null;
	ignore MemberInvites.add(s, "token-x", "X", #EngineDeveloper, null, admin, 0);
	assert MemberInvites.makeRoom(s);
	assert MemberInvites.get(s, 1) == null;
	ignore MemberInvites.add(s, "token-y", "Y", #EngineDeveloper, null, admin, 0);
	// Only open invites and a pending proposal are left.
	assert not MemberInvites.makeRoom(s);
	assert MemberInvites.get(s, 2) != null;
	// One settled invite does not make room for two: the refusal keeps it.
	MemberInvites.setRedeemed(s, 3, ?{ by = guest; at = 1; proposalId = null }, 0);
	ignore MemberInvites.add(s, "token-z", "Z", #EngineDeveloper, null, admin, 0);
	assert not MemberInvites.makeRoom(s);
	assert MemberInvites.get(s, 3) != null;
};

// A redeemed invite whose vote has not settled is found past its expiry;
// once released it stays for the grace period, then goes.
do {
	let s = fresh();
	let id = MemberInvites.add(s, "token-a", "Alice", #EngineDeveloper, null, admin, 0);
	MemberInvites.setRedeemed(s, id, ?{ by = guest; at = 1; proposalId = ?7 }, 8 * day);
	assert MemberInvites.findByToken(s, "token-a", 9 * day) != null;
	MemberInvites.releaseSettled(s, func(_) = false, 9 * day + 7 * day);
	let ?(_, released) = MemberInvites.findByToken(s, "token-a", 10 * day) else Runtime.trap("the outcome stays readable");
	assert released.expiresAt == 16 * day;
	MemberInvites.purge(s, 16 * day);
	assert MemberInvites.get(s, id) == null;
};

// An open invite holds its name as `Names.key` compares names.
do {
	let s = fresh();
	ignore MemberInvites.add(s, "token-a", "Alice B.", #EngineDeveloper, null, owner, 0);
	assert MemberInvites.nameHeld(s, "alice b", 0);
	assert MemberInvites.nameHeld(s, "ALICE-B", 0);
	assert not MemberInvites.nameHeld(s, "Alice C", 0);
	assert not MemberInvites.nameHeld(s, "alice b", 7 * day);
};

// A removed member's open invites go; a redeemed one stays.
do {
	let s = fresh();
	let a = MemberInvites.add(s, "token-a", "Alice", #EngineDeveloper, null, admin, 0);
	let b = MemberInvites.add(s, "token-b", "Bob", #EngineDeveloper, null, admin, 0);
	let c = MemberInvites.add(s, "token-c", "Carol", #EngineAdmin, null, owner, 0);
	MemberInvites.setRedeemed(s, b, ?{ by = guest; at = 1; proposalId = ?0 }, 0);
	MemberInvites.removeOpenBy(s, admin, 1);
	assert MemberInvites.get(s, a) == null;
	assert MemberInvites.get(s, b) != null;
	assert MemberInvites.get(s, c) != null;
	MemberInvites.remove(s, c);
	assert MemberInvites.get(s, c) == null;
};

// The engine name is trimmed, optional, and at most 100 bytes.
do {
	assert MemberInvites.engineNameOf(null) == #ok(null);
	assert MemberInvites.engineNameOf(?"   ") == #ok(null);
	assert MemberInvites.engineNameOf(?"  Prod engine ") == #ok(?"Prod engine");
	let long = "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789x";
	switch (MemberInvites.engineNameOf(?long)) {
		case (#badRequest(_)) ();
		case (#ok(_)) Runtime.trap("a 101-byte engine name is refused");
	};
	for (bad in ["Prod\u{202E}gne", "Pro\u{200B}d", "Prod\nengine", "\u{FEFF}Prod"].vals()) {
		switch (MemberInvites.engineNameOf(?bad)) {
			case (#badRequest(_)) ();
			case (#ok(_)) Runtime.trap("an engine name with an invisible character is refused");
		};
	};
	assert MemberInvites.engineNameOf(?"Prod Zürich") == #ok(?"Prod Zürich");
};

// `Names.check` applies the `set` rules without a write, for a principal
// or for no principal yet, and counts held names toward the cap.
do {
	let names = Map.empty<Principal, Names.Entry>();
	assert Names.check(names, null, null, 0) == #clear;
	assert Names.check(names, null, ?"  Alice  ", 0) == #name("Alice");
	ignore Names.set(names, guest, ?"Alice", owner, 0);
	assert Map.size(names) == 1;
	switch (Names.check(names, null, ?"alice", 0)) {
		case (#badRequest(reason)) assert Text.startsWith(reason, #text "name is used by");
		case _ Runtime.trap("a name another principal holds is refused");
	};
	assert Names.check(names, ?guest, ?"alice", 0) == #name("alice");
	switch (Names.check(names, null, ?"Owner", 0)) {
		case (#badRequest(reason)) assert reason == "name is reserved";
		case _ Runtime.trap("a reserved name is refused");
	};
	// 1 stored name and 499 held: full for a new principal, not for one that
	// has a name already.
	switch (Names.check(names, ?admin, ?"Bob", Names.MAX_PRINCIPAL_NAMES - 1)) {
		case (#badRequest(reason)) assert reason == "the engine has 500 names already";
		case _ Runtime.trap("held names count toward the cap");
	};
	assert Names.check(names, ?guest, ?"Bob", Names.MAX_PRINCIPAL_NAMES - 1) == #name("Bob");
	assert Map.size(names) == 1;
};

Debug.print("MEMBER INVITES OK");
