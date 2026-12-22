/// Migration 25: the audit log.
///
/// One new stable field, empty on introduction:
///   * `auditLog`: the changes made without a proposal, the most recent
///     2,000 (see `AuditLog.mo`). What happened before this step was never
///     recorded, so the log starts here.
///
/// Its type is spelled out, so a later change to the entry arrives as a
/// migration of its own. Output-only: existing state carries through.

import VarArray "mo:core/VarArray";

module {
	type Role = { #EngineOwner; #PlatformAdmin; #EngineAdmin; #EngineDeveloper };

	type Entry = {
		seq : Nat;
		at : Int;
		kind : Text;
		actor_id : ?Principal;
		subject : ?Principal;
		canister_ids : [Principal];
		role : ?Role;
		detail : ?Text;
		count : Nat;
	};

	public func migration(_ : {}) : {
		auditLog : { slots : [var ?Entry]; var next : Nat };
	} {
		{
			auditLog = {
				slots = VarArray.repeat<?Entry>(null, 2_000);
				var next = 0;
			};
		};
	};
};
