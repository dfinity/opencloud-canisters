/// NNS registry canister actor reference for subnet-node discovery, and for
/// a calling canister's subnet (`EngineCallers.mo`).
///
/// The operator reads its own subnet's membership from the registry's
/// candid `get_subnet` query. A TYPED actor call (not the protobuf
/// `get_value`): this is what lets the refresh attach `(with timeout)` so
/// the cross-subnet call is bounded-wait (see `main.mo` — a CloudEngine
/// subnet rejects unbounded-wait off-subnet calls).
///
/// Only the `membership` field of the registry's `SubnetRecord` is declared
/// — candid decodes a record by field name, so the record's many other
/// fields are tolerated and dropped. Mirrors
/// `src/backend/src/canister_clients/registry.rs`; keep the two in step.

import Iter "mo:core/Iter";
import Principal "mo:core/Principal";

module {

	/// The NNS registry. Its id is fixed (index 0 of the NNS subnet), so it
	/// is identical on mainnet, every ic-prep testnet and under PocketIC.
	public let REGISTRY_CANISTER_ID : Text = "rwlgt-iiaaa-aaaaa-aaaaa-cai";

	/// Best-effort-response deadline for `get_subnet`, in seconds. Comfortably
	/// longer than an XNet round trip, and far shorter than the refresh
	/// interval it serves, so a timed-out attempt is simply retried on the
	/// next tick.
	public let CALL_TIMEOUT_SECONDS : Nat32 = 30;

	/// Maximum length of an IC principal in bytes. `Principal.fromBlob`
	/// traps on anything longer, so oversized `membership` entries are
	/// dropped rather than taking the refresh down with them.
	let MAX_PRINCIPAL_BYTES : Nat = 29;

	public type GetSubnetArgs = { subnet_id : ?Principal };

	/// The subset of the registry's `SubnetRecord` the operator reads.
	/// `membership` is the subnet's live node set, each entry raw principal
	/// bytes (`vec blob`).
	public type SubnetRecord = { membership : [Blob] };

	public type GetSubnetResult = { #Ok : SubnetRecord; #Err : Text };

	/// `get_subnet_for_canister`: the subnet the routing table places
	/// `principal` on.
	public type GetSubnetForCanisterArgs = { principal : ?Principal };

	public type GetSubnetForCanisterResult = {
		#Ok : { subnet_id : ?Principal };
		#Err : Text;
	};

	public type Registry = actor {
		get_subnet : GetSubnetArgs -> async GetSubnetResult;
		get_subnet_for_canister : GetSubnetForCanisterArgs -> async GetSubnetForCanisterResult;
	};

	public let registry : Registry = actor (REGISTRY_CANISTER_ID);

	/// Decode `membership` into node principals, skipping any entry whose raw
	/// bytes cannot be a principal (too long). Mirrors the Rust client, which
	/// drops undecodable entries the same way.
	public func nodePrincipals(membership : [Blob]) : [Principal] {
		let decodable = Iter.filter<Blob>(
			membership.values(),
			func(b) = b.size() <= MAX_PRINCIPAL_BYTES
		);
		Iter.toArray(Iter.map<Blob, Principal>(decodable, Principal.fromBlob));
	};
};
