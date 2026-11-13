/// The cycles/USD rate as the processor prices with it. Every processor sells
/// at OpenCloud's peg, so the rate is the platform's: the engine canister reads
/// it off the exchange-rate canister (or an admin sets it) and answers it to
/// anyone (`rate`). The processor keeps the last answer with when it fetched
/// it, and prices with it only while both are recent.

import Int64 "mo:core/Int64";

import EngineCanister "./EngineCanister";
import Types "./Types";

module {

	/// The engine canister's last answer and when the processor fetched it.
	public type Reading = {
		cycles_per_usd : Nat;
		/// When the engine canister read the rate (or an admin set it).
		read_at : Types.Timestamp;
		source : ?EngineCanister.RateSource;
		fetched_at : Types.Timestamp;
	};

	/// How often the rate is fetched again, and how old a fetch an update
	/// prices with before it fetches one of its own.
	public let REFRESH_SECONDS : Nat = 900;

	/// How often the promotion codes are read again. Each page is an HTTPS
	/// outcall billed on its response cap, not on what Stripe sends, so the
	/// rate's cadence cost about 40% of the processor's cycles. A code made by
	/// hand on Stripe is quotable within this; one the processor issues itself
	/// is added to the catalogue as it is made.
	public let CATALOGUE_REFRESH_SECONDS : Nat = 3_600;

	/// How old a rate may be before the processor stops pricing with it, on
	/// either clock: three of the engine canister's hourly reads missed, or
	/// twelve of the processor's fetches.
	public let MAX_AGE_NANOS : Int = 10_800_000_000_000;

	/// How far ahead of the processor's clock the engine canister's `read_at`
	/// may be: the two run on different subnets, whose clocks differ by
	/// seconds, and a rate read a moment before it was fetched must still
	/// price. Anything further ahead is a clock the processor does not trust.
	public let CLOCK_SKEW_NANOS : Int = 60_000_000_000;

	/// The reading of an answer fetched at `at`; none for a rate of zero,
	/// which would price every cycle at nothing.
	public func reading(rate : EngineCanister.Rate, at : Types.Timestamp) : ?Reading {
		if (rate.cycles_per_usd == 0) return null;
		?{
			cycles_per_usd = rate.cycles_per_usd;
			read_at = rate.read_at;
			source = rate.source;
			fetched_at = at;
		};
	};

	/// Whether a reading is recent enough to price with: fetched within
	/// `MAX_AGE_NANOS` and, unless an admin set it, read within it too. A set
	/// rate does not age while the engine canister answers it, so a recent
	/// fetch that still finds it is enough. A reading dated ahead of `now`
	/// (past `CLOCK_SKEW_NANOS`, for the engine canister's date) is a clock
	/// this canister does not have, and is not trusted either.
	public func usable(r : Reading, now : Int) : Bool {
		let fetchedAge = now - Int64.toInt(r.fetched_at);
		if (fetchedAge < 0 or fetchedAge > MAX_AGE_NANOS) return false;
		if (r.source == ?#set) return true;
		let readAge = now - Int64.toInt(r.read_at);
		readAge >= -CLOCK_SKEW_NANOS and readAge <= MAX_AGE_NANOS;
	};

	/// What `status` and `processorStatus` say of the rate: what a dollar
	/// bought at the reading the processor holds and when the engine canister
	/// read it, usable or not, so a reader can tell a stale rate from none.
	public func lastRate(reading : ?Reading) : {
		cycles_per_usd : ?Nat;
		rate_read_at : ?Types.Timestamp;
	} {
		switch (reading) {
			case (?r) ({ cycles_per_usd = ?r.cycles_per_usd; rate_read_at = ?r.read_at });
			case null ({ cycles_per_usd = null; rate_read_at = null });
		};
	};
};
