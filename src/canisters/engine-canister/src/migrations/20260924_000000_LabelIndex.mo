/// Migration 7 — key the name/slug index on the engine's **domain label**.
///
/// The index used to be keyed `(rawName, slur)`. That let two engines hold
/// keys that look distinct but produce one label: `"My Engine"` and
/// `"my engine"` both slugify to `my-engine`, so the index could report a
/// taken label as free. Re-keying on `(slugify(name), slur)` makes the key
/// literally the label, so its uniqueness is the property the platform
/// actually needs — see `NameSlugIndex.mo`.
///
/// The entry *type* is unchanged (`(Text, Text) -> EngineId`); only what
/// goes in the first component changes, which is why this has to be an
/// explicit step rather than an implicit carry-over — and why the actor's
/// stable signature is unaffected.
///
/// Re-running it is harmless: `slugifyName` is idempotent, so a key that is
/// already slugified re-keys onto itself and no entry is contested with
/// itself.
///
/// Re-keying can collide, and that collision is pre-existing rather than
/// introduced here: two engines whose names differ only in slugification
/// and which happen to share a slur were already serving the same label.
/// The first entry in key order keeps it and the other is walked onto a
/// free slur.
///
/// That walk moves `Metadata.slug` too, which is why this migration takes
/// the metadata store as well. The index is not where the label is read
/// from — the backend builds the live domain out of metadata — so moving
/// the index entry alone would leave the two disagreeing and the
/// collision the walk exists to resolve fully intact. With both moved,
/// the off-chain reconciler sees an expected label that no longer matches
/// the domain it issued, and re-issues.
///
/// No engine in production is known to be in this state; the branch
/// exists so the migration is total rather than trapping.

import Map "mo:core/Map";
import Text "mo:core/Text";

import Metadata "../Metadata";
import NameSlugIndex "../NameSlugIndex";
import Slug "../Slug";
import Types "../Types";

module {

	/// Matches `Engines.MAX_SLUR_ATTEMPTS`; see the collision note above.
	let MAX_SLUR_ATTEMPTS : Nat = 64;

	public func migration(
		old : {
			var nameSlugIndex : NameSlugIndex.Store;
			var metadata : Metadata.Store;
		}
	) : {
		var nameSlugIndex : NameSlugIndex.Store;
		var metadata : Metadata.Store;
	} {
		let rekeyed = Map.empty<NameSlugIndex.Key, Types.EngineId>();

		// `Map.entries` yields in key order, so which engine keeps a
		// contested label is deterministic — the same on every replica.
		for ((key, engineId) in Map.entries(old.nameSlugIndex)) {
			let (name, slur) = key;
			var candidate = NameSlugIndex.keyFor(name, slur);
			var attempt = 0;
			label find while (attempt < MAX_SLUR_ATTEMPTS) {
				switch (Map.get(rekeyed, NameSlugIndex.compareKey, candidate)) {
					// Free.
					case null break find;
					case (?owner) {
						// Already this engine's: an engine that held several
						// names re-keys into several entries.
						if (owner == engineId) break find;
						candidate := NameSlugIndex.keyFor(name, Slug.deriveSlur(engineId, name, attempt));
						attempt += 1;
					};
				};
			};
			Map.add(rekeyed, NameSlugIndex.compareKey, candidate, engineId);

			// Carry a moved slur into the engine's metadata, which is what
			// the backend actually renders the domain from. Guarded on the
			// stored slur still matching the key we came from: an engine
			// holding several entries must only move for its current one,
			// and a re-run must not rewrite metadata from a stale key.
			if (candidate.1 != slur) {
				switch (Map.get(old.metadata, Text.compare, engineId)) {
					case (?m) if (m.slug == slur) {
						Map.add(old.metadata, Text.compare, engineId, { m with slug = candidate.1 });
					};
					case _ ();
				};
			};
		};

		{ var nameSlugIndex = rekeyed; var metadata = old.metadata };
	};
};
