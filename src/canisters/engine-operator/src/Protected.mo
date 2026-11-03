/// engine-operator protected-canister storage.
///
/// The set of canister ids the engine has marked "protected" — canisters
/// whose SOLE controller is this operator. A `Set<Principal>` keyed by the
/// canister id, so adds are idempotent; helpers mutate the passed set in
/// place (as in `Domains.mo`) and the `Api` is stateless.
///
/// It is a stable field directly (plain data, no frozen-stored-form dance
/// like governance), minted empty by the `AddProtectedCanisters` migration.

import Principal "mo:core/Principal";
import Set "mo:core/Set";

module {

	/// The set of protected canister ids.
	public type Protected = Set.Set<Principal>;

	public class Api() {

		public func empty() : Protected = Set.empty<Principal>();

		/// Add `canisterId` to the set. Idempotent — returns whether the set
		/// changed (i.e. the id was newly added).
		public func add(p : Protected, canisterId : Principal) : Bool {
			if (Set.contains(p, Principal.compare, canisterId)) {
				false;
			} else {
				Set.add(p, Principal.compare, canisterId);
				true;
			};
		};

		/// Remove `canisterId` from the set. Returns whether the set changed
		/// (i.e. the id was present).
		public func remove(p : Protected, canisterId : Principal) : Bool {
			if (Set.contains(p, Principal.compare, canisterId)) {
				Set.remove(p, Principal.compare, canisterId);
				true;
			} else {
				false;
			};
		};

		/// Whether `canisterId` is protected.
		public func contains(p : Protected, canisterId : Principal) : Bool = Set.contains(p, Principal.compare, canisterId);

		/// All protected canister ids, sorted (the `Set` iterates in
		/// `Principal` order, giving a stable, deterministic listing
		/// regardless of insertion order).
		public func list(p : Protected) : [Principal] = Set.toArray(p);
	};
};
