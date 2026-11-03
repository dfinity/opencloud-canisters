/// Migration 15 — the billing accounts' histories are read off the cycles
/// ledger's index by whoever reads them, not copied here.
///
/// Drops what the history pass kept (`20261006_000100_BillingHistory`): the
/// index it read (`cyclesLedgerIndex`), where it got to on each account
/// (`historyCursors`, `historySweeps`), the blocks out no record named
/// (`unexplainedBlocks`), and the deduplication-time index only it read
/// (`waitingPaymentTimes`).
///
/// Drops its `#Deposit` records too, copies of the blocks in that the index
/// has itself, and their blocks off `paymentRecordBlocks`. Every other record
/// is the canister's own ledger call and stays, under its id.
///
/// `PaymentKind` loses `#Deposit` and `#Refund`, which nothing opens: no
/// environment holds a `#Refund`, and a `#Deposit` was only ever recorded.
/// moc refuses the narrowing as an implicit upgrade (M0170: the element type
/// of a mutable `Map` is invariant), so every intent and record is re-emitted
/// at the narrowed type. One the narrowed type cannot hold traps the upgrade
/// rather than being lost: a payment is money.
///
/// Reads the frozen `ProxyPayments.V2Payment*` and `BillingHistory.V1*`
/// shapes, what every environment has; the `V3Payment*` it writes are frozen
/// here, for a later step changing them to read.

import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Runtime "mo:core/Runtime";

import BillingHistoryMigration "20261006_000100_BillingHistory";
import ProxyPaymentsMigration "20261006_000000_ProxyPayments";

module {
	type V2PaymentKind = ProxyPaymentsMigration.V2PaymentKind;
	type V2PaymentIntent = ProxyPaymentsMigration.V2PaymentIntent;
	type V2PaymentRecord = ProxyPaymentsMigration.V2PaymentRecord;

	public type V3PaymentKind = {
		#Payout : { cycle_number : Nat; node_id : Principal; provider : Principal };
		#Burn : { cycle_number : Nat };
		#ProxyCreation : {
			engine_id : Text;
			proxy_id : Text;
			canister_id : ?Principal;
			refund_block : ?Nat;
		};
		#ProxyTopUp : {
			engine_id : Text;
			proxy_id : Text;
			canister_id : Principal;
			bounced : ?{ refund_block : ?Nat };
		};
		#ProxyReclaim : { engine_id : Text; proxy_id : Text; canister_id : Principal };
	};

	public type V3PaymentIntent = {
		id : Nat;
		subscription_id : Nat;
		kind : V3PaymentKind;
		amount : Nat;
		fee : Nat;
		memo : Blob;
		created_at_time : Int64;
		at : Int64;
		attempts : Nat;
		last_error : ?Text;
		last_attempt_at : ?Int64;
	};

	public type V3PaymentRecord = {
		id : Nat;
		subscription_id : Nat;
		kind : V3PaymentKind;
		amount : Nat;
		fee : Nat;
		block : Nat;
		at : Int64;
	};

	public func migration(
		old : {
			var paymentIntents : Map.Map<Nat, V2PaymentIntent>;
			var paymentRecords : Map.Map<Nat, V2PaymentRecord>;
			var paymentRecordBlocks : Map.Map<Nat, Nat>;
			var cyclesLedgerIndex : ?Principal;
			var historyCursors : Map.Map<Nat, Nat>;
			var historySweeps : Map.Map<Nat, BillingHistoryMigration.V1HistorySweep>;
			var unexplainedBlocks : Map.Map<Nat, BillingHistoryMigration.V1UnexplainedBlock>;
			var waitingPaymentTimes : Map.Map<Int64, Map.Map<Nat, ()>>;
		}
	) : {
		var paymentIntents : Map.Map<Nat, V3PaymentIntent>;
		var paymentRecords : Map.Map<Nat, V3PaymentRecord>;
		var paymentRecordBlocks : Map.Map<Nat, Nat>;
	} {
		let paymentIntents = Map.empty<Nat, V3PaymentIntent>();
		for ((id, intent) in Map.entries(old.paymentIntents)) {
			let ?kind = kindOf(intent.kind) else Runtime.trap("engine-canister migration: payment " # Nat.toText(id) # " waits as a kind nothing opens");
			Map.add(paymentIntents, Nat.compare, id, { intent with kind });
		};
		let paymentRecords = Map.empty<Nat, V3PaymentRecord>();
		let paymentRecordBlocks = Map.empty<Nat, Nat>();
		for ((id, record) in Map.entries(old.paymentRecords)) {
			switch (record.kind) {
				// The index has the block itself.
				case (#Deposit _) ();
				case _ {
					let ?kind = kindOf(record.kind) else Runtime.trap("engine-canister migration: record " # Nat.toText(id) # " is a refund, which nothing opens");
					Map.add(paymentRecords, Nat.compare, id, { record with kind });
					Map.add(paymentRecordBlocks, Nat.compare, record.block, id);
				};
			};
		};
		{
			var paymentIntents = paymentIntents;
			var paymentRecords = paymentRecords;
			var paymentRecordBlocks = paymentRecordBlocks;
		};
	};

	/// `kind` at the narrowed type; `null` for a `#Deposit` or a `#Refund`.
	func kindOf(kind : V2PaymentKind) : ?V3PaymentKind = switch (kind) {
		case (#Payout payout) ?#Payout(payout);
		case (#Burn burn) ?#Burn(burn);
		case (#ProxyCreation creation) ?#ProxyCreation(creation);
		case (#ProxyTopUp topUp) ?#ProxyTopUp(topUp);
		case (#ProxyReclaim reclaim) ?#ProxyReclaim(reclaim);
		case (#Deposit _ or #Refund _) null;
	};
};
