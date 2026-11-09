/// Pins `Engines.rename` and the `Slug` budget it enforces.
///
/// Three invariants carry the feature. First, the slug rules have to match
/// the Rust `slugify_name` byte for byte: the backend builds the engine's
/// domain from the canister's name and slur, so a disagreement means a
/// label the two sides compute differently. Second, a rename *keeps* the
/// old label entry, so renaming away from a name does not release the
/// platform domain it produced to the next engine that asks for it.
/// Third, two engines may share a name — the slur is what separates them —
/// so a rename onto a taken label re-rolls instead of refusing.
///
/// Driven by the backend integration test `engine_canister_rename_tests`
/// through `moc -r`; not part of the canister build.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import Acl "../src/Acl";
import Engines "../src/Engines";
import Members "../src/Members";
import Metadata "../src/Metadata";
import NameSlugIndex "../src/NameSlugIndex";
import Operator "../src/Operator";
import Slug "../src/Slug";
import Types "../src/Types";

let owner = Principal.fromText("2vxsx-fae");

/// A service over empty stores, plus the index itself so a test can
/// assert on what a rename left behind.
func fresh() : (Engines.Service, NameSlugIndex.Store, Metadata.Service) {
	let index = Map.empty<NameSlugIndex.Key, Types.EngineId>();
	let meta = Metadata.Service(Map.empty<Types.EngineId, Types.Metadata>());
	let engines = Engines.Service(
		Map.empty<Types.EngineId, Types.Engine>(),
		Acl.Service(Map.empty<Types.EngineId, Acl.EngineAcl>()),
		meta,
		NameSlugIndex.Service(index),
		Members.Service(Members.empty())
	);
	(engines, index, meta);
};

func args(id : Types.EngineId, name : Text, slug : Text) : Types.CreateEngineArgs = {
	id;
	metadata = { name; slug };
	node_ids = [];
	replica_version = "";
	extra_subnet_admins = [];
	resource_limits = null;
};

func seed(engines : Engines.Service, id : Types.EngineId, name : Text, slug : Text) {
	switch (engines.persistNew(owner, args(id, name, slug))) {
		case (#ok _) ();
		case (#err e) Runtime.trap("seed refused: " # debug_show (e));
	};
};

func renamed(r : Types.Result<Types.Metadata>) : Types.Metadata {
	switch (r) {
		case (#ok m) m;
		case (#err e) Runtime.trap("rename refused: " # debug_show (e));
	};
};

func refused(r : Types.Result<Types.Metadata>) : Types.EngineError {
	switch (r) {
		case (#ok m) Runtime.trap("rename went through: " # debug_show (m));
		case (#err e) e;
	};
};

/// The engine's label as `(name-slug, slur)` — what the backend builds its
/// domain from.
func labelOf(meta : Metadata.Service, id : Types.EngineId) : (Text, Text) {
	switch (meta.get(id)) {
		case (?m) (Slug.slugifyName(m.name), m.slug);
		case null Runtime.trap("no metadata for " # id);
	};
};

func repeatText(t : Text, n : Nat) : Text {
	var out = "";
	var i = 0;
	while (i < n) { out #= t; i += 1 };
	out;
};

// --- the slug rules match the Rust implementation ---
do {
	assert Slug.slugifyName("My Engine") == "my-engine";
	assert Slug.slugifyName("  Trim  Me  ") == "trim-me";
	assert Slug.slugifyName("a__b__c") == "a-b-c";
	// Non-ASCII is dropped, not transliterated.
	assert Slug.slugifyName("Über Ωmega 42") == "ber-mega-42";
	assert Slug.slugifyName("!!!") == "engine";
	assert Slug.slugifyName("") == "engine";
};

// --- the platform domain is the label under the base domain ---
do {
	assert Slug.platformDomain("My Engine", "ab1", "opencloud.org") == "my-engine--ab1.opencloud.org";
	assert Slug.platformDomain("İstanbul", "x9z", "opencloud.org") == "stanbul--x9z.opencloud.org";
};

// --- the label budget is the DNS limit minus the delimiter and slur ---
do {
	// `MAX_NAME_SLUG_LEN` is spelled as a literal (Motoko wants static
	// library bindings); pin it against the arithmetic it stands for.
	// Stated as a sum so the check itself cannot trap on Nat subtraction.
	assert Slug.MAX_NAME_SLUG_LEN + 2 + Slug.SLUR_LEN == Slug.MAX_DNS_LABEL_LEN;

	let atLimit = repeatText("a", Slug.MAX_NAME_SLUG_LEN);
	assert Text.size(atLimit) == Slug.MAX_NAME_SLUG_LEN;
	assert Slug.fitsLabelBudget(atLimit);
	assert not Slug.fitsLabelBudget(atLimit # "a");

	// Measured on the slug, not the raw input: a run of punctuation
	// collapses to one dash, so a long human name can still fit.
	assert Slug.fitsLabelBudget(repeatText("... ", 40) # "ok");
};

// --- a slur is lowercase letters, digits and single inner hyphens ---
do {
	assert Slug.isWellFormedSlur("ab1");
	assert Slug.isWellFormedSlur("a");
	assert Slug.isWellFormedSlur("a-b-c");
	assert Slug.isWellFormedSlur("engine-00000000-0000-4000-8000-000000000000");

	assert not Slug.isWellFormedSlur("");
	// DNS ignores case: `AB1` would answer on `ab1`'s domain.
	assert not Slug.isWellFormedSlur("AB1");
	assert not Slug.isWellFormedSlur("aB1");
	// A dot puts the label under another engine's domain.
	assert not Slug.isWellFormedSlur("x.other--ab1");
	assert not Slug.isWellFormedSlur("ab1.");
	assert not Slug.isWellFormedSlur("-ab");
	assert not Slug.isWellFormedSlur("ab-");
	assert not Slug.isWellFormedSlur("-");
	// The label's last `--` is where the console splits name from slur.
	assert not Slug.isWellFormedSlur("a--b");
	assert not Slug.isWellFormedSlur("a_b");
	assert not Slug.isWellFormedSlur("a b");
	assert not Slug.isWellFormedSlur("a*");
	assert not Slug.isWellFormedSlur("ü1");
	assert not Slug.isWellFormedSlur("a/b");
};

// --- the whole label fits one DNS label ---
do {
	let longest = repeatText("a", Slug.MAX_NAME_SLUG_LEN);
	assert Slug.labelFits(longest, "ab1");
	assert not Slug.labelFits(longest, "ab12");
	// Measured on the name's slug: punctuation collapses.
	assert Slug.labelFits("My Engine", repeatText("b", Slug.MAX_DNS_LABEL_LEN - 2 - 9));
	assert not Slug.labelFits("My Engine", repeatText("b", Slug.MAX_DNS_LABEL_LEN - 2 - 8));
};

// --- a create or backfill takes only a label the platform can issue ---
do {
	let (engines, index, meta) = fresh();
	func refusedCreate(name : Text, slug : Text) {
		switch (engines.persistNew(owner, args("e1", name, slug))) {
			case (#err(#BadRequest _)) ();
			case other Runtime.trap("create of " # debug_show ((name, slug)) # " was not refused: " # debug_show (other));
		};
	};
	func refusedBackfill(name : Text, slug : Text) {
		let engine : Types.Engine = {
			id = "e1";
			owner;
			subnet_id = null;
			node_ids = [];
			created_at = 0;
			deleted_at = null;
			subscription_id = null;
			engine_operator_id = null;
			all_in_one = null;
		};
		switch (engines.backfill({ engine; metadata = { name; slug }; admins = [] })) {
			case (#err(#BadRequest _)) ();
			case other Runtime.trap("backfill of " # debug_show ((name, slug)) # " was not refused: " # debug_show (other));
		};
	};
	for (
		(name, slug) in [
			("My Engine", "AB1"),
			("My Engine", "x.target--ab1"),
			("My Engine", "-ab"),
			("My Engine", "ab-"),
			("My Engine", "a--b"),
			("My Engine", "a_b"),
			(repeatText("a", Slug.MAX_NAME_SLUG_LEN + 1), "ab1"),
			(repeatText("a", Slug.MAX_NAME_SLUG_LEN), "ab12")
		].vals()
	) {
		refusedCreate(name, slug);
		refusedBackfill(name, slug);
	};
	// Nothing refused reached a store.
	assert Map.size(index) == 0;
	assert engines.get("e1") == null;
	assert meta.get("e1") == null;

	seed(engines, "e1", repeatText("a", Slug.MAX_NAME_SLUG_LEN), "ab1");
	assert labelOf(meta, "e1") == (repeatText("a", Slug.MAX_NAME_SLUG_LEN), "ab1");
};

// --- a rename fits one label with the slug it keeps; a retry resumes ---
do {
	let (engines, index, meta) = fresh();
	seed(engines, "e1", "shop", "abcd");
	// A name at the budget fits a three-character slug, not this one.
	switch (refused(engines.rename("e1", repeatText("a", Slug.MAX_NAME_SLUG_LEN)))) {
		case (#BadRequest _) ();
		case e Runtime.trap("expected #BadRequest, got " # debug_show (e));
	};
	assert labelOf(meta, "e1") == ("shop", "abcd");
	assert Map.size(index) == 1;
	ignore renamed(engines.rename("e1", repeatText("a", Slug.MAX_NAME_SLUG_LEN - 1)));

	// A create retried under an id that has its record resumes it, whatever
	// label the retry carries.
	switch (engines.persistNew(owner, args("e1", "shop", "AB1"))) {
		case (#ok e) assert e.id == "e1";
		case (#err e) Runtime.trap("a retry was refused: " # debug_show (e));
	};
};

// --- a rename moves the name, keeps the slug, and is idempotent ---
do {
	let (engines, _, _meta) = fresh();
	seed(engines, "e1", "My Engine", "ab1");

	let m = renamed(engines.rename("e1", "My Cool Engine"));
	assert m.name == "My Cool Engine" and m.slug == "ab1";
	// Renaming to the current name is a no-op that still reports state.
	assert renamed(engines.rename("e1", "My Cool Engine")) == m;
	// Surrounding whitespace is not part of a name: the trimmed one is
	// stored, so this is the current name again.
	assert renamed(engines.rename("e1", "  My Cool Engine \n")) == m;
};

// --- who the operator's answer lets rename ---
do {
	// The console's owner and admins, as the operator keeps them.
	assert Operator.mayRename(?#EngineOwner);
	assert Operator.mayRename(?#EngineAdmin);
	// A developer may not, nor a non-member; the operator's platform admin
	// is the backend, which renames as this canister's platform admin.
	assert not Operator.mayRename(?#EngineDeveloper);
	assert not Operator.mayRename(?#PlatformAdmin);
	assert not Operator.mayRename(null);
};

// --- the old label is retained, so the old domain cannot be re-claimed ---
do {
	let (engines, index, meta) = fresh();
	seed(engines, "e1", "My Engine", "ab1");
	ignore renamed(engines.rename("e1", "My Cool Engine"));

	// Both labels still point at e1, keyed on the slugified name …
	assert Map.get(index, NameSlugIndex.compareKey, ("my-engine", "ab1")) == ?"e1";
	assert Map.get(index, NameSlugIndex.compareKey, ("my-cool-engine", "ab1")) == ?"e1";

	// … so a new engine asking for exactly the label e1 renamed away from
	// does not get it. It is not refused — it is moved onto a free slur,
	// which is what stops it inheriting e1's old `my-engine--ab1` domain.
	seed(engines, "e2", "My Engine", "ab1");
	let taken = labelOf(meta, "e2");
	assert taken.0 == "my-engine" and taken.1 != "ab1";

	// e1 renaming back is fine — it never stopped owning the label.
	let back = renamed(engines.rename("e1", "My Engine"));
	assert back.name == "My Engine" and back.slug == "ab1";
};

// --- a hard delete releases every pair the engine accumulated ---
do {
	let (engines, index, meta) = fresh();
	seed(engines, "e1", "My Engine", "ab1");
	ignore renamed(engines.rename("e1", "My Cool Engine"));
	assert Map.size(index) == 2;

	engines.hardDelete("e1");
	assert Map.size(index) == 0;
	// The labels are genuinely reusable once the id is gone — e2 gets the
	// exact one e1 held, not a re-rolled neighbour.
	seed(engines, "e2", "My Engine", "ab1");
	assert labelOf(meta, "e2") == ("my-engine", "ab1");
};

// --- refusals ---
do {
	let (engines, index, _meta) = fresh();
	seed(engines, "e1", "My Engine", "ab1");

	assert refused(engines.rename("nope", "Whatever")) == #NotFound;
	assert refused(engines.rename("e1", "")) == #BadRequest("name must not be empty");

	// Blank is empty: the name is trimmed before it is judged.
	assert refused(engines.rename("e1", " \t\n ")) == #BadRequest("name must not be empty");

	// Too long is measured on the slug, and refused rather than silently
	// truncated into a label that would collide or mislead. The refusal says
	// how long the slug came out, for the console to show as it is.
	assert refused(engines.rename("e1", repeatText("a", Slug.MAX_NAME_SLUG_LEN + 1))) == #BadRequest(
		"name is too long: its DNS-safe form is 59 characters, and the domain label allows at most 58"
	);

	// A tombstoned engine is gone as far as naming is concerned.
	seed(engines, "e2", "Other Engine", "zz9");
	ignore engines.softDelete("e2");
	assert refused(engines.rename("e2", "Renamed While Dead")) == #NotFound;
	assert Map.size(index) == 2;
};

// --- a name's own length is bounded, not only its slug's ---
do {
	let (engines, _, meta) = fresh();
	// Punctuation collapses to one `-` in the slug, so only the raw count
	// can refuse these.
	let longest = repeatText("!", Engines.MAX_NAME_CHARS);
	let past = repeatText("!", Engines.MAX_NAME_CHARS + 1);
	let tooMany : Types.EngineError = #BadRequest("name is too long: an engine's name has at most 64 characters");

	switch (engines.persistNew(owner, args("e1", past, "ab1"))) {
		case (#err e) assert e == tooMany;
		case (#ok _) Runtime.trap("a create past the name's length was taken");
	};
	assert engines.get("e1") == null;
	seed(engines, "e1", longest, "ab1");

	seed(engines, "e2", "My Engine", "ab2");
	assert refused(engines.rename("e2", past)) == tooMany;
	assert labelOf(meta, "e2") == ("my-engine", "ab2");
	assert renamed(engines.rename("e2", longest)).name == longest;
	// Counted in characters, not UTF-8 bytes: 64 two-byte ones fit.
	let accented = repeatText("é", Engines.MAX_NAME_CHARS);
	assert renamed(engines.rename("e2", accented)).name == accented;
	assert refused(engines.rename("e2", accented # "é")) == tooMany;

	// A name stored before the bound is read back cut, never whole.
	assert Engines.truncateName(repeatText("é", 300), 256) == repeatText("é", 256);
	assert Engines.truncateName("My Engine", 256) == "My Engine";
	assert engines.nameOf("e1") == ?longest;
};

// --- two engines may share a name: the slur is what separates them ---
do {
	let (engines, index, meta) = fresh();
	// Same requested slur, same name: the second engine is walked onto a
	// free one rather than refused. Creation is where the platform hands
	// out slurs, so a caller has no input to correct.
	seed(engines, "e1", "Shared Name", "ab1");
	seed(engines, "e2", "Shared Name", "ab1");

	let first = labelOf(meta, "e1");
	let second = labelOf(meta, "e2");
	assert first.0 == "shared-name" and second.0 == "shared-name";
	assert first.1 == "ab1" and second.1 != "ab1";
	assert Map.size(index) == 2;

	// The same holds for a rename onto a name another engine already has.
	seed(engines, "e3", "Something Else", "zz9");
	ignore renamed(engines.rename("e3", "Shared Name"));
	let third = labelOf(meta, "e3");
	assert third.0 == "shared-name";
	assert third.1 != first.1 and third.1 != second.1;

	// e3 keeps its old label too, so renaming away never frees a domain.
	assert Map.get(index, NameSlugIndex.compareKey, ("something-else", "zz9")) == ?"e3";
};

// --- the index is keyed on the slugified name, not the raw one ---
do {
	let (engines, index, meta) = fresh();
	// These are different *names* that produce the same label. A raw-name
	// key would call the second one free; a label key does not.
	seed(engines, "e1", "My Engine", "ab1");
	seed(engines, "e2", "my engine", "ab1");

	assert labelOf(meta, "e1") == ("my-engine", "ab1");
	let second = labelOf(meta, "e2");
	assert second.0 == "my-engine" and second.1 != "ab1";
	assert Map.size(index) == 2;
	// Both are reachable under the slugified key, never the raw one.
	assert Map.get(index, NameSlugIndex.compareKey, ("My Engine", "ab1")) == null;
	assert Map.get(index, NameSlugIndex.compareKey, ("my-engine", "ab1")) == ?"e1";
};

Debug.print("ENGINE RENAME OK");
