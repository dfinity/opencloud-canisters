/// Runs `20260918_000000_ManagedLifecycle` on synthetic rows in the shape
/// production stores and traps on the first mismatch. Driven by the backend
/// integration test `engine_canister_migration_tests` through `moc -r`; not
/// part of the canister build.
///
/// What it pins: every subscription row and transition entry comes through
/// at the widened state type with nothing changed, every billing store is
/// minted empty so no existing row becomes canister-managed, and the rollout
/// switches come up on with nothing withheld.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import Ledger "../src/Ledger";
import Log "../src/Log";
import Types "../src/Types";
import SubscriptionsMigration "../src/migrations/20260714_000000_Subscriptions";
import Migration "../src/migrations/20260918_000000_ManagedLifecycle";

let subs = Map.empty<Types.SubscriptionId, SubscriptionsMigration.V1Subscription>();
let s7in : SubscriptionsMigration.V1Subscription = {
	id = 7;
	engine_id = "e7";
	state = #Active;
	state_since = 5;
	created_at = 4;
};
let s8in : SubscriptionsMigration.V1Subscription = {
	id = 8;
	engine_id = "e8";
	state = #Terminated({ reason = #Deleted; at = 9 });
	state_since = 9;
	created_at = 4;
};
let s9in : SubscriptionsMigration.V1Subscription = {
	id = 9;
	engine_id = "e9";
	state = #Canceling;
	state_since = 6;
	created_at = 4;
};
Map.add(subs, Nat.compare, 7, s7in);
Map.add(subs, Nat.compare, 8, s8in);
Map.add(subs, Nat.compare, 9, s9in);

let entries = Map.empty<Log.Key, SubscriptionsMigration.V1Transition>();
let t70in : SubscriptionsMigration.V1Transition = {
	seq = 0;
	at = 4;
	from = null;
	to = #Pending;
	reason = #Created;
	caller = Principal.fromText("aaaaa-aa");
	note = null;
};
let t81in : SubscriptionsMigration.V1Transition = {
	seq = 1;
	at = 9;
	from = ?#Frozen;
	to = #Terminated({ reason = #Deleted; at = 9 });
	reason = #FreezeDeadline;
	caller = Principal.fromText("aaaaa-aa");
	note = ?"n";
};
Map.add(entries, Log.compareKey, (7, 0 : Nat64), t70in);
Map.add(entries, Log.compareKey, (8, 1 : Nat64), t81in);
let nextSeq = Map.empty<Types.SubscriptionId, Nat64>();
Map.add(nextSeq, Nat.compare, 7, 1 : Nat64);
Map.add(nextSeq, Nat.compare, 8, 2 : Nat64);

let out = Migration.migration({
	var subscriptions = subs;
	var transitionLog = {
		entries;
		nextSeq;
		archivedBefore = Map.empty<Types.SubscriptionId, Nat64>();
	};
});

// --- subscriptions + log: carried verbatim at the widened type ---
assert Map.size(out.subscriptions) == 3;
let ?s7 = Map.get(out.subscriptions, Nat.compare, 7) else Runtime.trap("sub 7 missing");
assert s7.state == #Active and s7.state_since == 5 and s7.engine_id == "e7" and s7.created_at == 4;
let ?s8 = Map.get(out.subscriptions, Nat.compare, 8) else Runtime.trap("sub 8 missing");
assert s8.state == #Terminated({ reason = #Deleted; at = 9 });
let ?s9 = Map.get(out.subscriptions, Nat.compare, 9) else Runtime.trap("sub 9 missing");
assert s9.state == #Canceling;
assert Map.size(out.transitionLog.entries) == 2;
let ?t70 = Map.get(out.transitionLog.entries, Log.compareKey, (7, 0 : Nat64)) else Runtime.trap("t70 missing");
assert t70.from == null and t70.to == #Pending and t70.reason == #Created and t70.note == null;
let ?t81 = Map.get(out.transitionLog.entries, Log.compareKey, (8, 1 : Nat64)) else Runtime.trap("t81 missing");
assert t81.from == ?#Frozen and t81.to == #Terminated({ reason = #Deleted; at = 9 }) and t81.reason == #FreezeDeadline and t81.note == ?"n";
assert Map.get(out.transitionLog.nextSeq, Nat.compare, 7) == ?(1 : Nat64);
assert Map.get(out.transitionLog.nextSeq, Nat.compare, 8) == ?(2 : Nat64);
assert Map.size(out.transitionLog.archivedBefore) == 0;

// --- billing stores: minted empty, so nothing becomes canister-managed ---
assert Map.size(out.engineQuotes) == 0;
assert Map.size(out.billingCycles) == 0;
assert Map.size(out.openBillingCycles) == 0;
assert Map.size(out.paymentIntents) == 0;
assert Map.size(out.paymentRecords) == 0;
assert out.nextPaymentId == 0;
assert out.cyclesLedger == null;
assert out.ledgerFee == Ledger.DEFAULT_FEE;

// --- the rollout switches: on, with nothing withheld yet ---
assert out.featureFlags == { deferred_delete = true };
assert Map.size(out.deferredDeletions) == 0;
Debug.print("MIGRATION TEST OK");
