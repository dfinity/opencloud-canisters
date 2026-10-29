/// Pins which of the engine canister's rates the processor prices with: one
/// fetched within three hours and, unless an admin set it, read within three
/// hours too; never one fetched ahead of the processor's clock, nor read
/// further ahead than two subnets' clocks differ; never a rate of zero. And
/// what `status` and `processorStatus` say of the rate held. Driven by
/// `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Int "mo:core/Int";
import Runtime "mo:core/Runtime";

import Rate "../src/Rate";

let HOUR : Int = 3_600_000_000_000;
let start : Int64 = 1_000_000_000_000_000;
let t0 : Int = 1_000_000_000_000_000;

func fetched(source : ?{ #xrc; #set }, readAt : Int64, fetchedAt : Int64) : Rate.Reading {
	let ?r = Rate.reading({ cycles_per_usd = 710_000_000_000; read_at = readAt; source }, fetchedAt) else Runtime.trap("expected a reading");
	r;
};

// Three hours, on either clock: the engine canister's hourly reads missed
// three times, or the processor's fetches twelve times.
assert Rate.MAX_AGE_NANOS == 3 * HOUR;
assert Rate.REFRESH_SECONDS * 12 * 1_000_000_000 == Rate.MAX_AGE_NANOS;

// What the processor keeps of an answer: the answer, and when it fetched it.
do {
	let r = fetched(?#xrc, start, start + 5);
	assert r.cycles_per_usd == 710_000_000_000 and r.read_at == start and r.fetched_at == start + 5;
	assert r.source == ?#xrc;
	// A rate of zero would price every cycle at nothing: not kept.
	assert Rate.reading({ cycles_per_usd = 0; read_at = start; source = ?#xrc }, start) == null;
};

// A rate read off XRC ages on its own date, however recently it was fetched:
// an engine canister whose reads fail answers its last one, older each hour.
do {
	let r = fetched(?#xrc, start, start);
	assert Rate.usable(r, t0);
	assert Rate.usable(r, t0 + 3 * HOUR);
	assert not Rate.usable(r, t0 + 3 * HOUR + 1);
	let refetched = fetched(?#xrc, start, start + 3 * Int.toInt64(HOUR));
	assert not Rate.usable(refetched, t0 + 3 * HOUR + 1);
};

// A rate an admin set does not age while the engine canister answers it: a
// fetch that finds it, however long ago it was set, is enough.
do {
	let r = fetched(?#set, start, start + 30 * 24 * Int.toInt64(HOUR));
	assert Rate.usable(r, t0 + 30 * 24 * HOUR + 3 * HOUR);
	// The processor's own fetch still ages: an engine canister that stopped
	// answering may have ended the set rate long ago.
	assert not Rate.usable(r, t0 + 30 * 24 * HOUR + 3 * HOUR + 1);
};

// A source the processor does not know (a tag the engine canister added
// later) is a rate that ages, as one read off XRC does.
do {
	let r = fetched(null, start, start);
	assert Rate.usable(r, t0 + 3 * HOUR);
	assert not Rate.usable(r, t0 + 3 * HOUR + 1);
};

// The processor's own fetch is never dated ahead of its clock.
do {
	let r = fetched(?#set, start, start + 1);
	assert not Rate.usable(r, t0);
	assert Rate.usable(r, t0 + 1);
};

// The engine canister's clock is another subnet's: a rate read a moment
// before the fetch may be dated seconds ahead and still prices; one dated
// further ahead than the clocks differ is not trusted.
do {
	let ahead = fetched(?#xrc, start + Int.toInt64(Rate.CLOCK_SKEW_NANOS), start);
	assert Rate.usable(ahead, t0);
	let further = fetched(?#xrc, start + Int.toInt64(Rate.CLOCK_SKEW_NANOS) + 1, start);
	assert not Rate.usable(further, t0);
	// A set rate is not judged by its date at all.
	let set = fetched(?#set, start + Int.toInt64(Rate.CLOCK_SKEW_NANOS) + 1, start);
	assert Rate.usable(set, t0);
};

// What `status` and `processorStatus` both say of it: the rate held and when
// the engine canister read it, usable or not (`accepting` says whether it is
// priced with), and nothing before the first fetch.
do {
	let r = fetched(?#xrc, start, start + 5);
	assert Rate.lastRate(?r) == { cycles_per_usd = ?710_000_000_000; rate_read_at = ?start };
	assert Rate.lastRate(null) == { cycles_per_usd = null; rate_read_at = null };
};

Debug.print("PAYMENT PROCESSOR RATE OK");
