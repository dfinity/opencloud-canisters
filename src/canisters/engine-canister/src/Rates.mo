/// The cycles/USD rate every reader prices with, and its history: each
/// reading the canister took of the exchange-rate canister (`Xrc.mo`), and
/// each rate a platform admin set (`setRate`), the oldest first. Append-only:
/// the rate in force is the last one recorded, so the dollars any amount of
/// cycles was worth at a past moment are reproduced from the rate recorded
/// last before it.
///
/// A set rate holds until a reading is recorded again (`clearRate`): the
/// timer reads nothing while the last rate is a set one, and a reading that
/// went out before a rate was set, or before a reading already recorded, is
/// dropped when it comes back.
///
/// The write helpers mutate the captured list in place, like every other
/// store.

import Int "mo:core/Int";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";

import Types "./Types";

module {

	public type Store = List.List<Types.Rate>;

	/// How often the timer reads the exchange-rate canister.
	public let REFRESH_SECONDS : Nat = 3_600;

	/// The most rates `page` answers at once.
	public let MAX_PAGE : Nat = 500;

	public class Service(store : Store) {

		/// The rate in force: the last one recorded.
		public func current() : ?Types.Rate = List.last(store);

		/// Whether the rate in force is one a platform admin set.
		public func isSet() : Bool {
			switch (current()) {
				case (?{ source = #set }) true;
				case _ false;
			};
		};

		/// How many rates were ever recorded.
		public func size() : Nat = List.size(store);

		// The reads of the exchange-rate canister, numbered as they go out: the
		// last number given, the newest read whose answer is recorded (or that a
		// rate set later outranks), and the reads still out, with the canister
		// each went to. Transient, as the service is: an upgrade waits out every
		// read.
		var sent = 0;
		var settled = 0;
		let out = Map.empty<Nat, Principal>();

		/// Number a read of `xrc` as it goes out.
		public func begin(xrc : Principal) : Nat {
			sent += 1;
			Map.add(out, Nat.compare, sent, xrc);
			sent;
		};

		/// The read numbered `read` came back, whatever it answered.
		public func finish(read : Nat) = Map.remove(out, Nat.compare, read);

		/// Whether a read of `xrc` is still out. One of another canister does
		/// not count: a read left hanging on a canister named before cannot hold
		/// up the reads of the one named now.
		public func reading(xrc : Principal) : Bool {
			for (to in Map.values(out)) {
				if (to == xrc) return true;
			};
			false;
		};

		/// Record the rate read `read` answered, unless a newer read's rate or a
		/// rate set since was recorded first: answers can come back out of order,
		/// and an older one would put an older rate in force under a later
		/// `read_at`.
		public func recordReading(read : Nat, rate : Types.Rate) : ?Types.Rate {
			if (read <= settled) return null;
			settled := read;
			?record(rate);
		};

		/// Record a rate set by hand: newer than every read still out.
		public func recordSet(rate : Types.Rate) : Types.Rate {
			settled := sent;
			record(rate);
		};

		public func record(rate : Types.Rate) : Types.Rate {
			List.add(store, rate);
			rate;
		};

		/// Up to `limit` rates (at most [MAX_PAGE]) from position `start` back,
		/// the newest first: from the newest when `start` is `null` or past it.
		public func page(start : ?Nat, limit : ?Nat) : Types.RatesPage {
			let size = switch (limit) {
				case (?n) Nat.max(1, Nat.min(n, MAX_PAGE));
				case null MAX_PAGE;
			};
			// One past the newest position answered.
			let end = switch (start) {
				case (?s) Nat.min(s + 1, List.size(store));
				case null List.size(store);
			};
			let rates = List.empty<Types.Rate>();
			var position : Int = end;
			while (List.size(rates) < size and position > 0) {
				position -= 1;
				List.add(rates, List.at(store, Int.abs(position)));
			};
			{
				rates = List.toArray(rates);
				next = if (position > 0) ?Int.abs(position - 1) else null;
			};
		};
	};
};
