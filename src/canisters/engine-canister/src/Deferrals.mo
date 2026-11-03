/// Engines the machine has parked, keyed by subscription: which subnet they
/// still run on, why, and since when — a drain under
/// `FeatureFlags.deferred_delete` (the cycle closed, the row alive and
/// unmanaged), or the build fence's orphan whose `delete_engine` was refused.
/// A record lives until the engine is adopted again or its subnet deleted —
/// by `executeDeferredDeletion`, by the periodic pass retrying an orphan, by
/// an admin's force, or by `deleteEngine` / `hardDeleteEngine` — and is
/// dropped with it.
///
/// The write helpers mutate the captured map in place, like every other
/// store.

import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";

import Types "./Types";

module {

	public type Store = Map.Map<Types.SubscriptionId, Types.DeferredDeletion>;

	public class Service(store : Store) {

		public func get(id : Types.SubscriptionId) : ?Types.DeferredDeletion = Map.get(store, Nat.compare, id);

		/// Record a parked engine. The first call fixes `deferred_at` — the
		/// instant of the drain or of the refused deletion — and a later one
		/// refreshes only the cause, so an admin's force over a parked row
		/// shows on the record as it does on the row.
		public func record(deletion : Types.DeferredDeletion) : Types.DeferredDeletion {
			let stored = switch (get(deletion.subscription_id)) {
				case (?first) ({ first with cause = deletion.cause });
				case null deletion;
			};
			Map.add(store, Nat.compare, stored.subscription_id, stored);
			stored;
		};

		public func drop(id : Types.SubscriptionId) = Map.remove(store, Nat.compare, id);

		public func all() : [Types.DeferredDeletion] {
			let out = List.empty<Types.DeferredDeletion>();
			for (deletion in Map.values(store)) { List.add(out, deletion) };
			List.toArray(out);
		};
	};
};
