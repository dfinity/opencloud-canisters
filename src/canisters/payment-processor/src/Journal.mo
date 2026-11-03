/// The transfer journal: every transfer is written here before it is sent,
/// with the amount, destination, memo and `created_at_time` the ledger
/// deduplicates on, and a retry sends exactly the same transfer. Both kinds
/// go through it — an order's funding and a withdrawal back to the nominated
/// account — so both retry alike and both count as pending while in flight.
/// The ledger's answer is folded back in by `apply`, the one place a refusal
/// is read: `Duplicate` is the earlier send that landed, `BadFee` names the
/// fee to send once more, `TooOld` is for a person (the index lookup that
/// would settle it is a follow-up), `InsufficientFunds` holds the transfer
/// until the processor's account is refilled.

import Int64 "mo:core/Int64";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Text "mo:core/Text";

import Hmac "./Hmac";
import Ledger "./Ledger";
import Types "./Types";

module {

	public type Store = Map.Map<Nat, Types.Intent>;

	/// Transient refusals tolerated before a transfer is left for a person.
	public let MAX_ATTEMPTS : Nat = 8;

	public type Outcome = {
		#ok : Nat;
		#err : Ledger.TransferError;
		/// The call itself was rejected: nothing moved.
		#rejected : Text;
	};

	public type Effect = {
		#settled : Nat;
		/// Send again at once, with the fee the ledger named.
		#retryNow;
		#retryLater : Text;
		#held : Text;
		#needsReview : Text;
	};

	/// The intent after the ledger's answer, and what to do next.
	public func apply(intent : Types.Intent, outcome : Outcome) : (Types.Intent, Effect) {
		let attempts = intent.attempts + 1;
		switch (outcome) {
			case (#ok block) ({ intent with attempts; state = #settled({ block }) }, #settled(block));
			case (#err(#Duplicate { duplicate_of })) ({ intent with attempts; state = #settled({ block = duplicate_of }) }, #settled(duplicate_of));
			case (#err(#BadFee { expected_fee })) {
				// Once: a second BadFee means the ledger's fee is moving under us.
				switch (intent.fee) {
					case null ({ intent with attempts; fee = ?expected_fee; state = #pending }, #retryNow);
					case (?_) {
						let reason = "BadFee twice; expected " # Nat.toText(expected_fee);
						({ intent with attempts; state = #needsReview(reason) }, #needsReview(reason));
					};
				};
			};
			case (#err(#TooOld)) {
				let reason = "TooOld: past the ledger's deduplication window; check the index for block with this memo";
				({ intent with attempts; state = #needsReview(reason) }, #needsReview(reason));
			};
			case (#err(#InsufficientFunds { balance })) {
				let reason = "InsufficientFunds: the account holds " # Nat.toText(balance);
				({ intent with attempts; state = #held(reason) }, #held(reason));
			};
			case (#err(#BadBurn _)) {
				let reason = "BadBurn on a transfer";
				({ intent with attempts; state = #needsReview(reason) }, #needsReview(reason));
			};
			case (#err(e)) transientRefusal(intent, attempts, Ledger.errorText(e));
			case (#rejected message) transientRefusal(intent, attempts, "rejected: " # message);
		};
	};

	func transientRefusal(intent : Types.Intent, attempts : Nat, reason : Text) : (Types.Intent, Effect) {
		if (attempts >= MAX_ATTEMPTS) {
			let why = "gave up after " # Nat.toText(attempts) # " attempts: " # reason;
			return ({ intent with attempts; state = #needsReview(why) }, #needsReview(why));
		};
		({ intent with attempts; state = #pending }, #retryLater(reason));
	};

	/// The ledger call an intent is sent as, every time the same.
	public func transferArgs(intent : Types.Intent) : Ledger.TransferArgs = {
		from_subaccount = null;
		to = intent.to;
		amount = intent.amount;
		fee = intent.fee;
		memo = ?intent.memo;
		created_at_time = ?intent.created_at_time;
	};

	/// A withdrawal's memo names the intent itself, as a funding's names its
	/// order: `sha256("withdrawal:<id>")`. Two withdrawals alike in one round
	/// are then two transfers to the ledger and not one it deduplicates.
	public func withdrawalMemo(id : Nat) : Blob = Hmac.sha256(Text.encodeUtf8("withdrawal:" # Nat.toText(id)));

	public func isOutstanding(intent : Types.Intent) : Bool {
		switch (intent.state) {
			case (#pending or #inFlight or #held _) true;
			case _ false;
		};
	};

	public class Service(intents : Store, nextId : () -> Nat, bumpId : () -> ()) {

		public func create(kind : Types.IntentKind, to : Types.LedgerAccount, amount : Nat, memo : Blob, now : Types.Timestamp) : Types.Intent {
			let intent : Types.Intent = {
				id = nextId();
				kind;
				to;
				amount;
				fee = null;
				memo;
				created_at_time = Int64.toNat64(now);
				created_at = now;
				attempts = 0;
				state = #pending;
			};
			Map.add(intents, Nat.compare, intent.id, intent);
			bumpId();
			intent;
		};

		/// A withdrawal, whose memo is minted from the id it is about to get.
		public func createWithdrawal(to : Types.LedgerAccount, amount : Nat, now : Types.Timestamp) : Types.Intent {
			create(#withdrawal, to, amount, withdrawalMemo(nextId()), now);
		};

		public func get(id : Nat) : ?Types.Intent = Map.get(intents, Nat.compare, id);

		public func put(intent : Types.Intent) = Map.add(intents, Nat.compare, intent.id, intent);

		/// Cycles journaled and not yet settled, with the fee each will cost:
		/// the one the ledger named for this intent, else `fallbackFee`, the
		/// ledger's fee as last read. The ledger takes the fee on top of the
		/// amount, so an intent that does not reserve one is short by it.
		public func pendingCycles(fallbackFee : Nat) : Nat {
			var total = 0;
			for (intent in Map.values(intents)) {
				if (isOutstanding(intent)) {
					total += intent.amount;
					switch (intent.fee) {
						case (?fee) total += fee;
						case null total += fallbackFee;
					};
				};
			};
			total;
		};

		/// Intents waiting to be sent: pending, and held ones the next pass
		/// tries again.
		public func waiting() : [Types.Intent] {
			let out = List.empty<Types.Intent>();
			for (intent in Map.values(intents)) {
				switch (intent.state) {
					case (#pending or #held _) List.add(out, intent);
					case _ {};
				};
			};
			List.toArray(out);
		};

		/// Transfers sent whose answer has not come back.
		public func inFlight() : Nat {
			var n = 0;
			for (intent in Map.values(intents)) if (intent.state == #inFlight) n += 1;
			n;
		};

		public func forOrder(orderId : Types.OrderId) : ?Types.Intent {
			for (intent in Map.values(intents)) {
				switch (intent.kind) {
					case (#funding { order_id }) if (order_id == orderId) return ?intent;
					// A withdrawal funds no order.
					case (#withdrawal) {};
				};
			};
			null;
		};
	};
};
