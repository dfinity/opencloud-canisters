/// Per-engine ACL. Doubles as the engine's subnet-admin set:
/// every ACL entry (owner + admins) is a subnet admin. Platform
/// admins are implicit subnet admins on every engine and live in
/// their own map, not here.
///
/// `mo:core/Map` is mutable. Store-level writes (`seedOwner`,
/// `seedOwnerAndAdmins`, `drop`) mutate the captured outer map in place.
/// `setAdmins` deliberately does NOT mutate the store: it returns a
/// fresh proposed inner ACL so `main.mo` can call the controller first
/// and only commit the ACL (via `commit`) on success.

import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Types "./Types";

module {

	public type EngineAcl = Map.Map<Principal, Types.Role>;
	public type Store = Map.Map<Types.EngineId, EngineAcl>;

	public class Service(store : Store) {

		public func seedOwner(id : Types.EngineId, owner : Principal) {
			let acl = Map.empty<Principal, Types.Role>();
			Map.add(acl, Principal.compare, owner, #Owner);
			Map.add(store, Text.compare, id, acl);
		};

		/// Owner + `#Admin` for each principal in `admins`. Overwrites
		/// any prior ACL for `id`.
		public func seedOwnerAndAdmins(
			id : Types.EngineId,
			owner : Principal,
			admins : [Principal]
		) {
			let acl = Map.empty<Principal, Types.Role>();
			Map.add(acl, Principal.compare, owner, #Owner);
			for (p in admins.vals()) {
				if (not Principal.equal(p, owner)) {
					Map.add(acl, Principal.compare, p, #Admin);
				};
			};
			Map.add(store, Text.compare, id, acl);
		};

		public func drop(id : Types.EngineId) = Map.remove(store, Text.compare, id);

		/// Principals in the ACL. Owner + admins; iteration order is ascending by principal.
		public func subnetAdmins(id : Types.EngineId) : [Principal] {
			switch (Map.get(store, Text.compare, id)) {
				case null [];
				case (?acl) Iter.toArray(Map.keys(acl));
			};
		};

		/// Compute the proposed ACL for the full desired admin set
		/// `admins`, WITHOUT mutating the store. The set replaces the
		/// current ACL and is adopted **verbatim**: the caller is
		/// responsible for including every mandatory principal. Each entry
		/// in `required` (e.g. the owner + engine-operator) must appear in
		/// `admins` or the call is rejected with `#BadRequest` — the ACL
		/// never silently re-adds a missing one. The `owner` is recorded
		/// as `#Owner`, every other principal as `#Admin`. Returns the
		/// fresh inner ACL and its key set. Commit it with [`commit`] once
		/// the downstream controller call succeeds.
		public func setAdmins(
			id : Types.EngineId,
			owner : Principal,
			admins : [Principal],
			required : [(Principal, Text)]
		) : Types.Result<(EngineAcl, [Principal])> {
			switch (Map.get(store, Text.compare, id)) {
				case (?_) ();
				case null return #err(#NotFound);
			};

			// Every mandatory principal must be part of the desired set —
			// reject rather than silently re-add it.
			for ((p, name) in required.vals()) {
				if (not contains(admins, p)) {
					return #err(#BadRequest(name # " must be a subnet admin"));
				};
			};

			let next = Map.empty<Principal, Types.Role>();
			for (p in admins.vals()) {
				if (Principal.equal(p, owner)) {
					Map.add(next, Principal.compare, p, #Owner);
				} else {
					Map.add(next, Principal.compare, p, #Admin);
				};
			};

			#ok((next, Iter.toArray(Map.keys(next))));
		};

		/// Whether `p` appears in `xs`.
		func contains(xs : [Principal], p : Principal) : Bool {
			for (x in xs.vals()) { if (Principal.equal(x, p)) return true };
			false;
		};

		/// Persist a proposed ACL produced by [`setAdmins`].
		public func commit(id : Types.EngineId, acl : EngineAcl) = Map.add(store, Text.compare, id, acl);
	};
};
