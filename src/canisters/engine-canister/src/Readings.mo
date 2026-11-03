/// Each billing account's last balance reading: what a query reads the
/// funding position off, since a query cannot call the ledger. A balance
/// read under the engine's write claim is recorded as it is; a payout moves
/// the reading by what it took off the account; an answer the refresh pass
/// got without the claim is kept only if nothing wrote the reading after the
/// read went out ([Service.recordIfUnmoved]), since a payout settled in
/// between may be in that answer or not.
///
/// Transient: `Lifecycle` builds one with the actor, so an upgrade starts
/// empty and the refresh pass reads every tracked account again.

import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Option "mo:core/Option";

import Types "./Types";

module {

	/// A billing account's balance as last read off the ledger, and when.
	public type Reading = {
		balance : Types.CyclesAmount;
		read_at : Types.Timestamp;
	};

	public class Service() {

		let readings = Map.empty<Types.SubscriptionId, Reading>();

		/// How many times each account's reading has been written: what a
		/// read made without the write claim compares against when its
		/// answer comes back.
		let versions = Map.empty<Types.SubscriptionId, Nat>();

		public func get(id : Types.SubscriptionId) : ?Reading = Map.get(readings, Nat.compare, id);

		/// The version a read sent now must find unchanged for its answer to
		/// be kept ([recordIfUnmoved]).
		public func version(id : Types.SubscriptionId) : Nat = Option.get(Map.get(versions, Nat.compare, id), 0);

		func bump(id : Types.SubscriptionId) = Map.add(versions, Nat.compare, id, version(id) + 1);

		/// A balance read under the write claim, so no payout out of the
		/// account was in flight: recorded as it is.
		public func record(id : Types.SubscriptionId, balance : Types.CyclesAmount, at : Types.Timestamp) {
			Map.add(readings, Nat.compare, id, { balance; read_at = at });
			bump(id);
		};

		/// An answer to a read sent without the write claim at `seen`
		/// ([version]): recorded only if nothing wrote the reading since —
		/// a read under the claim, a payout, a duplicate — and `false` when
		/// it is dropped.
		public func recordIfUnmoved(id : Types.SubscriptionId, seen : Nat, balance : Types.CyclesAmount, at : Types.Timestamp) : Bool {
			if (version(id) != seen) return false;
			record(id, balance, at);
			true;
		};

		/// A payout the ledger took: `amount` off the reading, which keeps its
		/// `read_at` (the payout moved it; nothing read it).
		public func debit(id : Types.SubscriptionId, amount : Types.CyclesAmount) {
			switch (get(id)) {
				case (?r) {
					let left : Types.CyclesAmount = if (r.balance <= amount) 0 else r.balance - amount;
					Map.add(readings, Nat.compare, id, { r with balance = left });
				};
				case null ();
			};
			bump(id);
		};

		/// A payout the ledger answered as a duplicate: it left the account on
		/// an earlier attempt, and the reading may already have it, so the
		/// reading goes rather than move.
		public func drop(id : Types.SubscriptionId) {
			Map.remove(readings, Nat.compare, id);
			bump(id);
		};

		/// Forget the reading of every account `tracked` no longer names — a
		/// torn-down engine's — with its version, so the store holds no more
		/// than the accounts anyone still reads.
		public func retain(tracked : Types.SubscriptionId -> Bool) {
			// Every reading has a version, so the versions name them all.
			let gone = List.empty<Types.SubscriptionId>();
			for (id in Map.keys(versions)) {
				if (not tracked(id)) List.add(gone, id);
			};
			for (id in List.values(gone)) {
				Map.remove(readings, Nat.compare, id);
				Map.remove(versions, Nat.compare, id);
			};
		};
	};
};
