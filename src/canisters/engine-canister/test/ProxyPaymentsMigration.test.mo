/// Runs `20261006_000000_ProxyPayments` on synthetic payments in the shape
/// every environment stores and traps on the first mismatch. Driven by the
/// backend integration test `engine_canister_migration_tests` through
/// `moc -r`; not part of the canister build.
///
/// What it pins: every payment intent and record comes through at the widened
/// `PaymentKind`, under its own id, with nothing changed.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";

import ManagedLifecycleMigration "../src/migrations/20260918_000000_ManagedLifecycle";
import Migration "../src/migrations/20261006_000000_ProxyPayments";

let provider = Principal.fromText("aaaaa-aa");

let payout : ManagedLifecycleMigration.V1PaymentIntent = {
	id = 3;
	subscription_id = 7;
	kind = #Payout({ cycle_number = 1; node_id = provider; provider });
	amount = 97;
	fee = 3;
	memo = "\01\02";
	created_at_time = 11;
	at = 12;
	attempts = 2;
	last_error = ?"TooOld";
	last_attempt_at = ?13;
};
let intents = Map.empty<Nat, ManagedLifecycleMigration.V1PaymentIntent>();
Map.add(intents, Nat.compare, 3, payout);

let burn : ManagedLifecycleMigration.V1PaymentRecord = {
	id = 1;
	subscription_id = 7;
	kind = #Burn({ cycle_number = 0 });
	amount = 50;
	fee = 3;
	block = 42;
	at = 9;
};
let refund : ManagedLifecycleMigration.V1PaymentRecord = {
	id = 2;
	subscription_id = 8;
	kind = #Refund({ to = provider });
	amount = 5;
	fee = 3;
	block = 43;
	at = 10;
};
let records = Map.empty<Nat, ManagedLifecycleMigration.V1PaymentRecord>();
Map.add(records, Nat.compare, 1, burn);
Map.add(records, Nat.compare, 2, refund);

let out = Migration.migration({
	var paymentIntents = intents;
	var paymentRecords = records;
});

assert Map.size(out.paymentIntents) == 1;
switch (Map.get(out.paymentIntents, Nat.compare, 3)) {
	case (?i) {
		assert i.id == 3 and i.subscription_id == 7 and i.amount == 97 and i.fee == 3;
		assert i.memo == "\01\02" and i.created_at_time == 11 and i.at == 12;
		assert i.attempts == 2 and i.last_error == ?"TooOld" and i.last_attempt_at == ?13;
		switch (i.kind) {
			case (#Payout { cycle_number = 1; node_id; provider = p }) assert node_id == provider and p == provider;
			case _ assert false;
		};
	};
	case null assert false;
};

assert Map.size(out.paymentRecords) == 2;
switch (Map.get(out.paymentRecords, Nat.compare, 1)) {
	case (?r) {
		assert r.id == 1 and r.subscription_id == 7 and r.amount == 50 and r.fee == 3 and r.block == 42 and r.at == 9;
		switch (r.kind) {
			case (#Burn { cycle_number = 0 }) ();
			case _ assert false;
		};
	};
	case null assert false;
};
switch (Map.get(out.paymentRecords, Nat.compare, 2)) {
	case (?r) {
		assert r.id == 2 and r.subscription_id == 8 and r.block == 43;
		switch (r.kind) {
			case (#Refund { to }) assert to == provider;
			case _ assert false;
		};
	};
	case null assert false;
};

Debug.print("PROXY PAYMENTS MIGRATION OK");
