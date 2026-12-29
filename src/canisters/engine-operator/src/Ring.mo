/// engine-operator: a ring of the most recent entries of a log. A new entry
/// takes the place of the oldest, so a log never outgrows its slots.

import List "mo:core/List";
import Nat "mo:core/Nat";
import VarArray "mo:core/VarArray";

module {

	/// `next` counts every entry ever added, so it numbers the entries and
	/// orders those of the same nanosecond.
	public type Ring<T> = {
		slots : [var ?T];
		var next : Nat;
	};

	public func empty<T>(capacity : Nat) : Ring<T> = {
		slots = VarArray.repeat<?T>(null, capacity);
		var next = 0;
	};

	/// Add the entry `make` builds from its number.
	public func add<T>(ring : Ring<T>, make : Nat -> T) {
		let capacity = ring.slots.size();
		if (capacity == 0) return;
		ring.slots[ring.next % capacity] := ?make(ring.next);
		ring.next += 1;
	};

	/// The newest entry that `test` accepts, looking back no further than the
	/// first entry that `within` refuses.
	public func findRecent<T>(ring : Ring<T>, within : T -> Bool, test : T -> Bool) : ?T {
		let first = oldest(ring);
		var n = ring.next;
		while (n > first) {
			n -= 1;
			switch (ring.slots[n % ring.slots.size()]) {
				case (?e) {
					if (not within(e)) return null;
					if (test(e)) return ?e;
				};
				case null ();
			};
		};
		null;
	};

	/// Put `entry` in place of the entry numbered `n`, while it is still held.
	public func replace<T>(ring : Ring<T>, n : Nat, entry : T) {
		if (n < ring.next and n >= oldest(ring)) ring.slots[n % ring.slots.size()] := ?entry;
	};

	/// The number of the oldest entry still held; `next` when there is none.
	public func oldest<T>(ring : Ring<T>) : Nat {
		let capacity = ring.slots.size();
		if (ring.next > capacity) ring.next - capacity else 0;
	};

	/// Newest first: at most `limit` entries, with a number under `before` when
	/// given.
	public func page<T>(ring : Ring<T>, before : ?Nat, limit : Nat) : [T] {
		let end = switch (before) {
			case (?b) Nat.min(b, ring.next);
			case null ring.next;
		};
		let first = oldest(ring);
		let out = List.empty<T>();
		var n = end;
		while (n > first and List.size(out) < limit) {
			n -= 1;
			switch (ring.slots[n % ring.slots.size()]) {
				case (?e) List.add(out, e);
				case null ();
			};
		};
		List.toArray(out);
	};
};
