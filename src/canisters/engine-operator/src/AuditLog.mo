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

import Array "mo:core/Array";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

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

	// `canister_ids` are the canisters it changed.
	public let CANISTER_CREATED : Text = "canister.created";
	public let CANISTER_INSTALLED : Text = "canister.installed";
	public let CANISTER_SETTINGS_CHANGED : Text = "canister.settings_changed";
	public let CANISTER_PROTECTED : Text = "canister.protected";
	public let CANISTER_UNPROTECTED : Text = "canister.unprotected";
	public let CANISTER_DELETED : Text = "canister.deleted";
	public let SNAPSHOT_TAKEN : Text = "snapshot.taken";
	// `detail` is the domain, and `canister_ids` the canister it leads to: none
	// for a domain of the engine itself.
	public let DOMAIN_ADDED : Text = "domain.added";
	public let DOMAIN_REMOVED : Text = "domain.removed";
	// `detail` is `<action kind>: <policy>`, as `policyText` writes it.
	public let POLICY_CHANGED : Text = "policy.changed";
	// A member's call the operator refused because of who called or because the
	// canister is protected. `detail` is `<call>: <reason>`.
	public let CALL_REFUSED : Text = "call.refused";

	/// The most canisters one entry holds. A larger batch is recorded as
	/// several entries, so no canister is left out.
	public let MAX_CANISTERS : Nat = 20;

	/// A member's refused calls to one method within an hour are one entry, so
	/// a script that keeps trying cannot push the changes out of the log.
	public let REFUSAL_WINDOW_NS : Int = 3_600_000_000_000;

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
		let total = event.canister_ids.size();
		var from = 0;
		loop {
			let canister_ids = Array.sliceToArray(event.canister_ids, from, Nat.min(from + MAX_CANISTERS, total));
			Ring.add<Entry>(log, func(seq) = { event with seq; at; canister_ids; detail; count = 1 });
			from += MAX_CANISTERS;
		} while (from < total);
	};

	/// The first `MAX_CANISTERS` different ids: a caller may repeat one.
	func firstDistinct(ids : [Principal]) : [Principal] {
		let out = List.empty<Principal>();
		for (id in ids.values()) {
			if (List.size(out) == MAX_CANISTERS) return List.toArray(out);
			if (List.find<Principal>(out, func(c) = c == id) == null) List.add(out, id);
		};
		List.toArray(out);
	};

	/// Record that `caller`'s `call` on `canister_ids` was refused, or count it
	/// on the entry of the last hour. That entry keeps its time, its place and
	/// its first reason, and gains the canisters it did not name, up to
	/// `MAX_CANISTERS`.
	public func recordRefusal(log : Log, at : Int, caller : Principal, call : Text, canister_ids : [Principal], reason : Text) {
		let prefix = call # ": ";
		let earlier = Ring.findRecent<Entry>(
			log,
			func(e) = at - e.at < REFUSAL_WINDOW_NS,
			func(e) = e.kind == CALL_REFUSED and e.actor_id == ?caller and (
				switch (e.detail) {
					case (?d) Text.startsWith(d, #text prefix);
					case null false;
				}
			)
		);
		switch (earlier) {
			case (?e) {
				Ring.replace(log, e.seq, { e with canister_ids = firstDistinct(e.canister_ids.concat(canister_ids)); count = e.count + 1 });
			};
			case null record(
				log,
				at,
				{
					kind = CALL_REFUSED;
					actor_id = ?caller;
					subject = null;
					canister_ids = firstDistinct(canister_ids);
					role = null;
					detail = ?(prefix # reason);
				}
			);
		};
	};

	/// The kind of a management call `proxy` relayed, `null` for one that
	/// changes nothing worth an entry: a read, a chunk upload, or the stop and
	/// start around an install.
	public func relayedKind(method : Text) : ?Text {
		switch (method) {
			case ("install_code" or "install_chunked_code") ?CANISTER_INSTALLED;
			case ("update_settings") ?CANISTER_SETTINGS_CHANGED;
			case _ null;
		};
	};

	/// `null` is the engine's default for the action.
	public func policyText(policy : ?Types.Policy) : Text {
		switch (policy) {
			case null "default";
			case (?#None) "none";
			case (?#Approvals({ count })) "approvals " # Nat.toText(switch (count) { case (?n) n; case null 1 });
			case (?#Majority({ percent })) "majority " # (switch (percent) { case (?n) Nat.toText(n) # "%"; case null "default" });
			case (?#Unanimous) "unanimous";
		};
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
