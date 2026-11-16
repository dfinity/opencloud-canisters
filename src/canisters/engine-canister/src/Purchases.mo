/// What `buyEngine` did with the cycles it took, kept per call so that a
/// repeat answers the same instead of paying again, and so that cycles it
/// owes back after another buyer took the nodes are sent until they land.
///
/// A call that names a deduplication time is keyed on its caller, engine
/// and that time, as the ledger deduplicates its transfer; one that names
/// none on the block its transfer landed at, which only a return still owed
/// is looked up by. A purchase that bought its engine is kept for good: a
/// repeat however late — a payment processor that lost the answer and asks
/// again after an outage — is answered bought, never read as nothing bought
/// for an engine its cycles built (one per engine, each paid for). The
/// others are kept for two days, past the ledger's deduplication window,
/// after which a repeat is refused as too old by the ledger anyway, nothing
/// of theirs kept; a return still owed is kept until it lands.
///
/// What a purchase is refused before anything is read or claimed lives here
/// too: a transfer the cycles ledger is sure to refuse ([foreseenRefusal]),
/// a caller whose purchases keep moving nothing ([refusedUntil]), and a
/// caller that never bought an engine asking for nodes whose purchases by
/// such callers keep moving nothing ([nodesRefusedUntil]). A purchase holds
/// its reservation and its nodes while its transfer is asked, so one that
/// can only fail would otherwise keep them from every other buyer, as often
/// as its caller asks, from as many principals as it likes.

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";
import Set "mo:core/Set";
import Text "mo:core/Text";

import Types "./Types";

module {

	public type Store = Map.Map<Text, Types.Purchase>;

	public let KEEP_NS : Types.Timestamp = 172_800_000_000_000;

	public func key(caller : Principal, engineId : Types.EngineId, createdAtTime : Nat64) : Text = Principal.toText(caller) # "/" # engineId # "/" # Nat64.toText(createdAtTime);

	public func blockKey(caller : Principal, engineId : Types.EngineId, block : Nat) : Text = Principal.toText(caller) # "/" # engineId # "/block-" # Nat.toText(block);

	/// Whether the purchase bought its engine.
	public func bought(p : Types.Purchase) : Bool = switch (p.outcome) {
		case (#bought) true;
		case _ false;
	};

	/// Whether the purchase still owes its cycles back.
	public func owes(p : Types.Purchase) : Bool = switch (p.outcome) {
		case (#returned { block = null }) true;
		case _ false;
	};

	/// What subscription `id`'s account still owes back to purchases whose
	/// nodes another buyer took as their cycles landed: those nodes, and the
	/// cycles (each return's amount, its fee apart). The cycles are on the
	/// account and not its buyer's to build on, nor to hold nodes with.
	public func owedReturn(store : Store, id : Types.SubscriptionId) : ?{
		nodes : [Principal];
		amount : Nat;
		returns : Nat;
	} {
		var found : ?{ nodes : [Principal]; amount : Nat; returns : Nat } = null;
		for (p in Map.values(store)) {
			if (p.subscription_id == id) switch (p.outcome, found) {
				case (#returned { nodes; amount; block = null }, null) found := ?{
					nodes;
					amount;
					returns = 1;
				};
				case (#returned { amount; block = null }, ?f) found := ?{
					f with amount = f.amount + amount;
					returns = f.returns + 1;
				};
				case _ ();
			};
		};
		found;
	};

	/// Every subscription a kept purchase names.
	public func subscriptionIds(store : Store) : Set.Set<Types.SubscriptionId> {
		let out = Set.empty<Types.SubscriptionId>();
		for (p in Map.values(store)) Set.add(out, Nat.compare, p.subscription_id);
		out;
	};

	/// The purchases whose cycles are still owed back.
	public func owed(store : Store) : [(Text, Types.Purchase)] {
		let out = List.empty<(Text, Types.Purchase)>();
		for ((k, p) in Map.entries(store)) if (owes(p)) List.add(out, (k, p));
		List.toArray(out);
	};

	/// Forget the purchases older than [KEEP_NS], a purchase that bought its
	/// engine and a return still owed apart.
	public func prune(store : Store, now : Types.Timestamp) {
		let old = List.empty<Text>();
		for ((k, p) in Map.entries(store)) {
			if (now - p.at > KEEP_NS and not bought(p) and not owes(p)) List.add(old, k);
		};
		for (k in List.values(old)) Map.remove(store, Text.compare, k);
	};

	/// The deduplication time a purchase's return is sent with, every time
	/// the same: the instant the purchase was recorded, or the one a return
	/// still owed near the end of the ledger's window moved it to.
	public func returnTime(p : Types.Purchase) : Nat64 = Int64.toNat64(p.at);

	// --- what a purchase is refused before it reads or claims anything ---

	/// The cycles ledger's longest memo, in bytes.
	public let MAX_MEMO_BYTES : Nat = 32;

	/// How far back the cycles ledger deduplicates a transfer.
	public let LEDGER_WINDOW_NS : Int = 86_400_000_000_000;

	/// How far a transfer's time may run ahead of the cycles ledger's clock:
	/// the ledger's minute, doubled, since this canister's clock is another
	/// subnet's. A time inside it is left to the ledger to judge.
	public let LEDGER_DRIFT_NS : Int = 120_000_000_000;

	/// The refusal the cycles ledger is sure to give the transfer `args` asks
	/// for, at `now`, given the ledger's `fee`: another fee named, a memo
	/// past its length, a time past its window or ahead of its clock. `null`
	/// when the ledger may take it.
	public func foreseenRefusal(args : Types.BuyEngineArgs, fee : Nat, now : Types.Timestamp) : ?Types.BuyEngineResult {
		switch (args.fee) {
			case (?f) if (f != fee) return ?#transfer_failed(#BadFee({ expected_fee = fee }));
			case null ();
		};
		switch (args.memo) {
			case (?m) if (Blob.size(m) > MAX_MEMO_BYTES) {
				return ?#err(#BadRequest("the memo is " # Nat.toText(Blob.size(m)) # " bytes; the cycles ledger takes at most " # Nat.toText(MAX_MEMO_BYTES)));
			};
			case null ();
		};
		switch (args.created_at_time) {
			case (?t) {
				let at = Nat64.toNat(t);
				let clock = Int64.toInt(now);
				if (at + LEDGER_WINDOW_NS + LEDGER_DRIFT_NS < clock) return ?#transfer_failed(#TooOld);
				if (at > clock + LEDGER_DRIFT_NS) {
					return ?#transfer_failed(#CreatedInFuture({ ledger_time = Nat.toNat64(Int.abs(clock)) }));
				};
			};
			case null ();
		};
		null;
	};

	/// Each caller's purchases that read the ledger and moved nothing within
	/// [REFUSAL_WINDOW_NS], oldest first: kept in a transient map, like the
	/// tick cooldowns, so an upgrade forgets them.
	public type Refusals = Map.Map<Principal, [Types.Timestamp]>;

	public func emptyRefusals() : Refusals = Map.empty<Principal, [Types.Timestamp]>();

	/// How many purchases that moved nothing a caller may make within the
	/// window before the next is refused unread: plenty for a buyer who
	/// approved too little and asks again, and a few seconds an hour at most
	/// that one caller's failing transfers can keep a reservation from others.
	public let MAX_REFUSALS : Nat = 10;

	public let REFUSAL_WINDOW_NS : Types.Timestamp = 3_600_000_000_000;

	/// `caller`'s purchases that moved nothing within the window at `now`,
	/// oldest first. Older ones are dropped on the way.
	public func recentRefusals(store : Refusals, caller : Principal, now : Types.Timestamp) : [Types.Timestamp] {
		let ?times = Map.get(store, Principal.compare, caller) else return [];
		let kept = Array.filter<Types.Timestamp>(times, func t = now - t < REFUSAL_WINDOW_NS);
		if (kept.size() == 0) {
			Map.remove(store, Principal.compare, caller);
		} else if (kept.size() < times.size()) {
			Map.add(store, Principal.compare, caller, kept);
		};
		kept;
	};

	/// How many callers [noteRefusal] starts keeping for a purchase refused
	/// off its reads: those cost nothing to make from as many principals as
	/// one likes, and held nothing of anyone's. A transfer refused while the
	/// purchase held its reservation is always kept: only a caller with the
	/// cycles to pass the reads gets that far.
	public let MAX_CALLERS_KEPT : Nat = 10_000;

	/// Record that a purchase of `caller`'s moved nothing at `now`, keeping
	/// only the last [MAX_REFUSALS]: the ones that can still refuse the next.
	/// `held`: refused once it held the reservation and its nodes, rather
	/// than off its reads; a new caller refused off its reads is not kept once
	/// [MAX_CALLERS_KEPT] are.
	public func noteRefusal(store : Refusals, caller : Principal, now : Types.Timestamp, held : Bool) {
		if (not held and not Map.containsKey(store, Principal.compare, caller) and Map.size(store) >= MAX_CALLERS_KEPT) return;
		let times = Array.concat(recentRefusals(store, caller, now), [now]);
		let keep = Nat.min(times.size(), MAX_REFUSALS);
		Map.add(store, Principal.compare, caller, Array.sliceToArray<Types.Timestamp>(times, times.size() - keep, times.size()));
	};

	/// Forget the callers none of whose refusals is within the window at
	/// `now`: the tick pass, so callers that never ask again are not kept.
	public func pruneRefusals(store : Refusals, now : Types.Timestamp) {
		let old = List.empty<Principal>();
		for ((caller, times) in Map.entries(store)) {
			if (times.size() == 0 or now - times[times.size() - 1] >= REFUSAL_WINDOW_NS) List.add(old, caller);
		};
		for (caller in List.values(old)) Map.remove(store, Principal.compare, caller);
	};

	/// When `caller` may buy again, if its purchases moved nothing
	/// [MAX_REFUSALS] times within the window at `now`: once the oldest of
	/// them leaves it. `null` when it may now.
	public func refusedUntil(store : Refusals, caller : Principal, now : Types.Timestamp) : ?Types.Timestamp {
		let recent = recentRefusals(store, caller, now);
		if (recent.size() < MAX_REFUSALS) null else ?(recent[0] + REFUSAL_WINDOW_NS);
	};

	// --- what a node's purchases by first-time buyers may hold ---

	/// The callers that bought an engine with `buyEngine`, as the text their
	/// purchases are keyed under, read off the purchases that did (kept for
	/// good): a caller that has paid for an engine before. Kept as text so
	/// that reading a key back can never trap the upgrade that rebuilds it;
	/// added to as purchases land.
	public type Buyers = Set.Set<Text>;

	public func buyers(store : Store) : Buyers {
		let out = Set.empty<Text>();
		for ((k, p) in Map.entries(store)) {
			if (bought(p)) switch (Text.split(k, #char '/').next()) {
				case (?caller) Set.add(out, Text.compare, caller);
				case null ();
			};
		};
		out;
	};

	/// Note that `caller` bought an engine.
	public func noteBuyer(set : Buyers, caller : Principal) = Set.add(set, Text.compare, Principal.toText(caller));

	/// Whether `caller` bought an engine before.
	public func isBuyer(set : Buyers, caller : Principal) : Bool = Set.contains(set, Text.compare, Principal.toText(caller));

	/// How many purchases by callers that never bought an engine may hold a
	/// node and then move nothing within [REFUSAL_WINDOW_NS] before the next
	/// such purchase of it is refused unread. Counted per node rather than
	/// per caller because a principal costs nothing to make, while the nodes
	/// are what such a purchase keeps from every other buyer: a few seconds
	/// an hour at most, however many principals ask. A caller that bought an
	/// engine before, and the payment processor, are held to their own
	/// [MAX_REFUSALS] alone, so neither is refused for what others did.
	public let MAX_NODE_REFUSALS : Nat = 5;

	/// Record that a purchase by a caller that never bought an engine held
	/// `nodes` and moved nothing at `now`, keeping each node's last
	/// [MAX_NODE_REFUSALS]: the ones that can still refuse the next. The
	/// nodes are a quote's, so the map is bounded by the nodes there are.
	public func noteNodeRefusal(store : Refusals, nodes : [Principal], now : Types.Timestamp) {
		for (n in nodes.vals()) {
			let times = Array.concat(recentRefusals(store, n, now), [now]);
			let keep = Nat.min(times.size(), MAX_NODE_REFUSALS);
			Map.add(store, Principal.compare, n, Array.sliceToArray<Types.Timestamp>(times, times.size() - keep, times.size()));
		};
	};

	/// When a caller that never bought an engine may buy `nodes` again, if
	/// any of them held such purchases that moved nothing [MAX_NODE_REFUSALS]
	/// times within the window at `now`: once every one of them is below
	/// that again. `null` when it may now.
	public func nodesRefusedUntil(store : Refusals, nodes : [Principal], now : Types.Timestamp) : ?Types.Timestamp {
		var until : ?Types.Timestamp = null;
		for (n in nodes.vals()) {
			let recent = recentRefusals(store, n, now);
			if (recent.size() >= MAX_NODE_REFUSALS) {
				let at = recent[recent.size() - MAX_NODE_REFUSALS] + REFUSAL_WINDOW_NS;
				until := switch (until) {
					case (?u) ?Int64.max(u, at);
					case null ?at;
				};
			};
		};
		until;
	};
};
