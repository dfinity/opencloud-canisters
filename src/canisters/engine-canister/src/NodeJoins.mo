/// The recent joins and swaps an engine's billing cycles record, as its node
/// list shows them (`getEngineNodes`): which members joined in the last day,
/// and which nodes they replaced. Ported from the backend's
/// `joins_from_cycles` and `recent_membership_changes`
/// (`state/node_sync.rs`), which list the same for
/// `GET /v1/engines/{id}/nodes`; their unit tests are mirrored in
/// `test/NodeJoins.test.mo`. Pure.
///
/// A join is a line whose `joined_at` is not its cycle's start: the first
/// cycle and an adoption stamp every node they open with at the start, and a
/// later join or rejoin at its own instant, which a rollover carries over. A
/// swap's outgoing node leaves at that same instant — both halves of a change
/// are stamped at once — which is what pairs it with its replacement.

import Array "mo:core/Array";
import Int64 "mo:core/Int64";
import List "mo:core/List";
import Order "mo:core/Order";
import Principal "mo:core/Principal";
import Set "mo:core/Set";

import Types "./Types";

module {

	/// How long a join counts as recent, and a swapped-out node stays listed:
	/// a day, the backend's `NEW_NODE_SYNC_CEILING_SECS` and
	/// `REPLACED_NODE_VISIBLE_SECS`. Only a ceiling for the console, which
	/// keeps a node in view until it has caught up with its peers.
	public let WINDOW : Types.Timestamp = 86_400_000_000_000;

	/// The most members, and the most replaced nodes, one `getEngineNodes`
	/// answers. An engine runs far fewer, and one swap at a time leaves far
	/// fewer replaced in a day; this only bounds the reply.
	public let MAX_LISTED = 100;

	/// A join the billing cycles record: the node, when, and the node that
	/// left the subnet at that instant, if one did.
	public type Join = {
		node_id : Principal;
		joined_at : Types.Timestamp;
		replaced : ?Principal;
	};

	public type Replacement = {
		node_id : Principal;
		replaced_by : Principal;
		left_at : Types.Timestamp;
	};

	/// What the engine's recent joins still say about its nodes.
	public type Changes = {
		/// Members that joined in the window, each with when.
		joined : [(Principal, Types.Timestamp)];
		/// Swapped-out nodes still worth listing.
		replaced : [Replacement];
	};

	/// The joins recorded in `cycles` at or after `since`, each once.
	///
	/// Only the open cycle and those closed at or after `since` are read: a
	/// rollover carries a joiner into the next cycle but drops an outgoing
	/// node whose guarantee is paid, so a swap made shortly before it pairs
	/// only off the closed cycle. A join carried over is listed once.
	public func joins(cycles : [Types.BillingCycle], since : Types.Timestamp) : [Join] {
		let read = Array.filter<Types.BillingCycle>(
			cycles,
			func(cycle) = switch (cycle.closed_at) {
				case null true;
				case (?closed) closed >= since;
			}
		);
		let found = List.empty<(Principal, Types.Timestamp)>();
		for (cycle in read.vals()) {
			for (line in cycle.nodes.vals()) {
				if (line.joined_at != cycle.started_at and line.joined_at >= since) {
					List.add(found, (line.node.node_id, line.joined_at));
				};
			};
		};
		let sorted = Array.sort<(Principal, Types.Timestamp)>(List.toArray(found), compareJoin);
		let out = List.empty<Join>();
		var last : ?(Principal, Types.Timestamp) = null;
		for ((nodeId, joinedAt) in sorted.vals()) {
			let same = switch (last) {
				case (?(id, at)) Principal.equal(id, nodeId) and at == joinedAt;
				case null false;
			};
			if (not same) {
				List.add(out, { node_id = nodeId; joined_at = joinedAt; replaced = leftAt(read, joinedAt, nodeId) });
			};
			last := ?(nodeId, joinedAt);
		};
		List.toArray(out);
	};

	/// The node that left the subnet at `at`, other than `joiner`, on any line
	/// of `cycles`. The first one, as the backend pairs them: every change
	/// swaps at most one node for one (an owner's, by `NodeChanges.shape`; the
	/// backend's scaling and each class-migration step, by construction), so
	/// two departures never share a join's instant.
	func leftAt(cycles : [Types.BillingCycle], at : Types.Timestamp, joiner : Principal) : ?Principal {
		for (cycle in cycles.vals()) {
			for (line in cycle.nodes.vals()) {
				if (line.left_at == ?at and not Principal.equal(line.node.node_id, joiner)) {
					return ?line.node.node_id;
				};
			};
		};
		null;
	};

	func compareJoin(a : (Principal, Types.Timestamp), b : (Principal, Types.Timestamp)) : Order.Order {
		switch (Principal.compare(a.0, b.0)) {
			case (#equal) Int64.compare(a.1, b.1);
			case other other;
		};
	};

	/// Read the engine's recent `joins` against its current `members` at
	/// `now`.
	///
	/// Only a node's latest join counts: a node that left and joined again
	/// has a newer join, and the older one describes a swap since undone —
	/// A→B, then B→C, then C→B must list C as replaced by B, not A as well. A
	/// replacement that is no longer a member has nothing left to wait for,
	/// so its swap lists nothing; neither does a swapped-out node that is a
	/// member again.
	public func recent(joins : [Join], members : [Principal], now : Types.Timestamp) : Changes {
		let isMember = Set.fromIter(members.vals(), Principal.compare);
		let newestFirst = Array.sort<Join>(joins, func(a, b) = Int64.compare(b.joined_at, a.joined_at));
		let since = now - WINDOW;
		let seen = Set.empty<Principal>();
		let joined = List.empty<(Principal, Types.Timestamp)>();
		let replaced = List.empty<Replacement>();
		label rows for (join in newestFirst.vals()) {
			if (Set.contains(seen, Principal.compare, join.node_id)) continue rows;
			Set.add(seen, Principal.compare, join.node_id);
			if (not Set.contains(isMember, Principal.compare, join.node_id)) continue rows;

			if (join.joined_at <= since) continue rows;
			List.add(joined, (join.node_id, join.joined_at));

			let ?outgoing = join.replaced else continue rows;
			if (Set.contains(isMember, Principal.compare, outgoing)) continue rows;
			if (List.any<Replacement>(replaced, func(r) = Principal.equal(r.node_id, outgoing))) continue rows;
			List.add(replaced, { node_id = outgoing; replaced_by = join.node_id; left_at = join.joined_at });
		};
		{ joined = List.toArray(joined); replaced = List.toArray(replaced) };
	};
};
