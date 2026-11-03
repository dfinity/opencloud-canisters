/// Runs `20260924_000000_LabelIndex` on synthetic index entries in the shape
/// production stores and traps on the first mismatch. Driven by the backend
/// integration test `engine_canister_migration_tests` through `moc -r`; not
/// part of the canister build.
///
/// What it pins: every entry comes through re-keyed on the **slugified**
/// name with its slur and owner intact; an engine holding several names
/// keeps one entry per name; and the collision the re-key can expose — two
/// raw names that slugify alike sharing a slur, which were already serving
/// one label — resolves deterministically instead of dropping an engine or
/// looping, carrying the moved slur into `Metadata` so the backend renders
/// the label the index now says the engine owns.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Runtime "mo:core/Runtime";

import Metadata "../src/Metadata";
import NameSlugIndex "../src/NameSlugIndex";
import Text "mo:core/Text";
import Types "../src/Types";
import Migration "../src/migrations/20260924_000000_LabelIndex";

func store(entries : [(NameSlugIndex.Key, Types.EngineId)]) : NameSlugIndex.Store {
	let m = Map.empty<NameSlugIndex.Key, Types.EngineId>();
	for ((key, id) in entries.vals()) {
		Map.add(m, NameSlugIndex.compareKey, key, id);
	};
	m;
};

func ownerOf(s : NameSlugIndex.Store, key : NameSlugIndex.Key) : ?Types.EngineId = Map.get(s, NameSlugIndex.compareKey, key);

func metadataStore(entries : [(Types.EngineId, Types.Metadata)]) : Metadata.Store {
	let m = Map.empty<Types.EngineId, Types.Metadata>();
	for ((id, meta) in entries.vals()) {
		Map.add(m, Text.compare, id, meta);
	};
	m;
};

func slugOf(s : Metadata.Store, id : Types.EngineId) : ?Text.Text = switch (Map.get(s, Text.compare, id)) {
	case (?m) ?m.slug;
	case null null;
};

// --- raw names are re-keyed onto their slugs, owners and slurs intact ---
do {
	let old = store([
		(("My Engine", "ab1"), "e1"),
		(("Another  Engine!", "zz9"), "e2")
	]);
	let new = Migration.migration({
		var nameSlugIndex = old;
		var metadata = metadataStore([]);
	}).nameSlugIndex;

	assert Map.size(new) == 2;
	assert ownerOf(new, ("my-engine", "ab1")) == ?"e1";
	assert ownerOf(new, ("another-engine", "zz9")) == ?"e2";
	// The raw-name keys are gone, which is the whole point.
	assert ownerOf(new, ("My Engine", "ab1")) == null;
};

// --- an engine that held several names keeps one entry per name ---
do {
	// What a renamed engine looks like: the pair it kept plus its current
	// one, both owned by it.
	let old = store([
		(("My Engine", "ab1"), "e1"),
		(("My Cool Engine", "ab1"), "e1")
	]);
	let new = Migration.migration({
		var nameSlugIndex = old;
		var metadata = metadataStore([]);
	}).nameSlugIndex;

	assert Map.size(new) == 2;
	assert ownerOf(new, ("my-engine", "ab1")) == ?"e1";
	assert ownerOf(new, ("my-cool-engine", "ab1")) == ?"e1";
};

// --- a collision the re-key exposes resolves rather than dropping a row ---
do {
	// Two engines whose names differ only in slugification, sharing a slur:
	// distinct keys before, one label after. They were already serving the
	// same domain — the re-key is what surfaces it.
	let old = store([
		(("My Engine", "ab1"), "e1"),
		(("my engine", "ab1"), "e2")
	]);
	let meta = metadataStore([
		("e1", { name = "My Engine"; slug = "ab1" }),
		("e2", { name = "my engine"; slug = "ab1" })
	]);
	let migrated = Migration.migration({
		var nameSlugIndex = old;
		var metadata = meta;
	});
	let new = migrated.nameSlugIndex;

	// Neither engine is dropped, and neither shares a key with the other.
	assert Map.size(new) == 2;
	var seen1 = false;
	var seen2 = false;
	for ((key, owner) in Map.entries(new)) {
		assert key.0 == "my-engine";
		if (owner == "e1") seen1 := true;
		if (owner == "e2") seen2 := true;
	};
	assert seen1 and seen2;

	// One of them keeps the contested label; the other was walked off it.
	switch (ownerOf(new, ("my-engine", "ab1"))) {
		case (?_) ();
		case null Runtime.trap("the contested label was abandoned by both");
	};

	// And the walk reached `Metadata`, which is what the backend renders
	// the domain from. Moving only the index would leave the two
	// disagreeing and the collision unresolved.
	for ((key, owner) in Map.entries(new)) {
		if (slugOf(migrated.metadata, owner) != ?key.1) {
			Runtime.trap("metadata slug did not follow the index for " # owner);
		};
	};
	// Exactly one of them moved: the loser off `ab1`, the winner still on it.
	switch (slugOf(migrated.metadata, "e1"), slugOf(migrated.metadata, "e2")) {
		case (?a, ?b) if (a != b and (a == "ab1" or b == "ab1")) ();
		case _ Runtime.trap("expected exactly one engine to move off the contested slur");
	};
};

// --- an empty index migrates to an empty index ---
do {
	let new = Migration.migration({
		var nameSlugIndex = store([]);
		var metadata = metadataStore([]);
	}).nameSlugIndex;
	assert Map.size(new) == 0;
};

Debug.print("LABEL INDEX MIGRATION OK");
