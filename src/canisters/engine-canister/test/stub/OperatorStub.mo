/// A stand-in for an engine's operator in the engine canister's rename
/// PocketIC suite: `getRole`, answering the role a test sets for a principal
/// (none by default), as the operator's own query does, and remembering who
/// it was asked about. Compiled at test time by
/// `common::motoko::compile_actor`; not part of any build.

import Array "mo:core/Array";
import Map "mo:core/Map";
import Principal "mo:core/Principal";

persistent actor {

	public type Role = {
		#PlatformAdmin;
		#EngineOwner;
		#EngineAdmin;
		#EngineDeveloper;
	};

	let roles = Map.empty<Principal, Role>();
	var asked : [Principal] = [];

	public func setRole(p : Principal, role : ?Role) : async () {
		switch (role) {
			case (?r) Map.add(roles, Principal.compare, p, r);
			case null Map.remove(roles, Principal.compare, p);
		};
	};

	// An update, not the operator's query, so the stub can remember who it
	// was asked about: the engine canister calls it replicated either way.
	public func getRole(args : { principal_id : ?Principal }) : async {
		role : ?Role;
	} {
		switch (args.principal_id) {
			case (?p) {
				asked := Array.concat(asked, [p]);
				{ role = Map.get(roles, Principal.compare, p) };
			};
			case null { { role = null } };
		};
	};

	/// Every principal `getRole` was asked about, in order.
	public query func askedAbout() : async [Principal] {
		asked;
	};
};
