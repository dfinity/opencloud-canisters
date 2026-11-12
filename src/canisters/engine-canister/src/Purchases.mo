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

import Int64 "mo:core/Int64";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";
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
};
