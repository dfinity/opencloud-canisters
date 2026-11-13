/// Runs `20261113_000000_UnspentReturns` on synthetic stores in the shape
/// every environment stores and traps on the first mismatch. Driven by the
/// backend integration test `engine_canister_migration_tests` through
/// `moc -r`; not part of the canister build.
///
/// What it pins: every payment waiting and every record comes through under
/// its id, at the `PaymentKind` that gains `#Return`, with nothing on it
/// changed; and no return account is named.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import DropBillingHistoryMigration "../src/migrations/20261023_000000_DropBillingHistory";
import Migration "../src/migrations/20261113_000000_UnspentReturns";

let provider = Principal.fromText("aaaaa-aa");
let proxy = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");

let payout : DropBillingHistoryMigration.V3PaymentIntent = {
	id = 9;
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
let intents = Map.empty<Nat, DropBillingHistoryMigration.V3PaymentIntent>();
Map.add(intents, Nat.compare, 9, payout);

func record(id : Nat, kind : DropBillingHistoryMigration.V3PaymentKind, block : Nat) : DropBillingHistoryMigration.V3PaymentRecord = {
	id;
	subscription_id = 7;
	kind;
	amount = 50 + id;
	fee = 3;
	block;
	at = 40;
};
let burn = record(1, #Burn({ cycle_number = 0 }), 40);
let creation = record(2, #ProxyCreation({ engine_id = "e"; proxy_id = "p"; canister_id = ?proxy; refund_block = null }), 41);
let topUp = record(3, #ProxyTopUp({ engine_id = "e"; proxy_id = "p"; canister_id = proxy; bounced = ?{ refund_block = ?44 } }), 42);
let reclaim = record(4, #ProxyReclaim({ engine_id = "e"; proxy_id = "p"; canister_id = proxy }), 43);

let records = Map.empty<Nat, DropBillingHistoryMigration.V3PaymentRecord>();
for (r in [burn, creation, topUp, reclaim].vals()) {
	Map.add(records, Nat.compare, r.id, r);
};

let migrated = Migration.migration({
	var paymentIntents = intents;
	var paymentRecords = records;
});

assert migrated.returnAccount == null;

// The payment still waiting, unchanged.
assert Map.size(migrated.paymentIntents) == 1;
let ?waits = Map.get(migrated.paymentIntents, Nat.compare, 9) else Runtime.trap("the waiting payout is lost");
assert waits.amount == 97 and waits.fee == 3 and waits.memo == ("\01\02" : Blob);
assert waits.created_at_time == 11 and waits.at == 12 and waits.attempts == 2;
assert waits.last_error == ?"TooOld" and waits.last_attempt_at == ?13;
switch (waits.kind) {
	case (#Payout { cycle_number; node_id; provider = p }) assert cycle_number == 1 and node_id == provider and p == provider;
	case _ Runtime.trap("the waiting payout changed kind");
};

// Every record, under its id, of the same kind.
assert Map.size(migrated.paymentRecords) == 4;
for (r in [burn, creation, topUp, reclaim].vals()) {
	let ?m = Map.get(migrated.paymentRecords, Nat.compare, r.id) else Runtime.trap("record " # Nat.toText(r.id) # " is lost");
	assert m.subscription_id == r.subscription_id and m.block == r.block and m.amount == r.amount and m.fee == r.fee and m.at == r.at;
};
switch (Map.get(migrated.paymentRecords, Nat.compare, 1)) {
	case (?{ kind = #Burn { cycle_number } }) assert cycle_number == 0;
	case _ Runtime.trap("the burn changed kind");
};
switch (Map.get(migrated.paymentRecords, Nat.compare, 2)) {
	case (?{ kind = #ProxyCreation { canister_id; refund_block } }) assert canister_id == ?proxy and refund_block == null;
	case _ Runtime.trap("the proxy creation changed kind");
};
switch (Map.get(migrated.paymentRecords, Nat.compare, 3)) {
	case (?{ kind = #ProxyTopUp { bounced } }) assert bounced == ?{ refund_block = ?44 };
	case _ Runtime.trap("the proxy top-up changed kind");
};
switch (Map.get(migrated.paymentRecords, Nat.compare, 4)) {
	case (?{ kind = #ProxyReclaim { canister_id } }) assert canister_id == proxy;
	case _ Runtime.trap("the proxy reclaim changed kind");
};

Debug.print("UNSPENT RETURNS MIGRATION OK");
