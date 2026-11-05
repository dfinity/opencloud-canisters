/// engine-operator — is a caller a canister on this engine?
///
/// No system API reports a caller's subnet. So the caller must be a canister
/// (an opaque principal, which no user can sign as), and the NNS registry's
/// routing table (`get_subnet_for_canister`) must place it on the operator's
/// subnet. The registry is off-subnet, so the lookup is bounded-wait.
///
/// A "yes" is cached (transiently) for `CACHE_TTL_NS`, so a canister pays one
/// lookup an hour, not one per request. A "no" is never cached: it could
/// outlive a migration onto the engine.

import Error "mo:core/Error";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Time "mo:core/Time";

import Registry "./Registry";

module {

	/// Also how long a canister migrated off the engine can go on calling.
	public let CACHE_TTL_NS : Int = 3_600_000_000_000; // 1 h

	/// Verified same-engine canisters and when they were verified.
	public type Cache = Map.Map<Principal, Int>;

	public func emptyCache() : Cache = Map.empty<Principal, Int>();

	public type Verdict = {
		/// A canister on `subnet`.
		#sameEngine;
		/// A user, or a canister on another subnet.
		#other;
		/// The registry could not be asked; the caller may or may not qualify.
		#unknown : Text;
	};

	/// Whether `caller` is a canister on `subnet` (the operator's own).
	public func verify(cache : Cache, caller : Principal, subnet : Principal) : async Verdict {
		if (not caller.isCanister()) return #other;
		switch (cache.get(caller)) {
			case (?verifiedAt) if (Time.now() - verifiedAt < CACHE_TTL_NS) return #sameEngine;
			case null ();
		};
		try {
			switch (await (with timeout = Registry.CALL_TIMEOUT_SECONDS) Registry.registry.get_subnet_for_canister({ principal = ?caller })) {
				case (#Ok({ subnet_id = ?callerSubnet })) {
					if (callerSubnet != subnet) {
						cache.remove(caller);
						return #other;
					};
					cache.add(caller, Time.now());
					#sameEngine;
				};
				case (#Ok({ subnet_id = null })) #other;
				// The routing table places it nowhere ("Invalid canister ID").
				// Only a failed call is inconclusive.
				case (#Err(_)) #other;
			};
		} catch (e) {
			#unknown("registry call failed: " # Error.message(e));
		};
	};
};
