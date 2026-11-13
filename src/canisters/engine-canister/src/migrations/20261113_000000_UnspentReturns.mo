/// Migration 32 — an ended engine's unspent cycles go back to the account a
/// platform admin names.
///
/// Adds `returnAccount`, minted `null`: nothing is returned until one is set
/// (`setReturnAccount`).
///
/// `PaymentKind` gains `#Return`, the payment `returnUnspent` opens. moc
/// refuses the widening as an implicit upgrade (M0170: the element type of a
/// mutable `Map` is invariant), so every intent and record is re-emitted at
/// the widened type, unchanged, under its id.
///
/// Reads the frozen `DropBillingHistory.V3Payment*` shapes, what every
/// environment has; the `V4Payment*` it writes are frozen here, for a later
/// step changing them to read.

import Map "mo:core/Map";
import Nat "mo:core/Nat";

import DropBillingHistoryMigration "20261023_000000_DropBillingHistory";

module {
	type V3PaymentKind = DropBillingHistoryMigration.V3PaymentKind;
	type V3PaymentIntent = DropBillingHistoryMigration.V3PaymentIntent;
	type V3PaymentRecord = DropBillingHistoryMigration.V3PaymentRecord;

	public type V1LedgerAccount = { owner : Principal; subaccount : ?Blob };

	public type V4PaymentKind = {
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
		#Return : { to : V1LedgerAccount };
	};

	public type V4PaymentIntent = {
		id : Nat;
		subscription_id : Nat;
		kind : V4PaymentKind;
		amount : Nat;
		fee : Nat;
		memo : Blob;
		created_at_time : Int64;
		at : Int64;
		attempts : Nat;
		last_error : ?Text;
		last_attempt_at : ?Int64;
	};

	public type V4PaymentRecord = {
		id : Nat;
		subscription_id : Nat;
		kind : V4PaymentKind;
		amount : Nat;
		fee : Nat;
		block : Nat;
		at : Int64;
	};

	public func migration(
		old : {
			var paymentIntents : Map.Map<Nat, V3PaymentIntent>;
			var paymentRecords : Map.Map<Nat, V3PaymentRecord>;
		}
	) : {
		var paymentIntents : Map.Map<Nat, V4PaymentIntent>;
		var paymentRecords : Map.Map<Nat, V4PaymentRecord>;
		var returnAccount : ?V1LedgerAccount;
	} {
		let paymentIntents = Map.empty<Nat, V4PaymentIntent>();
		for ((id, intent) in Map.entries(old.paymentIntents)) {
			Map.add(paymentIntents, Nat.compare, id, { intent with kind = kindOf(intent.kind) });
		};
		let paymentRecords = Map.empty<Nat, V4PaymentRecord>();
		for ((id, record) in Map.entries(old.paymentRecords)) {
			Map.add(paymentRecords, Nat.compare, id, { record with kind = kindOf(record.kind) });
		};
		{
			var paymentIntents = paymentIntents;
			var paymentRecords = paymentRecords;
			var returnAccount = null;
		};
	};

	func kindOf(kind : V3PaymentKind) : V4PaymentKind = switch (kind) {
		case (#Payout payout) #Payout(payout);
		case (#Burn burn) #Burn(burn);
		case (#ProxyCreation creation) #ProxyCreation(creation);
		case (#ProxyTopUp topUp) #ProxyTopUp(topUp);
		case (#ProxyReclaim reclaim) #ProxyReclaim(reclaim);
	};
};
