/// Secondary index enforcing uniqueness of an engine's **domain label**.
///
/// Keyed by the structured tuple `(slugify(name), slur)` — the two
/// halves of the label `<slugify(name)>--<slur>`, as a tuple rather
/// than a concatenated string so `("foo--bar", "baz")` and
/// `("foo", "bar--baz")` cannot collapse onto one key.
///
/// Keying on the **slugified** name, not the raw one, is what makes
/// the invariant mean something: `"My Engine"` and `"my engine"` are
/// different names that produce the same label, so a raw-name key
/// would report a taken label as free. Callers pass the raw name and
/// this module slugifies — the key shape is the index's business, and
/// leaving it to callers is how the two drift apart.
///
/// Slug is set once at create/backfill time and never mutated. Name
/// *is* mutable (`renameEngine`), and a rename **adds** the new pair
/// without releasing the old one: the index is the set of every
/// `(name, slug)` an engine has ever held, not just its current one.
///
/// That retention is deliberate. The pair determines the engine's
/// platform domain (`<slugify(name)>--<slug>`), so releasing a
/// renamed-away pair would let a later engine claim the domain the
/// first one used to answer on and inherit its stale links. Keeping it
/// is the on-chain half of that guard; the off-chain half is the
/// tombstone check against `custom_domains` in the backend, which also
/// covers the case this index cannot see (`slugify` is not injective —
/// `"My Engine"` and `"my engine"` are different pairs mapping to the
/// same label).
///
/// Soft-deleted engines likewise keep their entries so a tombstoned
/// engine still blocks the same `(name, slug)` from being reused —
/// matching the behavior of the current Postgres path where
/// `engines.deleted_at` does not free up the row for reuse.
///
/// The index therefore grows on insert, rename and backfill, and
/// shrinks in exactly one place: `hardDelete`, which releases every
/// pair the engine held. Backfill is no exception despite being the
/// platform-admin override that rewrites metadata wholesale — it
/// cannot know that the domain the old label names has stopped being
/// served.
///
/// `mo:core/Map` is mutable: `reserve`/`releaseAll` mutate the captured map
/// in place (on success) and report the outcome via `Result`.

import List "mo:core/List";
import Map "mo:core/Map";
import Order "mo:core/Order";
import Set "mo:core/Set";
import Text "mo:core/Text";

import Slug "./Slug";
import Types "./Types";

module {

	/// `(slugify(name), slur)` — the label's two halves.
	public type Key = (Text, Text);
	public type Store = Map.Map<Key, Types.EngineId>;

	/// The index key for a raw name and slur. The single place the key
	/// shape is defined, so no caller can build one by hand.
	public func keyFor(name : Text, slur : Text) : Key = (Slug.slugifyName(name), slur);

	/// Lexicographic comparator on the tuple — `Map` requires a total
	/// order on the key type.
	public func compareKey(a : Key, b : Key) : Order.Order {
		switch (Text.compare(a.0, b.0)) {
			case (#equal) Text.compare(a.1, b.1);
			case other other;
		};
	};

	public class Service(store : Store) {

		/// `#ok(())` if the `(name, slug)` pair is free or already owned
		/// by `engineId` (idempotent re-insert), otherwise
		/// `#err(#SlugConflict k)`. Mutates the store only when the pair
		/// is newly reserved.
		public func reserve(
			name : Text,
			slur : Text,
			engineId : Types.EngineId
		) : Types.Result<()> {
			let key = keyFor(name, slur);
			switch (Map.get(store, compareKey, key)) {
				case (?owner) {
					if (owner == engineId) #ok(()) else #err(#SlugConflict(key.0 # "--" # key.1));
				};
				case null {
					Map.add(store, compareKey, key, engineId);
					#ok(());
				};
			};
		};

		/// Drop **every** entry pointing at `engineId`, whatever name it
		/// held when the entry was made. Idempotent.
		///
		/// The counterpart to rename's retention: a renamed engine owns
		/// several keys, and only a hard delete — which exists to make an
		/// id genuinely reusable — frees them. A full scan rather than a
		/// reverse index: the map holds one entry per name an engine has
		/// ever had across a fleet of a few hundred engines, so the scan
		/// is cheaper than the index it would take to avoid it.
		///
		/// Keys are collected before removing: mutating the map while
		/// iterating it is not safe.
		public func releaseAll(engineId : Types.EngineId) = releaseEvery(Set.singleton(engineId));

		/// [releaseAll] for each of `engineIds`, in one scan of the index
		/// whatever their number.
		public func releaseEvery(engineIds : Set.Set<Types.EngineId>) {
			let doomed = List.empty<Key>();
			for ((key, owner) in Map.entries(store)) {
				if (Set.contains(engineIds, Text.compare, owner)) List.add(doomed, key);
			};
			for (key in List.values(doomed)) {
				Map.remove(store, compareKey, key);
			};
		};
	};
};
