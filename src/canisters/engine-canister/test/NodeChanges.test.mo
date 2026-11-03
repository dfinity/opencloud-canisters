/// Pins `NodeChanges`, the rules an owner's `changeEngineNodes` passes on top
/// of the managed change's own. They were the backend's
/// `validate_membership_change` while only the backend could change nodes,
/// so the cases below are that function's unit tests, case for case: an
/// owner calling the canister must be refused exactly what the backend
/// refused.
///
/// Driven by the backend integration test `engine_canister_node_changes_tests`
/// through `moc -r`; not part of the canister build.

import Debug "mo:core/Debug";
import Text "mo:core/Text";

import NodeChanges "../src/NodeChanges";
import Types "../src/Types";

func ok(r : Types.Result<()>) : Bool = switch r { case (#ok()) true; case (#err _) false };

func refusedWith(r : Types.Result<()>, part : Text) : Bool {
	switch r {
		case (#err(#BadRequest message)) Text.contains(message, #text part);
		case _ false;
	};
};

// --- shape: add one, remove one, or swap one for one ---
do {
	assert ok(NodeChanges.shape(1, 0));
	assert ok(NodeChanges.shape(0, 1));
	assert ok(NodeChanges.shape(1, 1));
	assert refusedWith(NodeChanges.shape(0, 0), "no membership change");
	assert refusedWith(NodeChanges.shape(2, 0), "at most one node");
	assert refusedWith(NodeChanges.shape(0, 2), "at most one node");
	assert refusedWith(NodeChanges.shape(2, 1), "at most one node");
};

// --- limits: every shape the product offers passes at every size it runs ---
do {
	var size = 4;
	while (size <= 28) {
		assert ok(NodeChanges.limits(size, 1, 0));
		assert ok(NodeChanges.limits(size, 0, 1));
		assert ok(NodeChanges.limits(size, 1, 1));
		size += 1;
	};
};

// --- limits: the backend's 2f+1 cases ---
do {
	// 13 nodes: f = 4, so 9 replicas keep progress and 4 may go.
	assert ok(NodeChanges.limits(13, 4, 0));
	assert refusedWith(NodeChanges.limits(13, 5, 0), "at most 4 of this engine's 13 nodes");
	assert refusedWith(NodeChanges.limits(13, 5, 0), "to keep 9 replicas");
	assert ok(NodeChanges.limits(13, 0, 4));
	assert ok(NodeChanges.limits(13, 4, 4));
	assert ok(NodeChanges.limits(13, 4, 6));
	// 9 with state, 16 after: 11 needed.
	assert refusedWith(NodeChanges.limits(13, 4, 7), "needs 11 replicas with state, but only 9 have it");
	assert ok(NodeChanges.limits(13, 0, 8));
	assert not ok(NodeChanges.limits(13, 0, 9));
	// The removal is judged first.
	assert refusedWith(NodeChanges.limits(13, 10, 0), "may be removed at once");

	assert ok(NodeChanges.limits(4, 1, 0));
	assert refusedWith(NodeChanges.limits(4, 2, 0), "at most 1 of this engine's 4 nodes");
	assert ok(NodeChanges.limits(28, 9, 0));
	assert ok(NodeChanges.limits(7, 2, 0));
	assert not ok(NodeChanges.limits(7, 3, 0));
};

// --- classes: plain #type4 ranks with #type4_4 ---
do {
	assert NodeChanges.rank(#type4_1) < NodeChanges.rank(#type4_2);
	assert NodeChanges.rank(#type4_2) < NodeChanges.rank(#type4_3);
	assert NodeChanges.rank(#type4_3) < NodeChanges.rank(#type4_4);
	assert NodeChanges.rank(#type4_4) < NodeChanges.rank(#type4_5);
	assert NodeChanges.rank(#type4) == NodeChanges.rank(#type4_4);

	assert NodeChanges.slowest([]) == null;
	assert NodeChanges.slowest([#type4_3, #type4_1, #type4_5]) == ?#type4_1;
	assert NodeChanges.slowest([#type4_4, #type4_3]) == ?#type4_3;
};

// --- a plain add matches the slowest member exactly ---
do {
	assert ok(NodeChanges.joiningClass(#type4_2, #type4_2, false));
	assert ok(NodeChanges.joiningClass(#type4, #type4_4, false));
	assert refusedWith(NodeChanges.joiningClass(#type4_3, #type4_2, false), "same class as this engine's slowest node");
	assert refusedWith(NodeChanges.joiningClass(#type4_1, #type4_2, false), "same class as this engine's slowest node");
};

// --- a swap matches the node it replaces, or moves up ---
do {
	assert ok(NodeChanges.joiningClass(#type4_2, #type4_2, true));
	assert ok(NodeChanges.joiningClass(#type4_5, #type4_2, true));
	assert ok(NodeChanges.joiningClass(#type4_4, #type4, true));
	assert refusedWith(NodeChanges.joiningClass(#type4_1, #type4_2, true), "the node it replaces, or a more powerful one");
};

Debug.print("NODE CHANGES OK");
