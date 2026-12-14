/// The free nodes the backend keeps out of its offers, and why, as it last
/// reported them (`setExcludedNodes`): the ones its monitoring reads down,
/// and the ones in a data center being withdrawn. The canister leaves them
/// out of `listAvailableNodes` and refuses them to a new reservation and to
/// an owner's join, so a caller who never asks the backend cannot take one
/// either.
///
/// It fails open, as the backend's reader does. A down node counts only
/// while the report is younger than [MAX_AGE_NS], so a backend that stops
/// reporting releases it rather than hiding it forever; a withdrawn one
/// counts until a report leaves it out. The report is transient: an upgrade
/// clears it until the backend's next push.

import List "mo:core/List";
import Map "mo:core/Map";
import Principal "mo:core/Principal";

import Types "./Types";

module {

	/// The backend's own `MAX_AGE`, which its push waits out after a restart
	/// (`may_replace_report`).
	public let MAX_AGE_NS : Types.Timestamp = 3_600_000_000_000;

	public class Service() {

		var reasons = Map.empty<Principal, Types.ExclusionReason>();
		var reportedAt : ?Types.Timestamp = null;

		/// Replace the report whole with `nodes`, made at `at`. A node listed
		/// with both reasons is withdrawn, the reason that never lapses.
		public func set(nodes : [Types.ExcludedNode], at : Types.Timestamp) {
			let next = Map.empty<Principal, Types.ExclusionReason>();
			for (n in nodes.vals()) {
				if (Map.get(next, Principal.compare, n.node_id) != ?#Withdrawn) {
					Map.add(next, Principal.compare, n.node_id, n.reason);
				};
			};
			reasons := next;
			reportedAt := ?at;
		};

		/// Why `node` is kept out at `now`, or `null` when it is not.
		public func reason(node : Principal, now : Types.Timestamp) : ?Types.ExclusionReason {
			switch (Map.get(reasons, Principal.compare, node)) {
				case (?#Down) if (fresh(now)) ?#Down else null;
				case other other;
			};
		};

		/// The nodes kept out at `now`, in principal order, and when the
		/// report was made.
		public func current(now : Types.Timestamp) : Types.ExcludedNodes {
			let nodes = List.empty<Types.ExcludedNode>();
			for (node_id in Map.keys(reasons)) {
				switch (reason(node_id, now)) {
					case (?r) List.add(nodes, { node_id; reason = r });
					case null ();
				};
			};
			{ nodes = List.toArray(nodes); reported_at = reportedAt };
		};

		/// The refusal for the first of `nodeIds` kept out at `now`, if any.
		public func refusal(nodeIds : [Principal], now : Types.Timestamp) : ?Types.EngineError {
			for (n in nodeIds.vals()) {
				switch (reason(n, now)) {
					case (?#Down) return ?#BadRequest("node " # Principal.toText(n) # " is down: pick another node");
					case (?#Withdrawn) return ?#BadRequest("node " # Principal.toText(n) # " is in a data center being withdrawn: pick another node");
					case null ();
				};
			};
			null;
		};

		func fresh(now : Types.Timestamp) : Bool {
			switch (reportedAt) {
				case (?at) now - at < MAX_AGE_NS;
				case null false;
			};
		};
	};
};
