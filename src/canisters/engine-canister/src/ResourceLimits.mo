/// Per-engine subnet state limits, sized off the engine's smallest node:
/// state has to fit in every replica, not just the roomiest one.
///
/// - `maximum_state_delta`: a third of that node's RAM
/// - `maximum_state_size`: a fifth of that node's NVMe
///
/// An engine of dense (`#type4_5`) nodes only keeps the protocol defaults.
///
/// NOTE: mirrors `src/backend/src/services/subnet_resource_limits.rs`, which
/// sizes the subnets the backend creates; this one sizes the subnets the
/// canister builds from a funded quote (`Lifecycle.build`) and the ones a
/// platform admin resizes (`setSubnetResourceLimits`). Change one, change
/// the other.

import Types "./Types";

module {

	let GIB : Nat64 = 1_073_741_824;

	/// The state limit a subnet record that sets none (or sets `0`) gets:
	/// the replica's `SUBNET_MEMORY_CAPACITY`.
	public let PROTOCOL_MAXIMUM_STATE_SIZE : Nat64 = 2_199_023_255_552; // 2 TiB

	/// A subnet's state limit in bytes from its record's
	/// `maximum_state_size`, the protocol default in place of `0`.
	public func stateCapacity(maximumStateSize : Nat64) : Nat64 {
		if (maximumStateSize == 0) PROTOCOL_MAXIMUM_STATE_SIZE else maximumStateSize;
	};

	/// RAM and NVMe in GiB each node type carries. Plain `#type4` reads as
	/// hperf, as the backend maps it. Dense has none: it has the headroom to
	/// keep the protocol defaults.
	func hardware(nodeType : Types.NodeType) : ?{ ram : Nat64; nvme : Nat64 } {
		switch (nodeType) {
			case (#type4_1) ?{ ram = 8; nvme = 300 };
			case (#type4_2) ?{ ram = 32; nvme = 500 };
			case (#type4_3) ?{ ram = 64; nvme = 1024 };
			case (#type4_4 or #type4) ?{ ram = 128; nvme = 2048 };
			case (#type4_5) null;
		};
	};

	/// The limits for a subnet of `nodeTypes`, or `null` to keep the protocol
	/// defaults: no nodes, or dense ones only.
	public func forNodeTypes(nodeTypes : [Types.NodeType]) : ?Types.ResourceLimits {
		var smallest : ?{ ram : Nat64; nvme : Nat64 } = null;
		for (nodeType in nodeTypes.vals()) {
			switch (hardware(nodeType), smallest) {
				case (null, _) ();
				case (?h, null) smallest := ?h;
				case (?h, ?s) if (h.ram < s.ram) smallest := ?h;
			};
		};
		let ?s = smallest else return null;
		?{
			maximum_state_size = ?(s.nvme * GIB / 5);
			maximum_state_delta = ?(s.ram * GIB / 3);
		};
	};

	/// [forNodeTypes] for an existing subnet, where `0` puts a limit back to
	/// the protocol default.
	public func forSubnet(nodeTypes : [Types.NodeType]) : Types.ResourceLimits {
		switch (forNodeTypes(nodeTypes)) {
			case (?limits) limits;
			case null ({ maximum_state_size = ?0; maximum_state_delta = ?0 });
		};
	};

};
