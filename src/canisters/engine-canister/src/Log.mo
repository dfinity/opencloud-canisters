/// Append-only transition log, keyed by `(SubscriptionId, seq)` with
/// `seq` monotonic per subscription (genesis = 0). The small `append` /
/// `getTransitions` interface is archive-shaped so cold entries can
/// later move to an archive canister; `archivedBefore` tracks that
/// progress (currently unused).

import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Order "mo:core/Order";
import Text "mo:core/Text";

import Types "./Types";

module {

	public type Key = (Types.SubscriptionId, Nat64);

	/// One stable var bundling the entries, per-sub next-seq, and the
	/// (reserved) archival cursor.
	public type Store = {
		entries : Map.Map<Key, Types.Transition>;
		/// `subscriptionId → next seq to assign`. Absent = 0.
		nextSeq : Map.Map<Types.SubscriptionId, Nat64>;
		/// `subscriptionId → first seq not yet archived`. Unused in P3.
		archivedBefore : Map.Map<Types.SubscriptionId, Nat64>;
	};

	/// Lexicographic order on `(subscriptionId, seq)`.
	public func compareKey(a : Key, b : Key) : Order.Order {
		switch (Nat.compare(a.0, b.0)) {
			case (#equal) Nat64.compare(a.1, b.1);
			case other other;
		};
	};

	public class Service(store : Store) {

		/// The seq the next append for `subId` will get.
		public func nextSeqFor(subId : Types.SubscriptionId) : Nat64 {
			switch (Map.get(store.nextSeq, Nat.compare, subId)) {
				case (?n) n;
				case null 0;
			};
		};

		/// Append a transition for `subId`, assigning the next `seq`.
		public func append(
			subId : Types.SubscriptionId,
			at : Types.Timestamp,
			from : ?Types.SubscriptionState,
			to : Types.SubscriptionState,
			reason : Types.TransitionReason,
			caller : Principal,
			note : ?Text
		) : Types.Transition {
			let seq = nextSeqFor(subId);
			let entry : Types.Transition = {
				seq;
				at;
				from;
				to;
				reason;
				caller;
				note;
			};
			Map.add(store.entries, compareKey, (subId, seq), entry);
			Map.add(store.nextSeq, Nat.compare, subId, seq + 1);
			entry;
		};

		/// The most recent entry for `subId`, or `null` if it has no log.
		public func head(subId : Types.SubscriptionId) : ?Types.Transition {
			let next = nextSeqFor(subId);
			if (next == 0) return null;
			Map.get(store.entries, compareKey, (subId, next - 1));
		};

		/// Remove every log entry for `subId` plus its counters.
		/// Idempotent. For hard-delete cleanup — the append-only invariant
		/// only applies to live subscriptions.
		public func purge(subId : Types.SubscriptionId) {
			let end = nextSeqFor(subId);
			var seq : Nat64 = 0;
			while (seq < end) {
				Map.remove(store.entries, compareKey, (subId, seq));
				seq += 1;
			};
			Map.remove(store.nextSeq, Nat.compare, subId);
			Map.remove(store.archivedBefore, Nat.compare, subId);
		};

		/// Paginated read, ascending by `seq` from `fromSeq`, up to `limit`.
		public func getTransitions(
			subId : Types.SubscriptionId,
			fromSeq : Nat64,
			limit : Nat
		) : [Types.Transition] {
			let out = List.empty<Types.Transition>();
			let end = nextSeqFor(subId);
			var seq = fromSeq;
			label scan while (seq < end and List.size(out) < limit) {
				switch (Map.get(store.entries, compareKey, (subId, seq))) {
					case (?e) List.add(out, e);
					case null (); // gap: archived or never written
				};
				seq += 1;
			};
			List.toArray(out);
		};

		/// All entries across every subscription (platform-admin export).
		public func all() : [Types.Transition] {
			Iter.toArray(Map.values(store.entries));
		};
	};
};
