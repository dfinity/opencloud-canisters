/// Pins `ResourceLimits.forNodeTypes` to the backend's
/// `subnet_resource_limits::for_node_sizes`: the same figures, so an engine
/// gets the same limits whichever side builds its subnet.
///
/// Driven by the backend integration test
/// `engine_canister_resource_limits_rules_tests` through `moc -r`; not part
/// of the canister build.

import Debug "mo:core/Debug";

import ResourceLimits "../src/ResourceLimits";
import Types "../src/Types";

func limits(delta : Nat64, size : Nat64) : ?Types.ResourceLimits = ?{
	maximum_state_size = ?size;
	maximum_state_delta = ?delta;
};

// Each class: a third of its RAM, a fifth of its NVMe.
assert ResourceLimits.forNodeTypes([#type4_1]) == limits(2_863_311_530, 64_424_509_440);
assert ResourceLimits.forNodeTypes([#type4_2]) == limits(11_453_246_122, 107_374_182_400);
assert ResourceLimits.forNodeTypes([#type4_3]) == limits(22_906_492_245, 219_902_325_555);
assert ResourceLimits.forNodeTypes([#type4_4]) == limits(45_812_984_490, 439_804_651_110);
// Plain type4 reads as hperf.
assert ResourceLimits.forNodeTypes([#type4]) == ResourceLimits.forNodeTypes([#type4_4]);

// No nodes, or dense ones only: the protocol defaults.
assert ResourceLimits.forNodeTypes([]) == null;
assert ResourceLimits.forNodeTypes([#type4_5, #type4_5]) == null;

// The smallest node wins, in any order, and dense does not mask it.
let nano = ResourceLimits.forNodeTypes([#type4_1]);
assert ResourceLimits.forNodeTypes([#type4_4, #type4_1, #type4_3]) == nano;
assert ResourceLimits.forNodeTypes([#type4_1, #type4_3, #type4_4]) == nano;
let std = ResourceLimits.forNodeTypes([#type4_2]);
assert ResourceLimits.forNodeTypes([#type4_5, #type4_2]) == std;
assert ResourceLimits.forNodeTypes([#type4_2, #type4_5]) == std;

// An existing subnet gets the same limits, or 0 (the protocol defaults) where
// a new one keeps them.
assert ?ResourceLimits.forSubnet([#type4_5, #type4_1, #type4_2]) == nano;
let defaults : Types.ResourceLimits = { maximum_state_size = ?0; maximum_state_delta = ?0 };
assert ResourceLimits.forSubnet([#type4_5]) == defaults;
assert ResourceLimits.forSubnet([]) == defaults;

// A record's state limit as the replica reads it: `0` is the protocol's 2 TiB.
assert ResourceLimits.stateCapacity(0) == 2_199_023_255_552;
assert ResourceLimits.stateCapacity(32_212_254_720) == 32_212_254_720;

Debug.print("ENGINE CANISTER RESOURCE LIMITS OK");
