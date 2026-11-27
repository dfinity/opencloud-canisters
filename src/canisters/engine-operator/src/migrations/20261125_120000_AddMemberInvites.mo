/// Migration 20: member invites.
///
/// One new stable field, empty on introduction:
///   * `memberInvites`: the invites that let a person join the engine with
///     their own principal, by id, and the next id (see `MemberInvites.mo`).
///     The types are spelled out here, so a later change to them arrives as
///     a migration of its own.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";

module {
	type Role = {
		#PlatformAdmin;
		#EngineOwner;
		#EngineAdmin;
		#EngineDeveloper;
	};

	type Redeemed = { by : Principal; at : Int; proposalId : ?Nat };

	type Invite = {
		tokenHash : Blob;
		name : Text;
		role : Role;
		engineName : ?Text;
		createdBy : Principal;
		createdAt : Int;
		expiresAt : Int;
		redeemed : ?Redeemed;
	};

	public func migration(_ : {}) : {
		memberInvites : { invites : Map.Map<Nat, Invite>; var nextId : Nat };
	} {
		{ memberInvites = { invites = Map.empty<Nat, Invite>(); var nextId = 0 } };
	};
};
