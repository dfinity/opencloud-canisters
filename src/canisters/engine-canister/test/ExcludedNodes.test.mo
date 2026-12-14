/// Pins the nodes the backend keeps out of the offers (`ExcludedNodes.mo`):
/// a down node counts while the report is under an hour old, a withdrawn one
/// until a report leaves it out, and each report replaces the last whole.
/// Driven by the backend integration test
/// `engine_canister_excluded_nodes_rules_tests` through `moc -r`; not part of
/// the canister build.

import Debug "mo:core/Debug";
import Principal "mo:core/Principal";

import ExcludedNodes "../src/ExcludedNodes";

let down = Principal.fromText("y4y6u-ghx2d-c6jtr-lqtcj-6kj5n-lwn7s-go4uq-5cfc6-opopy-bdeg7-3ae");
let withdrawn = Principal.fromText("56r5e-yojhq-owisj-qszxd-2kxpm-7aq42-4dbpm-pxit4-zyts3-wieye-xqe");
let other = Principal.fromText("aaaaa-aa");
let at : Int64 = 1_000;
let hour = ExcludedNodes.MAX_AGE_NS;

// Nothing is kept out before the first report.
do {
	let excluded = ExcludedNodes.Service();
	assert excluded.reason(down, at) == null;
	assert excluded.refusal([down], at) == null;
	let none = excluded.current(at);
	assert none.nodes.size() == 0;
	assert none.reported_at == null;
};

// A down node counts while the report is under an hour old; a withdrawn one
// for as long as the report stands.
do {
	let excluded = ExcludedNodes.Service();
	excluded.set([{ node_id = down; reason = #Down }, { node_id = withdrawn; reason = #Withdrawn }], at);
	assert excluded.reason(down, at + hour - 1) == ?#Down;
	assert excluded.reason(down, at + hour) == null;
	assert excluded.reason(withdrawn, at + hour) == ?#Withdrawn;
	assert excluded.reason(other, at) == null;

	let fresh = excluded.current(at);
	assert fresh.nodes.size() == 2;
	assert fresh.reported_at == ?at;
	let stale = excluded.current(at + hour);
	assert stale.nodes == [{ node_id = withdrawn; reason = #Withdrawn }];
	assert stale.reported_at == ?at;

	// The first node kept out is refused, with its reason; others pass.
	switch (excluded.refusal([other, down], at)) {
		case (?#BadRequest m) assert m == "node " # Principal.toText(down) # " is down: pick another node";
		case _ assert false;
	};
	switch (excluded.refusal([withdrawn], at)) {
		case (?#BadRequest m) assert m == "node " # Principal.toText(withdrawn) # " is in a data center being withdrawn: pick another node";
		case _ assert false;
	};
	assert excluded.refusal([other], at) == null;
	assert excluded.refusal([down], at + hour) == null;
};

// Each report replaces the last whole, and restarts the hour.
do {
	let excluded = ExcludedNodes.Service();
	excluded.set([{ node_id = down; reason = #Down }, { node_id = withdrawn; reason = #Withdrawn }], at);
	excluded.set([{ node_id = down; reason = #Down }], at + hour);
	assert excluded.reason(down, at + hour) == ?#Down;
	assert excluded.reason(withdrawn, at + hour) == null;
	excluded.set([], at + hour);
	assert excluded.current(at + hour).nodes.size() == 0;
};

// A node reported with both reasons is withdrawn, whichever comes first.
do {
	let excluded = ExcludedNodes.Service();
	excluded.set([{ node_id = down; reason = #Withdrawn }, { node_id = down; reason = #Down }], at);
	assert excluded.reason(down, at + hour) == ?#Withdrawn;
	excluded.set([{ node_id = down; reason = #Down }, { node_id = down; reason = #Withdrawn }], at);
	assert excluded.reason(down, at + hour) == ?#Withdrawn;
	assert excluded.current(at).nodes.size() == 1;
};

Debug.print("EXCLUDED NODES RULES OK");
