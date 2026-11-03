/// Pins what the processor keeps of a payer's coupon: the discount their
/// customer carries as last read, known while they are on that customer; a
/// payer's latest read of their customer alone writing what it found — one
/// coming back after a newer one of theirs started changes nothing, with a
/// discount, none or a failure, and another payer's read of the same customer
/// never makes theirs late; a `once` coupon used up by the first invoice that
/// took it, on every payer of the customer invoiced, and still used up when
/// the read out while it did comes back, or when no read had kept it yet; a
/// repeating one never used up; and a customer that cannot be read forgetting
/// its own discount only. Driven by `payment_processor_rules_tests` through
/// `moc -r`.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import Discounts "../src/Discounts";
import Pricing "../src/Pricing";
import Types "../src/Types";

let alice = Principal.fromText("aaaaa-aa");
let bob = Principal.fromText("2vxsx-fae");
let carol = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");

// Alice's once coupon, 25 % off, on her customer.
let once : Types.CustomerDiscount = {
	customer = "cus_a";
	id = "di_1";
	coupon = "co_once";
	name = ?"Welcome";
	off = #percent_bp(2_500);
	duration = #once;
	duration_in_months = null;
	end = null;
	used_by = null;
	read_at = 10;
};

func knownOf(cache : Discounts.Cache, payer : Principal, customer : Text) : Types.CustomerDiscount {
	switch (Discounts.known(cache, payer, customer)) {
		case (?d) d;
		case null Runtime.trap("no discount known on " # customer);
	};
};

/// A read of `customer` for the payer, started and back with `found` before
/// any other of theirs starts.
func readNow(cache : Discounts.Cache, used : Discounts.Used, reads : Discounts.Reads, payer : Principal, customer : Text, found : ?Types.CustomerDiscount) {
	Discounts.remember(cache, used, reads, Discounts.startRead(reads, payer, customer), found);
};

// A read keeps the discount, known while the payer is on that customer; a
// read finding none forgets it.
do {
	let cache = Map.empty<Principal, Types.CustomerDiscount>();
	let used = Map.empty<Text, Types.OrderId>();
	let reads = Map.empty<(Principal, Text), Nat>();
	readNow(cache, used, reads, alice, "cus_a", ?once);
	assert Discounts.known(cache, alice, "cus_a") == ?once;
	// Moved to another customer by an import: nothing is known until it is read.
	assert Discounts.known(cache, alice, "cus_b") == null;
	assert Discounts.known(cache, bob, "cus_a") == null;
	readNow(cache, used, reads, alice, "cus_a", null);
	assert Discounts.known(cache, alice, "cus_a") == null;
};

// The invoice that takes a once coupon uses it up, by that order; the next
// naming it (its paid event) changes nothing, and one naming another
// discount nothing either. A repeating coupon is never used up.
do {
	let cache = Map.empty<Principal, Types.CustomerDiscount>();
	let used = Map.empty<Text, Types.OrderId>();
	let reads = Map.empty<(Principal, Text), Nat>();
	readNow(cache, used, reads, alice, "cus_a", ?once);
	assert Discounts.usedUp(cache, used, "cus_a", "topup-eng-1-2026-10-20", ["di_9"]) == null;
	assert knownOf(cache, alice, "cus_a").used_by == null;
	assert Discounts.usedUp(cache, used, "cus_a", "topup-eng-1-2026-10-21", ["di_1"]) == ?"co_once";
	assert knownOf(cache, alice, "cus_a").used_by == ?"topup-eng-1-2026-10-21";
	assert Discounts.usedUp(cache, used, "cus_a", "topup-eng-1-2026-10-21", ["di_1"]) == null;
	// Used up, it takes nothing off the next top-up.
	assert Pricing.customerDiscountCents(knownOf(cache, alice, "cus_a"), 4_378, 1_000) == null;
	let platform : Types.CustomerDiscount = {
		once with id = "di_2";
		coupon = "co_platform";
		off = #percent_bp(10_000);
		duration = #repeating;
		duration_in_months = ?12;
		end = ?1_000_000;
	};
	readNow(cache, used, reads, alice, "cus_a", ?platform);
	assert Discounts.usedUp(cache, used, "cus_a", "topup-eng-1-2026-10-22", ["di_2"]) == null;
	assert knownOf(cache, alice, "cus_a").used_by == null;
	// Read again after that invoice: still whole.
	readNow(cache, used, reads, alice, "cus_a", ?platform);
	assert knownOf(cache, alice, "cus_a").used_by == null;
	assert Pricing.customerDiscountCents(knownOf(cache, alice, "cus_a"), 4_378, 1_000) == ?4_378;
};

// An import can give several payers one customer (`importPayers`,
// `importTopups`), whose once coupon is theirs together: the invoice of one
// that takes it uses it up on every entry on that customer, not only the
// invoiced payer's, so no forecast of theirs prices after it before their
// own next read — which keeps it used up, or forgets their entry alone. A
// payer on another customer is untouched.
do {
	let cache = Map.empty<Principal, Types.CustomerDiscount>();
	let used = Map.empty<Text, Types.OrderId>();
	let reads = Map.empty<(Principal, Text), Nat>();
	readNow(cache, used, reads, alice, "cus_a", ?once);
	readNow(cache, used, reads, bob, "cus_a", ?once);
	readNow(cache, used, reads, carol, "cus_b", ?{ once with customer = "cus_b"; id = "di_8" });
	assert Discounts.usedUp(cache, used, "cus_a", "topup-eng-1-2026-10-21", ["di_1"]) == ?"co_once";
	assert knownOf(cache, alice, "cus_a").used_by == ?"topup-eng-1-2026-10-21";
	assert knownOf(cache, bob, "cus_a").used_by == ?"topup-eng-1-2026-10-21";
	assert Pricing.customerDiscountCents(knownOf(cache, bob, "cus_a"), 4_378, 1_000) == null;
	assert knownOf(cache, carol, "cus_b").used_by == null;
	// The paid event after the finalization changes nothing on either.
	assert Discounts.usedUp(cache, used, "cus_a", "topup-eng-1-2026-10-21", ["di_1"]) == null;
	// Bob's own read after, as Stripe answered it before the invoice: still
	// used up; one finding the discount gone forgets his entry, not Alice's.
	readNow(cache, used, reads, bob, "cus_a", ?once);
	assert knownOf(cache, bob, "cus_a").used_by == ?"topup-eng-1-2026-10-21";
	readNow(cache, used, reads, bob, "cus_a", null);
	assert Discounts.known(cache, bob, "cus_a") == null;
	assert knownOf(cache, alice, "cus_a").used_by == ?"topup-eng-1-2026-10-21";
};

// An import moved Alice off the customer her top-up was invoiced on before
// the invoice was finalized; Bob still shares that customer. The consumption
// is recorded on the customer invoiced (`order.stripe.customer`,
// `discountUsed`), so Bob's entry reads used up and Alice's on her customer
// now is untouched; recorded on her customer now, it would mark no one.
do {
	let cache = Map.empty<Principal, Types.CustomerDiscount>();
	let used = Map.empty<Text, Types.OrderId>();
	let reads = Map.empty<(Principal, Text), Nat>();
	readNow(cache, used, reads, alice, "cus_a", ?once);
	readNow(cache, used, reads, bob, "cus_a", ?once);
	readNow(cache, used, reads, alice, "cus_b", ?{ once with customer = "cus_b"; id = "di_9"; coupon = "co_new" });
	assert Discounts.usedUp(cache, used, "cus_b", "topup-eng-1-2026-10-21", ["di_1"]) == null;
	assert knownOf(cache, bob, "cus_a").used_by == null;
	assert Discounts.usedUp(cache, used, "cus_a", "topup-eng-1-2026-10-21", ["di_1"]) == ?"co_once";
	assert knownOf(cache, bob, "cus_a").used_by == ?"topup-eng-1-2026-10-21";
	assert knownOf(cache, alice, "cus_b").used_by == null;
};

// Reads of a customer overlap, and come back in any order. One started while
// Alice's forever coupon was still on her customer comes back after a newer
// read of hers found it gone (removed by hand on Stripe, which no invoice
// records): her latest read started is the one whose answer counts, so the
// late one puts nothing back, and the cache stays empty — as a late one
// finding none, or failing, leaves what the newer read kept.
do {
	let cache = Map.empty<Principal, Types.CustomerDiscount>();
	let used = Map.empty<Text, Types.OrderId>();
	let reads = Map.empty<(Principal, Text), Nat>();
	let forever : Types.CustomerDiscount = {
		once with id = "di_7";
		coupon = "co_forever";
		duration = #forever;
	};
	readNow(cache, used, reads, alice, "cus_a", ?forever);
	let a = Discounts.startRead(reads, alice, "cus_a");
	let b = Discounts.startRead(reads, alice, "cus_a");
	// B, the newer: the coupon is gone.
	Discounts.remember(cache, used, reads, b, null);
	assert Discounts.known(cache, alice, "cus_a") == null;
	// A, as Stripe answered it with the coupon still on.
	Discounts.remember(cache, used, reads, a, ?forever);
	assert Discounts.known(cache, alice, "cus_a") == null;
	// The other way round: the newer read kept the coupon; the older ones,
	// one finding none and one failing, change nothing.
	let c = Discounts.startRead(reads, alice, "cus_a");
	let d = Discounts.startRead(reads, alice, "cus_a");
	let e = Discounts.startRead(reads, alice, "cus_a");
	Discounts.remember(cache, used, reads, e, ?forever);
	Discounts.remember(cache, used, reads, c, null);
	assert Discounts.known(cache, alice, "cus_a") == ?forever;
	Discounts.forget(cache, reads, d);
	assert Discounts.known(cache, alice, "cus_a") == ?forever;
	// Her reads of other customers, and other payers' reads of this one, are
	// counted apart: none of them makes her latest read late.
	ignore Discounts.startRead(reads, alice, "cus_b");
	let f = Discounts.startRead(reads, alice, "cus_a");
	ignore Discounts.startRead(reads, alice, "cus_c");
	ignore Discounts.startRead(reads, bob, "cus_a");
	Discounts.remember(cache, used, reads, f, null);
	assert Discounts.known(cache, alice, "cus_a") == null;
	// Back in order, the next read writes again.
	readNow(cache, used, reads, alice, "cus_a", ?forever);
	assert Discounts.known(cache, alice, "cus_a") == ?forever;
};

// Alice and Bob share a customer: each payer's reads of it are counted apart,
// so Bob's read starting after Alice's never makes her reply late. Both
// reads out while the coupon was removed, both finding none, clear both
// entries whichever comes back first — and one of them finding the coupon
// still on, answered before it went, writes its payer's entry only, for that
// payer's next read to clear.
do {
	let cache = Map.empty<Principal, Types.CustomerDiscount>();
	let used = Map.empty<Text, Types.OrderId>();
	let reads = Map.empty<(Principal, Text), Nat>();
	let forever : Types.CustomerDiscount = {
		once with id = "di_7";
		coupon = "co_forever";
		duration = #forever;
	};
	readNow(cache, used, reads, alice, "cus_a", ?forever);
	readNow(cache, used, reads, bob, "cus_a", ?forever);
	let hers = Discounts.startRead(reads, alice, "cus_a");
	let his = Discounts.startRead(reads, bob, "cus_a");
	Discounts.remember(cache, used, reads, his, null);
	assert Discounts.known(cache, bob, "cus_a") == null;
	assert Discounts.known(cache, alice, "cus_a") == ?forever;
	Discounts.remember(cache, used, reads, hers, null);
	assert Discounts.known(cache, alice, "cus_a") == null;
	// His read out again while hers was answered before the coupon went.
	let hersAgain = Discounts.startRead(reads, alice, "cus_a");
	let hisAgain = Discounts.startRead(reads, bob, "cus_a");
	Discounts.remember(cache, used, reads, hisAgain, null);
	Discounts.remember(cache, used, reads, hersAgain, ?forever);
	assert Discounts.known(cache, alice, "cus_a") == ?forever;
	assert Discounts.known(cache, bob, "cus_a") == null;
	readNow(cache, used, reads, alice, "cus_a", null);
	assert Discounts.known(cache, alice, "cus_a") == null;
};

// A read out while an invoice took the once coupon — the payer's latest
// started, so its answer counts — comes back with the discount still on, as
// Stripe answered it before the invoice: used up all the same, by that order.
do {
	let cache = Map.empty<Principal, Types.CustomerDiscount>();
	let used = Map.empty<Text, Types.OrderId>();
	let reads = Map.empty<(Principal, Text), Nat>();
	readNow(cache, used, reads, alice, "cus_a", ?once);
	let out = Discounts.startRead(reads, alice, "cus_a");
	assert Discounts.usedUp(cache, used, "cus_a", "topup-eng-1-2026-10-21", ["di_1"]) == ?"co_once";
	Discounts.remember(cache, used, reads, out, ?once);
	let back = knownOf(cache, alice, "cus_a");
	assert back.used_by == ?"topup-eng-1-2026-10-21";
	assert Pricing.customerDiscountCents(back, 4_378, 1_000) == null;
	// The read after that finds the discount gone (Stripe drops a once
	// discount from the customer once an invoice takes it) and forgets it;
	// one started before it, answered before the invoice, puts nothing back.
	let stale = Discounts.startRead(reads, alice, "cus_a");
	readNow(cache, used, reads, alice, "cus_a", null);
	Discounts.remember(cache, used, reads, stale, ?once);
	assert Discounts.known(cache, alice, "cus_a") == null;
	// A coupon applied to her after is new: nothing used of it.
	readNow(cache, used, reads, alice, "cus_a", ?{ once with id = "di_3"; coupon = "co_again" });
	assert knownOf(cache, alice, "cus_a").used_by == null;
};

// No read had kept the discount when its invoice was finalized (an imported
// payer, their first read out while the top-up ran): the read coming back
// finds it used all the same.
do {
	let cache = Map.empty<Principal, Types.CustomerDiscount>();
	let used = Map.empty<Text, Types.OrderId>();
	let reads = Map.empty<(Principal, Text), Nat>();
	let first = Discounts.startRead(reads, bob, "cus_b");
	assert Discounts.usedUp(cache, used, "cus_b", "topup-eng-2-2026-10-21", ["di_5"]) == null;
	Discounts.remember(cache, used, reads, first, ?{ once with customer = "cus_b"; id = "di_5" });
	assert knownOf(cache, bob, "cus_b").used_by == ?"topup-eng-2-2026-10-21";
};

// An import moved Alice to another customer while a read of the old one was
// out, and a read of the new one kept its coupon: the old read failing late
// (the customer deleted on Stripe) forgets the old customer's discount only,
// as does a read of it finding none.
do {
	let cache = Map.empty<Principal, Types.CustomerDiscount>();
	let used = Map.empty<Text, Types.OrderId>();
	let reads = Map.empty<(Principal, Text), Nat>();
	let moved : Types.CustomerDiscount = {
		once with customer = "cus_b";
		id = "di_6";
		coupon = "co_new";
	};
	let old = Discounts.startRead(reads, alice, "cus_a");
	readNow(cache, used, reads, alice, "cus_b", ?moved);
	Discounts.forget(cache, reads, old);
	assert Discounts.known(cache, alice, "cus_b") == ?moved;
	readNow(cache, used, reads, alice, "cus_a", null);
	assert Discounts.known(cache, alice, "cus_b") == ?moved;
	// The read of the customer she has now failing forgets it.
	Discounts.forget(cache, reads, Discounts.startRead(reads, alice, "cus_b"));
	assert Discounts.known(cache, alice, "cus_b") == null;
};

// A read of the customer failing for good (the customer deleted on Stripe)
// forgets its discount, whichever read of the customer it is — the one
// reading the payer's default method, or the one `setDefaultIfNone` makes
// after a page saved a card: it is the payer's latest of the customer, so an
// older read that found the coupon still on, coming back after it, puts
// nothing back.
do {
	let cache = Map.empty<Principal, Types.CustomerDiscount>();
	let used = Map.empty<Text, Types.OrderId>();
	let reads = Map.empty<(Principal, Text), Nat>();
	readNow(cache, used, reads, alice, "cus_a", ?once);
	let older = Discounts.startRead(reads, alice, "cus_a");
	let failing = Discounts.startRead(reads, alice, "cus_a");
	Discounts.forget(cache, reads, failing);
	assert Discounts.known(cache, alice, "cus_a") == null;
	Discounts.remember(cache, used, reads, older, ?once);
	assert Discounts.known(cache, alice, "cus_a") == null;
};

Debug.print("PAYMENT PROCESSOR DISCOUNTS OK");
