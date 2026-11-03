/// Auth predicates over the platform-admin set and per-engine ACL.
///
/// `mo:core/Map` is mutable; the mutating helpers here (add/remove
/// platform admin) mutate the captured map in place. The read predicates
/// are pure.
///
/// `acls` is the same store `Acl.Service` owns — this service only reads
/// it, to answer "what role does `caller` hold on this engine?".

import Map "mo:core/Map";
import Option "mo:core/Option";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Types "./Types";

module {

	public type Acls = Map.Map<Types.EngineId, Map.Map<Principal, Types.Role>>;
	public type PlatformAdmins = Map.Map<Principal, ()>;

	/// Whether `caller` is the owner `engine`'s record names: who may delete
	/// and rename it without the backend. The record, not this canister's
	/// ACL, whose `#Owner` set doubles as the subnet's admins. Never the
	/// anonymous principal.
	public func isRecordOwner(caller : Principal, engine : Types.Engine) : Bool {
		not Principal.isAnonymous(caller) and Principal.equal(caller, engine.owner);
	};

	public class Service(admins : PlatformAdmins, acls : Acls, selfPrincipal : () -> Principal) {

		public func addPlatformAdmin(p : Principal) = Map.add(admins, Principal.compare, p, ());

		public func removePlatformAdmin(p : Principal) = Map.remove(admins, Principal.compare, p);

		public func platformAdminCount() : Nat = Map.size(admins);

		/// The canister's own principal is an admin, so it can reach its own
		/// admin endpoints by self-call. A predicate rather than a stored
		/// entry, so it cannot be removed and does not count towards
		/// [platformAdminCount]'s last-admin guard. Not a widening: only this
		/// canister's own code can originate a self-call, and it already has
		/// unrestricted access to this state.
		public func isPlatformAdmin(p : Principal) : Bool = Principal.equal(p, selfPrincipal()) or Option.isSome(Map.get(admins, Principal.compare, p));

		/// Platform admins are synthesized as `#Owner` on every engine.
		public func roleFor(caller : Principal, engineId : Types.EngineId) : ?Types.Role {
			if (isPlatformAdmin(caller)) { return ?#Owner };
			switch (Map.get(acls, Text.compare, engineId)) {
				case null null;
				case (?m) Map.get(m, Principal.compare, caller);
			};
		};

		/// Whether `p` may manage the engine's payments — change its top-ups,
		/// its card — as a payment processor asks before it acts for a
		/// signed-in user: an `#Owner` or `#Admin` on the engine's own ACL.
		/// The anonymous principal never may, and a platform admin is not
		/// synthesized in as [roleFor] does: the backend's principal runs
		/// OpenCloud, it does not pay for engines, and a processor asking
		/// about it should hear no.
		public func managesPayments(p : Principal, engineId : Types.EngineId) : Bool = Option.isSome(aclRole(p, engineId));

		/// `p`'s own role on the engine's ACL, as `getEngineFunding` answers
		/// it to a payment processor: `null` for the anonymous principal and
		/// for a platform admin with no role of its own, never synthesized in
		/// as [roleFor] does.
		public func aclRole(p : Principal, engineId : Types.EngineId) : ?Types.Role {
			if (Principal.isAnonymous(p)) return null;
			switch (Map.get(acls, Text.compare, engineId)) {
				case null null;
				case (?m) Map.get(m, Principal.compare, p);
			};
		};

		public func requireOwnerOrAdmin(caller : Principal, engineId : Types.EngineId) : Types.Result<()> {
			switch (roleFor(caller, engineId)) {
				case (?_) #ok(());
				case null #err(#Unauthorized);
			};
		};

		public func requireOwner(caller : Principal, engineId : Types.EngineId) : Types.Result<()> {
			switch (roleFor(caller, engineId)) {
				case (?#Owner) #ok(());
				case _ #err(#Unauthorized);
			};
		};
	};
};
