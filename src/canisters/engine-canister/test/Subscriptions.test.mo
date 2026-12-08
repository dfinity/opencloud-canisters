/// Pins the one write of `Subscriptions.mo`: `move` guards against the row
/// as stored now, not against the caller's snapshot, so a continuation that
/// awaited while another writer moved the row cannot overwrite what that
/// writer committed. Driven by the backend integration test
/// `engine_canister_transition_rules_tests` through `moc -r`; not part of
/// the canister build.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import Log "../src/Log";
import Subscriptions "../src/Subscriptions";
import Types "../src/Types";

let backend = Principal.fromText("aaaaa-aa");
let machine = Principal.fromText("2vxsx-fae");

func fresh() : Subscriptions.Service {
	let log = Log.Service({
		entries = Map.empty<Log.Key, Types.Transition>();
		nextSeq = Map.empty<Types.SubscriptionId, Nat64>();
		archivedBefore = Map.empty<Types.SubscriptionId, Nat64>();
	});
	var nextId = 1;
	Subscriptions.Service(
		Map.empty<Types.SubscriptionId, Types.Subscription>(),
		Map.empty<Types.EngineId, Types.SubscriptionId>(),
		log,
		func() : Types.SubscriptionId { let id = nextId; nextId += 1; id }
	);
};

func row(subs : Subscriptions.Service, id : Types.SubscriptionId) : Types.Subscription {
	let ?s = subs.get(id) else Runtime.trap("no subscription");
	s;
};

func moved(r : Types.Result<Types.Subscription>) : Types.Subscription {
	switch (r) {
		case (#ok s) s;
		case (#err e) Runtime.trap("move refused: " # debug_show (e));
	};
};

func refused(r : Types.Result<Types.Subscription>) : Text {
	switch (r) {
		case (#ok _) Runtime.trap("move went through");
		case (#err(#InvalidTransition msg)) msg;
		case (#err e) Runtime.trap("refused for another reason: " # debug_show (e));
	};
};

// --- a current snapshot moves along the table ---
do {
	let subs = fresh();
	let id = subs.mint("e1", #Pending, backend, 1);
	let ready = moved(subs.move(row(subs, id), #ReadyToCreate, #PaymentReceived, machine, 2));
	assert ready.state == #ReadyToCreate and ready.state_since == 2;
	let active = moved(subs.move(ready, #Active, #Created, machine, 3));
	assert active.state == #Active;
	assert subs.transitions(id, 0, 10).size() == 3 and subs.inconsistentIds() == [];
	// Off the table, refused and unchanged.
	ignore refused(subs.move(active, #Pending, #Created, machine, 4));
	assert row(subs, id).state == #Active;
};

// --- a stale snapshot never overwrites what another writer committed ---
do {
	let subs = fresh();
	let id = subs.mint("e1", #Active, backend, 1);
	// The backend's freeze read the row Active and went to halt the subnet;
	// meanwhile a billing step decided the engine goes and deleted it.
	let freezeSnapshot = row(subs, id);
	let deciding = moved(subs.move(row(subs, id), #Deleting({ cause = #Drained }), #RenewalFailed, machine, 2));
	assert deciding.state == #Deleting({ cause = #Drained });
	let gone = moved(subs.move(deciding, #Terminated({ reason = #Cancelled; at = 3 }), #RenewalFailed, machine, 3));
	assert gone.state == #Terminated({ reason = #Cancelled; at = 3 });
	// The freeze's continuation comes back with its Active snapshot: refused
	// as stale, naming both states, and the terminal state stands.
	let msg = refused(subs.move(freezeSnapshot, #Frozen, #RenewalFailed, backend, 4));
	assert msg == "stale Active: the subscription has moved since it was read and is now Terminated";
	assert row(subs, id).state == #Terminated({ reason = #Cancelled; at = 3 });
	assert subs.transitions(id, 0, 10).size() == 3;
	assert subs.inconsistentIds() == [];
};

// --- the other way round: the machine's snapshot is stale after a freeze ---
do {
	let subs = fresh();
	let id = subs.mint("e1", #Active, backend, 1);
	let billingSnapshot = row(subs, id);
	ignore moved(subs.move(row(subs, id), #Frozen, #RenewalFailed, backend, 2));
	let msg = refused(subs.move(billingSnapshot, #Deleting({ cause = #Drained }), #RenewalFailed, machine, 3));
	assert msg == "stale Active: the subscription has moved since it was read and is now Frozen";
	// Re-read, the machine may go on: a frozen row bills like an active one.
	let deciding = moved(subs.move(row(subs, id), #Deleting({ cause = #Drained }), #RenewalFailed, machine, 4));
	assert deciding.state == #Deleting({ cause = #Drained });
	assert subs.inconsistentIds() == [];
};

// --- a round trip is a move too: the same state again is still stale ---
do {
	let subs = fresh();
	let id = subs.mint("e1", #Active, backend, 1);
	// A freeze read the row Active and went to halt the subnet. Meanwhile a
	// second freeze committed Frozen and a reactivate committed Active again
	// — in the same round, on the same clock reading as the snapshot.
	let firstFreeze = row(subs, id);
	let frozen = moved(subs.move(row(subs, id), #Frozen, #RenewalFailed, backend, 1));
	assert frozen.state_since == 2;
	let back = moved(subs.move(row(subs, id), #Active, #PaymentReceived, backend, 1));
	assert back.state_since == 3;
	assert row(subs, id).state == #Active;
	// The first freeze's snapshot reads Active, as the row does now — but the
	// row has moved twice since, and the subnet it halted was unhalted after.
	let msg = refused(subs.move(firstFreeze, #Frozen, #RenewalFailed, backend, 1));
	assert msg == "stale Active: the subscription has moved since it was read and is now Active";
	assert row(subs, id).state == #Active and subs.transitions(id, 0, 10).size() == 3;
	// A later clock reading stamps the clock itself.
	let later = moved(subs.move(row(subs, id), #Frozen, #RenewalFailed, backend, 10));
	assert later.state_since == 10;
};

// --- a row on its way out keeps its cause, unless an admin forces it ---
do {
	let subs = fresh();
	let id = subs.mint("e1", #Active, backend, 1);
	let going = moved(subs.move(row(subs, id), #Deleting({ cause = #Canceled }), #UserCanceled, machine, 2));
	ignore refused(subs.move(going, #Deleting({ cause = #Drained }), #RenewalFailed, machine, 3));
	ignore refused(subs.move(going, #Deleting({ cause = #Deleted }), #UserCanceled, machine, 3));
	let forced = moved(subs.move(going, #Deleting({ cause = #Forced }), #AdminOverride, machine, 3));
	assert forced.state == #Deleting({ cause = #Forced });
	ignore refused(subs.move(forced, #Deleting({ cause = #Canceled }), #UserCanceled, machine, 4));
	let gone = moved(subs.move(forced, #Terminated({ reason = #Deleted; at = 5 }), #AdminOverride, machine, 5));
	assert gone.state == #Terminated({ reason = #Deleted; at = 5 });
};

// --- nothing enters #Canceling any more; a row left there still leaves ---
do {
	let subs = fresh();
	assert not subs.allowed(#Active, #Canceling);
	assert not subs.allowed(#Canceling, #Frozen);
	let exits : [Types.SubscriptionState] = [#Active, #Deleting({ cause = #Deleted }), #Terminated({ reason = #Deleted; at = 1 })];
	for (exit in exits.vals()) assert subs.allowed(#Canceling, exit);
};

// --- the public read of a row's states: every one it entered, the oldest
// first, without who moved it ---
do {
	let subs = fresh();
	let id = subs.mint("e1", #Active, backend, 1);
	ignore moved(subs.move(row(subs, id), #Frozen, #RenewalFailed, machine, 5));
	ignore moved(subs.move(row(subs, id), #Active, #PaymentReceived, machine, 9));
	ignore moved(subs.move(row(subs, id), #Deleting({ cause = #Deleted }), #AdminOverride, backend, 12));
	assert subs.stateChanges(id) == [
		{ at = 1; state = #Active; reason = #Created },
		{ at = 5; state = #Frozen; reason = #RenewalFailed },
		{ at = 9; state = #Active; reason = #PaymentReceived },
		{ at = 12; state = #Deleting({ cause = #Deleted }); reason = #AdminOverride }
	];
	assert subs.stateChanges(id + 1) == [];
};

Debug.print("TRANSITION RULES OK");
