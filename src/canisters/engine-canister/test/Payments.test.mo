/// Pins what a settlement retry may change about an intent: nothing but the
/// fee the ledger names in a definite `BadFee`, and then the amount moves by
/// the difference so the account is debited what the cycle fixed — or the
/// intent is dropped when the fee would take all of it. And what a closed
/// cycle owes: to whom each line goes, and that the account is debited
/// exactly the cycle's gross. Driven by the backend integration test
/// `engine_canister_payment_rules_tests` through `moc -r`; not part of the
/// canister build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import Payments "../src/Payments";
import Types "../src/Types";

func fresh() : Payments.Service {
	var nextId = 1;
	Payments.Service(
		Map.empty<Nat, Types.PaymentIntent>(),
		Map.empty<Nat, Types.PaymentRecord>(),
		Map.empty<Nat, Nat>(),
		func() : Nat { let id = nextId; nextId += 1; id }
	);
};

let provider = Principal.fromText("aaaaa-aa");
let node = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");
let payout : Types.PaymentKind = #Payout({
	cycle_number = 0;
	node_id = node;
	provider;
});

func intentOf(payments : Payments.Service, id : Nat) : Types.PaymentIntent {
	let ?i = payments.get(id) else Runtime.trap("no intent");
	i;
};

// --- every engine's records a page at a time, by id, and what still waits ---
do {
	let payments = fresh();
	let a = payments.open(7, payout, 10, 1, 1);
	let b = payments.open(8, payout, 20, 1, 1);
	let c = payments.open(7, #Burn({ cycle_number = 0 }), 30, 1, 1);
	ignore payments.settle(a, 100, 1, 2);
	ignore payments.settle(c, 101, 1, 2);
	let reclaim = payments.record(payments.allocate(), 9, #ProxyReclaim({ engine_id = "e"; proxy_id = "p"; canister_id = provider }), 5, 1, 102, 3);

	let first = payments.page(null, ?2);
	assert first.records.size() == 2 and first.records[0].id == a.id and first.records[1].id == c.id;
	assert first.next == ?reclaim.id;
	assert first.pending.size() == 1 and first.pending[0].id == b.id;
	let second = payments.page(first.next, ?2);
	assert second.records.size() == 1 and second.records[0].id == reclaim.id and second.next == null;

	// A limit of nothing still answers one record; none answers a full page.
	assert payments.page(null, ?0).records.size() == 1;
	assert payments.page(null, null).records.size() == 3;

	// The waiting payment lands under its own id, below a cursor already
	// past it: read again from the oldest pending, it is there.
	ignore payments.settle(b, 103, 1, 4);
	assert payments.page(?b.id, ?1).records[0].id == b.id;
	assert payments.page(null, null).pending.size() == 0;
};

// --- a page carries the oldest payments waiting, at most a page of them ---
do {
	let payments = fresh();
	for (_ in Nat.range(0, Payments.MAX_PAGE + 1)) ignore payments.open(7, payout, 10, 1, 1);
	let pending = payments.page(null, null).pending;
	assert pending.size() == Payments.MAX_PAGE;
	assert pending[0].id == 1;
};

// --- a BadFee moves the fee and the amount together ---
do {
	let payments = fresh();
	// Opened for a net of 100 under a fee of 3: the account is debited 100.
	let opened = payments.open(7, payout, 97, 3, 1);
	assert opened.amount == 97 and opened.fee == 3;
	// The ledger wants 5: the account is still debited 100, the provider 95.
	let ?higher = payments.refee(opened, 5) else Runtime.trap("dropped");
	assert higher.amount == 95 and higher.fee == 5;
	assert higher.memo == opened.memo and higher.created_at_time == opened.created_at_time;
	assert intentOf(payments, opened.id) == higher;
	// And back down to 2: 98 to the provider, 100 off the account.
	let ?lower = payments.refee(higher, 2) else Runtime.trap("dropped");
	assert lower.amount == 98 and lower.fee == 2;
	assert payments.pendingFor(7).size() == 1;
};

// --- a fee that would take the whole payout drops it ---
do {
	let payments = fresh();
	// Opened for a debit of 5; a fee of 6 leaves nothing to send.
	let opened = payments.open(7, payout, 2, 3, 1);
	assert payments.refee(opened, 6) == null;
	assert payments.get(opened.id) == null and payments.pendingFor(7).size() == 0;
	// Exactly the whole of it is no payout either: nothing would survive.
	let again = payments.open(7, payout, 2, 3, 1);
	assert payments.refee(again, 5) == null;
	assert payments.pendingFor(7).size() == 0;
	// One short of it does survive, as the smallest payout there is.
	let last = payments.open(7, payout, 2, 3, 1);
	let ?slim = payments.refee(last, 4) else Runtime.trap("dropped");
	assert slim.amount == 1 and slim.fee == 4;
};

// --- a stale timestamp is renewed, everything else untouched ---
do {
	let payments = fresh();
	let opened = payments.open(7, payout, 97, 3, 1);
	payments.renew(opened, 9);
	let renewed = intentOf(payments, opened.id);
	assert renewed.created_at_time == 9 and renewed.amount == 97 and renewed.fee == 3 and renewed.memo == opened.memo;
};

// --- what a closed cycle owes ---
//
// Three lines: two standard nodes and one dense (`#type4_5`) node, each
// charged three days at net 8 / gross 10. The cycle's gross is 90.
let dense = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
let other = Principal.fromText("r7inp-6aaaa-aaaaa-aaabq-cai");
func line(id : Principal, nodeType : Types.NodeType) : Types.BilledNode = {
	node = {
		node_id = id;
		provider;
		node_type = nodeType;
		dc = null;
		price = { net_cycles = 8; gross_cycles = 10 };
	};
	days = 3;
	net = 24;
	gross = 30;
	joined_at = 0;
	left_at = null;
	guaranteed_until = 0;
	guaranteed_days_left = 0;
};
let cycle : Types.BillingCycle = {
	subscription_id = 7;
	cycle_number = 2;
	started_at = 0;
	ends_at = 0;
	next_check_at = 0;
	closed_at = ?0;
	nodes = [line(node, #type4_1), line(other, #type4_2), line(dense, #type4_5)];
	total_gross = 90;
	total_net = 72;
	fee_share = 18;
};
func debit(owed : [Payments.Obligation], fee : Nat) : Nat {
	var total = 0;
	for (o in owed.vals()) { total += o.amount + fee };
	total;
};

// Each standard node's provider is paid its net; the dense node raises no
// payout at all — mainnet rewards it already — its whole gross joining the
// burn with the other two lines' fee share, so nothing is paid or burned
// twice and the debit is the cycle's gross.
do {
	let owed = Payments.obligationsOf(cycle, 1);
	assert owed.size() == 3;
	assert owed[0] == {
		kind = #Payout({ cycle_number = 2; node_id = node; provider });
		amount = 23;
	};
	assert owed[1] == {
		kind = #Payout({ cycle_number = 2; node_id = other; provider });
		amount = 23;
	};
	assert owed[2] == { kind = #Burn({ cycle_number = 2 }); amount = 6 + 6 + 30 - 1 };
	assert debit(owed, 1) == cycle.total_gross;
};

// A plain `#type4` node pays its provider nothing either: an engine adopted
// on it pays its whole price to the burn.
do {
	let adopted = { cycle with nodes = [line(node, #type4), line(other, #type4_1)] };
	let owed = Payments.obligationsOf(adopted, 1);
	assert owed.size() == 2;
	assert owed[0] == {
		kind = #Payout({ cycle_number = 2; node_id = other; provider });
		amount = 23;
	};
	assert owed[1] == { kind = #Burn({ cycle_number = 2 }); amount = 30 + 6 - 1 };
	assert debit(owed, 1) == 60;
};

// A line or share the fee would swallow raises nothing.
do {
	let owed = Payments.obligationsOf(cycle, 24);
	assert owed.size() == 1;
	assert owed[0] == { kind = #Burn({ cycle_number = 2 }); amount = 6 + 6 + 30 - 24 };
};

// --- a proxy's top-up waiting is told from the other payments ---
// It holds the ledger fee (`setLedgerFee`): a repeat of its withdraw is
// charged the fee in force, and its record takes the one it opened with.
do {
	let payments = fresh();
	assert not payments.anyTopUpWaiting();
	let paid = payments.open(7, payout, 97, 3, 1);
	assert payments.anyWaiting() and not payments.anyTopUpWaiting();
	let topUp = payments.open(7, #ProxyTopUp({ engine_id = "engine"; proxy_id = "proxy"; canister_id = node; bounced = null }), 100, 3, 1);
	assert payments.anyTopUpWaiting();
	payments.drop(topUp);
	assert not payments.anyTopUpWaiting();
	payments.drop(paid);
	assert not payments.anyWaiting();
};

// --- a record is found by the block it names ---
// Kept as records land, in stable state that outlives the service.
do {
	let intents = Map.empty<Nat, Types.PaymentIntent>();
	let records = Map.empty<Nat, Types.PaymentRecord>();
	let blocks = Map.empty<Nat, Nat>();
	var nextId = 1;
	let allocate = func() : Nat { let id = nextId; nextId += 1; id };
	let payments = Payments.Service(intents, records, blocks, allocate);
	let opened = payments.open(7, payout, 97, 3, 1);
	assert payments.recordOf(500) == null;
	ignore payments.settle(opened, 500, 3, 2);
	let reclaim = payments.record(payments.allocate(), 7, #ProxyReclaim({ engine_id = "e"; proxy_id = "p"; canister_id = provider }), 10, 0, 501, 3);
	assert payments.recordOf(500) == ?opened.id and payments.recordOf(501) == ?reclaim.id;
	let restarted = Payments.Service(intents, records, blocks, allocate);
	assert restarted.recordOf(500) == ?opened.id and restarted.recordOf(501) == ?reclaim.id;
	assert restarted.recordOf(502) == null;
};

// --- a top-up whose answer the ledger can still give holds the verdict ---
// A billing check that finds the account short waits for it: the balance may
// already show it while its debit still waits. Not a bounced one (its debit
// is nothing), not another account's, not one past the deduplication window.
do {
	let payments = fresh();
	let topUp : Types.PaymentKind = #ProxyTopUp({
		engine_id = "engine";
		proxy_id = "proxy";
		canister_id = node;
		bounced = null;
	});
	let opened = payments.open(7, topUp, 100, 3, 1_000);
	assert payments.topUpUnresolvedFor(7, 2_000);
	assert not payments.topUpUnresolvedFor(8, 2_000);
	assert not payments.topUpUnresolvedFor(7, 1_000 + Payments.DEDUPLICATION_WINDOW_NS);
	payments.drop(opened);
	ignore payments.open(7, #ProxyTopUp({ engine_id = "engine"; proxy_id = "proxy"; canister_id = node; bounced = ?{ refund_block = ?4 } }), 100, 3, 1_000);
	ignore payments.open(7, payout, 97, 3, 1_000);
	assert not payments.topUpUnresolvedFor(7, 2_000);
};

// --- `proxy_topups_unresolved`: proxies, not top-ups ---
// A proxy counts once however many of its top-ups wait, a proxy is its
// (engine, proxy) pair, and neither a bounced top-up, a settled one nor
// another kind of payment counts.
do {
	let payments = fresh();
	func topUpOf(engine : Text, proxy : Text, bounced : ?{ refund_block : ?Nat }) : Types.PaymentKind = #ProxyTopUp({
		engine_id = engine;
		proxy_id = proxy;
		canister_id = node;
		bounced;
	});
	assert payments.proxiesWithTopUpUnresolved() == 0;
	let first = payments.open(7, topUpOf("a/b", "c", null), 100, 3, 1_000);
	ignore payments.open(7, topUpOf("a/b", "c", null), 100, 3, 2_000);
	assert payments.proxiesWithTopUpUnresolved() == 1;
	// The same text joined either way is two proxies.
	ignore payments.open(8, topUpOf("a", "b/c", null), 100, 3, 1_000);
	assert payments.proxiesWithTopUpUnresolved() == 2;
	ignore payments.open(9, topUpOf("e", "p", ?{ refund_block = ?4 }), 100, 3, 1_000);
	ignore payments.open(9, payout, 97, 3, 1_000);
	assert payments.proxiesWithTopUpUnresolved() == 2;
	ignore payments.settle(first, 11, 3, 3_000);
	assert payments.proxiesWithTopUpUnresolved() == 2;
	for (intent in payments.all().vals()) {
		switch (intent.kind) {
			case (#ProxyTopUp { engine_id = "a/b" }) ignore payments.settle(intent, 12, 3, 3_000);
			case _ ();
		};
	};
	assert payments.proxiesWithTopUpUnresolved() == 1;
};

// An ended engine's return settles no billing cycle and pays no provider.
let returned : Types.PaymentKind = #Return({ to = { owner = provider; subaccount = null } });
assert Payments.cycleNumberOf(returned) == null;
assert Payments.providerOf(returned) == null;

Debug.print("PAYMENT RULES OK");
