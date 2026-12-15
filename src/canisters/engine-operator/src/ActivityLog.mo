/// engine-operator: the activity log, what the operator did to the engine's
/// canisters.
///
/// The operator sends configs, writes files, joins controllers, records
/// domains and marks sign-in canisters on its own timers and for several
/// callers. The log keeps the most recent
/// of these actions so a member can read what happened to a canister and in
/// what order, instead of working it out from the files the canister serves.
/// It is a ring: a new entry takes the place of the oldest.

import Iter "mo:core/Iter";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Text "mo:core/Text";
import VarArray "mo:core/VarArray";

module {

	/// A canister of a suite gets a few entries per change (its domain, the
	/// config its suite sends it), so 500 holds the last changes of a busy
	/// engine, and at `MAX_DETAIL_CHARS` each the whole log stays under half
	/// a megabyte of heap.
	public let CAPACITY : Nat = 500;

	/// A canister's refusal message and a list of domains are cut to this, so
	/// one entry cannot outgrow the others.
	public let MAX_DETAIL_CHARS : Nat = 300;

	/// The entries `page` gives when asked for none in particular.
	public let DEFAULT_LIMIT : Nat = 100;

	public type Kind = {
		/// `on_config_update` was called on the canister.
		#configSent;
		#domainAdded;
		#domainRemoved;
		/// The platform's subdomains of the canister were replaced.
		#platformDomainsSet;
		/// `setSignInCanister` marked the canister, unmarked it or left it.
		#signInCanisterSet;
		#appSet;
		#appRemoved;
		#suiteSet;
		#suiteRemoved;
		/// `applyManifest` wrote its apps and its suite.
		#manifestApplied;
		/// A canister of an app could not be asked which canister the app
		/// signs in through, so the app's config was not sent.
		#signInReadFailed;
		/// The operator added itself to the canister's controllers.
		#controllerJoined;
		/// The operator wrote the canister's `.well-known` files itself: a
		/// canister without `on_config_update`.
		#filesWritten;
	};

	/// `id` counts every entry ever recorded since the operator started, so it
	/// orders entries of the same nanosecond and pages past the ones read.
	/// `caller` is who asked, `null` for what the operator did on a timer.
	public type Entry = {
		id : Nat;
		at : Int;
		kind : Kind;
		canister_id : ?Principal;
		caller : ?Principal;
		detail : Text;
	};

	public type Log = {
		slots : [var ?Entry];
		var next : Nat;
	};

	public func empty() : Log = emptyOf(CAPACITY);

	/// A log of another size, for the tests.
	public func emptyOf(capacity : Nat) : Log = {
		slots = VarArray.repeat<?Entry>(null, capacity);
		var next = 0;
	};

	public func record(log : Log, at : Int, kind : Kind, canister_id : ?Principal, caller : ?Principal, detail : Text) {
		let capacity = log.slots.size();
		if (capacity == 0) return;
		log.slots[log.next % capacity] := ?{
			id = log.next;
			at;
			kind;
			canister_id;
			caller;
			detail = clip(detail);
		};
		log.next += 1;
	};

	/// Newest first: at most `limit` entries (`DEFAULT_LIMIT` when null or
	/// zero, never more than the log holds), older than `before_id` when given.
	public func page(log : Log, before_id : ?Nat, limit : ?Nat) : [Entry] {
		let capacity = log.slots.size();
		let wanted = switch (limit) {
			case (?n) if (n == 0) DEFAULT_LIMIT else Nat.min(n, capacity);
			case null DEFAULT_LIMIT;
		};
		let end = switch (before_id) {
			case (?b) Nat.min(b, log.next);
			case null log.next;
		};
		let oldest : Nat = if (log.next > capacity) log.next - capacity else 0;
		let out = List.empty<Entry>();
		var id = end;
		while (id > oldest and List.size(out) < wanted) {
			id -= 1;
			switch (log.slots[id % capacity]) {
				case (?e) List.add(out, e);
				case null ();
			};
		};
		List.toArray(out);
	};

	public func clip(text : Text) : Text = clipTo(text, MAX_DETAIL_CHARS);

	/// `text` cut to `max` characters (at least 3), the last three dots.
	public func clipTo(text : Text, max : Nat) : Text {
		if (text.size() <= max or max < 3) return text;
		Text.fromIter(Iter.take(text.chars(), max - 3 : Nat)) # "...";
	};

	/// What a `#configSent` entry keeps of the canister's own entry: half the
	/// detail, so a canister with many domains leaves room for its message.
	public let MAX_SENT_CHARS : Nat = 150;

	/// The detail of a `#configSent` entry: what sent it (`app`, `suite
	/// open-saas`), how the canister took it, what its own entry in the
	/// payload said, which is what decides the principals its pages derive,
	/// and the canister's message when it refused. `own` is null when the
	/// payload has no entry for the canister.
	public func configDetail(source : Text, result : Text, message : ?Text, own : ?{ derivation_origin : ?Text; domains : [Text] }) : Text {
		let sent = switch (own) {
			case (?{ derivation_origin; domains }) {
				"derivation_origin " # (switch (derivation_origin) { case (?o) o; case null "none" }) # "; domains " # listOf(domains);
			};
			case null "no entry of its own";
		};
		// The result comes first and what was sent is cut on its own: neither
		// a long list of domains nor a long message can push the result out.
		source # " config; " # result # "; " # clipTo(sent, MAX_SENT_CHARS) # (switch (message) { case (?m) "; it said: " # m; case null "" });
	};

	public func listOf(items : [Text]) : Text {
		if (items.size() == 0) "none" else Text.join(items.values(), ", ");
	};
};
