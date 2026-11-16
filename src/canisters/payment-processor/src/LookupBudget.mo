/// The promotion-code lookups on Stripe the processor admits in a minute.
/// `fund` looks up each code it has not seen within the minute, and each
/// lookup is an outcall, so the minute's lookups are bounded for the whole
/// processor. Within that bound each payer, and each engine, has a small
/// share of its own: a payer typing one code after another uses up their own
/// share, and the engine's, never the rest of the processor's, and the
/// engine's share holds however many of its managers type codes.
///
/// The minute is a fixed window, as the processor's single count was: the
/// counts start again at each whole minute. Only an admitted lookup counts, so
/// a minute's counts are at most `total` callers and `total` engines, and they
/// are dropped when the next minute's first lookup is asked for.

import Map "mo:core/Map";
import Order "mo:core/Order";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

module {

	public let MINUTE_NANOS : Int = 60_000_000_000;

	/// The whole processor's lookups a minute: a ceiling on the outcalls and on
	/// what the processor asks of Stripe, kept at what it was.
	public let PER_MINUTE : Nat = 60;

	/// One payer's, and one engine's, lookups a minute. A buyer types a code,
	/// perhaps mistypes it once or twice, and one looked up is answered from
	/// the cache for the rest of the minute; five is room for that. Twelve
	/// payers, each with an engine of their own, fill the minute, where one
	/// could before.
	public let PER_CALLER_PER_MINUTE : Nat = 5;

	public type Spender = {
		caller : Principal;
		engine_id : Text;
	};

	public class Budget(total : Nat, perSpender : Nat) {
		var minute : Int = 0;
		var spent : Nat = 0;
		let byCaller = Map.empty<Principal, Nat>();
		let byEngine = Map.empty<Text, Nat>();

		func countOf<K>(counts : Map.Map<K, Nat>, compare : (K, K) -> Order.Order, key : K) : Nat = switch (Map.get(counts, compare, key)) {
			case (?n) n;
			case null 0;
		};

		/// Whether `spender` may make one more lookup at `now` (nanoseconds),
		/// counted against the minute, the caller and the engine when it may.
		public func admit(spender : Spender, now : Int) : Bool {
			let current = now / MINUTE_NANOS;
			if (current != minute) {
				minute := current;
				spent := 0;
				Map.clear(byCaller);
				Map.clear(byEngine);
			};
			if (spent >= total) return false;
			let callerCount = countOf(byCaller, Principal.compare, spender.caller);
			let engineCount = countOf(byEngine, Text.compare, spender.engine_id);
			if (callerCount >= perSpender or engineCount >= perSpender) return false;
			spent += 1;
			Map.add(byCaller, Principal.compare, spender.caller, callerCount + 1);
			Map.add(byEngine, Text.compare, spender.engine_id, engineCount + 1);
			true;
		};

		/// The callers and the engines counted this minute: never more than
		/// `total` of each.
		public func tracked() : (Nat, Nat) = (Map.size(byCaller), Map.size(byEngine));
	};
};
