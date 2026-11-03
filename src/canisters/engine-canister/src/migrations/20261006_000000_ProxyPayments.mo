/// Migration 9 — what an engine's proxies move becomes payment records.
///
/// `PaymentKind` gains the proxy kinds — `#ProxyCreation`, `#ProxyTopUp` and
/// `#ProxyReclaim` — so every ledger call this canister makes on a billing
/// account leaves a record naming its block, and `#Deposit`, for what comes
/// into an account from elsewhere. moc refuses the widening as an
/// implicit upgrade (M0170: the element type of a mutable `Map` is invariant),
/// so every intent and record is re-emitted at the widened type, unchanged.
///
/// Reads the frozen `ManagedLifecycle.V1Payment*` shapes, what every
/// environment has; the `V2Payment*` it writes are frozen here, for a later
/// step changing them to read.

import Map "mo:core/Map";
import Nat "mo:core/Nat";

import ManagedLifecycleMigration "20260918_000000_ManagedLifecycle";

module {
	type V1PaymentKind = ManagedLifecycleMigration.V1PaymentKind;
	type V1PaymentIntent = ManagedLifecycleMigration.V1PaymentIntent;
	type V1PaymentRecord = ManagedLifecycleMigration.V1PaymentRecord;

	public type V2PaymentKind = {
		#Payout : { cycle_number : Nat; node_id : Principal; provider : Principal };
		#Burn : { cycle_number : Nat };
		#Refund : { to : Principal };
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
		#Deposit : {
			from : ?{ owner : Principal; subaccount : ?Blob };
			memo : ?Blob;
		};
	};

	public type V2PaymentIntent = {
		id : Nat;
		subscription_id : Nat;
		kind : V2PaymentKind;
		amount : Nat;
		fee : Nat;
		memo : Blob;
		created_at_time : Int64;
		at : Int64;
		attempts : Nat;
		last_error : ?Text;
		last_attempt_at : ?Int64;
	};

	public type V2PaymentRecord = {
		id : Nat;
		subscription_id : Nat;
		kind : V2PaymentKind;
		amount : Nat;
		fee : Nat;
		block : Nat;
		at : Int64;
	};

	public func migration(
		old : {
			var paymentIntents : Map.Map<Nat, V1PaymentIntent>;
			var paymentRecords : Map.Map<Nat, V1PaymentRecord>;
		}
	) : {
		var paymentIntents : Map.Map<Nat, V2PaymentIntent>;
		var paymentRecords : Map.Map<Nat, V2PaymentRecord>;
	} {
		let paymentIntents = Map.empty<Nat, V2PaymentIntent>();
		for ((id, intent) in Map.entries(old.paymentIntents)) {
			Map.add(paymentIntents, Nat.compare, id, { intent with kind = kindOf(intent.kind) });
		};
		let paymentRecords = Map.empty<Nat, V2PaymentRecord>();
		for ((id, record) in Map.entries(old.paymentRecords)) {
			Map.add(paymentRecords, Nat.compare, id, { record with kind = kindOf(record.kind) });
		};
		{
			var paymentIntents = paymentIntents;
			var paymentRecords = paymentRecords;
		};
	};

	func kindOf(kind : V1PaymentKind) : V2PaymentKind = kind;
};
