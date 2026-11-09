/// Pins the billing rules of `Billing.mo` on the cases a pass running late
/// exposes: which nodes a checkpoint bills, when an entering node prepays,
/// what a join at the cycle boundary does, what a removal leaves reserved and
/// charges, how a removed node rejoins and at what quote, which line the old
/// lump-sum rule left paid ahead, what a preview copies, and how the billed
/// engines are paged. Driven by the backend integration test
/// `engine_canister_billing_rules_tests` through `moc -r`; not part of the
/// canister build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import Billing "../src/Billing";
import Types "../src/Types";

let DAY = Billing.DAY_NS;
let G = Billing.GUARANTEE_DAYS;
let T0 : Types.Timestamp = 1_000 * DAY;

func node(id : Text) : Types.QuotedNode = {
	node_id = Principal.fromText(id);
	provider = Principal.fromText("aaaaa-aa");
	node_type = #type4_1;
	dc = null;
	price = { net_cycles = 8; gross_cycles = 10 };
};

let a = node("rrkah-fqaaa-aaaaa-aaaaq-cai");
let b = node("ryjl3-tyaaa-aaaaa-aaaba-cai");
let c = node("r7inp-6aaaa-aaaaa-aaabq-cai");
let d = node("rkp4c-7iaaa-aaaaa-aaaca-cai");
let f = node("rno2w-sqaaa-aaaaa-aaacq-cai");
/// Same in every way but the type: a dense node earns its provider nothing.
let dense = { node("renrk-eyaaa-aaaaa-aaada-cai") with node_type = #type4_5 };
/// Nor does a plain type4 node, the type the registry numbers first.
let type4 = { node("rdmx6-jaaaa-aaaaa-aaadq-cai") with node_type = #type4 };

func fresh() : Billing.Service = Billing.Service(
	Map.empty<Billing.Key, Types.BillingCycle>(),
	Map.empty<Types.SubscriptionId, Nat>(),
	Map.empty<Types.SubscriptionId, Types.Quote>(),
	Map.empty<Types.SubscriptionId, Types.Timestamp>()
);

/// Every engine's quote holds its nodes: `reservationsHoldNodes` on.
func always(_ : Types.Quote) : Bool = true;

func lineOf(billing : Billing.Service, cycle : Types.BillingCycle, q : Types.QuotedNode) : Types.BilledNode {
	let ?n = billing.billedNode(cycle, q.node_id) else Runtime.trap("no line for " # Principal.toText(q.node_id));
	n;
};

/// The check due now, then the clock past it — what one `bill` step does.
func check(billing : Billing.Service, cycle : Types.BillingCycle) : Types.BillingCycle = billing.advanceOneDay(billing.chargeDay(cycle));

/// `n` checks in a row.
func checks(billing : Billing.Service, cycle : Types.BillingCycle, n : Nat) : Types.BillingCycle {
	var c = cycle;
	var i = 0;
	while (i < n) {
		c := check(billing, c);
		i += 1;
	};
	c;
};

func holds(ids : [Principal], q : Types.QuotedNode) : Bool {
	for (id in ids.vals()) { if (Principal.equal(id, q.node_id)) return true };
	false;
};

/// Cycle `number` of subscription `id`, stored with `lines` node lines: all a
/// page of billed engines counts.
func storeCycle(billing : Billing.Service, id : Types.SubscriptionId, number : Nat, lines : Nat) : Types.BillingCycle {
	let line : Types.BilledNode = {
		node = a;
		days = 1;
		net = 8;
		gross = 10;
		joined_at = T0;
		left_at = null;
		guaranteed_until = T0;
		guaranteed_days_left = 0;
	};
	billing.put({
		subscription_id = id;
		cycle_number = number;
		started_at = T0;
		ends_at = T0 + 30 * DAY;
		next_check_at = T0 + DAY;
		closed_at = null;
		nodes = Array.repeat(line, lines);
		total_gross = 0;
		total_net = 0;
		fee_share = 0;
	});
};

func idsOf(engines : [(Types.SubscriptionId, [Types.BillingCycle])]) : [Types.SubscriptionId] = Array.map<(Types.SubscriptionId, [Types.BillingCycle]), Types.SubscriptionId>(engines, func(e) = e.0);

func numbersOf(cycles : [Types.BillingCycle]) : [Nat] = Array.map<Types.BillingCycle, Nat>(cycles, func(c) = c.cycle_number);

// --- activation prepays the first day; the first check is a day out ---
do {
	let billing = fresh();
	let c0 = billing.openFirstCycle(1, [a, b, c, d], T0);
	assert c0.cycle_number == 0;
	assert c0.started_at == T0;
	assert c0.next_check_at == T0 + DAY;
	assert billing.daysCharged(c0) == 1;
	assert c0.total_gross == 40 and c0.total_net == 32 and c0.fee_share == 8;
	for (n in c0.nodes.vals()) {
		assert n.days == 1 and n.joined_at == T0 and n.left_at == null;
		assert n.guaranteed_days_left + 1 == G;
	};
	assert billing.openCycle(1) == ?c0;

	// The drain date: six guaranteed checks, then the seventh needs a full
	// unguaranteed day on top of what the six cost.
	assert billing.drainDays(c0, 280) == ?7;
	assert billing.drainDays(c0, 279) == ?6;
	assert billing.drainDays(c0, 240 + 40 * 10) == ?16;

	// An on-time check bills every node once more.
	let c1 = check(billing, c0);
	assert c1.next_check_at == T0 + 2 * DAY;
	for (n in c1.nodes.vals()) { assert n.days == 2 and n.guaranteed_days_left + 2 == G };
};

// --- a join while the pass runs late: billed from the first check after it ---
do {
	let billing = fresh();
	let c0 = billing.openFirstCycle(1, [a, b, c, d], T0);
	// Three checks are overdue (T0+1d, T0+2d, T0+3d) when F joins at T0+3.5d.
	let joinedAt = T0 + 3 * DAY + DAY / 2;
	let joined = billing.addNodes(c0, [f], joinedAt);
	let fLine = lineOf(billing, joined, f);
	assert fLine.days == 1 and fLine.joined_at == joinedAt and fLine.guaranteed_days_left + 1 == G;
	assert not Billing.billsAt(joined, fLine) and Billing.billsAt(joined, lineOf(billing, joined, a));
	assert Billing.nextCheckFor(joined, fLine) == T0 + 4 * DAY;
	assert Billing.nextCheckFor(joined, lineOf(billing, joined, a)) == T0 + DAY;
	// F's guarantee is counted off the first check that bills it.
	assert billing.guaranteesEndAt(joined) == ?Billing.addDays(T0 + 4 * DAY, G - 2);
	// The drain projection walks the same rule: the three checks before
	// F's first bill the four (40 each), the next three bill five (50); at
	// the seventh (index 6) the four are past their guarantee and F has
	// three guaranteed checks left, so it needs 30 + 40 = 70 on top of the
	// 270 charged before it. 340 passes that check and fails the next; 339
	// fails it. A projection that billed F from the next check would call
	// both short a day earlier.
	assert billing.drainDays(joined, 340) == ?7;
	assert billing.drainDays(joined, 339) == ?6;
	assert billing.coversCheck(joined, 0) and billing.unguaranteedDailyGross(joined) == 0;

	// The catch-up: the three overdue checks bill the four nodes that were
	// there, and F not at all.
	var cycle = joined;
	for (k in [1, 2, 3].vals()) {
		cycle := check(billing, cycle);
		assert lineOf(billing, cycle, f).days == 1;
		assert lineOf(billing, cycle, a).days == 1 + k;
	};
	assert cycle.next_check_at == T0 + 4 * DAY;
	// The first check past its join bills F its second day.
	cycle := check(billing, cycle);
	assert lineOf(billing, cycle, f).days == 2 and lineOf(billing, cycle, f).guaranteed_days_left + 2 == G;
	assert lineOf(billing, cycle, a).days == 5;
};

// --- a join at the very instant of an overdue check: that check skips it ---
do {
	let billing = fresh();
	let c0 = billing.openFirstCycle(1, [a, b, c, d], T0);
	let joined = billing.addNodes(c0, [f], T0 + DAY);
	assert lineOf(billing, joined, f).days == 1;
	assert not Billing.billsAt(joined, lineOf(billing, joined, f));
	assert Billing.nextCheckFor(joined, lineOf(billing, joined, f)) == T0 + 2 * DAY;
	let caught = check(billing, joined);
	assert lineOf(billing, caught, f).days == 1 and lineOf(billing, caught, a).days == 2;
	let next = check(billing, caught);
	assert lineOf(billing, next, f).days == 2 and lineOf(billing, next, a).days == 3;
};

// --- a removal inside the guarantee reserves the node: no lump, charged a check at a time ---
do {
	let billing = fresh();
	let c0 = billing.openFirstCycle(1, [a, b, c, d], T0);
	let leftAt = T0 + DAY / 2;
	let removed = billing.removeNodes(c0, [a.node_id], leftAt);
	let aLine = lineOf(billing, removed, a);
	// Nothing is charged on the way out: the entry day only, the rest still owed.
	assert aLine.days == 1 and aLine.guaranteed_days_left + 1 == G and aLine.left_at == ?leftAt;
	assert not Billing.isInSubnet(aLine) and Billing.isReserved(aLine) and Billing.billsAt(removed, aLine);
	// Its last paid day starts at its last guaranteed check: T0+1d to T0+6d.
	assert aLine.guaranteed_until == T0 + 6 * DAY;
	assert not Billing.isPaidAhead(removed, aLine);
	assert billing.subnetSize(removed, []) == 3;
	// Held for this engine alone: no other engine may quote it, and its own may take it back.
	assert holds(billing.heldNodeIdsExcept(null, T0, always), a) and not holds(billing.heldNodeIdsExcept(?1, T0, always), a);
	assert holds(billing.heldNodeIdsExcept(?2, T0, always), a);
	// The guarantee is reserved as before, so the drain date is the one the lump
	// sum left: 280 pays six guaranteed checks of 40, then one of the three at 30.
	assert billing.guaranteeLiability(removed) == billing.guaranteeLiability(c0);
	assert billing.drainDays(removed, 280) == ?7;
	assert billing.drainDays(removed, 270) == ?7;
	assert billing.drainDays(removed, 269) == ?6;
	// The checks charge it one day at a time until its counter runs out...
	var cycle = removed;
	for (k in [1, 2, 3, 4, 5, 6].vals()) {
		cycle := check(billing, cycle);
		assert lineOf(billing, cycle, a).days == 1 + k;
	};
	let paid = lineOf(billing, cycle, a);
	assert paid.days == G and paid.guaranteed_days_left == 0 and not Billing.isReserved(paid);
	// Paid through today, never ahead of it: a removal's stamp is its last paid day.
	assert paid.guaranteed_until == Billing.currentDayStart(cycle) and not Billing.isPaidAhead(cycle, paid);
	// ...then stop, and the node is free.
	cycle := check(billing, cycle);
	assert lineOf(billing, cycle, a).days == G and not holds(billing.heldNodeIdsExcept(null, T0, always), a);
	// Past its guarantee a node owes nothing on the way out and is free at once.
	assert lineOf(billing, cycle, b).guaranteed_days_left == 0 and lineOf(billing, cycle, b).days == 8;
	let gone = billing.removeNodes(cycle, [b.node_id], cycle.next_check_at - DAY / 2);
	assert lineOf(billing, gone, b).days == 8 and lineOf(billing, gone, b).left_at != null;
	assert not Billing.isReserved(lineOf(billing, gone, b)) and not holds(billing.heldNodeIdsExcept(null, T0, always), b);
	assert not Billing.isPaidAhead(gone, lineOf(billing, gone, b));
};

// --- a line the lump-sum rule paid off may not rejoin before its marker ---
do {
	let billing = fresh();
	let c0 = billing.openFirstCycle(1, [a, b, c, d, f], T0);
	// What a removal under the old rule left behind: every guaranteed day
	// charged at once, the join's marker where the join put it.
	let joined = lineOf(billing, c0, f);
	let lump = {
		joined with days = G;
		net = G * 8;
		gross = G * 10;
		guaranteed_days_left = 0;
		left_at = ?(T0 + DAY / 2);
	};
	assert lump.guaranteed_until == Billing.addDays(T0, G);
	let legacy = {
		c0 with nodes = [lineOf(billing, c0, a), lineOf(billing, c0, b), lineOf(billing, c0, c), lineOf(billing, c0, d), lump]
	};
	assert Billing.isPaidAhead(legacy, lump);
	// Out and paid up, it is charged nothing more, and stays paid ahead
	// through the day after its last guaranteed check.
	let later = checks(billing, legacy, 6);
	assert lineOf(billing, later, f).days == G;
	assert Billing.isPaidAhead(later, lineOf(billing, later, f));
	// A split still names it a rejoiner: refusing it is the caller's part.
	assert billing.splitAdditions(later, [f.node_id]).rejoining == [lineOf(billing, later, f)];
	// From the day its marker names, it may rejoin.
	let marked = check(billing, later);
	assert not Billing.isPaidAhead(marked, lineOf(billing, marked, f));
};

// --- a rejoiner keeps its line's quote; only a node new to the cycle is priced ---
do {
	let billing = fresh();
	let removed = billing.removeNodes(billing.openFirstCycle(1, [a, b, c, d], T0), [a.node_id], T0 + DAY / 2);
	let split = billing.splitAdditions(removed, [a.node_id, f.node_id]);
	assert split.rejoining == [lineOf(billing, removed, a)];
	assert split.fresh == [f.node_id];
	// The line's own quote rejoins exactly as a fresh one would.
	let at = T0 + DAY * 3 / 4;
	assert billing.withJoins(removed, [lineOf(billing, removed, a).node], at) == billing.withJoins(removed, [a], at);
};

// --- a reserved node rejoins on its own line: nothing charged twice, no second guarantee ---
do {
	let billing = fresh();
	let c0 = billing.openFirstCycle(1, [a, b, c, d, f], T0);
	let removed = billing.removeNodes(c0, [a.node_id], T0 + DAY / 2);
	// Two checks charge the reserved line its second and third days.
	let cycle = checks(billing, removed, 2);
	let before = lineOf(billing, cycle, a);
	assert before.days == 3 and before.guaranteed_days_left + 3 == G;
	// Taking it back costs nothing: its guarantee is reserved, today is paid.
	assert billing.joinCost(cycle, [a]) == 0;
	let rejoinedAt = cycle.next_check_at - DAY / 2;
	let back = billing.addNodes(cycle, [a], rejoinedAt);
	let line = lineOf(billing, back, a);
	assert Billing.isInSubnet(line) and line.joined_at == rejoinedAt;
	assert line.days == 3 and line.guaranteed_days_left + 3 == G;
	// One line per node: the rejoin reopened it rather than adding one.
	assert back.nodes.size() == 5;
	// The next check bills it like any node in the subnet.
	assert lineOf(billing, check(billing, back), a).days == 4;
};

// --- a node past its guarantee rejoins: the same day for nothing, a later day for that day ---
do {
	let billing = fresh();
	// Seven checks: every node past its guarantee, eight days charged.
	var cycle = checks(billing, billing.openFirstCycle(1, [a, b, c, d, f], T0), 7);
	let leftAt = cycle.next_check_at - DAY / 2;
	cycle := billing.removeNodes(cycle, [a.node_id], leftAt);
	assert lineOf(billing, cycle, a).days == 8 and not Billing.isReserved(lineOf(billing, cycle, a));
	assert not holds(billing.heldNodeIdsExcept(null, T0, always), a);
	// Back on the day it left: that day was paid.
	assert billing.joinCost(cycle, [a]) == 0;
	assert lineOf(billing, billing.withJoins(cycle, [a], leftAt + DAY / 4), a).days == 8;
	// Two checks later it has billed nothing while out, and the day it comes
	// back on is unpaid: charged once, on entry, with no guarantee.
	cycle := checks(billing, cycle, 2);
	assert lineOf(billing, cycle, a).days == 8;
	assert billing.joinCost(cycle, [a]) == 10;
	let later = billing.addNodes(cycle, [a], cycle.next_check_at - DAY / 2);
	assert lineOf(billing, later, a).days == 9 and lineOf(billing, later, a).guaranteed_days_left == 0;
	assert later.nodes.size() == 5;
};

// --- teardown pays a reserved line's rest at once, keeping when it left ---
do {
	let billing = fresh();
	let removed = billing.removeNodes(billing.openFirstCycle(1, [a, b, c, d], T0), [a.node_id], T0 + DAY / 2);
	let released = billing.releaseAll(removed, T0 + DAY);
	let aLine = lineOf(billing, released, a);
	assert aLine.days == G and aLine.guaranteed_days_left == 0 and aLine.left_at == ?(T0 + DAY / 2);
	for (q in [b, c, d].vals()) {
		assert lineOf(billing, released, q).days == G and lineOf(billing, released, q).left_at == ?(T0 + DAY);
	};
	assert billing.guaranteeLiability(released) == 0 and billing.heldNodeIdsExcept(null, T0, always) == [];
};

// --- a reserved line crosses the boundary and is charged there until paid ---
do {
	let billing = fresh();
	// Run to T0+28d; F joins inside the day before it and is billed at it.
	var cycle = checks(billing, billing.openFirstCycle(1, [a, b, c, d], T0), 27);
	assert cycle.next_check_at == T0 + 28 * DAY;
	cycle := check(billing, billing.addNodes(cycle, [f], T0 + 27 * DAY + DAY / 2));
	assert lineOf(billing, cycle, f).days == 2 and lineOf(billing, cycle, f).guaranteed_days_left + 2 == G;
	// Removed with five guaranteed checks left, then charged at T0+29d.
	cycle := check(billing, billing.removeNodes(cycle, [f.node_id], T0 + 28 * DAY + DAY / 2));
	assert lineOf(billing, cycle, f).days == 3 and lineOf(billing, cycle, f).guaranteed_days_left + 3 == G;
	assert cycle.next_check_at == cycle.ends_at;
	// The rollover carries it, still reserved, with its counter.
	let ?c1 = billing.rollover(billing.closeCycle(cycle, cycle.ends_at)) else Runtime.trap("nothing carried");
	let carried = lineOf(billing, c1, f);
	assert Billing.isReserved(carried) and carried.days == 0 and carried.guaranteed_days_left + 3 == G;
	// The boundary check and the three after it pay the rest; then it is free.
	var next = checks(billing, c1, 4);
	assert lineOf(billing, next, f).days == 4 and lineOf(billing, next, f).guaranteed_days_left == 0;
	assert lineOf(billing, next, a).days == 4 and not holds(billing.heldNodeIdsExcept(null, T0, always), f);
	next := check(billing, next);
	assert lineOf(billing, next, f).days == 4;
};

// --- a preview copies the change and stores nothing ---
do {
	let billing = fresh();
	let c0 = billing.openFirstCycle(1, [a, b, c, d], T0);
	let at = T0 + DAY / 2;
	let copy = billing.withMembership(c0, [a.node_id], [f], at);
	assert billing.openCycle(1) == ?c0;
	assert billing.joinCost(c0, [f]) == G * 10;
	// What the change stores is exactly the copy.
	let applied = billing.addNodes(billing.removeNodes(c0, [a.node_id], at), [f], at);
	assert copy == applied;
	assert copy.total_gross == c0.total_gross + 10;
};

// --- rollover: entry times carry over, the boundary check prepays the new cycle ---
do {
	let billing = fresh();
	var cycle = billing.openFirstCycle(1, [a, b, c, d], T0);
	// Run to the last check of the cycle, T0+29d, and leave it pending.
	for (_ in [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28].vals()) {
		cycle := check(billing, cycle);
	};
	assert cycle.next_check_at == T0 + 29 * DAY and cycle.ends_at == T0 + 30 * DAY;
	// The pass runs a day late, and F joins at the boundary itself.
	let boundary = cycle.ends_at;
	cycle := billing.addNodes(cycle, [f], boundary);
	assert lineOf(billing, cycle, f).days == 1;
	// The overdue last check bills the four, not F, and the cycle closes.
	cycle := check(billing, cycle);
	assert lineOf(billing, cycle, a).days == 30 and lineOf(billing, cycle, f).days == 1;
	assert cycle.next_check_at == cycle.ends_at;
	let closed = billing.closeCycle(cycle, T0 + 29 * DAY);
	assert closed.closed_at == ?(T0 + 29 * DAY) and billing.openCycle(1) == null;
	assert closed.total_gross == 4 * 30 * 10 + 10;
	let ?c1 = billing.rollover(closed) else Runtime.trap("nothing carried");
	assert c1.cycle_number == 1 and c1.started_at == boundary and c1.next_check_at == boundary;
	assert billing.openCycle(1) == ?c1 and billing.daysCharged(c1) == 0;
	for (n in c1.nodes.vals()) { assert n.days == 0 and n.gross == 0 };
	assert lineOf(billing, c1, a).joined_at == T0 and lineOf(billing, c1, f).joined_at == boundary;
	assert lineOf(billing, c1, f).guaranteed_days_left + 1 == G;
	// The boundary check prepays the carried nodes' first day; F, which
	// entered at the boundary, prepaid its own and is billed from the next.
	let first = check(billing, c1);
	assert lineOf(billing, first, a).days == 1 and lineOf(billing, first, f).days == 0;
	let second = check(billing, first);
	assert lineOf(billing, second, a).days == 2 and lineOf(billing, second, f).days == 1;
};

// --- teardown pays every guarantee at once ---
do {
	let billing = fresh();
	let c0 = billing.openFirstCycle(1, [a, b, c, d], T0);
	let released = billing.releaseAll(c0, T0 + DAY / 2);
	for (n in released.nodes.vals()) {
		assert n.days == G and n.guaranteed_days_left == 0 and n.left_at == ?(T0 + DAY / 2);
	};
	assert billing.guaranteeLiability(released) == 0 and billing.dailyGross(released) == 0;
	assert billing.heldNodeIdsExcept(null, T0, always) == [];
};

// --- a dense node accrues its provider nothing ---
do {
	let billing = fresh();
	// Three standard lines and one dense, all charged the same first day.
	let c0 = billing.openFirstCycle(1, [a, b, c, dense], T0);
	assert lineOf(billing, c0, dense).days == 1 and lineOf(billing, c0, dense).net == 8;

	// The cycle still charges the customer for it — its gross is in the
	// total, and the close burns that whole gross ([Payments.obligationsOf]).
	assert c0.total_gross == 40 and c0.total_net == 32;

	// But no accrual names it: listing its net would promise its provider
	// money no payout will ever carry.
	let earned = billing.accruals(c0, c0.ends_at);
	assert earned.size() == 3;
	for (accrual in earned.vals()) {
		assert accrual.node_id != dense.node_id;
		assert accrual.net == 8;
	};
};

// --- an adoption is numbered after every cycle the subscription has had ---
do {
	let billing = fresh();
	// An engine new to the canister: the adopted cycle is its cycle 0, and it
	// runs CYCLE_DAYS like any other, however long the balance lasts.
	let adopted = billing.adoptCycle(1, [a, b], T0);
	assert adopted.cycle_number == 0 and adopted.ends_at == T0 + 30 * DAY;
	assert billing.daysCharged(adopted) == 1;
	for (n in adopted.nodes.vals()) { assert n.guaranteed_days_left == 0 };

	// Parked after a drain — cycle 0 and its rollover both closed — and
	// adopted again: the fresh cycle is 2, and the closed ones keep their
	// history.
	let c0 = billing.closeCycle(billing.openFirstCycle(2, [a, b, c, d], T0), T0 + 29 * DAY);
	let ?c1 = billing.rollover(c0) else Runtime.trap("the funded cycle rolls over");
	ignore billing.closeCycle(c1, c1.next_check_at);
	assert billing.openCycle(2) == null;
	let again = billing.adoptCycle(2, [a, b, c, d], T0 + 40 * DAY);
	assert again.cycle_number == 2 and again.started_at == T0 + 40 * DAY and again.ends_at == T0 + 70 * DAY;
	assert billing.openCycleNumber(2) == ?2;
	let ?kept = billing.cycleAt(2, 0) else Runtime.trap("cycle 0 is still there");
	assert kept.closed_at == ?(T0 + 29 * DAY) and kept.total_gross == c0.total_gross;
	assert billing.listCycles(2).size() == 3;
};

// --- a reservation holds its nodes until it lapses, from every engine but its own ---
do {
	let billing = fresh();
	func quoteFor(id : Nat, nodes : [Types.QuotedNode], madeAt : Types.Timestamp) : Types.Quote = {
		subscription_id = id;
		engine_id = "engine-" # debug_show (id);
		nodes;
		account = { owner = Principal.fromText("aaaaa-aa"); subaccount = "" };
		required = 0;
		expires_at = madeAt + Billing.RESERVATION_VALIDITY_NS;
		created_at = madeAt;
		replica_version = "";
		extra_subnet_admins = [];
	};
	assert Billing.RESERVATION_VALIDITY_NS == DAY / 24;
	// An engine's reservation, made at T0: held to the instant it lapses.
	let engine = quoteFor(1, [a, b, c, d], T0);
	billing.putQuote(engine);
	assert Billing.isLive(engine, T0) and Billing.isLive(engine, engine.expires_at);
	assert not Billing.isLive(engine, engine.expires_at + 1);
	assert holds(billing.heldNodeIdsExcept(null, T0, always), a) and holds(billing.heldNodeIdsExcept(null, engine.expires_at, always), d);
	// Past its hour an engine's quote keeps its nodes until a tick decides
	// it and drops the record: the money decides.
	assert holds(billing.heldNodeIdsExcept(null, engine.expires_at + 1, always), a);
	assert billing.quote(1) == ?engine;
	billing.dropQuote(1);
	assert billing.heldNodeIdsExcept(null, engine.expires_at + 1, always) == [];
	// An addition's reservation beside an open cycle: held from every other
	// engine, never from the engine it is reserved for.
	let c0 = billing.openFirstCycle(2, [a, b, c, d], T0 + DAY);
	let addition = quoteFor(2, [f], T0 + DAY);
	billing.putQuote(addition);
	let at = addition.expires_at;
	assert holds(billing.heldNodeIdsExcept(null, at, always), f) and holds(billing.heldNodeIdsExcept(?1, at, always), f);
	assert not holds(billing.heldNodeIdsExcept(?2, at, always), f);
	// The subnet's own nodes stay held for everyone, its own engine included.
	assert holds(billing.heldNodeIdsExcept(?2, at, always), a) and holds(billing.heldNodeIdsExcept(null, at, always), b);
	assert not holds(billing.heldNodeIdsExcept(null, at + 1, always), f) and holds(billing.heldNodeIdsExcept(null, at + 1, always), c);
	// Consumed by the join: the line holds the node from then on.
	billing.dropQuote(2);
	assert not holds(billing.heldNodeIdsExcept(null, at, always), f);
	let joined = billing.addNodes(c0, [f], at);
	assert Billing.isInSubnet(lineOf(billing, joined, f)) and holds(billing.heldNodeIdsExcept(null, at, always), f);
};

// --- with the switch off, an unpaid engine reservation holds nothing; a payment hold or a covering balance holds it ---
do {
	let billing = fresh();
	let engine : Types.Quote = {
		subscription_id = 1;
		engine_id = "engine-1";
		nodes = [a, b, c, d];
		account = { owner = Principal.fromText("aaaaa-aa"); subaccount = "" };
		required = 280;
		expires_at = T0 + Billing.RESERVATION_VALIDITY_NS;
		created_at = T0;
		replica_version = "";
		extra_subnet_admins = [];
	};
	let until = T0 + Billing.PAYMENT_HOLD_NS;
	assert Billing.PAYMENT_HOLD_NS == Billing.RESERVATION_VALIDITY_NS / 12;
	// On: held whatever was paid, as before the switch.
	assert Billing.engineQuoteHolds(engine, true, null, null, T0);
	assert Billing.engineQuoteHolds(engine, true, null, ?0, engine.expires_at + 1);
	// Off: nothing paid, nothing held.
	assert not Billing.engineQuoteHolds(engine, false, null, null, T0);
	assert not Billing.engineQuoteHolds(engine, false, null, ?279, T0);
	// A payment hold holds it to the instant it ends, past the quote's hour too.
	assert Billing.engineQuoteHolds(engine, false, ?until, null, until);
	assert not Billing.engineQuoteHolds(engine, false, ?until, ?279, until + 1);
	assert Billing.engineQuoteHolds(engine, false, ?(engine.expires_at + 10), null, engine.expires_at + 5);
	// An account that covers the quote holds it, the hold over or never made.
	assert Billing.engineQuoteHolds(engine, false, ?until, ?280, until + 1);
	assert Billing.engineQuoteHolds(engine, false, null, ?281, engine.expires_at + 1);

	// The rule as the held list applies it: to an engine's quote only.
	billing.putQuote(engine);
	let off = func(q : Types.Quote) : Bool = Billing.engineQuoteHolds(q, false, billing.paymentHeldUntil(q.subscription_id), null, T0);
	assert not holds(billing.heldNodeIdsExcept(null, T0, off), a);
	billing.holdForPayment(1, until);
	assert billing.paymentHeldUntil(1) == ?until;
	assert holds(billing.heldNodeIdsExcept(null, T0, off), a) and not holds(billing.heldNodeIdsExcept(?1, T0, off), a);
	// An addition's quote beside an open cycle holds its nodes while it
	// stands, whatever the rule says of engines' quotes.
	ignore billing.openFirstCycle(2, [b, c, d, dense], T0);
	billing.putQuote({ engine with subscription_id = 2; engine_id = "engine-2"; nodes = [f] });
	let never = func(_ : Types.Quote) : Bool = false;
	assert holds(billing.heldNodeIdsExcept(null, T0, never), f) and not holds(billing.heldNodeIdsExcept(null, T0, never), a);
	// The hold goes with its quote.
	billing.dropQuote(1);
	assert billing.paymentHeldUntil(1) == null;
};

// --- the nodes by type count the subnet's nodes only, in the registry's order of types ---
do {
	let billing = fresh();
	let c0 = billing.openFirstCycle(1, [dense, a, b, c, d], T0);
	assert billing.nodeTypes(c0) == [{ node_type = #type4_1; count = 4 }, { node_type = #type4_5; count = 1 }];
	// A node that left is no longer in the subnet, though its line stays reserved.
	let removed = billing.removeNodes(c0, [a.node_id], T0 + DAY / 2);
	assert billing.nodeTypes(removed) == [{ node_type = #type4_1; count = 3 }, { node_type = #type4_5; count = 1 }];
	assert billing.nodeTypes(billing.releaseAll(removed, T0 + DAY)) == [];
	// A plain type4 node is counted first, before the type4.x ones.
	let mixed = billing.openFirstCycle(2, [dense, a, b, c, type4], T0);
	assert billing.nodeTypes(mixed) == [{ node_type = #type4; count = 1 }, { node_type = #type4_1; count = 3 }, { node_type = #type4_5; count = 1 }];
};

// --- the billed engines a page at a time, by subscription id, each with its cycles in order ---
do {
	let billing = fresh();
	// Written in no order, engines and cycles interleaved: engine 5's first
	// cycle closed and rolled over, engine 9's second cycle before its first.
	let five = billing.closeCycle(billing.openFirstCycle(5, [a, b, c, d], T0), T0 + 30 * DAY);
	let two = billing.openFirstCycle(2, [a, b, c, d, f], T0);
	let nineLater = storeCycle(billing, 9, 1, 4);
	let ?fiveNext = billing.rollover(five) else Runtime.trap("nothing carried");
	let nine = storeCycle(billing, 9, 0, 4);
	// A reservation not funded yet has no cycle: it is not a billed engine.
	billing.putQuote({
		subscription_id = 7;
		engine_id = "engine-7";
		nodes = [f];
		account = { owner = Principal.fromText("aaaaa-aa"); subaccount = "" };
		required = 0;
		expires_at = T0 + Billing.RESERVATION_VALIDITY_NS;
		created_at = T0;
		replica_version = "";
		extra_subnet_admins = [];
	});

	// Answered by subscription id, each engine's cycles by number, the
	// closed with the open.
	let first = billing.billedEngines(null, ?2);
	assert idsOf(first.engines) == [2, 5] and first.next == ?9;
	assert first.engines[0].1 == [two];
	assert numbersOf(first.engines[1].1) == [0, 1] and first.engines[1].1 == [five, fiveNext];
	let second = billing.billedEngines(first.next, ?2);
	assert idsOf(second.engines) == [9] and second.next == null;
	assert second.engines[0].1 == [nine, nineLater];

	// A start between two engines answers from the next one: past the
	// reservation's subscription, which it skips, and past the last, nothing.
	let between = billing.billedEngines(?3, ?1);
	assert idsOf(between.engines) == [5] and between.next == ?9;
	assert idsOf(billing.billedEngines(?6, null).engines) == [9];
	let past = billing.billedEngines(?10, null);
	assert past.engines.size() == 0 and past.next == null;

	// A limit of nothing still answers one engine; none answers them all.
	let one = billing.billedEngines(null, ?0);
	assert idsOf(one.engines) == [2] and one.next == ?5;
	let all = billing.billedEngines(null, null);
	assert idsOf(all.engines) == [2, 5, 9] and all.next == null;
};

// --- a full page is MAX_PAGE engines, however many more a limit asks for ---
do {
	let billing = fresh();
	for (id in Nat.range(1, Billing.MAX_PAGE + 2)) ignore storeCycle(billing, id, 0, 1);
	let full = billing.billedEngines(null, null);
	assert full.engines.size() == Billing.MAX_PAGE and full.next == ?(Billing.MAX_PAGE + 1);
	assert billing.billedEngines(null, ?(Billing.MAX_PAGE + 1)) == full;
	let rest = billing.billedEngines(full.next, null);
	assert idsOf(rest.engines) == [Billing.MAX_PAGE + 1] and rest.next == null;
};

// --- a page ends before the engine whose node lines would take it past the cap ---
do {
	let billing = fresh();
	let cap = Billing.MAX_PAGE_NODE_LINES;
	// Engine 2's lines, over its two cycles, bring the page to the cap
	// exactly; engine 3's one more would take it past.
	ignore storeCycle(billing, 1, 0, cap - 2);
	ignore storeCycle(billing, 2, 0, 1);
	ignore storeCycle(billing, 2, 1, 1);
	ignore storeCycle(billing, 3, 0, 1);
	let page = billing.billedEngines(null, null);
	assert idsOf(page.engines) == [1, 2] and page.next == ?3;
	assert numbersOf(page.engines[1].1) == [0, 1];

	// An engine with more lines than the cap goes too, alone on its page:
	// an engine is never split.
	ignore storeCycle(billing, 4, 0, cap + 1);
	ignore storeCycle(billing, 5, 0, 1);
	let before = billing.billedEngines(page.next, null);
	assert idsOf(before.engines) == [3] and before.next == ?4;
	let alone = billing.billedEngines(before.next, null);
	assert idsOf(alone.engines) == [4] and alone.next == ?5;
	let (_, big) = alone.engines[0];
	assert big.size() == 1 and big[0].nodes.size() == cap + 1;
	let last = billing.billedEngines(alone.next, null);
	assert idsOf(last.engines) == [5] and last.next == null;

	// One engine's cycles are its own, the oldest first, whoever is beside
	// it; an engine with none has none.
	assert numbersOf(billing.listCycles(2)) == [0, 1];
	assert numbersOf(billing.listCycles(3)) == [0];
	assert billing.listCycles(6).size() == 0;
};

Debug.print("BILLING RULES OK");
