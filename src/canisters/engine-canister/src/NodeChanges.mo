/// The rules an owner's node change passes on top of the managed change's own
/// (`validateManagedMembership` in `main.mo`): the shapes the product offers,
/// the class a joining node must have, and the replicas the subnet keeps
/// making progress with. Ported from the backend's
/// `validate_membership_change`, which judged every change while only the
/// backend could make one; its unit tests are mirrored in
/// `test/NodeChanges.test.mo`. Pure.
///
/// Not here: waiting for a node that just joined to catch up before the next
/// one joins. That needs the nodes' metrics, which a canister cannot read, so
/// the console asks the backend for it before it offers an add.

import Nat "mo:core/Nat";

import Types "./Types";

module {

	/// A node type's class, slowest first: what "the same class" compares.
	/// Spelled out rather than taken from the variant order. Plain `#type4`
	/// ranks with `#type4_4`, as the backend shows those nodes as one class.
	public func rank(nodeType : Types.NodeType) : Nat {
		switch (nodeType) {
			case (#type4_1) 0;
			case (#type4_2) 1;
			case (#type4_3) 2;
			case (#type4_4 or #type4) 3;
			case (#type4_5) 4;
		};
	};

	/// Add one, remove one, or swap one for one: the shapes the product
	/// offers. A swap is count-neutral, so it never moves the engine across a
	/// fault-tolerance rung, and both halves land in one registry change.
	/// Anything larger would be a partly paid-for change if the registry
	/// change failed midway.
	public func shape(addCount : Nat, removeCount : Nat) : Types.Result<()> {
		if (addCount == 0 and removeCount == 0) return #err(#BadRequest("no membership change requested"));
		if (addCount > 1 or removeCount > 1) return #err(#BadRequest("at most one node may be added and one removed per change"));
		#ok(());
	};

	/// The subnet keeps making progress while `2f + 1` of its replicas carry
	/// state, `f = (size - 1) / 3`. A removal may take at most
	/// `size - (2f + 1)` nodes; an addition needs the nodes left with state
	/// to reach `2f + 1` of the size it ends at. Under [shape]'s one-and-one
	/// and the four-node floor this never binds; it is what keeps a wider
	/// shape from stalling a subnet should one ever be offered.
	public func limits(subnetSize : Nat, removeCount : Nat, addCount : Nat) : Types.Result<()> {
		let keep = quorum(subnetSize);
		let removable : Nat = if (subnetSize > keep) subnetSize - keep else 0;
		if (removeCount > removable) {
			return #err(#BadRequest("at most " # Nat.toText(removable) # " of this engine's " # Nat.toText(subnetSize) # " nodes may be removed at once, to keep " # Nat.toText(keep) # " replicas"));
		};
		let withState : Nat = subnetSize - removeCount;
		let needed = quorum(withState + addCount);
		if (withState < needed) {
			return #err(#BadRequest("after this change the engine needs " # Nat.toText(needed) # " replicas with state, but only " # Nat.toText(withState) # " have it"));
		};
		#ok(());
	};

	/// `2f + 1` for a subnet of `size`.
	func quorum(size : Nat) : Nat {
		let f : Nat = if (size == 0) 0 else (size - 1 : Nat) / 3;
		2 * f + 1;
	};

	/// The slowest class among `members`: consensus runs at its pace. `null`
	/// for no members.
	public func slowest(members : [Types.NodeType]) : ?Types.NodeType {
		var found : ?Types.NodeType = null;
		for (t in members.vals()) {
			switch (found) {
				case (?s) if (rank(t) < rank(s)) found := ?t;
				case null found := ?t;
			};
		};
		found;
	};

	/// Whether a node of class `joining` may join. A swap is judged against
	/// the node it replaces and may move up a class: the outgoing node's paid
	/// days are not refunded, so a swap down would only lose capacity. A plain
	/// add matches the slowest member exactly, so the set stays at one pace.
	public func joiningClass(joining : Types.NodeType, reference : Types.NodeType, swap : Bool) : Types.Result<()> {
		if (swap) {
			if (rank(joining) < rank(reference)) {
				return #err(#BadRequest("the joining node must be the same class as the node it replaces, or a more powerful one"));
			};
		} else if (rank(joining) != rank(reference)) {
			return #err(#BadRequest("the joining node must be the same class as this engine's slowest node"));
		};
		#ok(());
	};
};
