/// engine-operator: the audit log, who changed what on the engine without a
/// proposal.
///
/// The proposal record (`Governance.mo`) already says who asked for a governed
/// change, who voted and how it ended, so what a proposal did is not recorded
/// here. A change made directly (the owner adds a member, a person joins with
/// an invite link) leaves no proposal, and this is its only record.
///
/// Stable, unlike `ActivityLog.mo`, which keeps what the operator itself did.
///
/// `kind` is a `Text`, so a new kind needs no migration and an older client
/// shows it as it is. A kind already stored must never change its string.

import Nat "mo:core/Nat";

import ActivityLog "./ActivityLog";
import Ring "./Ring";
import Types "./Types";

module {

	/// The `AddAuditLog` migration mints the log with this many slots. Another
	/// capacity needs a migration that copies the entries over.
	public let CAPACITY : Nat = 2_000;

	/// The most entries one read gives, and what it gives when not told.
	public let MAX_LIMIT : Nat = 100;

	// `subject` is the member and `role` their role.
	public let MEMBER_ADDED : Text = "member.added";
	public let MEMBER_REMOVED : Text = "member.removed";
	// `role` is the role the link gives, `detail` the invite's id. Never its
	// name: every member reads this log, and only the owner and the admins may
	// list invites.
	public let INVITE_CREATED : Text = "invite.created";
	public let INVITE_REVOKED : Text = "invite.revoked";

	// How a member came in, the `detail` of a `MEMBER_ADDED` that was not an
	// `addMember` call.
	public let VIA_INVITE : Text = "invite";
	public let VIA_ENGINE_CANISTER : Text = "engine-canister";

	/// `seq` counts every entry ever recorded and goes on across upgrades.
	/// `actor_id` is on whose authority the change was made: the owner for a
	/// member who joined with the owner's link. `count` is how many times it
	/// happened, for entries that stand for a run of the same thing.
	public type Entry = {
		seq : Nat;
		at : Int;
		kind : Text;
		actor_id : ?Principal;
		subject : ?Principal;
		canister_ids : [Principal];
		role : ?Types.Role;
		detail : ?Text;
		count : Nat;
	};

	public type Log = Ring.Ring<Entry>;

	public type Event = {
		kind : Text;
		actor_id : ?Principal;
		subject : ?Principal;
		canister_ids : [Principal];
		role : ?Types.Role;
		detail : ?Text;
	};

	public func record(log : Log, at : Int, event : Event) {
		let detail = switch (event.detail) {
			case (?d) ?ActivityLog.clip(d);
			case null null;
		};
		Ring.add<Entry>(log, func(seq) = { event with seq; at; detail; count = 1 });
	};

	/// Newest first: at most `limit` entries (`MAX_LIMIT` when null or zero,
	/// and never more), older than `before_seq` when given.
	public func page(log : Log, before_seq : ?Nat, limit : ?Nat) : [Entry] {
		let wanted = switch (limit) {
			case (?n) if (n == 0) MAX_LIMIT else Nat.min(n, MAX_LIMIT);
			case null MAX_LIMIT;
		};
		Ring.page(log, before_seq, wanted);
	};
};
