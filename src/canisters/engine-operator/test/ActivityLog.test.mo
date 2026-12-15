/// Pins the activity log (`ActivityLog.mo`): that it keeps the newest
/// entries only, gives them newest first and in pages, and cuts a long
/// detail. Driven by the backend integration test
/// `engine_operator_suites_tests` through `moc -r`; not part of the canister
/// build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import ActivityLog "../src/ActivityLog";

let web = Principal.fromBlob("\01\01");
let admin = Principal.fromBlob("\02\01");

func ids(entries : [ActivityLog.Entry]) : [Nat] = Array.map<ActivityLog.Entry, Nat>(entries, func(e) = e.id);

func fill(log : ActivityLog.Log, count : Nat) {
	for (i in Nat.range(0, count)) ActivityLog.record(log, i, #domainAdded, ?web, ?admin, "d" # Nat.toText(i));
};

// An empty log has nothing to give.
do {
	let log = ActivityLog.emptyOf(3);
	assert ActivityLog.page(log, null, null) == [];
	assert ActivityLog.page(log, ?5, ?2) == [];
};

// Entries come back newest first, as recorded.
do {
	let log = ActivityLog.emptyOf(3);
	ActivityLog.record(log, 10, #domainAdded, ?web, ?admin, "hr.example.com");
	ActivityLog.record(log, 11, #configSent, ?web, null, "app config");
	assert ActivityLog.page(log, null, null) == [
		{
			id = 1;
			at = 11;
			kind = #configSent;
			canister_id = ?web;
			caller = null;
			detail = "app config";
		},
		{
			id = 0;
			at = 10;
			kind = #domainAdded;
			canister_id = ?web;
			caller = ?admin;
			detail = "hr.example.com";
		}
	];
};

// A full log drops its oldest entry for a new one, and ids keep counting.
do {
	let log = ActivityLog.emptyOf(3);
	fill(log, 3);
	assert ids(ActivityLog.page(log, null, null)) == [2, 1, 0];
	fill(log, 2);
	assert ids(ActivityLog.page(log, null, null)) == [4, 3, 2];
	fill(log, 3);
	assert ids(ActivityLog.page(log, null, null)) == [7, 6, 5];
	assert ActivityLog.page(log, null, ?1)[0].detail == "d2";
};

// Pages: `limit` entries, then the ones older than the last id read. An id
// the log dropped, or one it never gave, pages over what it still holds.
do {
	let log = ActivityLog.emptyOf(5);
	fill(log, 7);
	assert ids(ActivityLog.page(log, null, ?2)) == [6, 5];
	assert ids(ActivityLog.page(log, ?5, ?2)) == [4, 3];
	assert ids(ActivityLog.page(log, ?3, ?2)) == [2];
	assert ids(ActivityLog.page(log, ?2, ?2)) == [];
	assert ids(ActivityLog.page(log, ?0, null)) == [];
	assert ids(ActivityLog.page(log, ?99, ?2)) == [6, 5];
	// Zero and a limit past what the log holds give what it holds.
	assert ids(ActivityLog.page(log, null, ?0)) == [6, 5, 4, 3, 2];
	assert ids(ActivityLog.page(log, null, ?1000)) == [6, 5, 4, 3, 2];
};

// The default page, and the real log's size.
do {
	let log = ActivityLog.empty();
	fill(log, ActivityLog.CAPACITY + 10);
	let first = ActivityLog.page(log, null, null);
	assert first.size() == ActivityLog.DEFAULT_LIMIT;
	assert first[0].id == ActivityLog.CAPACITY + 9;
	let all = ActivityLog.page(log, null, ?ActivityLog.CAPACITY);
	assert all.size() == ActivityLog.CAPACITY;
	assert all[all.size() - 1].id == 10;
};

// A long detail is cut; a short one is kept whole.
do {
	let long = Text.join(Array.repeat<Text>("x", ActivityLog.MAX_DETAIL_CHARS + 50).values(), "");
	let cut = ActivityLog.clip(long);
	assert cut.size() == ActivityLog.MAX_DETAIL_CHARS;
	assert Text.endsWith(cut, #text "...");
	assert ActivityLog.clip("short") == "short";
	let log = ActivityLog.emptyOf(1);
	ActivityLog.record(log, 0, #configSent, null, null, long);
	assert ActivityLog.page(log, null, null)[0].detail == cut;
};

// What a config send says: what sent it, how the canister took it, the
// canister's own entry, then its message when it refused.
do {
	assert ActivityLog.configDetail("app", "applied", null, ?{ derivation_origin = ?"hr.example.com"; domains = ["hr.example.com", "aaaaa-aa.icp.net"] }) == "app config; applied; derivation_origin hr.example.com; domains hr.example.com, aaaaa-aa.icp.net";
	assert ActivityLog.configDetail("suite open-saas", "busy", ?"CAC-007: a sync is under way", ?{ derivation_origin = null; domains = [] }) == "suite open-saas config; busy; derivation_origin none; domains none; it said: CAC-007: a sync is under way";
	assert ActivityLog.configDetail("app", "failed", ?"timed out", null) == "app config; failed; no entry of its own; it said: timed out";
	assert ActivityLog.listOf([]) == "none";
	assert ActivityLog.listOf(["a", "b"]) == "a, b";
};

// A canister with many domains still says how it took the config, and
// keeps the start of its message, once the entry is cut.
do {
	let domains = Array.tabulate<Text>(40, func(i) = "shop-" # Nat.toText(i) # ".example.com");
	let detail = ActivityLog.clip(ActivityLog.configDetail("app", "failed", ?"the canister trapped", ?{ derivation_origin = ?"shop-0.example.com"; domains }));
	assert detail.size() <= ActivityLog.MAX_DETAIL_CHARS;
	assert Text.startsWith(detail, #text "app config; failed; derivation_origin shop-0.example.com; domains shop-0.example.com, ");
	assert Text.endsWith(detail, #text "...; it said: the canister trapped");
};

Debug.print("ACTIVITY LOG OK");
