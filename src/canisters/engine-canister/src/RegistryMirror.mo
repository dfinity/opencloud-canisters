/// The canister's copy of the part of the NNS registry the platform reads:
/// the node, node-operator, subnet, API boundary node and datacenter
/// records, the subnet list, the routing table's shards, the NNS subnet's id
/// and the elected replica versions. It says which nodes are free
/// (`listAvailableNodes`), serves the registry to the backend
/// (`getRegistrySubnets`, `getRegistryNodes`), the datacenters to the
/// console (`listDataCenters`), an engine's subnet and nodes to anyone
/// (`getEngineViews`, `getEngineNodes`), and a quote's node records and
/// replica version (`quoteEngine`). Each key keeps its latest value
/// only. It is kept current by replaying the registry's
/// change log (`Registry.fetchChangesSince`) from the version the copy is
/// at, so the first sync reads the whole history and every later one only
/// what changed since.
///
/// Values are kept as the registry's protobuf bytes and decoded when read,
/// so a field nobody reads yet is already there the day someone does: a
/// record family added later costs another full replay.

import Array "mo:core/Array";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";
import Set "mo:core/Set";
import Text "mo:core/Text";

import Registry "./Registry";
import ResourceLimits "./ResourceLimits";
import Types "./Types";

module {

	public type Store = {
		/// Every change up to this registry version is applied.
		var version : Nat64;
		/// The registry's latest version, as its last reply said.
		var latest : Nat64;
		values : Map.Map<Text, Registry.RegistryValue>;
	};

	/// The most nodes `listAvailableNodesPage` answers at once, and how many
	/// when it is not told: about 14 KB of Candid, so a reader that caps a
	/// reply's size (the ICP MCP connector does, near 35 KB) gets it whole.
	public let MAX_PAGE = 100;

	/// The most nodes `getRegistryNodes` answers at once: about 200 KB
	/// of Candid, so the backend reads mainnet's 2,800 nodes in three pages.
	public let MAX_NODES_PAGE = 1_000;

	public func keeps(key : Text) : Bool {
		if (key == Registry.SUBNET_LIST_KEY or key == Registry.ROOT_SUBNET_ID_KEY or key == Registry.STANDARD_ENGINE_REPLICA_VERSION_KEY) return true;
		let prefixes = [
			Registry.NODE_RECORD_KEY_PREFIX,
			Registry.NODE_OPERATOR_RECORD_KEY_PREFIX,
			Registry.SUBNET_RECORD_KEY_PREFIX,
			Registry.API_BOUNDARY_NODE_RECORD_KEY_PREFIX,
			Registry.DATA_CENTER_RECORD_KEY_PREFIX,
			Registry.CANISTER_RANGES_KEY_PREFIX,
			Registry.REPLICA_VERSION_KEY_PREFIX
		];
		for (prefix in prefixes.vals()) {
			if (Text.startsWith(key, #text(prefix))) return true;
		};
		false;
	};

	/// The node types a new engine may be built from: type4.1 to type4.5,
	/// as the backend offers them. A plain `#type4` node is priced only
	/// because the engines adopted on such nodes are billed; it is not
	/// offered.
	public func offeredType(t : ?Registry.NodeRewardType) : ?Types.NodeType {
		switch (t) {
			case (?#type4_1) ?#type4_1;
			case (?#type4_2) ?#type4_2;
			case (?#type4_3) ?#type4_3;
			case (?#type4_4) ?#type4_4;
			case (?#type4_5) ?#type4_5;
			case _ null;
		};
	};

	/// The node types the marketplace prices: [offeredType]'s, and plain
	/// `#type4`, priced only for the engines adopted on it.
	public func pricedType(t : ?Registry.NodeRewardType) : ?Types.NodeType {
		switch (t) {
			case (?#type4) ?#type4;
			case _ offeredType(t);
		};
	};

	public class Service(store : Store) {

		public func version() : Nat64 = store.version;

		public func status() : Types.RegistryCopyStatus = {
			version = store.version;
			latest = store.latest;
			caught_up = caughtUp();
		};

		/// Whether the copy held every change the registry had when it last
		/// replied. Never before the first reply: an empty copy would read as
		/// a registry with no nodes.
		public func caughtUp() : Bool = store.version > 0 and store.version >= store.latest;

		/// Apply one reply, read from version `since`. `#ok(true)` while the
		/// registry has versions past it, i.e. the next reply should be read
		/// at once. Another sync may have moved the copy while this reply was
		/// read (`runRegistrySync` runs beside the timer's): a reply it has
		/// overtaken holds nothing the copy lacks and is passed over, and one
		/// that goes further is applied whole, since each key's newest change
		/// after `since` supersedes what the copy took meanwhile.
		public func apply(since : Nat64, reply : Registry.Changes) : { #ok : Bool; #err : Text } {
			store.latest := Nat64.max(store.latest, reply.latest);
			switch (reply.reached) {
				case null {
					// A run of versions too big for one reply would leave the
					// copy here forever: say so, rather than read as caught up.
					if (reply.latest > since) {
						return #err("the registry is at version " # Nat64.toText(reply.latest) # " but returned no change past " # Nat64.toText(since));
					};
				};
				case (?reached) {
					if (reached <= since) {
						return #err("the registry returned changes up to version " # Nat64.toText(reached) # ", none past " # Nat64.toText(since));
					};
					if (reached > store.version) {
						for ((key, change) in reply.changes.vals()) {
							switch (change) {
								case (#set value) Map.add(store.values, Text.compare, key, value);
								case (#deleted _) Map.remove(store.values, Text.compare, key);
							};
						};
						store.version := reached;
						store.latest := Nat64.max(store.latest, reached);
					};
				};
			};
			#ok(store.version < store.latest);
		};

		/// The free nodes of the offered types, less those `held` says an
		/// engine holds: in no subnet the subnet list names, not an API
		/// boundary node, with an `http` address, and with an operator that
		/// names a provider. These are the backend's rules
		/// (`RegistryManager::extract_nodes`). `null` when the copy can't
		/// tell which nodes are in a subnet: a subnet list or a listed
		/// subnet's record that is missing or can't be read. Offering a node
		/// that is in a subnet would be worse than offering none.
		public func freeNodes(held : Principal -> Bool) : ?[Types.AvailableNode] {
			switch (walkFree(held, null, null)) {
				case null null;
				case (?page) ?page.nodes;
			};
		};

		/// [freeNodes] a page at a time, in the copy's key order: from the
		/// node `start` names (the first when `null`), at most `limit` nodes
		/// (`MAX_PAGE` when `null`, and never more), and `next`, the node the
		/// following page starts at while any is left. A page is read at one
		/// registry version, but the pages of one walk need not be.
		public func freeNodesPage(held : Principal -> Bool, start : ?Principal, limit : ?Nat) : ?{
			nodes : [Types.AvailableNode];
			next : ?Principal;
		} {
			let size = switch (limit) {
				case (?n) Nat.max(1, Nat.min(n, MAX_PAGE));
				case null MAX_PAGE;
			};
			walkFree(held, start, ?size);
		};

		/// The free nodes from `start`, `size` of them at most (all when
		/// `null`), and the next one past them. The node records are one run of
		/// keys, so the walk starts at the first and stops past the last.
		func walkFree(held : Principal -> Bool, start : ?Principal, size : ?Nat) : ?{
			nodes : [Types.AvailableNode];
			next : ?Principal;
		} {
			let assigned = switch (assignedNodes()) {
				case null return null;
				case (?set) set;
			};
			let from = switch (start) {
				case (?id) Registry.NODE_RECORD_KEY_PREFIX # Principal.toText(id);
				case null Registry.NODE_RECORD_KEY_PREFIX;
			};
			let out = List.empty<Types.AvailableNode>();
			label walk for ((key, value) in Map.entriesFrom(store.values, Text.compare, from)) {
				let ?idText = Text.stripStart(key, #text(Registry.NODE_RECORD_KEY_PREFIX)) else break walk;
				switch (freeNode(idText, value.value, assigned, held)) {
					case null ();
					case (?node) {
						if (?List.size(out) == size) {
							return ?{ nodes = List.toArray(out); next = ?node.node_id };
						};
						List.add(out, node);
					};
				};
			};
			?{ nodes = List.toArray(out); next = null };
		};

		/// [freeNodes]' answer for one node: the node when it is one of them,
		/// `null` when it is not — in a subnet, an API boundary node, held, of
		/// a type not offered, with no usable address or no provider — or
		/// when the copy can't tell which nodes are in a subnet.
		public func freeNodeById(nodeId : Principal, held : Principal -> Bool) : ?Types.AvailableNode {
			let assigned = switch (assignedNodes()) {
				case null return null;
				case (?set) set;
			};
			let idText = Principal.toText(nodeId);
			let ?value = Map.get(store.values, Text.compare, Registry.NODE_RECORD_KEY_PREFIX # idText) else return null;
			freeNode(idText, value.value, assigned, held);
		};

		func freeNode(idText : Text, value : Blob, assigned : Set.Set<Principal>, held : Principal -> Bool) : ?Types.AvailableNode {
			// The registry writes the key from the node's principal
			// (`make_node_record_key`), so the text always parses.
			let nodeId = Principal.fromText(idText);
			if (Set.contains(assigned, Principal.compare, nodeId)) return null;
			if (Map.containsKey(store.values, Text.compare, Registry.API_BOUNDARY_NODE_RECORD_KEY_PREFIX # idText)) return null;
			if (held(nodeId)) return null;
			describe(nodeId, value, offeredType);
		};

		/// A node as the copy has it, wherever it is, in the shape a free one
		/// is listed in: an engine's members and the nodes swapped out of it
		/// (`getEngineNodes`). `null` for a node the copy lacks, of no priced
		/// type, with no usable address, or whose operator is missing or names
		/// no provider.
		public func node(nodeId : Principal) : ?Types.AvailableNode = lookup(nodeId, pricedType);

		/// The members of `subnetIds`' subnets of the offered types, in the
		/// shape a free node is listed in (`listTakenNodes`). Subnets the copy
		/// doesn't list or can't read, and members [describe] rejects, add none.
		public func subnetNodes(subnetIds : [Principal]) : [Types.AvailableNode] {
			let out = List.empty<Types.AvailableNode>();
			for (subnetId in subnetIds.vals()) {
				let ?members = subnet(subnetId) else continue;
				for (nodeId in members.node_ids.vals()) {
					switch (lookup(nodeId, offeredType)) {
						case (?node) List.add(out, node);
						case null ();
					};
				};
			};
			List.toArray(out);
		};

		func lookup(nodeId : Principal, typed : ?Registry.NodeRewardType -> ?Types.NodeType) : ?Types.AvailableNode {
			let ?value = Map.get(store.values, Text.compare, Registry.NODE_RECORD_KEY_PREFIX # Principal.toText(nodeId)) else return null;
			describe(nodeId, value.value, typed);
		};

		/// A node record in the shape a node is listed in, when `typed` takes
		/// its type: `null` with no usable address, or an operator that is
		/// missing or names no provider.
		func describe(nodeId : Principal, value : Blob, typed : ?Registry.NodeRewardType -> ?Types.NodeType) : ?Types.AvailableNode {
			let #ok(record) = Registry.decodeNodeRecord(value) else return null;
			let ?nodeType = typed(record.node_reward_type) else return null;
			let ?http = record.http else return null;
			if (not usableAddress(http.ip_addr)) return null;
			let ?operatorId = record.node_operator_id else return null;
			let ?operatorValue = Map.get(store.values, Text.compare, Registry.NODE_OPERATOR_RECORD_KEY_PREFIX # Principal.toText(operatorId)) else return null;
			let #ok(operator) = Registry.decodeNodeOperatorRecord(operatorValue.value) else return null;
			let ?provider = operator.node_provider_principal_id else return null;
			?{
				node_id = nodeId;
				node_type = nodeType;
				operator = operatorId;
				provider;
				dc = if (operator.dc_id == "") null else ?operator.dc_id;
				ip_address = http.ip_addr;
				sev_enabled = record.chip_id != null;
				ipv4_address = switch (record.public_ipv4_config) {
					case (?config) if (config.ip_addr == "") null else ?config.ip_addr;
					case null null;
				};
			};
		};

		/// What the copy records of a node as far as its price goes
		/// (`previewFunding`): its type, and its operator's provider and
		/// datacenter. `#err` on what `reserveNodes` refuses off the registry:
		/// a node the copy lacks, of no priced type, with no operator, or whose
		/// operator is missing or names no provider.
		public func registryNode(nodeId : Principal) : { #ok : Types.RegistryNode; #err : Text } {
			let idText = Principal.toText(nodeId);
			let ?value = Map.get(store.values, Text.compare, Registry.NODE_RECORD_KEY_PREFIX # idText) else return #err("node " # idText # ": not in the registry");
			let #ok(record) = Registry.decodeNodeRecord(value.value) else return #err("node " # idText # ": its record can't be read");
			let ?nodeType = pricedType(record.node_reward_type) else return #err("node " # idText # " has no priceable node_reward_type");
			let ?operatorId = record.node_operator_id else return #err("node " # idText # " has no node_operator_id");
			let operatorText = Principal.toText(operatorId);
			let ?operatorValue = Map.get(store.values, Text.compare, Registry.NODE_OPERATOR_RECORD_KEY_PREFIX # operatorText) else return #err("node operator " # operatorText # ": not in the registry");
			let #ok(operator) = Registry.decodeNodeOperatorRecord(operatorValue.value) else return #err("node operator " # operatorText # ": its record can't be read");
			let ?provider = operator.node_provider_principal_id else return #err("node operator " # operatorText # " has no provider");
			#ok({
				node_id = nodeId;
				provider;
				node_type = nodeType;
				dc = if (operator.dc_id == "") null else ?operator.dc_id;
			});
		};

		/// Whether the copy holds the record a new engine on `versionId`
		/// needs, the standard engine version's for `""`
		/// (`Registry.fetchReplicaVersion`).
		public func holdsReplicaVersion(versionId : Text) : Bool = Map.containsKey(store.values, Text.compare, Registry.replicaVersionKey(versionId));

		/// The replica version the NNS subnet runs, as the copy has it
		/// (`Registry.fetchNnsReplicaVersion`): the subnet `nns_subnet_id`
		/// names, then that subnet record's `replica_version_id`. `null` when
		/// either is missing or can't be read, or the record names none.
		public func nnsReplicaVersion() : ?Text {
			let ?idValue = Map.get(store.values, Text.compare, Registry.ROOT_SUBNET_ID_KEY) else return null;
			let #ok(nnsSubnet) = Registry.decodeSubnetId(idValue.value) else return null;
			let ?recordValue = Map.get(store.values, Text.compare, Registry.SUBNET_RECORD_KEY_PREFIX # Principal.toText(nnsSubnet)) else return null;
			let #ok(version) = Registry.decodeSubnetReplicaVersion(recordValue.value) else return null;
			if (version == "") null else ?version;
		};

		/// The subnet `subnetId` as an engine's view answers it
		/// (`getEngineViews`): its members, its replica version, whether it
		/// is halted and its state limit. `null` when the subnet list does not name it, or the
		/// list or its record is missing or can't be read.
		public func subnet(subnetId : Principal) : ?Types.EngineSubnet {
			let #ok(listed) = subnetList() else return null;
			if (not Array.any<Principal>(listed, func(id) = Principal.equal(id, subnetId))) return null;
			let ?value = Map.get(store.values, Text.compare, Registry.SUBNET_RECORD_KEY_PREFIX # Principal.toText(subnetId)) else return null;
			let #ok(record) = Registry.decodeSubnetRecord(value.value) else return null;
			?{
				node_ids = record.membership;
				replica_version = record.replica_version_id;
				halted = record.is_halted;
				maximum_state_size = ?ResourceLimits.stateCapacity(record.maximum_state_size);
			};
		};

		/// Every subnet the subnet list names, with its routing-table ranges,
		/// every datacenter, and the NNS subnet. `#err` when the subnet list,
		/// a routing-table shard or the NNS subnet's id can't be read: a view
		/// built without them would say a subnet has no nodes or no
		/// canisters. A listed subnet whose record is missing or can't be
		/// read is left out, and so is a datacenter record that can't be
		/// read, as the backend's own registry leaves them out.
		public func subnets() : { #ok : Types.RegistrySubnets; #err : Text } {
			let subnetIds = switch (subnetList()) {
				case (#ok ids) ids;
				case (#err e) return #err(e);
			};
			let ranges = Map.empty<Principal, List.List<Types.CanisterIdRange>>();
			label shards for ((key, value) in Map.entriesFrom(store.values, Text.compare, Registry.CANISTER_RANGES_KEY_PREFIX)) {
				if (not Text.startsWith(key, #text(Registry.CANISTER_RANGES_KEY_PREFIX))) break shards;
				let #ok(entries) = Registry.decodeRoutingTable(value.value) else return #err("the routing table shard " # key # " can't be read");
				for (entry in entries.vals()) {
					let onSubnet = switch (Map.get(ranges, Principal.compare, entry.subnet_id)) {
						case (?list) list;
						case null {
							let list = List.empty<Types.CanisterIdRange>();
							Map.add(ranges, Principal.compare, entry.subnet_id, list);
							list;
						};
					};
					List.add(onSubnet, { start = entry.start; end = entry.end });
				};
			};
			let subnets = List.empty<Types.RegistrySubnet>();
			for (subnetId in subnetIds.vals()) {
				switch (Map.get(store.values, Text.compare, Registry.SUBNET_RECORD_KEY_PREFIX # Principal.toText(subnetId))) {
					case null ();
					case (?recordValue) switch (Registry.decodeSubnetRecord(recordValue.value)) {
						case (#err _) ();
						case (#ok record) List.add(
							subnets,
							{
								subnet_id = subnetId;
								subnet_type = record.subnet_type;
								replica_version = record.replica_version_id;
								node_ids = record.membership;
								admins = record.subnet_admins;
								halted = record.is_halted;
								canister_ranges = switch (Map.get(ranges, Principal.compare, subnetId)) {
									case (?list) List.toArray(list);
									case null [];
								};
							}
						);
					};
				};
			};
			let dataCenters = List.empty<Types.RegistryDataCenter>();
			label dcs for ((key, value) in Map.entriesFrom(store.values, Text.compare, Registry.DATA_CENTER_RECORD_KEY_PREFIX)) {
				if (not Text.startsWith(key, #text(Registry.DATA_CENTER_RECORD_KEY_PREFIX))) break dcs;
				switch (Registry.decodeDataCenterRecord(value.value)) {
					case (#ok record) List.add(dataCenters, record);
					case (#err _) ();
				};
			};
			let nnsSubnetId = switch (Map.get(store.values, Text.compare, Registry.ROOT_SUBNET_ID_KEY)) {
				case null null;
				case (?value) switch (Registry.decodeSubnetId(value.value)) {
					case (#ok id) ?id;
					case (#err _) return #err("the NNS subnet's id can't be read");
				};
			};
			#ok({
				registry_version = store.version;
				nns_subnet_id = nnsSubnetId;
				subnets = List.toArray(subnets);
				data_centers = List.toArray(dataCenters);
			});
		};

		/// The datacenters some node is in, by id: the one its operator names,
		/// for every node [nodesPage] lists. These are the rules of the
		/// backend's `GET /v1/datacenters`, which this replaces: a datacenter
		/// record no such node's operator names is left out (mainnet keeps
		/// records of datacenters that have none), and so is one that is
		/// missing or can't be read. Needs no subnet list.
		public func dataCenters() : [Types.RegistryDataCenter] {
			// Many nodes share an operator: each is read once.
			let operators = Set.empty<Principal>();
			let ids = Set.empty<Text>();
			label walk for ((key, value) in Map.entriesFrom(store.values, Text.compare, Registry.NODE_RECORD_KEY_PREFIX)) {
				if (not Text.startsWith(key, #text(Registry.NODE_RECORD_KEY_PREFIX))) break walk;
				let #ok(record) = Registry.decodeNodeRecord(value.value) else continue walk;
				let ?http = record.http else continue walk;
				if (not usableAddress(http.ip_addr)) continue walk;
				let ?operatorId = record.node_operator_id else continue walk;
				if (Set.contains(operators, Principal.compare, operatorId)) continue walk;
				Set.add(operators, Principal.compare, operatorId);
				let ?operatorValue = Map.get(store.values, Text.compare, Registry.NODE_OPERATOR_RECORD_KEY_PREFIX # Principal.toText(operatorId)) else continue walk;
				let #ok(operator) = Registry.decodeNodeOperatorRecord(operatorValue.value) else continue walk;
				if (operator.dc_id != "") Set.add(ids, Text.compare, operator.dc_id);
			};
			let out = List.empty<Types.RegistryDataCenter>();
			for (id in Set.values(ids)) {
				let ?value = Map.get(store.values, Text.compare, Registry.DATA_CENTER_RECORD_KEY_PREFIX # id) else continue;
				switch (Registry.decodeDataCenterRecord(value.value)) {
					case (#ok record) List.add(out, record);
					case (#err _) ();
				};
			};
			List.toArray(out);
		};

		/// Every node with a usable `http` address, a page at a time in the
		/// copy's key order, as [freeNodesPage] pages them: from the node
		/// `start` names, at most `limit` nodes (`MAX_PAGE` when `null`, and
		/// never more than `MAX_NODES_PAGE`), and `next`. Each with its
		/// operator's provider and datacenter, and the subnet it is in. `#err`
		/// when the subnet list can't be read: no node could say which subnet
		/// it is in.
		public func nodesPage(start : ?Principal, limit : ?Nat) : {
			#ok : { nodes : [Types.RegistryNodeInfo]; next : ?Principal };
			#err : Text;
		} {
			let size = switch (limit) {
				case (?n) Nat.max(1, Nat.min(n, MAX_NODES_PAGE));
				case null MAX_PAGE;
			};
			let subnetOf = switch (nodeSubnets()) {
				case (#ok map) map;
				case (#err e) return #err(e);
			};
			// Read once a page: many nodes share an operator.
			let operators = Map.empty<Principal, ?Registry.NodeOperatorRecord>();
			let operatorOf = func(id : Principal) : ?Registry.NodeOperatorRecord {
				switch (Map.get(operators, Principal.compare, id)) {
					case (?known) known;
					case null {
						let record = switch (Map.get(store.values, Text.compare, Registry.NODE_OPERATOR_RECORD_KEY_PREFIX # Principal.toText(id))) {
							case null null;
							case (?value) switch (Registry.decodeNodeOperatorRecord(value.value)) {
								case (#ok r) ?r;
								case (#err _) null;
							};
						};
						Map.add(operators, Principal.compare, id, record);
						record;
					};
				};
			};
			let from = switch (start) {
				case (?id) Registry.NODE_RECORD_KEY_PREFIX # Principal.toText(id);
				case null Registry.NODE_RECORD_KEY_PREFIX;
			};
			let out = List.empty<Types.RegistryNodeInfo>();
			label walk for ((key, value) in Map.entriesFrom(store.values, Text.compare, from)) {
				let ?idText = Text.stripStart(key, #text(Registry.NODE_RECORD_KEY_PREFIX)) else break walk;
				let #ok(record) = Registry.decodeNodeRecord(value.value) else continue walk;
				let ?http = record.http else continue walk;
				if (not usableAddress(http.ip_addr)) continue walk;
				let nodeId = Principal.fromText(idText);
				if (List.size(out) == size) return #ok({ nodes = List.toArray(out); next = ?nodeId });
				let operator = switch (record.node_operator_id) {
					case (?id) operatorOf(id);
					case null null;
				};
				List.add(
					out,
					{
						node_id = nodeId;
						node_reward_type = switch (record.node_reward_type) {
							case (?t) t;
							case null #unspecified;
						};
						operator = record.node_operator_id;
						provider = switch (operator) {
							case (?o) o.node_provider_principal_id;
							case null null;
						};
						dc = switch (operator) {
							case (?o) if (o.dc_id == "") null else ?o.dc_id;
							case null null;
						};
						ip_address = http.ip_addr;
						domain = record.domain;
						sev_enabled = record.chip_id != null;
						api_boundary_node = Map.containsKey(store.values, Text.compare, Registry.API_BOUNDARY_NODE_RECORD_KEY_PREFIX # idText);
						subnet = Map.get(subnetOf, Principal.compare, nodeId);
					}
				);
			};
			#ok({ nodes = List.toArray(out); next = null });
		};

		func subnetList() : { #ok : [Principal]; #err : Text } {
			let ?listValue = Map.get(store.values, Text.compare, Registry.SUBNET_LIST_KEY) else return #err("the copy has no subnet list");
			switch (Registry.decodeSubnetList(listValue.value)) {
				case (#ok ids) #ok(ids);
				case (#err _) #err("the subnet list can't be read");
			};
		};

		/// The subnet each node of a listed subnet is in. A listed subnet
		/// whose record is missing or can't be read counts as having none.
		func nodeSubnets() : { #ok : Map.Map<Principal, Principal>; #err : Text } {
			let subnetIds = switch (subnetList()) {
				case (#ok ids) ids;
				case (#err e) return #err(e);
			};
			let out = Map.empty<Principal, Principal>();
			for (subnetId in subnetIds.vals()) {
				let ?recordValue = Map.get(store.values, Text.compare, Registry.SUBNET_RECORD_KEY_PREFIX # Principal.toText(subnetId)) else continue;
				let #ok(members) = Registry.decodeSubnetMembership(recordValue.value) else continue;
				for (nodeId in members.vals()) Map.add(out, Principal.compare, nodeId, subnetId);
			};
			#ok(out);
		};

		/// Every node of every subnet the subnet list names. `null` when the
		/// copy can't tell: the list, or a listed subnet's record, missing or
		/// unreadable.
		public func assignedNodes() : ?Set.Set<Principal> {
			let ?listValue = Map.get(store.values, Text.compare, Registry.SUBNET_LIST_KEY) else return null;
			let #ok(subnets) = Registry.decodeSubnetList(listValue.value) else return null;
			let assigned = Set.empty<Principal>();
			for (subnetId in subnets.vals()) {
				let ?recordValue = Map.get(store.values, Text.compare, Registry.SUBNET_RECORD_KEY_PREFIX # Principal.toText(subnetId)) else return null;
				let #ok(members) = Registry.decodeSubnetMembership(recordValue.value) else return null;
				for (nodeId in members.vals()) Set.add(assigned, Principal.compare, nodeId);
			};
			?assigned;
		};
	};

	/// The backend drops a node whose address is empty or unspecified.
	func usableAddress(ip : Text) : Bool = ip != "" and ip != "::" and ip != "0.0.0.0";
};
