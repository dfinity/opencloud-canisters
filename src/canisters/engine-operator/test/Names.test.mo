/// Pins the principal-name rules: the text rules and the map (`Names.mo`), and
/// who may name whom (`Acl.canName`). Driven by the backend integration test
/// `engine_operator_principal_names_tests` through `moc -r`; not part of the
/// canister build.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Acl "../src/Acl";
import Names "../src/Names";

let alice = Principal.fromBlob("\01\01");
let bob = Principal.fromBlob("\01\02");
let writer = Principal.fromBlob("\01\03");

func nameOf(names : Names.Names, p : Principal) : ?Text {
	switch (Map.get(names, Principal.compare, p)) {
		case (?e) ?e.name;
		case null null;
	};
};

func refused(r : Names.SetResult) : Bool {
	switch (r) {
		case (#badRequest(_)) true;
		case (#ok) false;
	};
};

// The ends are trimmed and inner runs of spaces cut to one.
assert Names.normalize("  GitHub   Actions CI ") == ?"GitHub Actions CI";
assert Names.normalize("   ") == ?"";
assert Names.normalize("") == ?"";

// Printable ASCII and Latin letters only: no control, zero-width, bidi,
// no-break space, look-alike, fullwidth or combining character.
assert Names.normalize("a\nb") == null;
assert Names.normalize("a\tb") == null;
assert Names.normalize("Al\u{200B}ice") == null;
assert Names.normalize("\u{202E}ecila") == null;
assert Names.normalize("\u{2066}Alice\u{2069}") == null;
assert Names.normalize("Alice\u{A0}B") == null;
assert Names.normalize("\u{0430}lice") == null;
assert Names.normalize("\u{FF21}lice") == null;
assert Names.normalize("Jose\u{301}") == null;
assert Names.normalize("O\u{2019}Brien") == null;
assert Names.normalize("~ CI-key_2 (prod) ~") == ?"~ CI-key_2 (prod) ~";
assert Names.normalize("Bj\u{F6}rn") == ?"Bj\u{F6}rn";
assert Names.normalize("Jos\u{E9}") == ?"Jos\u{E9}";
assert Names.normalize("\u{141}ukasz") == ?"\u{141}ukasz";
assert Names.normalize("\u{218}tefan") == ?"\u{218}tefan";

// Not letters, or compatibility letters that copy ASCII text.
assert Names.normalize("2\u{D7}3") == null;
assert Names.normalize("2\u{F7}3") == null;
assert Names.normalize("\u{132}") == null;
assert Names.normalize("\u{133}") == null;
assert Names.normalize("\u{138}") == null;
assert Names.normalize("\u{13F}") == null;
assert Names.normalize("\u{140}") == null;
assert Names.normalize("\u{149}") == null;
assert Names.normalize("\u{17F}") == null;

// The key drops case, accents, spaces and punctuation.
assert Names.key("Alice B.") == Names.key("alice b");
assert Names.key("GitHub Actions CI") == "githubactionsci";
assert Names.key("...") == "";
assert Names.key("Bj\u{F6}rn") == "bjorn";
assert Names.key("BJ\u{D6}RN") == "bjorn";
assert Names.key("Stra\u{DF}e") == Names.key("STRASSE");
assert Names.key("\u{C6}sop") == "aesop";
assert Names.key("\u{130}") == "i";
assert Names.key("\u{131}") == "i";
assert Names.key("\u{218}tefan") == "stefan";

// A set stores the normalized name and who wrote it, when.
do {
	let names = Map.empty<Principal, Names.Entry>();
	assert Names.set(names, alice, ?"  Alice  ", writer, 7) == #ok;
	assert nameOf(names, alice) == ?"Alice";
	switch (Map.get(names, Principal.compare, alice)) {
		case (?e) assert e.updated_by == writer and e.updated_at == 7;
		case null assert false;
	};

	// The same name again changes nothing, so the last write stays.
	assert Names.set(names, alice, ?"Alice", bob, 9) == #ok;
	switch (Map.get(names, Principal.compare, alice)) {
		case (?e) assert e.updated_by == writer and e.updated_at == 7;
		case null assert false;
	};

	// A principal can change its own name to one with the same key.
	assert Names.set(names, alice, ?"ALICE", writer, 8) == #ok;
	assert nameOf(names, alice) == ?"ALICE";

	// Another principal cannot take a name with the same key, and the
	// reject names the holder.
	switch (Names.set(names, bob, ?"a.l.i.c.e", writer, 8)) {
		case (#badRequest(reason)) assert Text.contains(reason, #text(Principal.toText(alice)));
		case (#ok) assert false;
	};
	assert nameOf(names, bob) == null;

	// Accents do not make a name new.
	assert Names.set(names, alice, ?"Bj\u{F6}rn", writer, 8) == #ok;
	assert refused(Names.set(names, bob, ?"BJORN", writer, 8));
	assert refused(Names.set(names, bob, ?"Bj\u{F8}rn", writer, 8));

	// A null or blank name clears it; clearing nothing is fine.
	assert Names.set(names, alice, null, writer, 9) == #ok;
	assert nameOf(names, alice) == null;
	assert Names.set(names, alice, ?"   ", writer, 9) == #ok;
	assert Names.set(names, bob, ?"", writer, 9) == #ok;
	assert Map.size(names) == 0;

	// Once cleared, the name is free again.
	assert Names.set(names, bob, ?"Alice", writer, 10) == #ok;
};

// Refused texts leave the map as it was.
let fifty = "01234567890123456789012345678901234567890123456789";
assert fifty.size() == Names.MAX_NAME_CHARS;
do {
	let names = Map.empty<Principal, Names.Entry>();
	assert Names.set(names, alice, ?"Alice", writer, 1) == #ok;
	assert refused(Names.set(names, alice, ?"Al\u{200B}ice", writer, 2));
	assert refused(Names.set(names, alice, ?"...", writer, 2));
	assert refused(Names.set(names, alice, ?"Operator", writer, 2));
	assert refused(Names.set(names, alice, ?"you", writer, 2));
	assert refused(Names.set(names, alice, ?"Engine Owner", writer, 2));
	assert refused(Names.set(names, alice, ?"Platform-Admin", writer, 2));
	assert refused(Names.set(names, alice, ?"ADMIN", writer, 2));
	assert refused(Names.set(names, alice, ?"Engine operator", writer, 2));
	assert refused(Names.set(names, alice, ?"Developer", writer, 2));
	assert refused(Names.set(names, alice, ?"engine-admin", writer, 2));
	assert refused(Names.set(names, alice, ?"\u{C1}dmin", writer, 2));
	assert refused(Names.set(names, alice, ?(fifty # "x"), writer, 2));
	assert Names.set(names, alice, ?fifty, writer, 2) == #ok;
	assert Map.size(names) == 1;
};

// The cap stops a new name, not a change to a stored one.
do {
	let names = Map.empty<Principal, Names.Entry>();
	var i = 0;
	while (i < Names.MAX_PRINCIPAL_NAMES) {
		let p = Principal.fromBlob(Text.encodeUtf8("p" # debug_show i));
		assert Names.set(names, p, ?("key " # debug_show i), writer, 1) == #ok;
		i += 1;
	};
	assert refused(Names.set(names, alice, ?"One too many", writer, 2));
	let first = Principal.fromBlob(Text.encodeUtf8("p0"));
	assert Names.set(names, first, ?"Renamed", writer, 2) == #ok;
	assert Map.size(names) == Names.MAX_PRINCIPAL_NAMES;
};

// Who may name whom.
do {
	let acl = Acl.Api();
	// The owner names anyone, itself too.
	assert acl.canName(?#EngineOwner, ?#EngineOwner);
	assert acl.canName(?#EngineOwner, ?#PlatformAdmin);
	assert acl.canName(?#EngineOwner, ?#EngineAdmin);
	assert acl.canName(?#EngineOwner, ?#EngineDeveloper);
	assert acl.canName(?#EngineOwner, null);
	// The platform admin names nobody.
	assert not acl.canName(?#PlatformAdmin, ?#PlatformAdmin);
	assert not acl.canName(?#PlatformAdmin, ?#EngineOwner);
	assert not acl.canName(?#PlatformAdmin, ?#EngineAdmin);
	assert not acl.canName(?#PlatformAdmin, ?#EngineDeveloper);
	assert not acl.canName(?#PlatformAdmin, null);
	// An admin names developers and non-members only: not itself, not a peer,
	// not a higher role.
	assert not acl.canName(?#EngineAdmin, ?#EngineAdmin);
	assert not acl.canName(?#EngineAdmin, ?#EngineOwner);
	assert not acl.canName(?#EngineAdmin, ?#PlatformAdmin);
	assert acl.canName(?#EngineAdmin, ?#EngineDeveloper);
	assert acl.canName(?#EngineAdmin, null);
	// A developer and a stranger name nobody.
	assert not acl.canName(?#EngineDeveloper, ?#EngineDeveloper);
	assert not acl.canName(?#EngineDeveloper, null);
	assert not acl.canName(null, null);
};

Debug.print("PRINCIPAL NAMES OK");
