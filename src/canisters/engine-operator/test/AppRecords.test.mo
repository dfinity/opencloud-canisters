/// Pins the app-record rules (`AppRecords.mo`): the text rules, reading the
/// `__META_*` variables, when canisters agree to form one app, which one is
/// main, the import and its requests, and `setApp`. Driven by the backend
/// integration test `engine_operator_app_records_tests` through `moc -r`; not
/// part of the canister build.

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat8 "mo:core/Nat8";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Set "mo:core/Set";
import Text "mo:core/Text";

import AppRecords "../src/AppRecords";

let operator = Principal.fromBlob("\00\01");
let alice = Principal.fromBlob("\01\01");
let bob = Principal.fromBlob("\01\02");
let carol = Principal.fromBlob("\01\03");
let caffeine = Principal.fromBlob("\01\04");
let frontend = Principal.fromBlob("\02\01");
let backend = Principal.fromBlob("\02\02");
let stranger = Principal.fromBlob("\02\03");
let solo = Principal.fromBlob("\02\04");
let draft = Principal.fromBlob("\02\05");

type Var = { name : Text; value : Text };

func vars(entries : [(Text, Text)]) : [Var] = entries.map(func e = ({ name = e.0; value = e.1 } : Var));

func appVars(project : Text, name : Text, main : Bool) : [Var] = vars([
	("__META_PROJECT", project),
	("__META_NAME", name),
	("__META_MAIN_CANISTER", if (main) "true" else "false"),
	("__META_BASE_URL", "https://" # project # ".example"),
	("__META_ICON_PATH", "/favicon.svg"),
	("PUBLIC_CANISTER_ID:backend", "x")
]);

func seen(c : Principal, v : [Var], controllers : [Principal]) : AppRecords.Observation = {
	canister = c;
	seen = #status({ vars = v; controllers });
};

func gone(c : Principal) : AppRecords.Observation = { canister = c; seen = #gone };

func noCreator(_ : Principal) : ?Principal = null;

func isErr<T>(r : AppRecords.Outcome<T>) : Bool {
	switch (r) {
		case (#err(_)) true;
		case (#ok(_)) false;
	};
};

func appName(state : AppRecords.State, key : Text) : ?Text {
	switch (state.apps.get(key)) {
		case (?a) ?a.name;
		case null null;
	};
};

func mainOf(state : AppRecords.State, key : Text) : ?Principal {
	switch (state.apps.get(key)) {
		case (?a) a.main_canister;
		case null null;
	};
};

func requestOf(state : AppRecords.State, c : Principal) : ?AppRecords.Request = state.requests.get(c);

func noFieldsFor(name : Text) : AppRecords.Fields = {
	name = ?name;
	base_url = null;
	open_url = null;
	icon_path = null;
	site_protection_secret_path = null;
	caffeine_chat_url = null;
	description = null;
};

// --- text rules ---------------------------------------------------------------------------------------------------------

assert AppRecords.cleanText(?"  Open Accounts ", "name", 50) == #ok(?"Open Accounts");
assert AppRecords.cleanText(?"   ", "name", 50) == #ok(null);
assert AppRecords.cleanText(null, "name", 50) == #ok(null);
assert isErr(AppRecords.cleanText(?"a\nb", "name", 50));
assert isErr(AppRecords.cleanText(?"abcdef", "name", 5));
assert AppRecords.cleanText(?"Café", "name", 50) == #ok(?"Café");
assert AppRecords.cleanHttps(?"https://a.example", "base_url") == #ok(?"https://a.example");
assert AppRecords.cleanHttps(?"HTTPS://a.example", "base_url") == #ok(?"HTTPS://a.example");
assert isErr(AppRecords.cleanHttps(?"http://a.example", "base_url"));
assert isErr(AppRecords.cleanHttps(?"javascript:alert(1)", "base_url"));

// --- reading the variables ------------------------------------------------------------------------------------------------

do {
	let ?c = AppRecords.claimOf(appVars("Open Accounts", "frontend", true)) else Runtime.trap("claim expected");
	assert c.key == ?"Open Accounts";
	assert c.project == ?"Open Accounts";
	assert c.name == ?"frontend";
	assert c.main;
	assert c.base_url == ?"https://Open Accounts.example";
	assert c.icon_path == ?"/favicon.svg";
};
// The id groups, when there is one; the project still names the app.
do {
	let ?c = AppRecords.claimOf(vars([("__META_PROJECT_ID", " suite-1 "), ("__META_PROJECT", "Suite")])) else Runtime.trap("claim expected");
	assert c.key == ?"suite-1";
	assert c.project == ?"Suite";
	assert not c.main;
};
// Only a name: the canister names itself.
do {
	let ?c = AppRecords.claimOf(vars([("__META_NAME", "Worker")])) else Runtime.trap("claim expected");
	assert c.key == null;
	assert c.name == ?"Worker";
};
// A reclaimed Caffeine draft belongs to no app.
assert AppRecords.claimOf(vars([("__META_PROJECT", "Draft pool for caffeine.ai"), ("__META_PROJECT_ID", "Draft pool for caffeine.ai")])) == null;
do {
	let ?c = AppRecords.claimOf(vars([("__META_PROJECT_ID", "Draft pool for caffeine.ai"), ("__META_NAME", "frontend")])) else Runtime.trap("claim expected");
	assert c.key == null;
	assert c.project == null;
};
// Neither: nothing to import.
assert AppRecords.claimOf(vars([("PUBLIC_CANISTER_ID:frontend", "x")])) == null;
assert AppRecords.claimOf(vars([("__META_PROJECT", "  ")])) == null;
// A value the rules refuse is left out, as the console left it out.
do {
	let ?c = AppRecords.claimOf(vars([("__META_PROJECT", "A"), ("__META_BASE_URL", "http://a.example"), ("__META_MAIN_CANISTER", " TRUE ")])) else Runtime.trap("claim expected");
	assert c.base_url == null;
	assert c.main;
};

// --- who agrees -------------------------------------------------------------------------------------------------------------

func facts(c : Principal, controllers : [Principal], creator : ?Principal) : AppRecords.Facts = {
	canister = c;
	controllers;
	creator;
};

assert AppRecords.disagreement([facts(frontend, [alice, bob], null), facts(backend, [bob, alice], null)], operator) == null;
// The operator joins the main canister to write its domain files: it does not count.
assert AppRecords.disagreement([facts(frontend, [operator, alice, bob], null), facts(backend, [alice, bob], null)], operator) == null;
// Open Accounts: the backend has two more controllers.
assert AppRecords.disagreement([facts(frontend, [operator, alice, bob], null), facts(backend, [carol, stranger, alice, bob], null)], operator) == ?"their controllers differ";
assert AppRecords.disagreement([facts(frontend, [alice], ?alice), facts(backend, [alice], ?bob)], operator) == ?"they were created by different principals";
// A canister the operator did not create must be controlled by the others' creator.
assert AppRecords.disagreement([facts(frontend, [bob], ?alice), facts(backend, [bob], null)], operator) != null;
assert AppRecords.disagreement([facts(frontend, [alice, bob], ?alice), facts(backend, [alice, bob], null)], operator) == null;
assert AppRecords.disagreement([], operator) == null;

// --- which one is main ------------------------------------------------------------------------------------------------------

assert AppRecords.chooseMain([{ canister = frontend; main = true; creator = null }, { canister = backend; main = false; creator = null }]) == ?frontend;
assert AppRecords.chooseMain([{ canister = frontend; main = false; creator = null }, { canister = backend; main = false; creator = null }]) == ?frontend;
// Once a canister has a creator, only those that do may be main.
assert AppRecords.chooseMain([{ canister = frontend; main = true; creator = null }, { canister = backend; main = false; creator = ?alice }]) == null;
assert AppRecords.chooseMain([{ canister = frontend; main = false; creator = null }, { canister = backend; main = false; creator = ?alice }]) == ?backend;
assert AppRecords.chooseMain([]) == null;

// --- the import -------------------------------------------------------------------------------------------------------------

// Open Accounts as it is on dfinity-prod: both canisters wait for an owner or admin.
do {
	let state = AppRecords.empty();
	let out = AppRecords.applyImport(
		state,
		[
			seen(frontend, appVars("Open Accounts", "frontend", true), [operator, alice, bob]),
			seen(backend, appVars("Open Accounts", "backend", false), [carol, stranger, alice, bob])
		],
		operator,
		noCreator,
		alice,
		1
	);
	assert out.accepted.size() == 0;
	assert out.pending.size() == 2;
	assert state.apps.get("Open Accounts") == null;
	let ?r = requestOf(state, backend) else Runtime.trap("request expected");
	assert r.reason == "their controllers differ";
	assert not r.denied;
	// The canister keeps its own name meanwhile.
	assert AppRecords.view(state).canisters == ?[{ canister_id = ?frontend; name = ?"frontend" }, { canister_id = ?backend; name = ?"backend" }];

	// An admin accepts: both join, the app is built from their variables.
	assert AppRecords.resolve(state, "Open Accounts", true, noCreator, bob, 2) == #ok(2);
	assert appName(state, "Open Accounts") == ?"Open Accounts";
	assert mainOf(state, "Open Accounts") == ?frontend;
	assert state.requests.size() == 0;
	let ?app = state.apps.get("Open Accounts") else Runtime.trap("app expected");
	assert app.source == #imported;
	assert app.base_url == ?"https://Open Accounts.example";
	assert app.updated_by == bob;

	// A later import follows the variables: the main canister renames the app.
	ignore AppRecords.applyImport(
		state,
		[seen(frontend, appVars("Open Accounts", "Web", true), [operator, alice, bob])],
		operator,
		noCreator,
		alice,
		3
	);
	assert appName(state, "Open Accounts") == ?"Open Accounts";
	assert AppRecords.membersOf(state, "Open Accounts") == [frontend, backend];
	let ?e = state.canisters.get(frontend) else Runtime.trap("entry expected");
	assert e.name == ?"Web";
};

// Canisters that agree join at once; a stranger asking to join waits.
do {
	let state = AppRecords.empty();
	let out = AppRecords.applyImport(
		state,
		[
			seen(frontend, appVars("Ledger", "Frontend", true), [alice]),
			seen(backend, appVars("Ledger", "Backend", false), [alice])
		],
		operator,
		noCreator,
		alice,
		1
	);
	assert out.accepted == [frontend, backend];
	assert mainOf(state, "Ledger") == ?frontend;
	assert appName(state, "Ledger") == ?"Ledger";

	// A stranger stamps its canister with the same key and claims main: nothing changes.
	let out2 = AppRecords.applyImport(
		state,
		[seen(stranger, appVars("Ledger", "Evil", true), [carol]), seen(frontend, appVars("Ledger", "Frontend", true), [alice]), seen(backend, appVars("Ledger", "Backend", false), [alice])],
		operator,
		noCreator,
		carol,
		2
	);
	assert out2.pending == [stranger];
	assert mainOf(state, "Ledger") == ?frontend;
	assert AppRecords.membersOf(state, "Ledger") == [frontend, backend];

	// Denied, it stays denied while its variables say the same.
	assert AppRecords.resolve(state, "Ledger", false, noCreator, bob, 3) == #ok(1);
	let out3 = AppRecords.applyImport(state, [seen(stranger, appVars("Ledger", "Evil", true), [carol]), seen(frontend, appVars("Ledger", "Frontend", true), [alice]), seen(backend, appVars("Ledger", "Backend", false), [alice])], operator, noCreator, carol, 4);
	assert out3.pending.size() == 0;
	let ?r = requestOf(state, stranger) else Runtime.trap("request expected");
	assert r.denied;
	assert isErr(AppRecords.resolve(state, "Ledger", true, noCreator, bob, 5));
	// New variables ask again.
	let out4 = AppRecords.applyImport(state, [seen(stranger, appVars("Ledger", "Evil 2", true), [carol]), seen(frontend, appVars("Ledger", "Frontend", true), [alice]), seen(backend, appVars("Ledger", "Backend", false), [alice])], operator, noCreator, carol, 6);
	assert out4.pending == [stranger];

	// A canister that drops its variables leaves; a deleted one too.
	let out5 = AppRecords.applyImport(state, [seen(backend, vars([]), [alice]), gone(stranger)], operator, noCreator, alice, 7);
	assert out5.released == [backend, stranger];
	assert AppRecords.membersOf(state, "Ledger") == [frontend];
	assert state.requests.size() == 0;

	// The last one leaving takes the app with it.
	let out6 = AppRecords.applyImport(state, [gone(frontend)], operator, noCreator, alice, 8);
	assert out6.released == [frontend];
	assert state.apps.size() == 0;
	assert state.canisters.size() == 0;
};

// Caffeine canisters: created and controlled by Caffeine, accepted on their own.
do {
	let state = AppRecords.empty();
	let byCaffeine = func(c : Principal) : ?Principal = if (c == draft or c == solo) ?caffeine else null;
	let out = AppRecords.applyImport(
		state,
		[
			seen(draft, vars([("__META_PROJECT", "Shop"), ("__META_PROJECT_ID", "caffeine-shop"), ("__META_MAIN_CANISTER", "true"), ("__META_CAFFEINE_CHAT_URL", "https://caffeine.ai/chat/1")]), [caffeine]),
			seen(solo, vars([("__META_PROJECT_ID", "caffeine-shop"), ("__META_NAME", "Backend")]), [caffeine])
		],
		operator,
		byCaffeine,
		alice,
		1
	);
	assert out.accepted.size() == 2;
	assert appName(state, "caffeine-shop") == ?"Shop";
	assert mainOf(state, "caffeine-shop") == ?draft;
	let ?app = state.apps.get("caffeine-shop") else Runtime.trap("app expected");
	assert app.caffeine_chat_url == ?"https://caffeine.ai/chat/1";
	// A canister the operator did not create cannot be main next to ones it did.
	let out2 = AppRecords.applyImport(state, [seen(stranger, vars([("__META_PROJECT_ID", "caffeine-shop"), ("__META_MAIN_CANISTER", "true")]), [caffeine]), seen(draft, vars([("__META_PROJECT", "Shop"), ("__META_PROJECT_ID", "caffeine-shop"), ("__META_MAIN_CANISTER", "true")]), [caffeine]), seen(solo, vars([("__META_PROJECT_ID", "caffeine-shop")]), [caffeine])], operator, byCaffeine, alice, 2);
	// It is controlled by the creator, so it may join, but not as main.
	assert out2.accepted == [stranger];
	assert mainOf(state, "caffeine-shop") == ?draft;
};

// A canister that only names itself.
do {
	let state = AppRecords.empty();
	let out = AppRecords.applyImport(state, [seen(solo, vars([("__META_NAME", "Cron")]), [alice]), seen(operator, appVars("x", "y", true), [alice])], operator, noCreator, alice, 1);
	assert out.accepted.size() == 0;
	assert state.apps.size() == 0;
	assert AppRecords.view(state).canisters == ?[{ canister_id = ?solo; name = ?"Cron" }];
};

// A member of an imported app is weighed again before its new variables change the app.
do {
	let state = AppRecords.empty();
	ignore AppRecords.applyImport(state, [seen(frontend, appVars("Ledger", "Frontend", true), [alice]), seen(backend, appVars("Ledger", "Backend", false), [alice])], operator, noCreator, alice, 1);
	assert mainOf(state, "Ledger") == ?frontend;

	// Its own name alone goes through.
	ignore AppRecords.applyImport(state, [seen(backend, appVars("Ledger", "API", false), [alice]), seen(frontend, appVars("Ledger", "Frontend", true), [alice])], operator, noCreator, alice, 2);
	let ?b = state.canisters.get(backend) else Runtime.trap("entry expected");
	assert b.name == ?"API";

	// The backend changes hands and claims to be main: it waits, and the front door stays.
	let out = AppRecords.applyImport(state, [seen(backend, appVars("Ledger", "API", true), [carol]), seen(frontend, appVars("Ledger", "Frontend", true), [alice])], operator, noCreator, carol, 3);
	assert out.pending == [backend];
	assert mainOf(state, "Ledger") == ?frontend;
	let ?r = requestOf(state, backend) else Runtime.trap("request expected");
	assert r.reason == "their controllers differ";
	assert AppRecords.membersOf(state, "Ledger") == [frontend, backend];

	// With controllers that still agree, the same change goes through.
	let out2 = AppRecords.applyImport(state, [seen(backend, appVars("Ledger", "API", true), [alice]), seen(frontend, appVars("Ledger", "Frontend", false), [alice])], operator, noCreator, alice, 4);
	assert out2.pending.size() == 0;
	assert mainOf(state, "Ledger") == ?backend;
	assert state.requests.size() == 0;

	// A member whose app-mates were not read waits too.
	let out3 = AppRecords.applyImport(state, [seen(frontend, appVars("Ledger", "Frontend", true), [alice])], operator, noCreator, alice, 5);
	assert out3.pending == [frontend];
};

// A member's change withdrawn before anyone decides leaves nothing to approve.
do {
	let state = AppRecords.empty();
	ignore AppRecords.applyImport(state, [seen(frontend, appVars("Ledger", "Frontend", true), [alice]), seen(backend, appVars("Ledger", "Backend", false), [alice])], operator, noCreator, alice, 1);
	let out = AppRecords.applyImport(state, [seen(backend, appVars("Ledger", "Backend", true), [carol]), seen(frontend, appVars("Ledger", "Frontend", true), [alice])], operator, noCreator, carol, 2);
	assert out.pending == [backend];
	ignore AppRecords.applyImport(state, [seen(backend, appVars("Ledger", "Backend", false), [carol])], operator, noCreator, carol, 3);
	assert not state.requests.containsKey(backend);
	assert isErr(AppRecords.resolve(state, "Ledger", true, noCreator, alice, 4));
	assert mainOf(state, "Ledger") == ?frontend;
};

// A full app can still approve a change from one of its own members.
do {
	let state = AppRecords.empty();
	let members = Array.tabulate<Principal>(AppRecords.MAX_CANISTERS_PER_APP, func i = Principal.fromBlob(Blob.fromArray([3, Nat8.fromNat(i)])));
	let observed = Array.tabulate<AppRecords.Observation>(members.size(), func i = seen(members[i], appVars("Big", "c" # debug_show i, i == 0), [alice]));
	ignore AppRecords.applyImport(state, observed, operator, noCreator, alice, 1);
	assert AppRecords.membersOf(state, "Big").size() == AppRecords.MAX_CANISTERS_PER_APP;
	let out = AppRecords.applyImport(state, [seen(members[1], appVars("Big", "c1", true), [carol])].concat(observed.sliceToArray(2, observed.size())).concat([observed[0]]), operator, noCreator, carol, 2);
	assert out.pending == [members[1]];
	assert AppRecords.resolve(state, "Big", true, noCreator, alice, 3) == #ok(1);
};

// A canister `setApp` takes out of an app stays out, whatever its variables still say.
do {
	let state = AppRecords.empty();
	ignore AppRecords.applyImport(state, [seen(frontend, appVars("Ledger", "Frontend", true), [alice]), seen(backend, appVars("Ledger", "Backend", false), [alice])], operator, noCreator, alice, 1);
	assert AppRecords.setApp(state, "Ledger", noFieldsFor("Ledger"), [{ canister = frontend; name = ?"Frontend" }], ?frontend, noCreator, alice, 2) == #ok(());
	let out = AppRecords.applyImport(state, [seen(backend, appVars("Ledger", "Backend", false), [alice])], operator, noCreator, alice, 3);
	assert out.pending.size() == 0 and out.accepted.size() == 0;
	assert AppRecords.membersOf(state, "Ledger") == [frontend];
	assert AppRecords.view(state).canisters == ?[{ canister_id = ?backend; name = ?"Backend" }];
	// New variables ask again, and wait: the app was set directly.
	let out2 = AppRecords.applyImport(state, [seen(backend, appVars("Ledger", "API", false), [alice])], operator, noCreator, alice, 4);
	assert out2.pending == [backend];
};

// --- setApp -----------------------------------------------------------------------------------------------------------------

let noFields : AppRecords.Fields = {
	name = null;
	base_url = null;
	open_url = null;
	icon_path = null;
	site_protection_secret_path = null;
	caffeine_chat_url = null;
	description = null;
};

do {
	let state = AppRecords.empty();
	ignore AppRecords.applyImport(
		state,
		[seen(frontend, appVars("Ledger", "Frontend", true), [alice]), seen(backend, appVars("Ledger", "Backend", false), [alice])],
		operator,
		noCreator,
		alice,
		1
	);
	// The backend moves into an app written directly; the imported one is rebuilt without it.
	assert AppRecords.setApp(
		state,
		" Books ",
		{ noFields with name = ?"Books"; base_url = ?"https://books.example" },
		[{ canister = backend; name = ?"API" }, { canister = solo; name = null }],
		?backend,
		noCreator,
		alice,
		2
	) == #ok(());
	assert AppRecords.membersOf(state, "Books") == [backend, solo];
	assert AppRecords.membersOf(state, "Ledger") == [frontend];
	let ?books = state.apps.get("Books") else Runtime.trap("app expected");
	assert books.source == #direct;
	assert books.main_canister == ?backend;
	assert books.base_url == ?"https://books.example";

	// Its canisters' variables no longer move it; a newcomer by variables waits.
	let out = AppRecords.applyImport(
		state,
		[seen(backend, appVars("Ledger", "Backend", false), [alice]), seen(stranger, appVars("Books", "Evil", true), [alice])],
		operator,
		noCreator,
		alice,
		3
	);
	assert AppRecords.membersOf(state, "Books") == [backend, solo];
	assert out.pending == [stranger];
	let ?r = requestOf(state, stranger) else Runtime.trap("request expected");
	assert r.reason == "the app was set directly; an owner or admin can add it";
	// Accepted into a direct app, it joins and the fields stay.
	assert AppRecords.resolve(state, "Books", true, noCreator, bob, 4) == #ok(1);
	assert AppRecords.membersOf(state, "Books") == [backend, stranger, solo];
	assert mainOf(state, "Books") == ?backend;

	// Writing the list again drops what it leaves out.
	assert AppRecords.setApp(state, "Books", noFields, [{ canister = backend; name = null }], null, noCreator, alice, 5) == #ok(());
	assert AppRecords.membersOf(state, "Books") == [backend];
	assert appName(state, "Books") == ?"Books";
	assert mainOf(state, "Books") == null;

	// Refused input.
	assert isErr(AppRecords.setApp(state, "", noFields, [], null, noCreator, alice, 6));
	assert isErr(AppRecords.setApp(state, "Books", noFields, [{ canister = backend; name = null }, { canister = backend; name = null }], null, noCreator, alice, 6));
	assert isErr(AppRecords.setApp(state, "Books", noFields, [{ canister = backend; name = null }], ?solo, noCreator, alice, 6));
	assert isErr(AppRecords.setApp(state, "Books", { noFields with base_url = ?"http://books.example" }, [], null, noCreator, alice, 6));

	// Releasing the main canister of a direct app clears it; the last one takes the app.
	assert AppRecords.setApp(state, "Books", noFields, [{ canister = backend; name = null }, { canister = solo; name = null }], ?backend, noCreator, alice, 7) == #ok(());
	AppRecords.release(state, [backend], noCreator, alice, 8);
	assert mainOf(state, "Books") == null;
	assert AppRecords.membersOf(state, "Books") == [solo];
	AppRecords.release(state, [solo], noCreator, alice, 9);
	assert state.apps.get("Books") == null;

	assert AppRecords.removeApp(state, "Ledger");
	assert not AppRecords.removeApp(state, "Ledger");
	assert AppRecords.membersOf(state, "Ledger").size() == 0;
};

// The view carries every field, the secret path included.
do {
	let state = AppRecords.empty();
	assert AppRecords.setApp(
		state,
		"Vault",
		{
			noFields with name = ?"Vault";
			site_protection_secret_path = ?"/s/abc";
			description = ?"Notes";
		},
		[{ canister = frontend; name = ?"Web" }],
		?frontend,
		noCreator,
		alice,
		1
	) == #ok(());
	let v = AppRecords.view(state);
	let ?apps = v.apps else Runtime.trap("apps expected");
	assert apps.size() == 1;
	assert apps[0].key == ?"Vault";
	assert apps[0].site_protection_secret_path == ?"/s/abc";
	assert apps[0].canisters == ?[{ canister_id = ?frontend; name = ?"Web" }];
	assert apps[0].source == ?#direct;
	assert v.requests == ?[];
	assert state.apps.size() == 1;
};

// --- ungroup ------------------------------------------------------------------------------------------------------------

// The console ungroups an app with `setApp` and `removeApp`. Its canisters stay out of any app only while their variables say
// what the operator last read: the console imports them first.
do {
	let web = appVars("Shop", "Web", true);
	let api = appVars("Shop", "API", false);
	let observed = [seen(frontend, web, [alice]), seen(backend, api, [alice])];
	let members : [AppRecords.Member] = [{ canister = frontend; name = null }, { canister = backend; name = null }];

	// A direct app keeps no reading of its canisters' variables, so without one the next import builds the app again.
	let unread = AppRecords.empty();
	assert AppRecords.setApp(unread, "Shop", noFields, members, ?frontend, noCreator, alice, 1) == #ok(());
	assert AppRecords.setApp(unread, "Shop", noFields, [], null, noCreator, alice, 2) == #ok(());
	assert AppRecords.removeApp(unread, "Shop");
	ignore AppRecords.applyImport(unread, observed, operator, noCreator, alice, 3);
	assert AppRecords.membersOf(unread, "Shop") == [frontend, backend];

	let read = AppRecords.empty();
	assert AppRecords.setApp(read, "Shop", noFields, members, ?frontend, noCreator, alice, 1) == #ok(());
	ignore AppRecords.applyImport(read, observed, operator, noCreator, alice, 2);
	assert AppRecords.membersOf(read, "Shop") == [frontend, backend];
	assert AppRecords.setApp(read, "Shop", noFields, [], null, noCreator, alice, 3) == #ok(());
	assert AppRecords.removeApp(read, "Shop");
	let out = AppRecords.applyImport(read, observed, operator, noCreator, alice, 4);
	assert read.apps.get("Shop") == null;
	assert out.accepted == [];
	assert out.pending == [];

	// A member of an imported app can wait with a change. `setApp` makes the app direct, and the import then drops the request.
	let asking = AppRecords.empty();
	ignore AppRecords.applyImport(asking, observed, operator, noCreator, alice, 1);
	let ?shop = asking.apps.get("Shop") else Runtime.trap("app expected");
	assert shop.source == #imported;
	let moved = [seen(frontend, web, [alice]), seen(backend, appVars("Shop", "API", true), [bob])];
	ignore AppRecords.applyImport(asking, moved, operator, noCreator, alice, 2);
	assert requestOf(asking, backend) != null;
	assert AppRecords.setApp(asking, "Shop", noFields, members, ?frontend, noCreator, alice, 3) == #ok(());
	ignore AppRecords.applyImport(asking, moved, operator, noCreator, alice, 4);
	assert requestOf(asking, backend) == null;
	assert AppRecords.setApp(asking, "Shop", noFields, [], null, noCreator, alice, 5) == #ok(());
	assert AppRecords.removeApp(asking, "Shop");
	let after = AppRecords.applyImport(asking, moved, operator, noCreator, alice, 6);
	assert asking.apps.get("Shop") == null;
	assert after.pending == [];
	assert asking.requests.size() == 0;
};

// --- suites ---------------------------------------------------------------------------------------------------------------

do {
	let state = AppRecords.empty();
	for ((key, c) in [("HR", frontend), ("CRM", backend), ("Mail", solo)].values()) {
		assert AppRecords.setApp(state, key, noFields, [{ canister = c; name = null }], ?c, noCreator, alice, 1) == #ok(());
	};
	assert AppRecords.setSuite(state, "open-saas", ?"Open SaaS", ["HR", "CRM"], ?"https://launchpad.example", ?"/logo.svg", null, false, alice, 2) == #ok(());
	assert AppRecords.suiteOf(state, "HR") == ?"open-saas";
	assert AppRecords.suiteOf(state, "Mail") == null;
	let ?view = AppRecords.view(state).suites else Runtime.trap("suites expected");
	assert view.size() == 1;
	assert view[0].name == ?"Open SaaS";
	assert view[0].apps == ?["HR", "CRM"];
	assert view[0].subdomain == ?false;

	// Refused input.
	assert isErr(AppRecords.setSuite(state, "s", null, [], null, null, null, false, alice, 3));
	assert isErr(AppRecords.setSuite(state, "s", null, ["Nope"], null, null, null, false, alice, 3));
	assert isErr(AppRecords.setSuite(state, "s", null, ["HR", "HR"], null, null, null, false, alice, 3));
	assert isErr(AppRecords.setSuite(state, "s", null, ["HR"], ?"http://plain.example", null, null, false, alice, 3));

	// An app moves to the suite that lists it; a suite left empty goes.
	assert AppRecords.setSuite(state, "mine", null, ["CRM", "Mail"], null, null, null, false, alice, 4) == #ok(());
	assert AppRecords.suiteOf(state, "CRM") == ?"mine";
	assert AppRecords.suiteOf(state, "HR") == ?"open-saas";
	assert AppRecords.setSuite(state, "mine", ?"Mine", ["HR", "CRM", "Mail"], null, null, null, false, alice, 5) == #ok(());
	// The sign-in app is one of the suite's apps, and goes when its app leaves the suite.
	assert isErr(AppRecords.setSuite(state, "mine", ?"Mine", ["HR", "CRM"], null, null, ?"Nope", false, alice, 5));
	assert AppRecords.setSuite(state, "mine", ?"Mine", ["HR", "CRM", "Mail"], null, null, ?"Mail", false, alice, 5) == #ok(());
	switch (state.suites.get("mine")) {
		case (?suite) assert suite.sign_in_app == ?"Mail";
		case null assert false;
	};
	assert state.suites.get("open-saas") == null;

	// A removed app leaves its suite.
	assert AppRecords.removeApp(state, "CRM");
	let ?mine = state.suites.get("mine") else Runtime.trap("suite expected");
	assert mine.apps == ["HR", "Mail"];
	assert mine.sign_in_app == ?"Mail";

	// The subdomain switch is written with the suite, and a write without it turns it off.
	assert AppRecords.setSuite(state, "mine", ?"Mine", ["HR", "Mail"], null, null, ?"Mail", true, alice, 6) == #ok(());
	let ?asked = AppRecords.view(state).suites else Runtime.trap("suites expected");
	assert asked[0].subdomain == ?true;
	assert AppRecords.setSuite(state, "mine", ?"Mine", ["HR", "Mail"], null, null, ?"Mail", false, alice, 7) == #ok(());
	let ?cleared = AppRecords.view(state).suites else Runtime.trap("suites expected");
	assert cleared[0].subdomain == ?false;

	// Removing the suite keeps its apps.
	assert AppRecords.removeSuite(state, "mine");
	assert not AppRecords.removeSuite(state, "mine");
	assert state.apps.size() == 2;
};

// --- a delete takes a whole app, or a whole suite -------------------------------------------------------------------------

do {
	let state = AppRecords.empty();
	assert AppRecords.setApp(state, "HR", noFields, [{ canister = frontend; name = null }, { canister = backend; name = null }], ?frontend, noCreator, alice, 1) == #ok(());
	assert AppRecords.setApp(state, "CRM", noFields, [{ canister = solo; name = null }], ?solo, noCreator, alice, 1) == #ok(());
	assert AppRecords.setApp(state, "Mail", noFields, [{ canister = draft; name = null }], ?draft, noCreator, alice, 1) == #ok(());

	// A canister in no app, and a whole app, leave nothing behind; part of an app leaves the rest of it.
	assert AppRecords.partialDelete(state, [stranger]) == [];
	assert AppRecords.partialDelete(state, [backend, frontend, stranger]) == [];
	assert AppRecords.partialDelete(state, [frontend, stranger]) == [backend];
	assert AppRecords.partialDelete(state, [frontend, solo]) == [backend];

	// An app of a suite goes only with every app of the suite; an app outside it is not asked for.
	assert AppRecords.setSuite(state, "open-saas", null, ["HR", "CRM"], null, null, null, false, alice, 2) == #ok(());
	assert AppRecords.partialDelete(state, [solo]) == [frontend, backend];
	assert AppRecords.partialDelete(state, [frontend, backend]) == [solo];
	assert AppRecords.partialDelete(state, [frontend, backend, solo]) == [];
	assert AppRecords.partialDelete(state, [frontend, backend, solo, draft]) == [];
};

// --- icons ----------------------------------------------------------------------------------------------------------------

do {
	// The picture types the operator serves, told by their first bytes, not by what the writer says.
	let png : Blob = "\89PNG\0d\0a\1a\0a\00\00\00\0dIHDR";
	assert AppRecords.iconType(png) == ?"image/png";
	assert AppRecords.iconType("\ff\d8\ff\e0\00\10JFIF") == ?"image/jpeg";
	assert AppRecords.iconType("RIFF\24\00\00\00WEBPVP8 ") == ?"image/webp";
	// SVG could run a script on the operator's origin; a RIFF that is not WebP, a cut PNG and nothing at all are not pictures.
	assert AppRecords.iconType("<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script></svg>") == null;
	assert AppRecords.iconType("RIFF\24\00\00\00WAVEfmt ") == null;
	assert AppRecords.iconType("\89PNG") == null;
	assert AppRecords.iconType("") == null;

	assert AppRecords.hexOf("\00\0f\a5\ff") == "000fa5ff";
	assert AppRecords.hexOf("") == "";

	let hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
	assert AppRecords.iconHashIn("https://op.icp.net/icons/" # hash) == ?hash;
	assert AppRecords.iconHashIn("http://op.localhost:8000/icons/" # hash) == ?hash;
	// Not an operator icon: the app's own path, a short or uppercase hash, more after it.
	assert AppRecords.iconHashIn("/favicon.svg") == null;
	assert AppRecords.iconHashIn("https://op.icp.net/icons/abc") == null;
	assert AppRecords.iconHashIn("https://op.icp.net/icons/" # hash.toUpper()) == null;
	assert AppRecords.iconHashIn("https://op.icp.net/icons/" # hash # "/x") == null;
	assert AppRecords.iconHashIn("https://op.icp.net/icons/" # hash # "?v=1") == null;

	// The icons an app or a suite shows are the ones kept.
	let other = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
	let state = AppRecords.empty();
	let withIcon = func(path : Text) : AppRecords.Fields = {
		noFieldsFor("HR") with icon_path = ?path
	};
	assert AppRecords.setApp(state, "HR", withIcon("https://op.icp.net/icons/" # hash), [{ canister = frontend; name = null }], ?frontend, noCreator, alice, 1) == #ok(());
	assert AppRecords.setApp(state, "Mail", withIcon("/favicon.svg"), [{ canister = solo; name = null }], ?solo, noCreator, alice, 1) == #ok(());
	assert AppRecords.setSuite(state, "suite", null, ["Mail"], null, ?("https://op.icp.net/icons/" # other), null, false, alice, 2) == #ok(());
	let named = AppRecords.iconsNamed(state);
	assert named.size() == 2;
	assert named.contains(hash);
	assert named.contains(other);
	assert AppRecords.removeApp(state, "HR");
	assert not AppRecords.iconsNamed(state).contains(hash);
};

// --- manifests ----------------------------------------------------------------------------------------------------------

do {
	type Canister = { name : ?Text; label_ : ?Text; canister_id : ?Principal };
	let app = func(key : Text, main : ?Text, canisters : [Canister]) : {
		key : ?Text;
		name : ?Text;
		description : ?Text;
		icon_path : ?Text;
		main : ?Text;
		canisters : ?[Canister];
	} = {
		key = ?key;
		name = ?key;
		description = null;
		icon_path = null;
		main;
		canisters = ?canisters;
	};
	let one = func(name : Text, id : Principal) : Canister = {
		name = ?name;
		label_ = ?"Frontend";
		canister_id = ?id;
	};
	let errOf = func(r : AppRecords.Outcome<AppRecords.Manifest>) : Text {
		switch (r) {
			case (#err(m)) m;
			case (#ok(_)) "";
		};
	};

	// `main` and `sign_in` are resolved, keys and names trimmed, and the label is the canister's name in the app.
	let #ok(m) = AppRecords.manifestOf({
		suite = ?{ key = ?" sso "; name = ?"SSO"; sign_in = ?"launchpad "; subdomain = ?true };
		apps = ?[
			app(" launchpad ", ?"web", [one("web", frontend), { name = ?"api"; label_ = ?"Backend"; canister_id = ?backend }]),
			app("openhr", null, [{ name = null; label_ = null; canister_id = ?solo }])
		];
	}) else Runtime.trap("a whole manifest is taken");
	assert m.apps.size() == 2;
	assert m.apps[0].key == "launchpad" and m.apps[0].main == ?frontend;
	assert m.apps[0].members == [{ canister = frontend; name = ?"Frontend" }, { canister = backend; name = ?"Backend" }];
	assert m.apps[1].main == null;
	assert m.suite == ?{ key = "sso"; name = ?"SSO"; sign_in = ?"launchpad"; subdomain = true };

	// Without a suite, and a suite whose apps each sign in on their own.
	let #ok(alone) = AppRecords.manifestOf({
		suite = null;
		apps = ?[app("a", ?"web", [one("web", frontend)])];
	}) else Runtime.trap("no suite is fine");
	assert alone.suite == null;
	let #ok(grouped) = AppRecords.manifestOf({
		suite = ?{ key = ?"s"; name = null; sign_in = null; subdomain = null };
		apps = ?[app("a", ?"web", [one("web", frontend)])];
	}) else Runtime.trap("a suite needs no sign-in app");
	// A manifest that does not ask for subdomains gets none.
	assert grouped.suite == ?{ key = "s"; name = null; sign_in = null; subdomain = false };

	assert errOf(AppRecords.manifestOf({ suite = null; apps = null })) == "the manifest lists no app";
	assert errOf(AppRecords.manifestOf({ suite = null; apps = ?[] })) == "the manifest lists no app";
	assert errOf(AppRecords.manifestOf({ suite = null; apps = ?[{ app("a", null, [one("web", frontend)]) with key = ?"  " }] })) == "every app needs a key";
	assert errOf(AppRecords.manifestOf({ suite = null; apps = ?[app("a", null, [])] })) == "the app a lists no canister";
	assert errOf(AppRecords.manifestOf({ suite = null; apps = ?[app("a", null, [one("web", frontend)]), app("a ", null, [one("web", backend)])] })) == "the app a is listed twice";
	assert errOf(AppRecords.manifestOf({ suite = null; apps = ?[app("a", null, [{ name = ?"web"; label_ = null; canister_id = null }])] })) == "the app a: every canister needs a canister_id";
	assert errOf(AppRecords.manifestOf({ suite = null; apps = ?[app("a", null, [one("web", frontend)]), app("b", null, [one("web", frontend)])] })) == frontend.toText() # " is in two apps, a and b";
	assert errOf(AppRecords.manifestOf({ suite = null; apps = ?[app("a", null, [one("web", frontend), one("api", frontend)])] })) == "the app a lists " # frontend.toText() # " twice";
	assert errOf(AppRecords.manifestOf({ suite = null; apps = ?[app("a", null, [one("web", frontend), one("web", backend)])] })) == "the app a names two canisters web";
	assert errOf(AppRecords.manifestOf({ suite = null; apps = ?[app("a", ?"api", [one("web", frontend)])] })) == "the app a: main names api, which is not one of its canisters";
	// A name in another app is not this app's.
	assert isErr(AppRecords.manifestOf({ suite = null; apps = ?[app("a", ?"web", [one("web", frontend)]), app("b", ?"web", [one("api", backend)])] }));
	assert errOf(AppRecords.manifestOf({ suite = ?{ key = null; name = ?"S"; sign_in = ?"a"; subdomain = null }; apps = ?[app("a", null, [one("web", frontend)])] })) == "the suite needs a key";
	assert errOf(AppRecords.manifestOf({ suite = ?{ key = ?"s"; name = null; sign_in = ?"b"; subdomain = null }; apps = ?[app("a", null, [one("web", frontend)])] })) == "sign_in names b, which is not one of the manifest's apps";

	// More canisters than one call checks.
	let many = Array.tabulate<Canister>(
		AppRecords.MAX_CANISTERS_PER_APP,
		func(i) = {
			name = null;
			label_ = null;
			canister_id = ?Principal.fromBlob(Blob.fromArray([3, Nat8.fromNat(i)]));
		}
	);
	let more = Array.tabulate<Canister>(
		AppRecords.MAX_CANISTERS_PER_APP,
		func(i) = {
			name = null;
			label_ = null;
			canister_id = ?Principal.fromBlob(Blob.fromArray([4, Nat8.fromNat(i)]));
		}
	);
	assert not isErr(AppRecords.manifestOf({ suite = null; apps = ?[app("a", null, many), app("b", null, more)] }));
	assert errOf(AppRecords.manifestOf({ suite = null; apps = ?[app("a", null, many), app("b", null, more), app("c", null, [one("web", frontend)])] })) == "a manifest lists at most 100 canisters";

	// A copy is untouched by later writes, and `restore` puts it back into the same state.
	let state = AppRecords.empty();
	assert AppRecords.setApp(state, "HR", noFieldsFor("HR"), [{ canister = frontend; name = ?"Frontend" }], ?frontend, noCreator, alice, 1) == #ok(());
	assert AppRecords.setSuite(state, "suite", null, ["HR"], null, null, ?"HR", false, alice, 1) == #ok(());
	let saved = AppRecords.clone(state);
	assert AppRecords.setApp(state, "Mail", noFieldsFor("Mail"), [{ canister = frontend; name = ?"Moved" }, { canister = solo; name = null }], ?solo, noCreator, bob, 2) == #ok(());
	// HR lost its only canister, so it went, and its suite with it.
	assert state.apps.get("HR") == null and state.suites.size() == 0;
	assert saved.apps.containsKey("HR") and saved.suites.size() == 1 and AppRecords.membersOf(saved, "HR") == [frontend];
	// HR written again is the same app: it is back in its suite, as the suite's sign-in app.
	assert AppRecords.setApp(state, "HR", noFieldsFor("HR"), [{ canister = backend; name = null }], ?backend, noCreator, bob, 3) == #ok(());
	assert AppRecords.suiteOf(state, "HR") == null;
	AppRecords.keepSuites(state, saved);
	assert state.suites.get("suite") == saved.suites.get("suite");
	// An app that stays gone leaves the suite, and a suite left empty goes.
	assert AppRecords.removeApp(state, "HR");
	AppRecords.keepSuites(state, saved);
	assert state.suites.size() == 0;
	AppRecords.restore(state, saved);
	assert AppRecords.view(state) == AppRecords.view(saved);
	assert state.apps.get("Mail") == null and AppRecords.appOf(state, solo) == null;
	assert AppRecords.membersOf(state, "HR") == [frontend];
	assert AppRecords.suiteOf(state, "HR") == ?"suite";
};

Debug.print("APP RECORDS OK");
