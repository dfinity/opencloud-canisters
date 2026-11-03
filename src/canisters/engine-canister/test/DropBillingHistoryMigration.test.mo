/// Runs `20261023_000000_DropBillingHistory` on synthetic stores in the shape
/// every environment stores and traps on the first mismatch. Driven by the
/// backend integration test `engine_canister_migration_tests` through
/// `moc -r`; not part of the canister build.
///
/// What it pins: every record of the canister's own ledger calls, and every
/// payment still waiting, comes through under its id with nothing on it
/// changed; the `#Deposit` copies go, and their blocks off the block index,
/// while every other record keeps its block there.

import Debug "mo:core/Debug";
import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import BillingHistoryMigration "../src/migrations/20261006_000100_BillingHistory";
import ProxyPaymentsMigration "../src/migrations/20261006_000000_ProxyPayments";
import Migration "../src/migrations/20261023_000000_DropBillingHistory";

let provider = Principal.fromText("aaaaa-aa");
let proxy = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");

let payout : ProxyPaymentsMigration.V2PaymentIntent = {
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
let intents = Map.empty<Nat, ProxyPaymentsMigration.V2PaymentIntent>();
Map.add(intents, Nat.compare, 9, payout);

func record(id : Nat, kind : ProxyPaymentsMigration.V2PaymentKind, block : Nat) : ProxyPaymentsMigration.V2PaymentRecord = {
	id;
	subscription_id = 7;
	kind;
	amount = 50 + id;
	fee = 3;
	block;
	at = Int.toInt64(id);
};
let burn = record(1, #Burn({ cycle_number = 0 }), 40);
let deposit = record(2, #Deposit({ from = ?{ owner = provider; subaccount = null }; memo = ?"\05" }), 41);
let creation = record(3, #ProxyCreation({ engine_id = "e"; proxy_id = "p"; canister_id = ?proxy; refund_block = null }), 42);
let reclaim = record(4, #ProxyReclaim({ engine_id = "e"; proxy_id = "p"; canister_id = proxy }), 43);
let mint = record(5, #Deposit({ from = null; memo = null }), 44);

let records = Map.empty<Nat, ProxyPaymentsMigration.V2PaymentRecord>();
let blocks = Map.empty<Nat, Nat>();
for (r in [burn, deposit, creation, reclaim, mint].vals()) {
	Map.add(records, Nat.compare, r.id, r);
	Map.add(blocks, Nat.compare, r.block, r.id);
};

let unexplained = Map.empty<Nat, BillingHistoryMigration.V1UnexplainedBlock>();
let kept : BillingHistoryMigration.V1UnexplainedBlock = {
	subscription_id = 7;
	block = 45;
	at = 6;
	operation = #Burn;
	amount = 3;
	fee = null;
	memo = null;
	created_at_time = null;
};
Map.add(unexplained, Nat.compare, 45, kept);
let cursors = Map.empty<Nat, Nat>();
Map.add(cursors, Nat.compare, 7, 45);
let sweeps = Map.empty<Nat, BillingHistoryMigration.V1HistorySweep>();
Map.add(sweeps, Nat.compare, 8, { top = 50; next = 46 });
let times = Map.empty<Int64, Map.Map<Nat, ()>>();
let waiting = Map.empty<Nat, ()>();
Map.add(waiting, Nat.compare, 9, ());
Map.add(times, Int64.compare, 11 : Int64, waiting);

let migrated = Migration.migration({
	var paymentIntents = intents;
	var paymentRecords = records;
	var paymentRecordBlocks = blocks;
	var cyclesLedgerIndex = ?proxy;
	var historyCursors = cursors;
	var historySweeps = sweeps;
	var unexplainedBlocks = unexplained;
	var waitingPaymentTimes = times;
});

// The payment still waiting, unchanged.
assert Map.size(migrated.paymentIntents) == 1;
let ?waits = Map.get(migrated.paymentIntents, Nat.compare, 9) else Runtime.trap("the waiting payout is lost");
assert waits.amount == 97 and waits.fee == 3 and waits.memo == ("\01\02" : Blob);
assert waits.created_at_time == 11 and waits.attempts == 2 and waits.last_error == ?"TooOld";
switch (waits.kind) {
	case (#Payout { cycle_number; provider = p }) assert cycle_number == 1 and p == provider;
	case _ Runtime.trap("the waiting payout changed kind");
};

// The canister's own records, under their ids and blocks; the deposits gone.
assert Map.size(migrated.paymentRecords) == 3;
for (r in [burn, creation, reclaim].vals()) {
	let ?m = Map.get(migrated.paymentRecords, Nat.compare, r.id) else Runtime.trap("record " # Nat.toText(r.id) # " is lost");
	assert m.block == r.block and m.amount == r.amount and m.fee == r.fee and m.at == r.at;
	assert Map.get(migrated.paymentRecordBlocks, Nat.compare, r.block) == ?r.id;
};
switch (Map.get(migrated.paymentRecords, Nat.compare, 3)) {
	case (?{ kind = #ProxyCreation { canister_id } }) assert canister_id == ?proxy;
	case _ Runtime.trap("the proxy creation changed kind");
};
assert Map.get(migrated.paymentRecords, Nat.compare, deposit.id) == null;
assert Map.get(migrated.paymentRecords, Nat.compare, mint.id) == null;
assert Map.get(migrated.paymentRecordBlocks, Nat.compare, deposit.block) == null;
assert Map.get(migrated.paymentRecordBlocks, Nat.compare, mint.block) == null;
assert Map.size(migrated.paymentRecordBlocks) == 3;

Debug.print("DROP BILLING HISTORY MIGRATION OK");
