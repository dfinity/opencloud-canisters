/// Pins the registry copy (`RegistryMirror.mo`) and the `get_changes_since`
/// reply it is fed from (`Registry.decodeGetChangesSinceResponse`): which
/// keys are kept, how far a reply moves the copy, when the copy counts as
/// caught up, and which nodes it calls free. Also pins reading the NNS
/// subnet's replica version: the subnet `nns_subnet_id` names, then that
/// subnet record's `replica_version_id`. The bytes are written here from
/// the protos, so this pins the canister's reading of them; the PocketIC test
/// `the_registry_copy_offers_the_nodes_the_backend_offers` holds that reading
/// to the real registry. Driven by the backend integration test
/// `engine_canister_registry_mirror_rules_tests` through `moc -r`; not part of
/// the canister build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Set "mo:core/Set";
import Sha256 "mo:sha2/Sha256";
import Text "mo:core/Text";

import Protobuf "../src/Protobuf";
import Registry "../src/Registry";
import RegistryMirror "../src/RegistryMirror";
import Types "../src/Types";

func message(fields : [[Nat8]]) : Blob = Array.toBlob(Array.flatten(fields));
func bytes(field : Nat64, value : Blob) : [Nat8] = Protobuf.bytesField(field, value);
func text(field : Nat64, value : Text) : [Nat8] = bytes(field, Text.encodeUtf8(value));
func varint(field : Nat64, value : Nat64) : [Nat8] = Protobuf.varintField(field, value);
func principal(field : Nat64, p : Principal) : [Nat8] = bytes(field, Principal.toBlob(p));
func fixed32(field : Nat64, value : Nat32) : [Nat8] = Protobuf.fixed32Field(field, value);
// A `types.v1.CanisterId` or `SubnetId`: principal_id 1, a `PrincipalId`
// with the principal in raw 1.
func idMessage(field : Nat64, p : Principal) : [Nat8] = bytes(field, message([bytes(1, message([principal(1, p)]))]));

// `HighCapacityRegistryValue`: value 1, version 2, deletion_marker 3,
// large_value_chunk_keys 4, timestamp_nanoseconds 5.
func set(version : Nat64, value : Blob) : [Nat8] = bytes(2, message([bytes(1, value), varint(2, version), varint(5, 1)]));
func deleted(version : Nat64) : [Nat8] = bytes(2, message([varint(2, version), varint(3, 1)]));
func noContent(version : Nat64) : [Nat8] = bytes(2, message([varint(2, version)]));
func emptied(version : Nat64) : [Nat8] = bytes(2, message([varint(2, version), varint(3, 0)]));
// `LargeValueChunkKeys`: chunk_content_sha256s 1.
func chunked(version : Nat64) : [Nat8] = bytes(2, message([varint(2, version), bytes(4, message([bytes(1, "h1"), bytes(1, "h2")]))]));

// `HighCapacityRegistryDelta`: key 1, values 2.
func delta(key : Text, values : [[Nat8]]) : [Nat8] = bytes(3, message(Array.concat([text(1, key)], values)));

// `HighCapacityRegistryGetChangesSinceResponse`: error 1, version 2, deltas 3.
func reply(latest : Nat64, deltas : [[Nat8]]) : Blob = message(Array.concat([varint(2, latest)], deltas));

func decoded(r : Blob) : Registry.Reply {
	switch (Registry.decodeGetChangesSinceResponse(r, RegistryMirror.keeps)) {
		case (#ok changes) changes;
		case (#err e) Runtime.trap("decode failed: " # debug_show (e));
	};
};

// From bytes, so each is a valid principal whatever its text.
let n1 = Principal.fromBlob("\01\01");
let n2 = Principal.fromBlob("\01\02");
let n3 = Principal.fromBlob("\01\03");
let n4 = Principal.fromBlob("\01\04");
let n5 = Principal.fromBlob("\01\05");
let operator = Principal.fromBlob("\02\01");
let provider = Principal.fromBlob("\03\01");
let subnet = Principal.fromBlob("\04\01");

let nodeKey = func(p : Principal) : Text = Registry.NODE_RECORD_KEY_PREFIX # Principal.toText(p);

// `NodeRecord`: http 6 (`ConnectionEndpoint`: ip_addr 1, port 2),
// node_operator_id 15, chip_id 16, public_ipv4_config 18
// (`IPv4InterfaceConfig`: ip_addr 1, gateway_ip_addr 2, prefix_length 3),
// node_reward_type 20 (type4.1 is 8, type4.5 is 12, type4 is 7).
func ipv4NodeRecord(rewardType : Nat64, ip : Text, sev : Bool, ipv4 : ?Text) : Blob {
	message([
		bytes(6, message([text(1, ip), varint(2, 8080)])),
		principal(15, operator),
		if (sev) bytes(16, "chip") else [],
		switch (ipv4) {
			case (?address) bytes(18, message([text(1, address), text(2, "192.0.2.1"), varint(3, 24)]));
			case null [];
		},
		varint(20, rewardType)
	]);
};

func nodeRecord(rewardType : Nat64, ip : Text, sev : Bool) : Blob = ipv4NodeRecord(rewardType, ip, sev, null);

// --- keys ---

assert RegistryMirror.keeps("subnet_list");
assert RegistryMirror.keeps(nodeKey(n1));
assert RegistryMirror.keeps("node_operator_record_x");
assert RegistryMirror.keeps("subnet_record_x");
assert RegistryMirror.keeps("api_boundary_node_x");
assert RegistryMirror.keeps("data_center_record_x");
assert RegistryMirror.keeps("canister_ranges_00000000000000000101");
assert RegistryMirror.keeps("nns_subnet_id");
assert RegistryMirror.keeps("replica_version_abc");
assert RegistryMirror.keeps("standard_engine_replica_version");
assert not RegistryMirror.keeps("routing_table");
assert not RegistryMirror.keeps("crypto_record_x");
assert not RegistryMirror.keeps("subnet_listing");

// --- a reply ---

do {
	let changes = decoded(
		reply(
			40,
			[
				// Out of order: the newest value wins, not the last.
				delta(nodeKey(n1), [set(12, "new"), set(11, "old")]),
				delta(nodeKey(n2), [set(11, "old"), set(12, "new")]),
				delta(nodeKey(n3), [deleted(12), set(11, "x")]),
				// Only a set marker deletes: no content, or an unset marker, is
				// a present, empty value.
				delta(nodeKey(n4), [noContent(13)]),
				delta(nodeKey(n5), [emptied(13)]),
				// A key nobody keeps: dropped, chunked or not, but its version
				// still moves the reply's end.
				delta("routing_table", [chunked(20), set(14, "x")])
			]
		)
	);
	assert changes.latest == 40;
	assert changes.reached == ?20;
	assert changes.changes == [
		(nodeKey(n1), #set({ value = "new"; version = 12 })),
		(nodeKey(n2), #set({ value = "new"; version = 12 })),
		(nodeKey(n3), #deleted(12)),
		(nodeKey(n4), #set({ value = ""; version = 13 })),
		(nodeKey(n5), #set({ value = ""; version = 13 }))
	];
};

// No delta: nothing past the version asked.
assert decoded(reply(40, [])) == { latest = 40; reached = null; changes = [] };

// A kept key's newest value chunked comes back as its chunks' hashes, in
// order, for `get_chunk`; an older chunked one is passed over.
assert decoded(reply(40, [delta(nodeKey(n1), [chunked(12)])])).changes == [(nodeKey(n1), #chunked({ version = 12; chunks = ["h1", "h2"] }))];
assert decoded(reply(40, [delta(nodeKey(n1), [chunked(11), set(12, "v")])])).changes == [(nodeKey(n1), #set({ value = "v"; version = 12 }))];

// Chunks read back are joined in order, each checked against its hash.
do {
	let hashes = [Sha256.fromBlob(#sha256, "ab"), Sha256.fromBlob(#sha256, "cd")];
	assert Registry.assembleChunks(hashes, ["ab", "cd"]) == #ok("abcd");
	switch (Registry.assembleChunks(hashes, ["ab", "ce"])) {
		case (#err(#Failed _)) ();
		case _ assert false;
	};
	switch (Registry.assembleChunks(hashes, ["ab"])) {
		case (#err(#Failed _)) ();
		case _ assert false;
	};
};

// The registry's error.
switch (Registry.decodeGetChangesSinceResponse(message([bytes(1, message([varint(1, 2), text(2, "bad version")]))]), RegistryMirror.keeps)) {
	case (#err(#Failed reason)) assert reason == "registry error 2: bad version";
	case _ assert false;
};

// Bytes that end inside a field.
switch (Registry.decodeGetChangesSinceResponse("\1a\05\0a", RegistryMirror.keeps)) {
	case (#err(#Failed _)) ();
	case _ assert false;
};

// --- the NNS subnet's replica version ---

// `nns_subnet_id` holds a `SubnetId`: principal_id 1, a `PrincipalId` with
// the subnet in raw 1.
assert Registry.decodeSubnetId(message([bytes(1, message([principal(1, subnet)]))])) == #ok(subnet);
switch (Registry.decodeSubnetId("")) {
	case (#err(#Failed _)) ();
	case _ assert false;
};

// `SubnetRecord`: membership 3, replica_version_id 9, dkg_interval_length 10.
assert Registry.decodeSubnetReplicaVersion(message([principal(3, n1), text(9, "nns-version"), varint(10, 499)])) == #ok("nns-version");
// An engine subnet on the standard version names none.
assert Registry.decodeSubnetReplicaVersion(message([principal(3, n1)])) == #ok("");

// --- subnets, datacenters and the routing table ---

// `SubnetRecord`: membership 3, replica_version_id 9, subnet_type 15,
// is_halted 17, subnet_admins 31 (each a `PrincipalId`, raw 1),
// resource_limits 34 (`ResourceLimits`: maximum_state_size 1); an unread
// field (dkg_interval_length 10, maximum_state_delta 2) is skipped.
assert Registry.decodeSubnetRecord(
	message([
		principal(3, n1),
		principal(3, n2),
		text(9, "v1"),
		varint(10, 499),
		varint(15, 5),
		varint(17, 1),
		bytes(31, message([principal(1, operator)])),
		bytes(34, message([varint(1, 32_212_254_720), varint(2, 2_863_311_530)]))
	])
) == #ok({
	membership = [n1, n2];
	replica_version_id = "v1";
	subnet_type = #cloud_engine;
	is_halted = true;
	subnet_admins = [operator];
	maximum_state_size = 32_212_254_720;
});
// proto3 leaves the defaults out.
assert Registry.decodeSubnetRecord("") == #ok({
	membership = [];
	replica_version_id = "";
	subnet_type = #unspecified;
	is_halted = false;
	subnet_admins = [];
	maximum_state_size = 0;
});
// Limits that set no state size leave it unset.
switch (Registry.decodeSubnetRecord(message([bytes(34, message([varint(2, 1)]))]))) {
	case (#ok r) assert r.maximum_state_size == 0;
	case _ assert false;
};
switch (Registry.decodeSubnetRecord(message([bytes(34, "\08")]))) {
	case (#err(#Failed _)) ();
	case _ assert false;
};
switch (Registry.decodeSubnetRecord(message([varint(15, 2)]))) {
	case (#ok r) assert r.subnet_type == #system_;
	case _ assert false;
};
switch (Registry.decodeSubnetRecord(message([varint(15, 9)]))) {
	case (#ok r) assert r.subnet_type == #unknown(9);
	case _ assert false;
};

// A single's bits read as the same number: every single is a double.
assert Registry.float32(0x423d81f2) == 47.37689971923828;
assert Registry.float32(0xc2f4d6bc) == -122.41940307617188;
assert Registry.float32(0) == 0.0;
assert Registry.float32(1) == 1.401298464324817e-45;
assert Registry.float32(0x7f800000) == 1.0 / 0.0;

// `DataCenterRecord`: id 1, region 2, owner 3, gps 4 (`Gps`: latitude 1,
// longitude 2, both `float`).
let zh1 = message([text(1, "zh1"), text(2, "Europe,CH,Zurich"), text(3, "Owner"), bytes(4, message([fixed32(1, 0x423d81f2), fixed32(2, 0x4108aace)]))]);
assert Registry.decodeDataCenterRecord(zh1) == #ok({
	id = "zh1";
	region = "Europe,CH,Zurich";
	owner = "Owner";
	gps = ?{ latitude = 47.37689971923828; longitude = 8.54170036315918 };
});
assert Registry.decodeDataCenterRecord(message([text(1, "x")])) == #ok({
	id = "x";
	region = "";
	owner = "";
	gps = null;
});

// `RoutingTable`: entries 1 (`Entry`: range 1, subnet_id 2;
// `CanisterIdRange`: start_canister_id 3, end_canister_id 4).
let c0 = Principal.fromBlob("\00\00\00\00\00\00\00\00\01\01");
let c1 = Principal.fromBlob("\00\00\00\00\00\0f\ff\ff\01\01");
let c2 = Principal.fromBlob("\00\00\00\00\00\10\00\00\01\01");
let c3 = Principal.fromBlob("\00\00\00\00\00\1f\ff\ff\01\01");
func routingEntry(start : Principal, end : Principal, onSubnet : Principal) : [Nat8] = bytes(1, message([bytes(1, message([idMessage(3, start), idMessage(4, end)])), idMessage(2, onSubnet)]));
let otherSubnet = Principal.fromBlob("\04\03");
let shard = message([routingEntry(c0, c1, subnet), routingEntry(c2, c3, otherSubnet)]);
assert Registry.decodeRoutingTable(shard) == #ok([
	{ start = c0; end = c1; subnet_id = subnet },
	{ start = c2; end = c3; subnet_id = otherSubnet }
]);
// An entry without its subnet is no range to guess at.
switch (Registry.decodeRoutingTable(message([bytes(1, message([bytes(1, message([idMessage(3, c0), idMessage(4, c1)]))]))]))) {
	case (#err(#Failed _)) ();
	case _ assert false;
};

// --- applying replies ---

let store : RegistryMirror.Store = {
	var version = 0;
	var latest = 0;
	values = Map.empty();
};
let mirror = RegistryMirror.Service(store);

// Empty, it is never caught up, even before any reply says otherwise.
assert not mirror.caughtUp();

func subnetList(subnets : [Principal]) : Blob = message(Array.map<Principal, [Nat8]>(subnets, func(s) = principal(2, s)));
func subnetRecord(members : [Principal]) : Blob = message(Array.concat([varint(1, 5)], Array.map<Principal, [Nat8]>(members, func(m) = principal(3, m))));

let operatorRecord = message([principal(1, operator), varint(2, 10), principal(3, provider), text(4, "zh1"), text(6, "2001:db8::1")]);

// The first reply covers versions 1 to 10 of 25: there is more.
assert mirror.apply(
	0,
	{
		latest = 25;
		reached = ?10;
		changes = [
			("subnet_list", #set({ value = subnetList([subnet]); version = 1 })),
			(Registry.SUBNET_RECORD_KEY_PREFIX # Principal.toText(subnet), #set({ value = subnetRecord([n1]); version = 2 })),
			(Registry.NODE_OPERATOR_RECORD_KEY_PREFIX # Principal.toText(operator), #set({ value = operatorRecord; version = 3 })),
			(nodeKey(n1), #set({ value = nodeRecord(8, "2001:db8::a", false); version = 4 })),
			(nodeKey(n2), #set({ value = ipv4NodeRecord(8, "2001:db8::b", true, ?"192.0.2.2"); version = 5 })),
			// A config without an address is no IPv4 address.
			(nodeKey(n3), #set({ value = ipv4NodeRecord(12, "2001:db8::c", false, ?""); version = 6 })),
			(nodeKey(n4), #set({ value = nodeRecord(7, "2001:db8::d", false); version = 7 })),
			(nodeKey(n5), #set({ value = nodeRecord(8, "2001:db8::e", false); version = 8 }))
		];
	}
) == #ok(true);
assert mirror.version() == 10;
assert not mirror.caughtUp();

// The rest: n5 becomes an API boundary node.
assert mirror.apply(
	10,
	{
		latest = 25;
		reached = ?25;
		changes = [(Registry.API_BOUNDARY_NODE_RECORD_KEY_PREFIX # Principal.toText(n5), #set({ value = "\08\01"; version = 25 }))];
	}
) == #ok(false);
assert mirror.caughtUp();

// Nothing new.
assert mirror.apply(25, { latest = 25; reached = null; changes = [] }) == #ok(false);
assert mirror.caughtUp();

// A registry ahead of the copy that sends nothing would keep it behind for
// good: refused, and the copy no longer reads as caught up.
switch (mirror.apply(25, { latest = 30; reached = null; changes = [] })) {
	case (#err _) ();
	case _ assert false;
};
assert not mirror.caughtUp();

// A reply that does not move past the copy is refused and changes nothing.
switch (mirror.apply(25, { latest = 30; reached = ?25; changes = [(nodeKey(n2), #deleted(25))] })) {
	case (#err _) ();
	case _ assert false;
};
assert Map.containsKey(store.values, Text.compare, nodeKey(n2));
assert mirror.apply(25, { latest = 30; reached = ?30; changes = [] }) == #ok(false);
assert mirror.caughtUp();

// --- free nodes ---

let nobodyHolds = func(_ : Principal) : Bool = false;

func freeNodes(held : Principal -> Bool) : [Types.AvailableNode] {
	switch (mirror.freeNodes(held)) {
		case (?nodes) nodes;
		case null Runtime.trap("the copy should tell which nodes are free");
	};
};

func find(nodes : [Types.AvailableNode], id : Principal) : ?Types.AvailableNode = Array.find<Types.AvailableNode>(nodes, func(n) = Principal.equal(n.node_id, id));

// n1 is in the subnet, n4 is a plain type4, n5 an API boundary node: n2 and
// n3 are free.
do {
	let free = freeNodes(nobodyHolds);
	assert free.size() == 2;
	assert find(free, n2) == ?{
		node_id = n2;
		node_type = #type4_1;
		operator;
		provider;
		dc = ?"zh1";
		ip_address = "2001:db8::b";
		sev_enabled = true;
		ipv4_address = ?"192.0.2.2";
	};
	assert find(free, n3) == ?{
		node_id = n3;
		node_type = #type4_5;
		operator;
		provider;
		dc = ?"zh1";
		ip_address = "2001:db8::c";
		sev_enabled = false;
		ipv4_address = null;
	};
};

// A node an engine holds is not free.
assert freeNodes(func(id) = Principal.equal(id, n2)).size() == 1;

// --- an engine subnet's nodes ---

// The members of the offered types, as a free node is listed: n1, but not n4,
// a plain type4, nor n2, with no usable address. A subnet the list does not
// name adds none.
do {
	let engineMirror = RegistryMirror.Service({
		var version = 0;
		var latest = 0;
		values = Map.empty();
	});
	let engineSubnet = Principal.fromBlob("\04\04");
	assert engineMirror.apply(
		0,
		{
			latest = 1;
			reached = ?1;
			changes = [
				("subnet_list", #set({ value = subnetList([engineSubnet]); version = 1 })),
				(Registry.SUBNET_RECORD_KEY_PREFIX # Principal.toText(engineSubnet), #set({ value = subnetRecord([n1, n4, n2]); version = 1 })),
				(Registry.NODE_OPERATOR_RECORD_KEY_PREFIX # Principal.toText(operator), #set({ value = operatorRecord; version = 1 })),
				(nodeKey(n1), #set({ value = nodeRecord(8, "2001:db8::a", false); version = 1 })),
				(nodeKey(n4), #set({ value = nodeRecord(7, "2001:db8::d", false); version = 1 })),
				(nodeKey(n2), #set({ value = nodeRecord(8, "::", false); version = 1 }))
			];
		}
	) == #ok(false);
	assert engineMirror.subnetNodes([engineSubnet, subnet]) == [{
		node_id = n1;
		node_type = #type4_1;
		operator;
		provider;
		dc = ?"zh1";
		ip_address = "2001:db8::a";
		sev_enabled = false;
		ipv4_address = null;
	}];
	assert engineMirror.subnetNodes([]) == [];
};

// A page at a time, in key order: each page's `next` is where the following
// one starts, and the pages add up to the whole list.
do {
	func page(held : Principal -> Bool, start : ?Principal, limit : ?Nat) : {
		nodes : [Types.AvailableNode];
		next : ?Principal;
	} {
		switch (mirror.freeNodesPage(held, start, limit)) {
			case (?p) p;
			case null Runtime.trap("the copy should tell which nodes are free");
		};
	};
	let whole = freeNodes(nobodyHolds);
	let first = page(nobodyHolds, null, ?1);
	assert first.nodes == [whole[0]];
	assert first.next == ?whole[1].node_id;
	let second = page(nobodyHolds, first.next, ?1);
	assert second.nodes == [whole[1]];
	assert second.next == null;
	// No limit is the most a page holds, here all of them; a limit of 0
	// still answers one.
	assert page(nobodyHolds, null, null) == { nodes = whole; next = null };
	assert page(nobodyHolds, null, ?0).nodes.size() == 1;
	// A held node is passed over, not counted.
	let unheld = page(func(id) = Principal.equal(id, whole[0].node_id), null, ?1);
	assert unheld == { nodes = [whole[1]]; next = null };
};

// A node with no address, or the unspecified one, is not offered; nor is one
// whose operator names no provider.
assert mirror.apply(
	30,
	{
		latest = 31;
		reached = ?31;
		changes = [(nodeKey(n2), #set({ value = nodeRecord(8, "::", false); version = 31 }))];
	}
) == #ok(false);
assert find(freeNodes(nobodyHolds), n2) == null;
assert mirror.apply(
	31,
	{
		latest = 32;
		reached = ?32;
		changes = [(Registry.NODE_OPERATOR_RECORD_KEY_PREFIX # Principal.toText(operator), #set({ value = message([principal(1, operator), text(4, "zh1")]); version = 32 }))];
	}
) == #ok(false);
assert freeNodes(nobodyHolds).size() == 0;
assert mirror.apply(
	32,
	{
		latest = 33;
		reached = ?33;
		changes = [(Registry.NODE_OPERATOR_RECORD_KEY_PREFIX # Principal.toText(operator), #set({ value = operatorRecord; version = 33 }))];
	}
) == #ok(false);

// Leaving the subnet frees n1; a deleted node is gone.
assert mirror.apply(
	33,
	{
		latest = 34;
		reached = ?34;
		changes = [
			(Registry.SUBNET_RECORD_KEY_PREFIX # Principal.toText(subnet), #set({ value = subnetRecord([]); version = 34 })),
			(nodeKey(n3), #deleted(34))
		];
	}
) == #ok(false);
do {
	let free = freeNodes(nobodyHolds);
	assert free.size() == 1;
	assert find(free, n1) != null;
};

// A subnet the list names but the copy has no record of: it can't tell
// which nodes are in it, so it offers none.
assert mirror.apply(
	34,
	{
		latest = 35;
		reached = ?35;
		changes = [("subnet_list", #set({ value = subnetList([subnet, Principal.fromBlob("\04\02")]); version = 35 }))];
	}
) == #ok(false);
assert mirror.freeNodes(nobodyHolds) == null;

// Two syncs at once (`runRegistrySync` beside the timer's), both read from
// 35. The first to land moves the copy to 36; the second's reply, which it
// has overtaken, is passed over rather than refused.
assert mirror.apply(35, { latest = 36; reached = ?36; changes = [] }) == #ok(false);
assert mirror.apply(35, { latest = 36; reached = ?36; changes = [(nodeKey(n1), #deleted(36))] }) == #ok(false);
assert mirror.version() == 36;
assert Map.containsKey(store.values, Text.compare, nodeKey(n1));
// One read from 35 that goes past the copy is applied whole: its newest
// change of each key since 35 is the latest there is.
assert mirror.apply(35, { latest = 37; reached = ?37; changes = [(nodeKey(n1), #deleted(37))] }) == #ok(false);
assert mirror.version() == 37;
assert not Map.containsKey(store.values, Text.compare, nodeKey(n1));
// A reply read while the registry was still at 36 leaves the copy caught up.
assert mirror.apply(36, { latest = 36; reached = null; changes = [] }) == #ok(false);
assert mirror.caughtUp();

// --- the backend's view: subnets and nodes ---

// n2 back with an address and in the subnet, which is now halted, an
// engine, with an admin, two ranges, its datacenter and the NNS's id; n6 has
// an operator with no record and a class the registry added later.
let n6 = Principal.fromBlob("\01\06");
let stranger = Principal.fromBlob("\02\09");
assert mirror.apply(
	37,
	{
		latest = 38;
		reached = ?38;
		changes = [
			("subnet_list", #set({ value = subnetList([subnet]); version = 38 })),
			(Registry.SUBNET_RECORD_KEY_PREFIX # Principal.toText(subnet), #set({ value = message([principal(3, n2), text(9, "v1"), varint(15, 5), varint(17, 1), bytes(31, message([principal(1, operator)]))]); version = 38 })),
			(nodeKey(n2), #set({ value = ipv4NodeRecord(8, "2001:db8::b", true, ?"192.0.2.2"); version = 38 })),
			(nodeKey(n6), #set({ value = message([bytes(6, message([text(1, "2001:db8::f")])), principal(15, stranger), text(19, "n6.example.org"), varint(20, 99)]); version = 38 })),
			("canister_ranges_00000000000000000101", #set({ value = message([routingEntry(c0, c1, subnet), routingEntry(c2, c3, otherSubnet)]); version = 38 })),
			(Registry.DATA_CENTER_RECORD_KEY_PREFIX # "zh1", #set({ value = zh1; version = 38 })),
			("nns_subnet_id", #set({ value = message([bytes(1, message([principal(1, subnet)]))]); version = 38 }))
		];
	}
) == #ok(false);

switch (mirror.subnets()) {
	case (#ok view) {
		assert view.registry_version == 38;
		assert view.nns_subnet_id == ?subnet;
		assert view.subnets == [{
			subnet_id = subnet;
			subnet_type = #cloud_engine;
			replica_version = "v1";
			node_ids = [n2];
			admins = [operator];
			halted = true;
			canister_ranges = [{ start = c0; end = c1 }];
		}];
		assert view.data_centers == [{
			id = "zh1";
			region = "Europe,CH,Zurich";
			owner = "Owner";
			gps = ?{ latitude = 47.37689971923828; longitude = 8.54170036315918 };
		}];
	};
	case (#err e) Runtime.trap(e);
};

do {
	func page(start : ?Principal, limit : ?Nat) : {
		nodes : [Types.RegistryNodeInfo];
		next : ?Principal;
	} {
		switch (mirror.nodesPage(start, limit)) {
			case (#ok p) p;
			case (#err e) Runtime.trap(e);
		};
	};
	let whole = page(null, null);
	assert whole.next == null;
	// n2 lost its address to "::" earlier and has it back; n1 and n3 are
	// gone.
	assert whole.nodes.size() == 4;
	func node(id : Principal) : Types.RegistryNodeInfo {
		switch (Array.find<Types.RegistryNodeInfo>(whole.nodes, func(n) = Principal.equal(n.node_id, id))) {
			case (?n) n;
			case null Runtime.trap("node missing from the view");
		};
	};
	assert node(n2) == {
		node_id = n2;
		node_reward_type = #type4_1;
		operator = ?operator;
		provider = ?provider;
		dc = ?"zh1";
		ip_address = "2001:db8::b";
		domain = null;
		sev_enabled = true;
		api_boundary_node = false;
		subnet = ?subnet;
	};
	assert node(n4).node_reward_type == #type4;
	assert node(n4).subnet == null;
	assert node(n5).api_boundary_node;
	assert node(n6) == {
		node_id = n6;
		node_reward_type = #unknown(99);
		operator = ?stranger;
		provider = null;
		dc = null;
		ip_address = "2001:db8::f";
		domain = ?"n6.example.org";
		sev_enabled = false;
		api_boundary_node = false;
		subnet = null;
	};
	// A page at a time: each `next` starts the following page, and the
	// pages add up to the whole list.
	let first = page(null, ?3);
	assert first.nodes.size() == 3;
	assert first.next == ?whole.nodes[3].node_id;
	assert page(first.next, ?3) == { nodes = [whole.nodes[3]]; next = null };
	// A limit of 0 still answers one.
	assert page(null, ?0).nodes.size() == 1;
};

// What `previewFunding` prices a node by: its type (plain type4 too), and its
// operator's provider and datacenter. A node the copy lacks, of no priced
// type, or whose operator is missing, is refused.
assert mirror.registryNode(n2) == #ok({
	node_id = n2;
	provider;
	node_type = #type4_1;
	dc = ?"zh1";
});
switch (mirror.registryNode(n4)) {
	case (#ok node) assert node.node_type == #type4;
	case (#err e) Runtime.trap(e);
};
for (refused in [n1, n6].vals()) {
	switch (mirror.registryNode(refused)) {
		case (#err _) ();
		case (#ok _) assert false;
	};
};
assert RegistryMirror.pricedType(?#type4) == ?#type4;
assert RegistryMirror.offeredType(?#type4) == null;
assert RegistryMirror.pricedType(?#type1) == null;

// An engine's subnet as its view answers it, and its nodes wherever they
// are, in a free node's shape (`getEngineViews`, `getEngineNodes`): a node
// in a subnet and a plain type4 one too. A subnet the list does not name
// has no view, nor does a node the copy lacks or of no priced type.
// A record that sets no state limit gets the protocol's 2 TiB.
assert mirror.subnet(subnet) == ?{
	node_ids = [n2];
	replica_version = "v1";
	halted = true;
	maximum_state_size = ?2_199_023_255_552;
};
assert mirror.subnet(otherSubnet) == null;
assert mirror.node(n2) == ?{
	node_id = n2;
	node_type = #type4_1;
	operator;
	provider;
	dc = ?"zh1";
	ip_address = "2001:db8::b";
	sev_enabled = true;
	ipv4_address = ?"192.0.2.2";
};
switch (mirror.node(n4)) {
	case (?node) assert node.node_type == #type4;
	case null assert false;
};
assert mirror.node(n1) == null;
assert mirror.node(n6) == null;
switch (mirror.assignedNodes()) {
	case (?assigned) {
		assert Set.contains(assigned, Principal.compare, n2);
		assert not Set.contains(assigned, Principal.compare, n4);
	};
	case null assert false;
};

// --- the console's datacenters ---

// zh1, the datacenter of n2's operator, is the one a node is in. ge1 has a
// record and an operator, whose one node has no usable address; sg1 has a
// record and nothing in it.
let geOperator = Principal.fromBlob("\02\02");
let n7 = Principal.fromBlob("\01\07");
func n7Record(ip : Text) : Blob = message([bytes(6, message([text(1, ip), varint(2, 8080)])), principal(15, geOperator)]);
assert mirror.apply(
	38,
	{
		latest = 39;
		reached = ?39;
		changes = [
			(Registry.DATA_CENTER_RECORD_KEY_PREFIX # "ge1", #set({ value = message([text(1, "ge1"), text(2, "Europe,CH,Geneva"), text(3, "Other")]); version = 39 })),
			(Registry.DATA_CENTER_RECORD_KEY_PREFIX # "sg1", #set({ value = message([text(1, "sg1")]); version = 39 })),
			(Registry.NODE_OPERATOR_RECORD_KEY_PREFIX # Principal.toText(geOperator), #set({ value = message([principal(1, geOperator), principal(3, provider), text(4, "ge1")]); version = 39 })),
			(nodeKey(n7), #set({ value = n7Record("::"); version = 39 }))
		];
	}
) == #ok(false);
assert mirror.dataCenters() == [{
	id = "zh1";
	region = "Europe,CH,Zurich";
	owner = "Owner";
	gps = ?{ latitude = 47.37689971923828; longitude = 8.54170036315918 };
}];
// The backend's view still has every record.
switch (mirror.subnets()) {
	case (#ok view) assert view.data_centers.size() == 3;
	case (#err e) Runtime.trap(e);
};
// With an address, n7 puts ge1 in.
assert mirror.apply(39, { latest = 40; reached = ?40; changes = [(nodeKey(n7), #set({ value = n7Record("2001:db8::7"); version = 40 }))] }) == #ok(false);
assert Array.map<Types.RegistryDataCenter, Text>(mirror.dataCenters(), func(dc) = dc.id) == ["ge1", "zh1"];

// Without a subnet list no node can say which subnet it is in.
assert mirror.apply(40, { latest = 41; reached = ?41; changes = [("subnet_list", #deleted(41))] }) == #ok(false);
assert mirror.subnet(subnet) == null;
switch (mirror.assignedNodes()) {
	case null ();
	case (?_) assert false;
};
switch (mirror.nodesPage(null, null)) {
	case (#err _) ();
	case (#ok _) assert false;
};
switch (mirror.subnets()) {
	case (#err _) ();
	case (#ok _) assert false;
};
// A node's datacenter needs no subnet.
assert mirror.dataCenters().size() == 2;

// --- the replica version a quote builds with ---

// What `quoteEngine` reads off the copy rather than the registry: the
// standard engine version's record for "", an elected version's for any
// other id, and none once the registry deletes it; without the standard
// version, the NNS subnet's (`nns_subnet_id`'s record names "v1").
assert not mirror.holdsReplicaVersion("");
assert not mirror.holdsReplicaVersion("v1");
assert mirror.nnsReplicaVersion() == ?"v1";
assert mirror.apply(
	41,
	{
		latest = 42;
		reached = ?42;
		changes = [
			("standard_engine_replica_version", #set({ value = message([text(1, "v1")]); version = 42 })),
			("replica_version_v1", #set({ value = message([]); version = 42 }))
		];
	}
) == #ok(false);
assert mirror.holdsReplicaVersion("");
assert mirror.holdsReplicaVersion("v1");
assert not mirror.holdsReplicaVersion("v2");
assert mirror.apply(42, { latest = 43; reached = ?43; changes = [("replica_version_v1", #deleted(43))] }) == #ok(false);
assert not mirror.holdsReplicaVersion("v1");

Debug.print("REGISTRY MIRROR RULES OK");
