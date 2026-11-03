/// Pins `NodeJoins`, the recent joins and swaps `getEngineNodes` lists off an
/// engine's billing cycles. They were the backend's `joins_from_cycles` and
/// `recent_membership_changes` (`state/node_sync.rs`) while the console read
/// an engine's nodes from it, so the cases below are those functions' unit
/// tests, case for case: the console must list what the backend listed.
///
/// Driven by the backend integration test `engine_canister_node_joins_tests`
/// through `moc -r`; not part of the canister build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Principal "mo:core/Principal";

import NodeJoins "../src/NodeJoins";
import Types "../src/Types";

let SEC : Int64 = 1_000_000_000;
let HOUR : Int64 = 3_600;
let DAY : Int64 = 86_400;
/// When the cycle opened, in seconds: every node it opened with joined here.
let START : Int64 = 1_800_000_000;

func node(n : Nat8) : Principal = Principal.fromBlob(Array.toBlob([n]));

func line(n : Nat8, joined : Int64, left : ?Int64) : Types.BilledNode = {
	node = {
		node_id = node(n);
		provider = node(200);
		node_type = #type4_2;
		dc = null;
		price = { net_cycles = 0; gross_cycles = 0 };
	};
	days = 0;
	net = 0;
	gross = 0;
	joined_at = joined * SEC;
	left_at = switch (left) { case (?t) ?(t * SEC); case null null };
	guaranteed_until = joined * SEC;
	guaranteed_days_left = 0;
};

func cycleFrom(started : Int64, closed : ?Int64, nodes : [Types.BilledNode]) : Types.BillingCycle = {
	subscription_id = 1;
	cycle_number = 0;
	started_at = started * SEC;
	ends_at = (started + 30 * DAY) * SEC;
	next_check_at = started * SEC;
	closed_at = switch (closed) { case (?t) ?(t * SEC); case null null };
	nodes;
	total_gross = 0;
	total_net = 0;
	fee_share = 0;
};

func cycle(nodes : [Types.BilledNode]) : Types.BillingCycle = cycleFrom(START, null, nodes);

// --- joins (the backend's `joins_from_cycles`) ---

// The nodes a cycle opened with are not joins.
do {
	let opened = cycle([line(1, START, null), line(2, START, null), line(3, START, null), line(4, START, null)]);
	assert NodeJoins.joins([opened], 0) == [];
};

// A join is listed at its own instant.
do {
	let at = START + HOUR;
	assert NodeJoins.joins([cycle([line(1, START, null), line(5, at, null)])], 0) == [{
		node_id = node(5);
		joined_at = at * SEC;
		replaced = null;
	}];
};

// A swap pairs the joiner with the node that left at the same instant.
do {
	let swap = START + 2 * HOUR;
	let joins = NodeJoins.joins(
		[cycle([line(1, START, ?(START + 60)), line(2, START, ?swap), line(3, START, null), line(6, swap, null)])],
		0
	);
	assert joins == [{ node_id = node(6); joined_at = swap * SEC; replaced = ?node(2) }];
};

// Joins before the window are left out.
do {
	let early = START + 60;
	let late = START + DAY;
	let opened = cycle([line(1, START, null), line(5, early, null), line(6, late, null)]);
	let joins = NodeJoins.joins([opened], (START + HOUR) * SEC);
	assert joins.size() == 1;
	assert joins[0].node_id == node(6);
};

// A swap just before a rollover keeps its outgoing node. The swap lands an
// hour before the cycle ends. The rollover carries the joiner and the
// untouched member into the next cycle, but not the outgoing node, whose
// guarantee was paid: only the closed cycle still has its `left_at`.
do {
	let end = START + 30 * DAY;
	let swap = end - HOUR;
	let closed = cycleFrom(START, ?end, [line(1, START, null), line(2, START, ?swap), line(6, swap, null)]);
	let open = cycleFrom(end, null, [line(1, START, null), line(6, swap, null)]);
	let joins = NodeJoins.joins([closed, open], (end - DAY) * SEC);
	assert joins == [{ node_id = node(6); joined_at = swap * SEC; replaced = ?node(2) }];
};

// A cycle that closed before the window is not read: nothing in it can be
// a join inside the window.
do {
	let end = START + 30 * DAY;
	let closed = cycleFrom(START, ?end, [line(1, START, null), line(5, START + HOUR, null)]);
	let open = cycleFrom(end, null, [line(1, START, null)]);
	assert NodeJoins.joins([closed, open], (end + 1) * SEC) == [];
};

// --- recent (the backend's `recent_membership_changes`) ---

let NOW : Int64 = 1_800_000_000;

func join(n : Nat8, replaced : ?Nat8, secsAgo : Int64) : NodeJoins.Join = {
	node_id = node(n);
	joined_at = (NOW - secsAgo) * SEC;
	replaced = switch (replaced) { case (?r) ?node(r); case null null };
};

func nodes(ns : [Nat8]) : [Principal] = Array.map<Nat8, Principal>(ns, node);

func recent(joins : [NodeJoins.Join], members : [Nat8]) : NodeJoins.Changes = NodeJoins.recent(joins, nodes(members), NOW * SEC);

func replacement(n : Nat8, by : Nat8, secsAgo : Int64) : NodeJoins.Replacement = {
	node_id = node(n);
	replaced_by = node(by);
	left_at = (NOW - secsAgo) * SEC;
};

// A fresh swap marks the incoming node and lists the outgoing one.
assert recent([join(2, ?1, 60)], [2, 9]) == {
	joined = [(node(2), (NOW - 60) * SEC)];
	replaced = [replacement(1, 2, 60)];
};

// The outgoing node outlives the sync window up to its ceiling: a slow
// catch-up hours in still keeps its row, a day on it is gone.
assert recent([join(2, ?1, 15 * 60 + 60)], [2]).replaced == [replacement(1, 2, 15 * 60 + 60)];
assert recent([join(2, ?1, DAY - HOUR)], [2]).replaced == [replacement(1, 2, DAY - HOUR)];
assert recent([join(2, ?1, DAY)], [2]).replaced == [];

// Nothing is listed once the replacement has left.
assert recent([join(2, ?1, 60)], [9]) == { joined = []; replaced = [] };

// Nothing is listed for an outgoing node that is a member again.
assert recent([join(2, ?1, 60)], [1, 2]).replaced == [];

// Only a node's latest join counts. A→B, B→C, C→B: B is back, C is the node
// it replaced. A's swap was undone when B left, so A must not come back
// with it.
do {
	let changes = recent([join(2, ?1, 40 * 60), join(3, ?2, 30 * 60), join(2, ?3, 60)], [2]);
	assert changes.replaced == [replacement(3, 2, 60)];
	assert changes.joined == [(node(2), (NOW - 60) * SEC)];
};

// A plain add replaces nothing.
do {
	let changes = recent([join(2, null, 60)], [2]);
	assert changes.replaced == [];
	assert changes.joined.size() == 1;
};

// A node stops being a recent join after a day.
assert recent([join(2, null, DAY)], [2]).joined == [];

// --- both, as `getEngineNodes` reads them ---

// A swap read off the cycles names the joiner's instant as the outgoing
// node's `left_at`.
do {
	let swap = NOW - HOUR;
	let joins = NodeJoins.joins([cycleFrom(NOW - 2 * DAY, null, [line(1, NOW - 2 * DAY, ?swap), line(2, swap, null), line(3, NOW - 2 * DAY, null)])], (NOW - DAY) * SEC);
	assert NodeJoins.recent(joins, nodes([2, 3]), NOW * SEC) == {
		joined = [(node(2), swap * SEC)];
		replaced = [{ node_id = node(1); replaced_by = node(2); left_at = swap * SEC }];
	};
};

Debug.print("NODE JOINS OK");
