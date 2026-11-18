/// Read-only client for the NNS registry canister. Internal: nothing here
/// is on the canister's candid interface, so the types and the error live
/// here rather than in `Types.mo` — the way `Controller.mo` owns the
/// shell's types.
///
/// Not a typed actor reference like `Controller.mo`, because `get_value`
/// and `get_changes_since` are not candid endpoints: the registry exports
/// them as `canister_query`s that speak protobuf on both sides, which is why
/// they are absent from the registry's own `.did`. The call goes out as raw
/// bytes and both the envelope and the records are coded here over
/// `Protobuf`.
///
/// Wire formats mirrored from dfinity/ic — the field numbers below are the
/// only thing to update if any of these protos ever renumbers:
///   * `rs/registry/transport/proto/ic_registry_transport/pb/v1/transport.proto`
///   * `rs/protobuf/def/registry/node/v1/node.proto`
///   * `rs/protobuf/def/registry/node_operator/v1/node_operator.proto`
///   * `rs/protobuf/def/registry/subnet/v1/subnet.proto`
///   * `rs/protobuf/def/registry/dc/v1/dc.proto`
///   * `rs/protobuf/def/registry/routing_table/v1/routing_table.proto`
///   * `rs/protobuf/def/types/v1/types.proto`

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Error "mo:core/Error";
import IC "mo:core/InternetComputer";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Nat32 "mo:core/Nat32";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";
import Sha256 "mo:sha2/Sha256";
import Text "mo:core/Text";

import Protobuf "./Protobuf";

module {

	/// Canister index 0 of the NNS subnet, so the id is identical on
	/// mainnet, on every ic-prep testnet and under PocketIC — nothing to
	/// configure. A `func`, not a `let`: `Principal.fromText` is non-static
	/// (moc M0014).
	public func canisterId() : Principal = Principal.fromText("rwlgt-iiaaa-aaaaa-aaaaa-cai");

	public let GET_VALUE_METHOD = "get_value";
	public let GET_CHANGES_SINCE_METHOD = "get_changes_since";
	public let GET_CHUNK_METHOD = "get_chunk";

	/// The registry sync's calls are bounded-wait: a call that never returns
	/// times out into the sync's own failure path, so the next pass retries
	/// rather than waiting forever, and no call left open can hold up
	/// stopping the canister for an upgrade. Both are queries with nothing
	/// to undo, so a reply lost to the timeout costs only the retry. Matches
	/// the engine-operator's own `Registry.CALL_TIMEOUT_SECONDS`.
	public let SYNC_CALL_TIMEOUT_SECONDS : Nat32 = 30;

	// Keys as `rs/registry/keys/src/lib.rs` makes them.
	public let NODE_RECORD_KEY_PREFIX = "node_record_";
	public let NODE_OPERATOR_RECORD_KEY_PREFIX = "node_operator_record_";
	public let SUBNET_LIST_KEY = "subnet_list";
	public let SUBNET_RECORD_KEY_PREFIX = "subnet_record_";
	public let API_BOUNDARY_NODE_RECORD_KEY_PREFIX = "api_boundary_node_";
	public let DATA_CENTER_RECORD_KEY_PREFIX = "data_center_record_";
	public let REPLICA_VERSION_KEY_PREFIX = "replica_version_";
	public let STANDARD_ENGINE_REPLICA_VERSION_KEY = "standard_engine_replica_version";
	public let ROOT_SUBNET_ID_KEY = "nns_subnet_id";
	/// The routing table's shards, each keyed by its first range's start.
	public let CANISTER_RANGES_KEY_PREFIX = "canister_ranges_";

	/// Its own type rather than a case on `Types.EngineError`: that variant
	/// is in the candid interface, so extending it would widen the public
	/// surface — and break the `.did` baseline — for an error no external
	/// caller can receive.
	public type Error = {
		/// Nothing stored under the key. A removed node looks the same:
		/// `get_value` filters tombstones out rather than reporting them.
		#NotFound;
		#Failed : Text;
	};

	public type Result<T> = { #ok : T; #err : Error };

	// Field names mirror the proto's, hence snake_case: these are read
	// straight off the wire and are easier to check against `node.proto`
	// when they read the same.

	public type ConnectionEndpoint = {
		/// An IPv6 address is in RFC5952 form, i.e. NOT bracketed.
		ip_addr : Text;
		port : Nat32;
	};

	public type IPv4InterfaceConfig = {
		ip_addr : Text;
		gateway_ip_addr : [Text];
		prefix_length : Nat32;
	};

	/// Every registry node class, not just the `type4` ones the
	/// marketplace prices (`Types.NodeType` mirrors that subset).
	/// `#unknown` carries the raw value: proto enums are open, and
	/// rejecting an unrecognised one would make every node record
	/// unreadable the day the registry adds a class.
	public type NodeRewardType = {
		#unspecified;
		#type0;
		#type1;
		#type1_1;
		#type2;
		#type3;
		#type3_1;
		#type4;
		#type4_1;
		#type4_2;
		#type4_3;
		#type4_4;
		#type4_5;
		#unknown : Nat64;
	};

	/// Every field is optional on the wire — proto3 omits defaults — so a
	/// record carrying only some of them still decodes.
	public type NodeRecord = {
		xnet : ?ConnectionEndpoint;
		http : ?ConnectionEndpoint;
		node_operator_id : ?Principal;
		/// Its presence is what marks a node as SEV-enabled; the bytes are
		/// opaque here.
		chip_id : ?Blob;
		hostos_version_id : ?Text;
		public_ipv4_config : ?IPv4InterfaceConfig;
		domain : ?Text;
		node_reward_type : ?NodeRewardType;
		ssh_node_state_write_access : [Text];
	};

	/// `SubnetType`, open like [NodeRewardType].
	public type SubnetType = {
		#unspecified;
		#application;
		#system_;
		#verified_application;
		#cloud_engine;
		#unknown : Nat64;
	};

	/// The fields of a `SubnetRecord` the canister reads.
	public type SubnetRecord = {
		membership : [Principal];
		/// `""` on an engine that runs the standard version.
		replica_version_id : Text;
		subnet_type : SubnetType;
		is_halted : Bool;
		subnet_admins : [Principal];
		/// `resource_limits.maximum_state_size`, in bytes. `0` where the
		/// record sets none, which the protocol reads as its own default.
		maximum_state_size : Nat64;
	};

	public type Gps = {
		latitude : Float;
		longitude : Float;
	};

	public type DataCenterRecord = {
		id : Text;
		region : Text;
		owner : Text;
		gps : ?Gps;
	};

	/// One routing-table entry: the canister ids `start` to `end`, both
	/// included, are on `subnet_id`.
	public type RoutingTableEntry = {
		start : Principal;
		end : Principal;
		subnet_id : Principal;
	};

	/// A node operator: the entity that added a node, and the link from a
	/// node to its **provider** and datacenter.
	public type NodeOperatorRecord = {
		node_operator_principal_id : ?Principal;
		node_allowance : Nat64;
		node_provider_principal_id : ?Principal;
		dc_id : Text;
		ipv6 : ?Text;
		// `rewardable_nodes` / `max_rewardable_nodes` (proto3 `map<string,
		// uint32>`, i.e. repeated key/value submessages) are skipped — no
		// consumer needs the per-type reward counts yet.
	};

	/// One record as read, plus the registry version it was last mutated at
	/// — NOT the version the read ran at.
	public type Entry<T> = {
		record : T;
		version : Nat64;
	};

	public type RegistryValue = {
		value : Blob;
		version : Nat64;
	};

	/// What a key became by the last version a `get_changes_since` reply
	/// covers: its newest change there, not every step on the way.
	public type Change = {
		#set : RegistryValue;
		/// Removed at this version.
		#deleted : Nat64;
	};

	/// A change as a `get_changes_since` reply carries it. A value the
	/// registry split into chunks is named by their SHA-256 hashes, in order,
	/// for `fetchChangesSince` to read with `get_chunk`.
	public type ReplyChange = Change or {
		#chunked : { version : Nat64; chunks : [Blob] };
	};

	/// One `get_changes_since` reply as decoded, before its chunks are read.
	public type Reply = {
		latest : Nat64;
		reached : ?Nat64;
		changes : [(Text, ReplyChange)];
	};

	/// One `get_changes_since` reply, cut down to the keys asked for.
	public type Changes = {
		/// The registry's latest version when it replied.
		latest : Nat64;
		/// The newest version any change in the reply carries, whatever its
		/// key: the last version the reply covers. `null` when it carries
		/// none, i.e. nothing past the version asked.
		reached : ?Nat64;
		/// The newest change of each key the reader keeps.
		changes : [(Text, Change)];
	};

	type RegistryError = {
		code : Nat64;
		reason : Text;
	};

	// --- wire field numbers ---

	// `RegistryGetValueRequest`. Field 1 (`version`) is a
	// `google.protobuf.UInt64Value` wrapper message, not a bare varint; we
	// never set it, and leaving it out asks for the latest version.
	let REQUEST_KEY_FIELD : Nat64 = 2;

	// `HighCapacityRegistryGetValueResponse`.
	let RESPONSE_ERROR_FIELD : Nat64 = 1;
	let RESPONSE_VERSION_FIELD : Nat64 = 2;
	let RESPONSE_VALUE_FIELD : Nat64 = 3;
	let RESPONSE_CHUNK_KEYS_FIELD : Nat64 = 4;

	// `RegistryGetChangesSinceRequest`.
	let CHANGES_REQUEST_VERSION_FIELD : Nat64 = 1;

	// `HighCapacityRegistryGetChangesSinceResponse`.
	let CHANGES_ERROR_FIELD : Nat64 = 1;
	let CHANGES_VERSION_FIELD : Nat64 = 2;
	let CHANGES_DELTAS_FIELD : Nat64 = 3;

	// `HighCapacityRegistryDelta`.
	let DELTA_KEY_FIELD : Nat64 = 1;
	let DELTA_VALUES_FIELD : Nat64 = 2;

	// `HighCapacityRegistryValue`. Fields 1, 3 and 4 are its `content`
	// oneof; 5 (`timestamp_nanoseconds`) is skipped.
	let VALUE_VALUE_FIELD : Nat64 = 1;
	let VALUE_VERSION_FIELD : Nat64 = 2;
	let VALUE_DELETION_MARKER_FIELD : Nat64 = 3;
	let VALUE_CHUNK_KEYS_FIELD : Nat64 = 4;

	// `LargeValueChunkKeys`.
	let CHUNK_KEYS_SHA256S_FIELD : Nat64 = 1;

	// `SubnetListRecord`.
	let SUBNET_LIST_SUBNETS_FIELD : Nat64 = 2;

	// `SubnetRecord`.
	let SUBNET_MEMBERSHIP_FIELD : Nat64 = 3;
	let SUBNET_REPLICA_VERSION_ID_FIELD : Nat64 = 9;
	let SUBNET_TYPE_FIELD : Nat64 = 15;
	let SUBNET_IS_HALTED_FIELD : Nat64 = 17;
	let SUBNET_RESOURCE_LIMITS_FIELD : Nat64 = 34;

	// `ResourceLimits`.
	let RESOURCE_LIMITS_MAXIMUM_STATE_SIZE_FIELD : Nat64 = 1;

	// `DataCenterRecord`.
	let DC_ID_FIELD : Nat64 = 1;
	let DC_REGION_FIELD : Nat64 = 2;
	let DC_OWNER_FIELD : Nat64 = 3;
	let DC_GPS_FIELD : Nat64 = 4;

	// `Gps`: two `float`s.
	let GPS_LATITUDE_FIELD : Nat64 = 1;
	let GPS_LONGITUDE_FIELD : Nat64 = 2;

	// `RoutingTable`, its `Entry` and `CanisterIdRange`. A range's ends are
	// `types.v1.CanisterId` messages, the principal in field 1 like
	// `SubnetId`'s.
	let ROUTING_TABLE_ENTRIES_FIELD : Nat64 = 1;
	let ROUTING_ENTRY_RANGE_FIELD : Nat64 = 1;
	let ROUTING_ENTRY_SUBNET_ID_FIELD : Nat64 = 2;
	let RANGE_START_FIELD : Nat64 = 3;
	let RANGE_END_FIELD : Nat64 = 4;

	// `types.v1.SubnetId`, the value of `nns_subnet_id`.
	let SUBNET_ID_PRINCIPAL_ID_FIELD : Nat64 = 1;

	// `RegistryError`.
	let ERROR_CODE_FIELD : Nat64 = 1;
	let ERROR_REASON_FIELD : Nat64 = 2;
	let KEY_NOT_PRESENT : Nat64 = 1;

	// `NodeRecord`.
	let NODE_XNET_FIELD : Nat64 = 5;
	let NODE_HTTP_FIELD : Nat64 = 6;
	let NODE_OPERATOR_ID_FIELD : Nat64 = 15;
	let NODE_CHIP_ID_FIELD : Nat64 = 16;
	let NODE_HOSTOS_VERSION_ID_FIELD : Nat64 = 17;
	let NODE_PUBLIC_IPV4_CONFIG_FIELD : Nat64 = 18;
	let NODE_DOMAIN_FIELD : Nat64 = 19;
	let NODE_REWARD_TYPE_FIELD : Nat64 = 20;
	let NODE_SSH_STATE_WRITE_ACCESS_FIELD : Nat64 = 21;

	// `NodeOperatorRecord`.
	let OPERATOR_PRINCIPAL_ID_FIELD : Nat64 = 1;
	let OPERATOR_NODE_ALLOWANCE_FIELD : Nat64 = 2;
	let OPERATOR_PROVIDER_PRINCIPAL_ID_FIELD : Nat64 = 3;
	let OPERATOR_DC_ID_FIELD : Nat64 = 4;
	let OPERATOR_IPV6_FIELD : Nat64 = 6;

	// `SubnetRecord`.
	let SUBNET_ADMINS_FIELD : Nat64 = 31;

	// `types.v1.PrincipalId`.
	let PRINCIPAL_ID_RAW_FIELD : Nat64 = 1;

	// `ConnectionEndpoint`.
	let ENDPOINT_IP_ADDR_FIELD : Nat64 = 1;
	let ENDPOINT_PORT_FIELD : Nat64 = 2;

	// `IPv4InterfaceConfig`.
	let IPV4_IP_ADDR_FIELD : Nat64 = 1;
	let IPV4_GATEWAY_IP_ADDR_FIELD : Nat64 = 2;
	let IPV4_PREFIX_LENGTH_FIELD : Nat64 = 3;

	let MAX_U32 : Nat64 = 4_294_967_295;

	let MAX_PRINCIPAL_BYTES = 29;

	// --- reads ---
	//
	// Each `fetch*` is one call out of the canister, so they are reachable
	// only from an `update`. A reject is caught and returned rather than
	// trapping the caller's whole message.

	public func fetchNodeRecord(nodeId : Principal) : async Result<Entry<NodeRecord>> {
		entry(await fetchValue(nodeRecordKey(nodeId)), decodeNodeRecord);
	};

	public func fetchNodeOperatorRecord(operatorId : Principal) : async Result<Entry<NodeOperatorRecord>> {
		entry(await fetchValue(nodeOperatorRecordKey(operatorId)), decodeNodeOperatorRecord);
	};

	public func fetchSubnetAdmins(subnetId : Principal) : async Result<Entry<[Principal]>> {
		entry(await fetchValue(subnetRecordKey(subnetId)), decodeSubnetAdmins);
	};

	/// Whether a new engine can run `versionId`: `#NotFound` when the
	/// registry would refuse it at `create_engine`. A blank id runs the
	/// standard engine version, so it needs that record; any other id must
	/// be elected, i.e. have its `replica_version_<id>` record. Only presence
	/// counts, so nothing is decoded.
	public func fetchReplicaVersion(versionId : Text) : async Result<()> {
		switch (await fetchValue(Text.encodeUtf8(replicaVersionKey(versionId)))) {
			case (#err e) #err(e);
			case (#ok _) #ok(());
		};
	};

	/// The replica version the NNS subnet runs, which is elected by
	/// construction: what a new engine runs on a network without the
	/// standard engine version, as the backend picks it for the subnets it
	/// creates (`get_nns_replica_version`).
	public func fetchNnsReplicaVersion() : async* Result<Text> {
		let nnsSubnet = switch (entry(await fetchValue(Text.encodeUtf8(ROOT_SUBNET_ID_KEY)), decodeSubnetId)) {
			case (#err e) return #err(e);
			case (#ok e) e.record;
		};
		switch (entry(await fetchValue(subnetRecordKey(nnsSubnet)), decodeSubnetReplicaVersion)) {
			case (#err e) #err(e);
			case (#ok { record = "" }) #err(#Failed("the NNS subnet " # Principal.toText(nnsSubnet) # " has no replica_version_id"));
			case (#ok e) #ok(e.record);
		};
	};

	/// The changes after `version`, as far as one reply goes: the registry
	/// answers a run of versions that fits its message limit (1000 at most),
	/// so a reader asks again from `reached` until it gets to `latest`. Only
	/// the keys `keep` accepts come back, but every key counts towards
	/// `reached`. A kept value the registry chunked is read back whole with
	/// `get_chunk` before the reply is answered, so a reply is applied whole
	/// or not at all.
	public func fetchChangesSince(version : Nat64, keep : Text -> Bool) : async* Result<Changes> {
		let outcome = try {
			decodeGetChangesSinceResponse(await (with timeout = SYNC_CALL_TIMEOUT_SECONDS) IC.call(canisterId(), GET_CHANGES_SINCE_METHOD, encodeGetChangesSinceRequest(version)), keep);
		} catch (e) {
			#err(#Failed("call failed: " # Error.message(e)));
		};
		let reply = switch (outcome) {
			case (#ok r) r;
			case (#err(#Failed reason)) return #err(#Failed(GET_CHANGES_SINCE_METHOD # "(" # Nat64.toText(version) # "): " # reason));
			case (#err e) return #err(e);
		};
		let changes = List.empty<(Text, Change)>();
		for ((key, change) in reply.changes.vals()) {
			switch (change) {
				case (#set value) List.add(changes, (key, #set value));
				case (#deleted at) List.add(changes, (key, #deleted at));
				case (#chunked { version = at; chunks }) switch (await* fetchChunked(chunks)) {
					case (#ok value) List.add(changes, (key, #set({ value; version = at })));
					case (#err(#Failed reason)) return #err(#Failed(GET_CHUNK_METHOD # " for " # key # ": " # reason));
					case (#err e) return #err(e);
				};
			};
		};
		#ok({
			latest = reply.latest;
			reached = reply.reached;
			changes = List.toArray(changes);
		});
	};

	type GetChunkResponse = { #Ok : { content : ?Blob }; #Err : Text };

	/// A chunked value read back whole: each chunk by its hash, one call
	/// each, then checked and joined ([assembleChunks]).
	func fetchChunked(hashes : [Blob]) : async* Result<Blob> {
		let registry = actor (Principal.toText(canisterId())) : actor {
			get_chunk : shared query { content_sha256 : ?Blob } -> async GetChunkResponse;
		};
		let contents = List.empty<Blob>();
		for (hash in hashes.vals()) {
			let response = try {
				await (with timeout = SYNC_CALL_TIMEOUT_SECONDS) registry.get_chunk({
					content_sha256 = ?hash;
				});
			} catch (e) {
				return #err(#Failed("call failed: " # Error.message(e)));
			};
			switch (response) {
				case (#Ok({ content = ?bytes })) List.add(contents, bytes);
				case (#Ok({ content = null })) return #err(#Failed("a chunk came back empty"));
				case (#Err reason) return #err(#Failed(reason));
			};
		};
		assembleChunks(hashes, List.toArray(contents));
	};

	/// A chunked value from its chunks, in order, each checked against the
	/// SHA-256 hash it was asked by, as the IC client does
	/// (`get_chunk_with_validation`).
	public func assembleChunks(hashes : [Blob], contents : [Blob]) : Result<Blob> {
		if (hashes.size() != contents.size()) return #err(#Failed("expected " # Nat.toText(hashes.size()) # " chunks, got " # Nat.toText(contents.size())));
		let out = List.empty<Nat8>();
		var i = 0;
		while (i < hashes.size()) {
			if (Sha256.fromBlob(#sha256, contents[i]) != hashes[i]) return #err(#Failed("chunk " # Nat.toText(i) # " does not match its hash"));
			for (byte in contents[i].vals()) List.add(out, byte);
			i += 1;
		};
		#ok(Array.toBlob(List.toArray(out)));
	};

	/// Decode a fetched value into an `Entry`. Kept off the `async`
	/// boundary: an `async` result must be a shared type, which an
	/// unconstrained type parameter is not (moc M0033).
	func entry<T>(fetched : Result<RegistryValue>, decode : Blob -> Result<T>) : Result<Entry<T>> {
		switch (fetched) {
			case (#err e) #err(e);
			case (#ok value) switch (decode(value.value)) {
				case (#err e) #err(e);
				case (#ok record) #ok({ record; version = value.version });
			};
		};
	};

	func fetchValue(key : Blob) : async Result<RegistryValue> {
		let outcome = try {
			decodeGetValueResponse(await IC.call(canisterId(), GET_VALUE_METHOD, encodeGetValueRequest(key)));
		} catch (e) {
			// Not necessarily a reject: `catch` also sees a failed call or a
			// trap in the callee.
			#err(#Failed("call failed: " # Error.message(e)));
		};
		// Label every failure, not just the call's. A malformed reply, a
		// chunked value and a registry error are all equally anonymous in a
		// log without the method and key that produced them. `#NotFound`
		// carries no message and is not a fault, so it passes through.
		switch (outcome) {
			case (#err(#Failed reason)) #err(#Failed(GET_VALUE_METHOD # "(" # keyText(key) # "): " # reason));
			case other other;
		};
	};

	/// A key rendered for diagnostics. Registry keys are UTF-8 by
	/// construction here, so the fallback is unreachable in practice.
	func keyText(key : Blob) : Text {
		switch (Text.decodeUtf8(key)) {
			case (?text) text;
			case null "<non-utf8 key>";
		};
	};

	// --- keys ---

	public func nodeRecordKey(nodeId : Principal) : Blob = Text.encodeUtf8(NODE_RECORD_KEY_PREFIX # Principal.toText(nodeId));

	public func nodeOperatorRecordKey(operatorId : Principal) : Blob = Text.encodeUtf8(NODE_OPERATOR_RECORD_KEY_PREFIX # Principal.toText(operatorId));

	public func subnetRecordKey(subnetId : Principal) : Blob = Text.encodeUtf8(SUBNET_RECORD_KEY_PREFIX # Principal.toText(subnetId));

	/// The record a new engine on `versionId` needs ([fetchReplicaVersion]),
	/// as text: the registry copy keys its values by it.
	public func replicaVersionKey(versionId : Text) : Text = if (versionId == "") STANDARD_ENGINE_REPLICA_VERSION_KEY else REPLICA_VERSION_KEY_PREFIX # versionId;

	public func encodeGetValueRequest(key : Blob) : Blob = Array.toBlob(Protobuf.bytesField(REQUEST_KEY_FIELD, key));

	public func encodeGetChangesSinceRequest(version : Nat64) : Blob = Array.toBlob(Protobuf.varintField(CHANGES_REQUEST_VERSION_FIELD, version));

	public func decodeGetChangesSinceResponse(reply : Blob, keep : Text -> Bool) : Result<Reply> {
		let reader = Protobuf.Reader(Blob.toArray(reply));
		var error : ?RegistryError = null;
		var latest : Nat64 = 0;
		var reached : ?Nat64 = null;
		let changes = List.empty<(Text, ReplyChange)>();

		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed("get_changes_since field tag");
			};
			if (tag.field == CHANGES_ERROR_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.lengthDelimited()) {
					case (?bytes) error := ?decodeRegistryError(bytes);
					case null return malformed("get_changes_since error");
				};
			} else if (tag.field == CHANGES_VERSION_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				switch (reader.varint()) {
					case (?v) latest := v;
					case null return malformed("get_changes_since version");
				};
			} else if (tag.field == CHANGES_DELTAS_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				let bytes = switch (reader.lengthDelimited()) {
					case (?b) b;
					case null return malformed("get_changes_since delta");
				};
				let delta = switch (decodeDelta(bytes, keep)) {
					case (#ok d) d;
					case (#err e) return #err(e);
				};
				reached := switch (reached, delta.newest) {
					case (?r, ?n) ?Nat64.max(r, n);
					case (null, n) n;
					case (r, null) r;
				};
				switch (delta.change) {
					case (?change) List.add(changes, (delta.key, change));
					case null ();
				};
			} else if (not reader.skip(tag.wire)) {
				return malformed("get_changes_since field " # Nat64.toText(tag.field));
			};
		};

		switch (error) {
			case (?e) #err(#Failed(errorText(e)));
			case null #ok({ latest; reached; changes = List.toArray(changes) });
		};
	};

	/// `SubnetListRecord.subnets`: every subnet's id.
	public func decodeSubnetList(value : Blob) : Result<[Principal]> = decodePrincipals(value, SUBNET_LIST_SUBNETS_FIELD, "subnet list");

	/// `SubnetRecord.membership`: the subnet's nodes. Nothing else of the
	/// record is read.
	public func decodeSubnetMembership(value : Blob) : Result<[Principal]> = decodePrincipals(value, SUBNET_MEMBERSHIP_FIELD, "subnet membership");

	func decodePrincipals(value : Blob, field : Nat64, what : Text) : Result<[Principal]> {
		let reader = Protobuf.Reader(Blob.toArray(value));
		let out = List.empty<Principal>();
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed(what # " field tag");
			};
			if (tag.field == field and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (readPrincipal(reader)) {
					case (?p) List.add(out, p);
					case null return malformed(what);
				};
			} else if (not reader.skip(tag.wire)) {
				return malformed(what # " field " # Nat64.toText(tag.field));
			};
		};
		#ok(List.toArray(out));
	};

	public func decodeGetValueResponse(reply : Blob) : Result<RegistryValue> {
		let reader = Protobuf.Reader(Blob.toArray(reply));
		var error : ?RegistryError = null;
		var version : Nat64 = 0;
		var value : ?Blob = null;

		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed("get_value field tag");
			};
			if (tag.field == RESPONSE_ERROR_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.lengthDelimited()) {
					case (?bytes) error := ?decodeRegistryError(bytes);
					case null return malformed("get_value error");
				};
			} else if (tag.field == RESPONSE_VERSION_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				switch (reader.varint()) {
					case (?v) version := v;
					case null return malformed("get_value version");
				};
			} else if (tag.field == RESPONSE_VALUE_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.blob()) {
					case (?v) value := ?v;
					case null return malformed("get_value value");
				};
			} else if (tag.field == RESPONSE_CHUNK_KEYS_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				// Only a value of 10,000 bytes or more, in a mutation too big
				// for one reply, is chunked (`chunkify`). A node or operator
				// record is far smaller, so fail loudly rather than carry a
				// `get_chunk` path that would never run here.
				return #err(#Failed("registry returned a chunked value"));
			} else if (not reader.skip(tag.wire)) {
				return malformed("get_value field " # Nat64.toText(tag.field));
			};
		};

		switch (error) {
			case (?e) if (e.code == KEY_NOT_PRESENT) #err(#NotFound) else #err(#Failed(errorText(e)));
			case null switch (value) {
				case (?v) #ok({ value = v; version });
				// Not `#NotFound`: absence is reported as `KEY_NOT_PRESENT`
				// above, so a reply with neither is a malformed or partial
				// one, and calling it "not found" would hide that. Matches
				// the Rust client (`rs/nns/common/src/registry.rs`), which
				// treats missing content as a malformed message.
				case null malformed("get_value reply has neither an error nor a value");
			};
		};
	};

	public func decodeNodeRecord(value : Blob) : Result<NodeRecord> {
		let reader = Protobuf.Reader(Blob.toArray(value));
		var xnet : ?ConnectionEndpoint = null;
		var http : ?ConnectionEndpoint = null;
		var nodeOperatorId : ?Principal = null;
		var chipId : ?Blob = null;
		var hostosVersionId : ?Text = null;
		var publicIpv4Config : ?IPv4InterfaceConfig = null;
		var domain : ?Text = null;
		var nodeRewardType : ?NodeRewardType = null;
		let sshNodeStateWriteAccess = List.empty<Text>();

		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed("node record field tag");
			};
			if (tag.field == NODE_XNET_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (readEndpoint(reader)) {
					case (?e) xnet := ?e;
					case null return malformed("xnet");
				};
			} else if (tag.field == NODE_HTTP_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (readEndpoint(reader)) {
					case (?e) http := ?e;
					case null return malformed("http");
				};
			} else if (tag.field == NODE_OPERATOR_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (readPrincipal(reader)) {
					case (?p) nodeOperatorId := ?p;
					case null return malformed("node_operator_id");
				};
			} else if (tag.field == NODE_CHIP_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.blob()) {
					case (?bytes) chipId := ?bytes;
					case null return malformed("chip_id");
				};
			} else if (tag.field == NODE_HOSTOS_VERSION_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) {
					case (?t) hostosVersionId := ?t;
					case null return malformed("hostos_version_id");
				};
			} else if (tag.field == NODE_PUBLIC_IPV4_CONFIG_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (readIPv4Config(reader)) {
					case (?config) publicIpv4Config := ?config;
					case null return malformed("public_ipv4_config");
				};
			} else if (tag.field == NODE_DOMAIN_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) {
					case (?t) domain := ?t;
					case null return malformed("domain");
				};
			} else if (tag.field == NODE_REWARD_TYPE_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				switch (reader.varint()) {
					case (?raw) nodeRewardType := ?rewardType(raw);
					case null return malformed("node_reward_type");
				};
			} else if (tag.field == NODE_SSH_STATE_WRITE_ACCESS_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) {
					case (?key) List.add(sshNodeStateWriteAccess, key);
					case null return malformed("ssh_node_state_write_access");
				};
			} else if (not reader.skip(tag.wire)) {
				return malformed("node record field " # Nat64.toText(tag.field));
			};
		};

		#ok({
			xnet;
			http;
			node_operator_id = nodeOperatorId;
			chip_id = chipId;
			hostos_version_id = hostosVersionId;
			public_ipv4_config = publicIpv4Config;
			domain;
			node_reward_type = nodeRewardType;
			ssh_node_state_write_access = List.toArray(sshNodeStateWriteAccess);
		});
	};

	public func decodeNodeOperatorRecord(value : Blob) : Result<NodeOperatorRecord> {
		let reader = Protobuf.Reader(Blob.toArray(value));
		var operatorId : ?Principal = null;
		var nodeAllowance : Nat64 = 0;
		var providerId : ?Principal = null;
		var dcId = "";
		var ipv6 : ?Text = null;

		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed("node operator field tag");
			};
			if (tag.field == OPERATOR_PRINCIPAL_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (readPrincipal(reader)) {
					case (?p) operatorId := ?p;
					case null return malformed("node_operator_principal_id");
				};
			} else if (tag.field == OPERATOR_NODE_ALLOWANCE_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				switch (reader.varint()) {
					case (?v) nodeAllowance := v;
					case null return malformed("node_allowance");
				};
			} else if (tag.field == OPERATOR_PROVIDER_PRINCIPAL_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (readPrincipal(reader)) {
					case (?p) providerId := ?p;
					case null return malformed("node_provider_principal_id");
				};
			} else if (tag.field == OPERATOR_DC_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) {
					case (?t) dcId := t;
					case null return malformed("dc_id");
				};
			} else if (tag.field == OPERATOR_IPV6_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) {
					case (?t) ipv6 := ?t;
					case null return malformed("ipv6");
				};
			} else if (not reader.skip(tag.wire)) {
				return malformed("node operator field " # Nat64.toText(tag.field));
			};
		};

		#ok({
			node_operator_principal_id = operatorId;
			node_allowance = nodeAllowance;
			node_provider_principal_id = providerId;
			dc_id = dcId;
			ipv6;
		});
	};

	/// A `SubnetRecord`'s `subnet_admins`; every other field is skipped.
	public func decodeSubnetAdmins(value : Blob) : Result<[Principal]> {
		let reader = Protobuf.Reader(Blob.toArray(value));
		let admins = List.empty<Principal>();
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed("subnet field tag");
			};
			if (tag.field == SUBNET_ADMINS_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (readPrincipalId(reader)) {
					case (?p) List.add(admins, p);
					case null return malformed("subnet_admins");
				};
			} else if (not reader.skip(tag.wire)) {
				return malformed("subnet field " # Nat64.toText(tag.field));
			};
		};
		#ok(List.toArray(admins));
	};

	/// A `SubnetRecord`'s `replica_version_id`, `""` when it has none (an
	/// engine on the standard version); every other field is skipped.
	public func decodeSubnetReplicaVersion(value : Blob) : Result<Text> {
		let reader = Protobuf.Reader(Blob.toArray(value));
		var version = "";
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed("subnet field tag");
			};
			if (tag.field == SUBNET_REPLICA_VERSION_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) {
					case (?t) version := t;
					case null return malformed("replica_version_id");
				};
			} else if (not reader.skip(tag.wire)) {
				return malformed("subnet field " # Nat64.toText(tag.field));
			};
		};
		#ok(version);
	};

	/// A `SubnetRecord`'s fields as [SubnetRecord] names them; every other
	/// field is skipped.
	public func decodeSubnetRecord(value : Blob) : Result<SubnetRecord> {
		let reader = Protobuf.Reader(Blob.toArray(value));
		let membership = List.empty<Principal>();
		var replicaVersionId = "";
		var subnetType : SubnetType = #unspecified;
		var isHalted = false;
		let admins = List.empty<Principal>();
		var maximumStateSize : Nat64 = 0;
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed("subnet field tag");
			};
			if (tag.field == SUBNET_MEMBERSHIP_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (readPrincipal(reader)) {
					case (?p) List.add(membership, p);
					case null return malformed("membership");
				};
			} else if (tag.field == SUBNET_REPLICA_VERSION_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) {
					case (?t) replicaVersionId := t;
					case null return malformed("replica_version_id");
				};
			} else if (tag.field == SUBNET_TYPE_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				switch (reader.varint()) {
					case (?raw) subnetType := subnetTypeOf(raw);
					case null return malformed("subnet_type");
				};
			} else if (tag.field == SUBNET_IS_HALTED_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				switch (reader.varint()) {
					case (?raw) isHalted := raw != 0;
					case null return malformed("is_halted");
				};
			} else if (tag.field == SUBNET_ADMINS_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (readPrincipalId(reader)) {
					case (?p) List.add(admins, p);
					case null return malformed("subnet_admins");
				};
			} else if (tag.field == SUBNET_RESOURCE_LIMITS_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.lengthDelimited()) {
					case null return malformed("resource_limits");
					case (?bytes) switch (decodeMaximumStateSize(bytes)) {
						case (?size) maximumStateSize := size;
						case null return malformed("resource_limits");
					};
				};
			} else if (not reader.skip(tag.wire)) {
				return malformed("subnet field " # Nat64.toText(tag.field));
			};
		};
		#ok({
			membership = List.toArray(membership);
			replica_version_id = replicaVersionId;
			subnet_type = subnetType;
			is_halted = isHalted;
			subnet_admins = List.toArray(admins);
			maximum_state_size = maximumStateSize;
		});
	};

	public func decodeDataCenterRecord(value : Blob) : Result<DataCenterRecord> {
		let reader = Protobuf.Reader(Blob.toArray(value));
		var id = "";
		var region = "";
		var owner = "";
		var gps : ?Gps = null;
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed("datacenter field tag");
			};
			if (tag.field == DC_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) { case (?t) id := t; case null return malformed("id") };
			} else if (tag.field == DC_REGION_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) { case (?t) region := t; case null return malformed("region") };
			} else if (tag.field == DC_OWNER_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) { case (?t) owner := t; case null return malformed("owner") };
			} else if (tag.field == DC_GPS_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.lengthDelimited()) {
					case null return malformed("gps");
					case (?bytes) switch (decodeGps(bytes)) {
						case (?g) gps := ?g;
						case null return malformed("gps");
					};
				};
			} else if (not reader.skip(tag.wire)) {
				return malformed("datacenter field " # Nat64.toText(tag.field));
			};
		};
		#ok({ id; region; owner; gps });
	};

	/// One shard of the routing table (a `canister_ranges_` value): its
	/// entries in order.
	public func decodeRoutingTable(value : Blob) : Result<[RoutingTableEntry]> {
		let reader = Protobuf.Reader(Blob.toArray(value));
		let entries = List.empty<RoutingTableEntry>();
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed("routing table field tag");
			};
			if (tag.field == ROUTING_TABLE_ENTRIES_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.lengthDelimited()) {
					case null return malformed("routing table entry");
					case (?bytes) switch (decodeRoutingEntry(bytes)) {
						case (?entry) List.add(entries, entry);
						case null return malformed("routing table entry");
					};
				};
			} else if (not reader.skip(tag.wire)) {
				return malformed("routing table field " # Nat64.toText(tag.field));
			};
		};
		#ok(List.toArray(entries));
	};

	/// A `SubnetId` message, as `nns_subnet_id` holds it: the subnet in its
	/// `principal_id`.
	public func decodeSubnetId(value : Blob) : Result<Principal> {
		let reader = Protobuf.Reader(Blob.toArray(value));
		var subnet : ?Principal = null;
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed("subnet id field tag");
			};
			if (tag.field == SUBNET_ID_PRINCIPAL_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (readPrincipalId(reader)) {
					case (?p) subnet := ?p;
					case null return malformed("principal_id");
				};
			} else if (not reader.skip(tag.wire)) {
				return malformed("subnet id field " # Nat64.toText(tag.field));
			};
		};
		switch (subnet) {
			case (?p) #ok(p);
			case null malformed("subnet id has no principal_id");
		};
	};

	/// The text of a failed read, for folding into a caller's own error.
	public func failureText(error : Error) : Text {
		switch (error) {
			case (#NotFound) "not found in the registry";
			case (#Failed reason) reason;
		};
	};

	// --- nested messages ---

	/// A `types.v1.PrincipalId` message, the principal in its `raw` field.
	func readPrincipalId(reader : Protobuf.Reader) : ?Principal {
		let ?bytes = reader.lengthDelimited() else return null;
		let inner = Protobuf.Reader(bytes);
		var principal : ?Principal = null;
		while (not inner.atEnd()) {
			let ?tag = inner.tag() else return null;
			if (tag.field == PRINCIPAL_ID_RAW_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				let ?p = readPrincipal(inner) else return null;
				principal := ?p;
			} else if (not inner.skip(tag.wire)) {
				return null;
			};
		};
		principal;
	};

	/// A value's `content`, as `rs/registry/transport/src/high_capacity.rs`
	/// reads it (`dechunkify_value`): only a set deletion marker is a
	/// deletion. No content at all, or an unset marker, is a present, empty
	/// value. A chunked value is named by its chunks' hashes.
	type Content = { #value : Blob; #deleted; #chunked : [Blob] };

	/// One key's run of values: the newest version among them, and the
	/// newest change when the key is kept. A key that isn't valid UTF-8 is
	/// never kept, but its versions still count.
	func decodeDelta(bytes : [Nat8], keep : Text -> Bool) : Result<{ key : Text; newest : ?Nat64; change : ?ReplyChange }> {
		// The key first, so that only a kept key's values are copied out.
		let key = deltaKey(bytes);
		let kept = switch (key) { case (?k) keep(k); case null false };
		let reader = Protobuf.Reader(bytes);
		var newest : ?(Nat64, ?Content) = null;
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) {
				case (?t) t;
				case null return malformed("delta field tag");
			};
			if (tag.field == DELTA_VALUES_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				let value = switch (reader.lengthDelimited()) {
					case null return malformed("delta value");
					case (?valueBytes) switch (decodeValue(valueBytes, kept)) {
						case null return malformed("delta value");
						case (?v) v;
					};
				};
				newest := switch (newest) {
					case (?(version, _)) if (value.0 > version) ?value else newest;
					case null ?value;
				};
			} else if (not reader.skip(tag.wire)) {
				return malformed("delta field " # Nat64.toText(tag.field));
			};
		};

		let keyText = switch (key) { case (?k) k; case null "" };
		switch (newest) {
			case null #ok({ key = keyText; newest = null; change = null });
			case (?(version, content)) {
				let change : ?ReplyChange = switch (content) {
					case null null;
					case (?#value value) ?#set({ value; version });
					case (?#deleted) ?#deleted(version);
					case (?#chunked chunks) ?#chunked({ version; chunks });
				};
				#ok({ key = keyText; newest = ?version; change });
			};
		};
	};

	/// Every `bytes` value of a repeated `field`; `null` on a malformed one.
	func decodeBlobs(bytes : [Nat8], field : Nat64) : ?[Blob] {
		let reader = Protobuf.Reader(bytes);
		let out = List.empty<Blob>();
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) { case (?t) t; case null return null };
			if (tag.field == field and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.blob()) { case (?b) List.add(out, b); case null return null };
			} else if (not reader.skip(tag.wire)) {
				return null;
			};
		};
		?List.toArray(out);
	};

	func deltaKey(bytes : [Nat8]) : ?Text {
		let reader = Protobuf.Reader(bytes);
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) { case (?t) t; case null return null };
			if (tag.field == DELTA_KEY_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				return reader.text();
			} else if (not reader.skip(tag.wire)) {
				return null;
			};
		};
		null;
	};

	/// A value's version, and its content when `kept`: the bytes of a value
	/// nobody keeps are stepped over, not copied.
	func decodeValue(bytes : [Nat8], kept : Bool) : ?(Nat64, ?Content) {
		let reader = Protobuf.Reader(bytes);
		var version : Nat64 = 0;
		var content : Content = #value("");
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) { case (?t) t; case null return null };
			if (tag.field == VALUE_VERSION_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				switch (reader.varint()) { case (?v) version := v; case null return null };
			} else if (kept and tag.field == VALUE_VALUE_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.blob()) { case (?v) content := #value(v); case null return null };
			} else if (kept and tag.field == VALUE_DELETION_MARKER_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				switch (reader.varint()) {
					case (?marker) content := if (marker == 0) #value("") else #deleted;
					case null return null;
				};
			} else if (kept and tag.field == VALUE_CHUNK_KEYS_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.lengthDelimited()) {
					case null return null;
					case (?keys) switch (decodeBlobs(keys, CHUNK_KEYS_SHA256S_FIELD)) {
						case null return null;
						case (?hashes) content := #chunked(hashes);
					};
				};
			} else if (not reader.skip(tag.wire)) {
				return null;
			};
		};
		?(version, if (kept) ?content else null);
	};

	/// An entry needs all three of its range's ends and its subnet: one
	/// missing any is malformed, not a range to guess at.
	func decodeRoutingEntry(bytes : [Nat8]) : ?RoutingTableEntry {
		let reader = Protobuf.Reader(bytes);
		var start : ?Principal = null;
		var end : ?Principal = null;
		var subnet : ?Principal = null;
		while (not reader.atEnd()) {
			let ?tag = reader.tag() else return null;
			if (tag.field == ROUTING_ENTRY_RANGE_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				let ?range = reader.lengthDelimited() else return null;
				let inner = Protobuf.Reader(range);
				while (not inner.atEnd()) {
					let ?rangeTag = inner.tag() else return null;
					if (rangeTag.field == RANGE_START_FIELD and rangeTag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
						let ?p = readIdMessage(inner) else return null;
						start := ?p;
					} else if (rangeTag.field == RANGE_END_FIELD and rangeTag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
						let ?p = readIdMessage(inner) else return null;
						end := ?p;
					} else if (not inner.skip(rangeTag.wire)) {
						return null;
					};
				};
			} else if (tag.field == ROUTING_ENTRY_SUBNET_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				let ?p = readIdMessage(reader) else return null;
				subnet := ?p;
			} else if (not reader.skip(tag.wire)) {
				return null;
			};
		};
		let (?s, ?e, ?id) = (start, end, subnet) else return null;
		?{ start = s; end = e; subnet_id = id };
	};

	/// A `types.v1.CanisterId` or `SubnetId` message: the principal in its
	/// `principal_id`, a `PrincipalId`.
	func readIdMessage(reader : Protobuf.Reader) : ?Principal {
		let ?bytes = reader.lengthDelimited() else return null;
		let inner = Protobuf.Reader(bytes);
		var principal : ?Principal = null;
		while (not inner.atEnd()) {
			let ?tag = inner.tag() else return null;
			if (tag.field == SUBNET_ID_PRINCIPAL_ID_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				let ?p = readPrincipalId(inner) else return null;
				principal := ?p;
			} else if (not inner.skip(tag.wire)) {
				return null;
			};
		};
		principal;
	};

	/// A `ResourceLimits` message's `maximum_state_size`, `0` where it sets
	/// none; every other field is skipped.
	func decodeMaximumStateSize(bytes : [Nat8]) : ?Nat64 {
		let reader = Protobuf.Reader(bytes);
		var size : Nat64 = 0;
		while (not reader.atEnd()) {
			let ?tag = reader.tag() else return null;
			if (tag.field == RESOURCE_LIMITS_MAXIMUM_STATE_SIZE_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				let ?raw = reader.varint() else return null;
				size := raw;
			} else if (not reader.skip(tag.wire)) {
				return null;
			};
		};
		?size;
	};

	func decodeGps(bytes : [Nat8]) : ?Gps {
		let reader = Protobuf.Reader(bytes);
		var latitude = 0.0;
		var longitude = 0.0;
		while (not reader.atEnd()) {
			let ?tag = reader.tag() else return null;
			if (tag.field == GPS_LATITUDE_FIELD and tag.wire == Protobuf.WIRE_FIXED32) {
				let ?bits = reader.fixed32() else return null;
				latitude := float32(bits);
			} else if (tag.field == GPS_LONGITUDE_FIELD and tag.wire == Protobuf.WIRE_FIXED32) {
				let ?bits = reader.fixed32() else return null;
				longitude := float32(bits);
			} else if (not reader.skip(tag.wire)) {
				return null;
			};
		};
		?{ latitude; longitude };
	};

	/// An IEEE 754 single from its bits, exactly: every single is a double.
	/// Motoko reads no float from its bits, so it is built from its parts.
	public func float32(bits : Nat32) : Float {
		let exponent = Nat32.toNat((bits >> 23) & 0xFF);
		let fraction = Nat32.toNat(bits & 0x7F_FFFF);
		let magnitude = if (exponent == 255) {
			if (fraction == 0) 1.0 / 0.0 else 0.0 / 0.0;
		} else if (exponent == 0) {
			// Subnormal: fraction × 2^-149.
			scale(Nat.toFloat(fraction), -149);
		} else {
			scale(Nat.toFloat(fraction + 0x80_0000), (exponent : Int) - 150);
		};
		if (bits >> 31 == 1) -magnitude else magnitude;
	};

	/// `x` × 2^`power`, by doublings or halvings, so exactly.
	func scale(x : Float, power : Int) : Float {
		var out = x;
		var left = power;
		while (left > 0) { out *= 2.0; left -= 1 };
		while (left < 0) { out /= 2.0; left += 1 };
		out;
	};

	func readEndpoint(reader : Protobuf.Reader) : ?ConnectionEndpoint {
		switch (reader.lengthDelimited()) {
			case null null;
			case (?bytes) decodeConnectionEndpoint(bytes);
		};
	};

	func decodeConnectionEndpoint(bytes : [Nat8]) : ?ConnectionEndpoint {
		let reader = Protobuf.Reader(bytes);
		var ipAddr = "";
		var port : Nat32 = 0;
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) { case (?t) t; case null return null };
			if (tag.field == ENDPOINT_IP_ADDR_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) { case (?t) ipAddr := t; case null return null };
			} else if (tag.field == ENDPOINT_PORT_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				switch (readNat32(reader)) { case (?p) port := p; case null return null };
			} else if (not reader.skip(tag.wire)) {
				return null;
			};
		};
		?{ ip_addr = ipAddr; port };
	};

	func readIPv4Config(reader : Protobuf.Reader) : ?IPv4InterfaceConfig {
		switch (reader.lengthDelimited()) {
			case null null;
			case (?bytes) decodeIPv4Config(bytes);
		};
	};

	func decodeIPv4Config(bytes : [Nat8]) : ?IPv4InterfaceConfig {
		let reader = Protobuf.Reader(bytes);
		var ipAddr = "";
		let gateways = List.empty<Text>();
		var prefixLength : Nat32 = 0;
		while (not reader.atEnd()) {
			let tag = switch (reader.tag()) { case (?t) t; case null return null };
			if (tag.field == IPV4_IP_ADDR_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) { case (?t) ipAddr := t; case null return null };
			} else if (tag.field == IPV4_GATEWAY_IP_ADDR_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) { case (?t) List.add(gateways, t); case null return null };
			} else if (tag.field == IPV4_PREFIX_LENGTH_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				switch (readNat32(reader)) { case (?p) prefixLength := p; case null return null };
			} else if (not reader.skip(tag.wire)) {
				return null;
			};
		};
		?{
			ip_addr = ipAddr;
			gateway_ip_addr = List.toArray(gateways);
			prefix_length = prefixLength;
		};
	};

	/// Decoded leniently — it is only ever rendered into a message, so a
	/// field we can't read is dropped rather than escalated into a second,
	/// less informative error.
	func decodeRegistryError(bytes : [Nat8]) : RegistryError {
		let reader = Protobuf.Reader(bytes);
		var code : Nat64 = 0;
		var reason = "";
		label fields while (not reader.atEnd()) {
			let tag = switch (reader.tag()) { case (?t) t; case null break fields };
			if (tag.field == ERROR_CODE_FIELD and tag.wire == Protobuf.WIRE_VARINT) {
				switch (reader.varint()) { case (?c) code := c; case null break fields };
			} else if (tag.field == ERROR_REASON_FIELD and tag.wire == Protobuf.WIRE_LENGTH_DELIMITED) {
				switch (reader.text()) { case (?t) reason := t; case null break fields };
			} else if (not reader.skip(tag.wire)) {
				break fields;
			};
		};
		{ code; reason };
	};

	// --- scalars ---

	/// A `bytes` field holding a principal. `null` past 29 bytes, which is
	/// the longest a principal can be and would otherwise trap
	/// `Principal.fromBlob`.
	func readPrincipal(reader : Protobuf.Reader) : ?Principal {
		switch (reader.blob()) {
			case null null;
			case (?bytes) if (bytes.size() > MAX_PRINCIPAL_BYTES) null else ?Principal.fromBlob(bytes);
		};
	};

	func readNat32(reader : Protobuf.Reader) : ?Nat32 {
		switch (reader.varint()) {
			case null null;
			case (?value) if (value > MAX_U32) null else ?Nat64.toNat32(value);
		};
	};

	func subnetTypeOf(value : Nat64) : SubnetType {
		switch (value) {
			case 0 #unspecified;
			case 1 #application;
			case 2 #system_;
			case 4 #verified_application;
			case 5 #cloud_engine;
			case other #unknown(other);
		};
	};

	/// The numbering is the registry's, not ordered by class: `type3.1` is
	/// 5 and `type1.1` is 6.
	func rewardType(value : Nat64) : NodeRewardType {
		switch (value) {
			case 0 #unspecified;
			case 1 #type0;
			case 2 #type1;
			case 3 #type2;
			case 4 #type3;
			case 5 #type3_1;
			case 6 #type1_1;
			case 7 #type4;
			case 8 #type4_1;
			case 9 #type4_2;
			case 10 #type4_3;
			case 11 #type4_4;
			case 12 #type4_5;
			case other #unknown(other);
		};
	};

	func errorText(error : RegistryError) : Text {
		let code = "registry error " # Nat64.toText(error.code);
		if (error.reason == "") code else code # ": " # error.reason;
	};

	func malformed<T>(what : Text) : Result<T> = #err(#Failed("malformed registry reply: " # what));
};
