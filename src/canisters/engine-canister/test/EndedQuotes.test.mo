/// Pins which records of a quote the tick pass may remove (`EndedQuotes`):
/// only a never-built, soft-deleted engine whose row went from the `#Pending`
/// it was born in straight to `#Terminated` — lapsed, cancelled or deleted
/// before anyone paid — and only once it has been kept a week, longer than
/// `buyEngine` keeps a purchase and than the ledger deduplicates a transfer.
/// Driven by `engine_canister_ended_quotes_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Int64 "mo:core/Int64";
import Principal "mo:core/Principal";

import EndedQuotes "../src/EndedQuotes";
import Purchases "../src/Purchases";
import Types "../src/Types";

let owner = Principal.fromText("2vxsx-fae");
let subnet = Principal.fromText("aaaaa-aa");
let T0 : Types.Timestamp = 1_700_000_000_000_000_000;
let ENDED : Types.Timestamp = T0 + 3_600_000_000_000;

let engine : Types.Engine = {
	id = "engine-1";
	owner;
	subnet_id = null;
	node_ids = [];
	created_at = T0;
	deleted_at = ?ENDED;
	subscription_id = ?7;
	engine_operator_id = null;
	all_in_one = null;
};

func row(state : Types.SubscriptionState) : Types.Subscription = {
	id = 7;
	engine_id = "engine-1";
	state;
	state_since = ENDED;
	created_at = T0;
};

func entry(seq : Nat64, to : Types.SubscriptionState, reason : Types.TransitionReason) : Types.Transition = {
	seq;
	at = ENDED;
	from = null;
	to;
	reason;
	caller = owner;
	note = null;
};

let lapsed = row(#Terminated({ reason = #Cancelled; at = ENDED }));
let born = entry(0, #Pending, #Created);
let unpaid = [born, entry(1, #Terminated({ reason = #Cancelled; at = ENDED }), #TimerExpiry)];

// Lapsed or cancelled, and deleted by its owner before anyone paid: ended
// unpaid, at the instant the row terminated.
assert EndedQuotes.endedUnpaid(engine, lapsed, unpaid) == ?ENDED;
let deleted = row(#Terminated({ reason = #Deleted; at = ENDED }));
assert EndedQuotes.endedUnpaid(engine, deleted, [born, entry(1, #Terminated({ reason = #Deleted; at = ENDED }), #UserCanceled)]) == ?ENDED;

// Funded on the way: never removed, whatever became of it.
assert EndedQuotes.endedUnpaid(engine, lapsed, [born, entry(1, #ReadyToCreate, #PaymentReceived), entry(2, #Terminated({ reason = #Cancelled; at = ENDED }), #UserCanceled)]) == null;
// Born running (a free or backfilled engine), or with no log.
assert EndedQuotes.endedUnpaid(engine, lapsed, [entry(0, #Active, #Created), entry(1, #Terminated({ reason = #Deleted; at = ENDED }), #UserCanceled)]) == null;
assert EndedQuotes.endedUnpaid(engine, lapsed, []) == null;
// A row still moving.
assert EndedQuotes.endedUnpaid(engine, row(#Pending), [born]) == null;
// A record with a subnet, or not deleted, or another engine's row.
assert EndedQuotes.endedUnpaid({ engine with subnet_id = ?subnet }, lapsed, unpaid) == null;
assert EndedQuotes.endedUnpaid({ engine with deleted_at = null }, lapsed, unpaid) == null;
assert EndedQuotes.endedUnpaid({ engine with id = "engine-2" }, lapsed, unpaid) == null;

// Kept a week, then due.
assert not EndedQuotes.due(ENDED, ENDED);
assert not EndedQuotes.due(ENDED, ENDED + EndedQuotes.KEEP_NS - 1);
assert EndedQuotes.due(ENDED, ENDED + EndedQuotes.KEEP_NS);

// Longer than a purchase that bought nothing is kept, and than the ledger
// takes a transfer's time: one asked again after the removal is refused by
// its age before anything is read.
assert EndedQuotes.KEEP_NS > Purchases.KEEP_NS;
assert Int64.toInt(EndedQuotes.KEEP_NS) > Purchases.LEDGER_WINDOW_NS + Purchases.LEDGER_DRIFT_NS;
assert EndedQuotes.PER_PASS > 0 and EndedQuotes.PER_PASS <= EndedQuotes.SCAN_PER_PASS;

Debug.print("ENGINE CANISTER ENDED QUOTES OK");
