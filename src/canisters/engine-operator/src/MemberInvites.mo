/// engine-operator member invites.
///
/// An invite lets a person join the engine with their own principal: an
/// owner or an admin gives a name and a role, and gets a link with a token.
/// Whoever opens the link and signs in redeems it. The operator keeps only
/// the token's SHA-256, so nobody reads the token again, the creator
/// included. A token works once, until its invite expires or is revoked.
///
/// An invite holds its name until the name is written: while it is open,
/// and while the proposal its redeem submitted waits (see `holdsName`). A
/// redeemed invite stays until it expires, so the person who redeemed it can
/// see how it went.
///
/// Who may create, list, revoke and redeem is decided in `main.mo`; this
/// module holds the map and its rules. A stable field, from the
/// `AddMemberInvites` migration.

import Char "mo:core/Char";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Sha256 "mo:sha2/Sha256";

import AppRecords "./AppRecords";
import Names "./Names";
import Types "./Types";

module {

	/// The most open invites on one engine.
	public let MAX_OPEN_INVITES : Nat = 20;

	/// How long an invite works: 7 days, in nanoseconds.
	public let INVITE_TTL_NS : Int = 604_800_000_000_000;

	/// The random bytes in a token. Sent as twice as many hex digits.
	public let TOKEN_BYTES : Nat = 32;

	/// The most invites the operator keeps, redeemed ones included: a
	/// redeemed invite stays until it expires, so this bounds the map that
	/// create, redeem and every name write scan.
	public let MAX_STORED_INVITES : Nat = 100;

	/// The longest engine name an invite keeps, in bytes.
	public let MAX_ENGINE_NAME_BYTES : Nat = 100;

	/// Who redeemed an invite, when, and the proposal that adds them while
	/// the add waits for approval (`null` once the name is written).
	public type Redeemed = {
		by : Principal;
		at : Int;
		proposalId : ?Nat;
	};

	public type Invite = {
		tokenHash : Blob;
		name : Text;
		role : Types.Role;
		// The engine's name as the creator's console showed it, for the page
		// that opens the link: a person who is not a member cannot read it.
		engineName : ?Text;
		createdBy : Principal;
		createdAt : Int;
		expiresAt : Int;
		redeemed : ?Redeemed;
	};

	public type State = {
		invites : Map.Map<Nat, Invite>;
		var nextId : Nat;
	};

	/// The token for `entropy` (`raw_rand` gives `TOKEN_BYTES` bytes), as
	/// lowercase hex.
	public func tokenFromEntropy(entropy : Blob) : ?Text {
		if (entropy.size() < TOKEN_BYTES) return null;
		?AppRecords.hexOf(entropy);
	};

	/// What the operator keeps of `token`.
	public func hashToken(token : Text) : Blob = Sha256.fromBlob(#sha256, Text.encodeUtf8(token));

	/// Whether `invite` still works for a first redeem at `now`.
	public func isOpen(invite : Invite, now : Int) : Bool = invite.redeemed == null and now < invite.expiresAt;

	/// Remove the invites that expired by `now`, except one whose proposal
	/// is still pending (`releaseSettled` runs first): it holds its name until
	/// the vote settles, whatever its token's expiry.
	public func purge(state : State, now : Int) {
		let expired = Iter.toArray(
			Iter.filter<(Nat, Invite)>(
				Map.entries(state.invites),
				func((_, i)) = now >= i.expiresAt and not awaitsProposal(i)
			)
		);
		for ((id, _) in expired.vals()) Map.remove(state.invites, Nat.compare, id);
	};

	/// The open invites at `now`, oldest first.
	public func open(state : State, now : Int) : [(Nat, Invite)] {
		Iter.toArray(Iter.filter<(Nat, Invite)>(Map.entries(state.invites), func((_, i)) = isOpen(i, now)));
	};

	public func countOpen(state : State, now : Int) : Nat = open(state, now).size();

	/// Whether `invite` was redeemed into a proposal that has not settled
	/// (see `releaseSettled`).
	func awaitsProposal(invite : Invite) : Bool {
		switch (invite.redeemed) {
			case (?{ proposalId = ?_ }) true;
			case _ false;
		};
	};

	/// Whether `invite` holds its name and a slot of its role at `now`: open
	/// until it expires, or redeemed into a proposal that has not settled,
	/// which may still be adopted or running after the expiry.
	public func holdsName(invite : Invite, now : Int) : Bool {
		switch (invite.redeemed) {
			case null now < invite.expiresAt;
			case (?{ proposalId = ?_ }) true;
			case (?{ proposalId = null }) false;
		};
	};

	/// The invites that hold a name at `now`.
	public func countHolding(state : State, now : Int) : Nat {
		var n = 0;
		for ((_, i) in Map.entries(state.invites)) {
			if (holdsName(i, now)) n += 1;
		};
		n;
	};

	/// The invites of `role` that hold a slot of it at `now`.
	public func countHoldingOfRole(state : State, role : Types.Role, now : Int) : Nat {
		var n = 0;
		for ((_, i) in Map.entries(state.invites)) {
			if (holdsName(i, now) and i.role == role) n += 1;
		};
		n;
	};

	/// Drop the proposal of each redeemed invite whose proposal `pending` says
	/// has settled: the invite stops holding its name and its slot, and stays
	/// redeemed, so its token still works only once. It stays at least until
	/// `keepUntil`, so its redeemer can still read the outcome.
	public func releaseSettled(state : State, pending : Nat -> Bool, keepUntil : Int) {
		let entries = Iter.toArray(Map.entries(state.invites));
		for ((id, i) in entries.vals()) {
			switch (i.redeemed) {
				case (?r) {
					switch (r.proposalId) {
						case (?p) if (not pending(p)) {
							let expiresAt = if (keepUntil > i.expiresAt) keepUntil else i.expiresAt;
							Map.add(state.invites, Nat.compare, id, { i with redeemed = ?{ r with proposalId = null }; expiresAt });
						};
						case null ();
					};
				};
				case null ();
			};
		};
	};

	/// Whether an invite holds a name that matches `name` at `now`
	/// (compared as `Names.key` compares).
	public func nameHeld(state : State, name : Text, now : Int) : Bool {
		let k = Names.key(name);
		for ((_, i) in Map.entries(state.invites)) {
			if (holdsName(i, now) and Names.key(i.name) == k) return true;
		};
		false;
	};

	/// The invite whose redeem submitted proposal `proposalId`.
	public func findByProposal(state : State, proposalId : Nat) : ?(Nat, Invite) {
		for ((id, i) in Map.entries(state.invites)) {
			switch (i.redeemed) {
				case (?{ proposalId = ?p }) if (p == proposalId) return ?(id, i);
				case _ ();
			};
		};
		null;
	};

	/// The invite whose token is `token`, open or redeemed, unless it expired
	/// by `now`. One whose proposal has not settled is found past its expiry,
	/// so its redeemer can read how the vote ended.
	public func findByToken(state : State, token : Text, now : Int) : ?(Nat, Invite) {
		let hash = hashToken(token);
		for ((id, i) in Map.entries(state.invites)) {
			if (i.tokenHash == hash and (now < i.expiresAt or awaitsProposal(i))) return ?(id, i);
		};
		null;
	};

	public func get(state : State, id : Nat) : ?Invite = Map.get(state.invites, Nat.compare, id);

	/// Store a new invite and return its id.
	public func add(
		state : State,
		token : Text,
		name : Text,
		role : Types.Role,
		engineName : ?Text,
		createdBy : Principal,
		now : Int
	) : Nat {
		let id = state.nextId;
		state.nextId += 1;
		Map.add(
			state.invites,
			Nat.compare,
			id,
			{
				tokenHash = hashToken(token);
				name;
				role;
				engineName;
				createdBy;
				createdAt = now;
				expiresAt = now + INVITE_TTL_NS;
				redeemed = null;
			}
		);
		id;
	};

	/// Set or clear who redeemed invite `id`. An invite whose redeem waits for
	/// a vote stays until `keepUntil`, so its redeemer can see the outcome.
	public func setRedeemed(state : State, id : Nat, redeemed : ?Redeemed, keepUntil : Int) {
		switch (Map.get(state.invites, Nat.compare, id)) {
			case (?i) {
				let expiresAt = if (keepUntil > i.expiresAt) keepUntil else i.expiresAt;
				Map.add(state.invites, Nat.compare, id, { i with redeemed; expiresAt });
			};
			case null ();
		};
	};

	public func remove(state : State, id : Nat) = Map.remove(state.invites, Nat.compare, id);

	/// Make room for one more invite under `MAX_STORED_INVITES`: remove the
	/// oldest settled invites (redeemed, with no pending proposal). A removed
	/// token matches nothing, so it still works only once. `false`, removing
	/// nothing, when the settled invites are too few to make room.
	public func makeRoom(state : State) : Bool {
		if (Map.size(state.invites) < MAX_STORED_INVITES) return true;
		// Ids grow with time, so the map's order is oldest first.
		let settled = Iter.toArray(
			Iter.filter<(Nat, Invite)>(
				Map.entries(state.invites),
				func((_, i)) {
					switch (i.redeemed) {
						case (?{ proposalId = null }) true;
						case _ false;
					};
				}
			)
		);
		var excess : Nat = Map.size(state.invites) + 1 - MAX_STORED_INVITES;
		// A refusal removes nothing.
		if (settled.size() < excess) return false;
		for ((id, _) in settled.vals()) {
			if (excess == 0) return true;
			Map.remove(state.invites, Nat.compare, id);
			excess -= 1;
		};
		true;
	};

	/// Remove the open invites `creator` made: they leave with the role that
	/// let `creator` make them.
	public func removeOpenBy(state : State, creator : Principal, now : Int) {
		for ((id, i) in open(state, now).vals()) {
			if (Principal.equal(i.createdBy, creator)) Map.remove(state.invites, Nat.compare, id);
		};
	};

	/// `raw` as an invite keeps an engine name: its ends trimmed, `null` when
	/// blank. Too long is refused.
	public func engineNameOf(raw : ?Text) : { #ok : ?Text; #badRequest : Text } {
		let ?text = raw else return #ok(null);
		let trimmed = Text.trim(text, #char ' ');
		if (trimmed == "") return #ok(null);
		// A person who is not a member reads it as the engine's name: no
		// control, zero-width or bidi character may change how it reads.
		for (c in trimmed.chars()) {
			let code = Char.toNat32(c);
			if (
				code < 0x20 or (code >= 0x7F and code <= 0x9F) or (code >= 0x200B and code <= 0x200F) or (code >= 0x202A and code <= 0x202E) or (code >= 0x2060 and code <= 0x2069) or code == 0xFEFF
			) return #badRequest("engine_name must not hold control or invisible characters");
		};
		if (Text.encodeUtf8(trimmed).size() > MAX_ENGINE_NAME_BYTES) {
			return #badRequest("engine_name must be at most 100 bytes");
		};
		#ok(?trimmed);
	};
};
