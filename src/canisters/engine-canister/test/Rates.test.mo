/// Pins the cycles/USD rate (`Rates.mo`, `Xrc.mo`): which XRC answers and
/// which rates set by hand are held plausible, the dollar's cycles at a
/// reading, that the rate in force is the last one recorded, when a set rate
/// holds, which answer is recorded when reads come back out of order, which
/// reads count as out, and how the history pages back, the newest first.
/// Driven by the backend integration test `engine_canister_rates_rules_tests`
/// through `moc -r`; not part of the canister build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";

import Rates "../src/Rates";
import Types "../src/Types";
import Xrc "../src/Xrc";

// An XRC answer: a dollar buys between 0.4 and 1 XDR, at any scale XRC
// answers with, and buys 10^12 cycles an XDR, rounded down.
assert Xrc.reading({ rate = 710_000_000; metadata = { decimals = 9 } }) == ?710_000_000_000;
assert Xrc.reading({ rate = 7_123; metadata = { decimals = 4 } }) == ?712_300_000_000;
assert Xrc.reading({ rate = 7_123_456_789_123; metadata = { decimals = 13 } }) == ?712_345_678_912;
// Inverted (an XDR in dollars), past the bounds, zero or garbled: none.
assert Xrc.reading({ rate = 1_408_000_000; metadata = { decimals = 9 } }) == null;
assert Xrc.reading({ rate = 1_000_000_000; metadata = { decimals = 9 } }) == null;
assert Xrc.reading({ rate = 400_000_000; metadata = { decimals = 9 } }) == null;
assert Xrc.reading({ rate = 0; metadata = { decimals = 9 } }) == null;
assert Xrc.reading({ rate = 7; metadata = { decimals = 31 } }) == null;

// A rate set by hand is held to the same bounds, in cycles.
assert Xrc.plausibleCyclesPerUsd(710_000_000_000);
assert Xrc.plausibleCyclesPerUsd(400_000_000_001);
assert Xrc.plausibleCyclesPerUsd(999_999_999_999);
assert not Xrc.plausibleCyclesPerUsd(400_000_000_000);
assert not Xrc.plausibleCyclesPerUsd(1_000_000_000_000);
assert not Xrc.plausibleCyclesPerUsd(1_408_000_000_000);
assert not Xrc.plausibleCyclesPerUsd(0);

func reading(cycles : Nat, at : Int64) : Types.Rate = {
	cycles_per_usd = cycles;
	read_at = at;
	source = #xrc;
};

func set(cycles : Nat, at : Int64) : Types.Rate = {
	cycles_per_usd = cycles;
	read_at = at;
	source = #set;
};

func cyclesOf(page : Types.RatesPage) : [Nat] = Array.map<Types.Rate, Nat>(page.rates, func(r) = r.cycles_per_usd);

// No rate before the first, and an empty history.
do {
	let rates = Rates.Service(List.empty<Types.Rate>());
	assert rates.current() == null;
	assert not rates.isSet();
	assert rates.size() == 0;
	let page = rates.page(null, null);
	assert page.rates.size() == 0 and page.next == null;
	assert rates.page(?5, ?1).next == null;
};

// The rate in force is the last one recorded; a set one holds until a reading
// is recorded after it.
do {
	let rates = Rates.Service(List.empty<Types.Rate>());
	ignore rates.record(reading(710_000_000_000, 10));
	assert rates.current() == ?reading(710_000_000_000, 10);
	assert not rates.isSet();
	ignore rates.record(set(700_000_000_000, 20));
	assert rates.isSet();
	assert rates.current() == ?set(700_000_000_000, 20);
	ignore rates.record(reading(711_000_000_000, 30));
	assert not rates.isSet();
	assert rates.current() == ?reading(711_000_000_000, 30);
	assert rates.size() == 3;
};

// Answers come back out of order: one to a read sent before a reading already
// recorded is older than it and is dropped; one to a later read is recorded.
let xrc = Principal.fromText("uf6dk-hyaaa-aaaaq-qaaaq-cai");
let other = Principal.fromText("6mlog-cqaaa-aaaaa-qaajq-cai");
do {
	let rates = Rates.Service(List.empty<Types.Rate>());
	let first = rates.begin(xrc);
	let second = rates.begin(xrc);
	assert rates.recordReading(second, reading(712_000_000_000, 20)) == ?reading(712_000_000_000, 20);
	assert rates.recordReading(first, reading(711_000_000_000, 30)) == null;
	assert rates.current() == ?reading(712_000_000_000, 20);
	// In order, both are recorded.
	let third = rates.begin(xrc);
	let fourth = rates.begin(xrc);
	assert rates.recordReading(third, reading(713_000_000_000, 40)) != null;
	assert rates.recordReading(fourth, reading(714_000_000_000, 50)) != null;
	assert rates.size() == 3;
};

// A rate set while a read is out outranks its answer; a read sent after the
// set rate (clearRate's) is recorded and ends it.
do {
	let rates = Rates.Service(List.empty<Types.Rate>());
	let before = rates.begin(xrc);
	ignore rates.recordSet(set(700_000_000_000, 10));
	assert rates.recordReading(before, reading(710_000_000_000, 20)) == null;
	assert rates.isSet();
	let clearing = rates.begin(xrc);
	assert rates.recordReading(clearing, reading(711_000_000_000, 30)) != null;
	assert not rates.isSet();
};

// A read is out from begin to finish, and only for the canister it went to:
// one hanging on a canister named before does not hold up the one named now.
do {
	let rates = Rates.Service(List.empty<Types.Rate>());
	assert not rates.reading(xrc);
	let hanging = rates.begin(other);
	assert rates.reading(other);
	assert not rates.reading(xrc);
	let read = rates.begin(xrc);
	assert rates.reading(xrc);
	rates.finish(read);
	assert not rates.reading(xrc);
	assert rates.reading(other);
	rates.finish(hanging);
	assert not rates.reading(other);
};

// Pages run newest first, `next` names the next older position, and the last
// page names none.
do {
	let rates = Rates.Service(List.empty<Types.Rate>());
	for (i in Nat.range(0, 5)) {
		ignore rates.record(reading(700_000_000_000 + i, 0));
	};
	let first = rates.page(null, ?2);
	assert cyclesOf(first) == [700_000_000_004, 700_000_000_003];
	assert first.next == ?2;
	let second = rates.page(first.next, ?2);
	assert cyclesOf(second) == [700_000_000_002, 700_000_000_001];
	assert second.next == ?0;
	let last = rates.page(second.next, ?2);
	assert cyclesOf(last) == [700_000_000_000];
	assert last.next == null;
	// The whole history in one page when it fits; a start past the newest
	// answers from the newest; at least one rate, whatever the limit.
	let all = rates.page(null, null);
	assert all.rates.size() == 5 and all.next == null;
	assert cyclesOf(rates.page(?99, ?1)) == [700_000_000_004];
	assert cyclesOf(rates.page(?3, ?0)) == [700_000_000_003];
	assert rates.page(?3, ?0).next == ?2;
};

// A page holds at most MAX_PAGE rates.
do {
	let rates = Rates.Service(List.empty<Types.Rate>());
	for (i in Nat.range(0, Rates.MAX_PAGE + 1)) {
		ignore rates.record(reading(700_000_000_000, 0));
	};
	let page = rates.page(null, ?(Rates.MAX_PAGE * 2));
	assert page.rates.size() == Rates.MAX_PAGE;
	assert page.next == ?0;
};

Debug.print("RATES RULES OK");
