/// Pins `ReservationLimits`: what a user's own reservations may hold, how
/// many cancels and moves an owner keeps and when they refuse the next
/// reservation, how long one nobody paid may still be moved, how many new
/// reservations all users together make in an hour, and which limits a
/// platform admin may set. Driven by
/// `engine_canister_reservation_limits_rules_tests` through `moc -r`.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Int "mo:core/Int";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import EndedQuotes "../src/EndedQuotes";
import ReservationLimits "../src/ReservationLimits";
import Types "../src/Types";

let limits : Types.ReservationLimits = {
	max_nodes = 13;
	max_open_reservations = 2;
	max_open_nodes = 26;
	cancel_allowance = 2;
	cancel_window_seconds = 3_600;
};
let SECOND : Types.Timestamp = 1_000_000_000;
let HOUR : Types.Timestamp = 3_600 * SECOND;
func secs(n : Nat) : Types.Timestamp = Int.toInt64(n) * SECOND;
let none : ReservationLimits.Open = { reservations = 0; nodes = 0 };

func refusedWith(r : ?Types.EngineError, fragment : Text) {
	switch (r) {
		case (?#BadRequest m) if (not Text.contains(m, #text fragment)) Runtime.trap("expected [" # fragment # "] in: " # m);
		case other Runtime.trap("expected a refusal naming [" # fragment # "], got " # debug_show (other));
	};
};

// --- nodes per reservation ---
assert ReservationLimits.refusal(limits, none, 13, [], 0) == null;
refusedWith(ReservationLimits.refusal(limits, none, 14, [], 0), "at most 13 nodes");

// --- reservations waiting at once: the opening the console reads ---
assert ReservationLimits.refusal(limits, { reservations = 1; nodes = 4 }, 4, [], 0) == null;
switch (ReservationLimits.refusal(limits, { reservations = 2; nodes = 8 }, 4, [], 0)) {
	case (?#BadRequest m) assert Text.startsWith(m, #text "at most 2 ");
	case other Runtime.trap("expected the open-reservation refusal, got " # debug_show (other));
};
// None at all closes self-service reservations.
refusedWith(ReservationLimits.refusal({ limits with max_open_reservations = 0 }, none, 4, [], 0), "at most 0");

// --- nodes those hold together ---
assert ReservationLimits.refusal(limits, { reservations = 1; nodes = 13 }, 13, [], 0) == null;
refusedWith(ReservationLimits.refusal(limits, { reservations = 1; nodes = 13 }, 14, [], 0), "at most 13 nodes");
refusedWith(ReservationLimits.refusal({ limits with max_open_nodes = 16 }, { reservations = 1; nodes = 13 }, 4, [], 0), "hold 16 nodes together");

// --- cancels: the allowance, then a wait for the oldest to leave the window ---
do {
	let cancels = ReservationLimits.emptyCancels();
	let owner = Principal.fromText("2vxsx-fae");
	let other = Principal.fromText("aaaaa-aa");

	ReservationLimits.noteCancel(cancels, limits, owner, 10 * SECOND);
	ReservationLimits.noteCancel(cancels, limits, owner, 20 * SECOND);
	// Two cancels are within the allowance.
	let two = ReservationLimits.recentCancels(cancels, limits, owner, 30 * SECOND);
	assert two == [10 * SECOND, 20 * SECOND];
	assert ReservationLimits.refusal(limits, none, 4, two, 30 * SECOND) == null;

	// A third waits until the first is an hour old: 10 s + 1 h - 30 s.
	ReservationLimits.noteCancel(cancels, limits, owner, 30 * SECOND);
	let three = ReservationLimits.recentCancels(cancels, limits, owner, 30 * SECOND);
	assert three.size() == 3;
	refusedWith(ReservationLimits.refusal(limits, none, 4, three, 30 * SECOND), "reserve again in 3580 seconds");

	// Only allowance + 1 are kept: the oldest goes.
	ReservationLimits.noteCancel(cancels, limits, owner, 40 * SECOND);
	assert ReservationLimits.recentCancels(cancels, limits, owner, 40 * SECOND) == [20 * SECOND, 30 * SECOND, 40 * SECOND];

	// Another owner's cancels are theirs.
	assert ReservationLimits.recentCancels(cancels, limits, other, 40 * SECOND) == [];

	// Once the oldest leaves the window the owner reserves again, and what
	// left the window is forgotten.
	let later = 20 * SECOND + HOUR;
	let left = ReservationLimits.recentCancels(cancels, limits, owner, later);
	assert left == [30 * SECOND, 40 * SECOND];
	assert ReservationLimits.refusal(limits, none, 4, left, later) == null;
	assert ReservationLimits.recentCancels(cancels, limits, owner, 41 * SECOND + HOUR) == [];

	// No allowance: every cancel waits out the window.
	let strict = { limits with cancel_allowance = 0 };
	let fresh = ReservationLimits.emptyCancels();
	ReservationLimits.noteCancel(fresh, strict, owner, 0);
	refusedWith(ReservationLimits.refusal(strict, none, 4, ReservationLimits.recentCancels(fresh, strict, owner, SECOND), SECOND), "reserve again in 3599 seconds");
	assert ReservationLimits.recentCancels(fresh, strict, owner, HOUR) == [];
};

// --- moves: counted as cancels, against the mover's own allowance ---
do {
	let moves = ReservationLimits.emptyCancels();
	let mover = Principal.fromText("2vxsx-fae");
	let other = Principal.fromText("aaaaa-aa");
	// One reservation moved back and forth: each move is noted as a cancel.
	var i = 0;
	while (i <= limits.cancel_allowance) {
		let at = secs(i);
		assert ReservationLimits.refusal(limits, none, 4, ReservationLimits.recentCancels(moves, limits, mover, at), at) == null;
		ReservationLimits.noteCancel(moves, limits, mover, at);
		i += 1;
	};
	// Past the allowance the mover waits, on their own account.
	let at = secs(i);
	refusedWith(ReservationLimits.refusal(limits, none, 4, ReservationLimits.recentCancels(moves, limits, mover, at), at), "you cancelled or moved 3 reservations");
	// Nobody else does.
	assert ReservationLimits.recentCancels(moves, limits, other, at) == [];
	assert ReservationLimits.refusal(limits, none, 4, ReservationLimits.recentCancels(moves, limits, other, at), at) == null;
	// However often the mover tries, only allowance + 1 are kept.
	ReservationLimits.noteCancel(moves, limits, mover, at);
	assert ReservationLimits.recentCancels(moves, limits, mover, at).size() == limits.cancel_allowance + 1;
};

// --- how long a reservation nobody paid may still be moved ---
do {
	let DAY : Types.Timestamp = 24 * HOUR;
	assert ReservationLimits.MOVABLE_FOR_NS == 86_400_000_000_000;
	assert ReservationLimits.moveRefusal(0, 0) == null;
	assert ReservationLimits.moveRefusal(HOUR, DAY + HOUR - 1) == null;
	refusedWith(ReservationLimits.moveRefusal(HOUR, DAY + HOUR), "within a day of being made");
	refusedWith(ReservationLimits.moveRefusal(0, 3 * DAY), "reserve the engine again");
};

// --- what all users make together ---
do {
	let cap = ReservationLimits.USERS_PER_WINDOW;
	let set = ?cap;
	// A tenth of what the tick pass removes in an hour, at a pass every five
	// minutes, so the removal keeps ahead whatever number of principals users
	// reserve under.
	assert cap * 10 <= EndedQuotes.PER_PASS * 12;
	// A reservation nobody paid stands a day and an hour at most, moved.
	assert ReservationLimits.MOVABLE_FOR_NS <= 24 * ReservationLimits.USERS_WINDOW_NS;

	var times : [Types.Timestamp] = [];
	var i = 0;
	while (i < cap) {
		assert ReservationLimits.usersRefusal(ReservationLimits.recentReservations(times, secs(i)), set, secs(i)) == null;
		times := ReservationLimits.noteReservation(times, set, secs(i));
		i += 1;
	};
	assert times.size() == cap;
	// The next waits for the first, made at 0, to be an hour old.
	let at = secs(cap);
	refusedWith(ReservationLimits.usersRefusal(ReservationLimits.recentReservations(times, at), set, at), "reserve again in " # Int.toText(3_600 - cap : Int) # " seconds");

	// Only the last [cap] are kept.
	let more = ReservationLimits.noteReservation(times, set, at);
	assert more.size() == cap;
	assert more[0] == SECOND and more[cap - 1] == at;

	// An hour after the first, it has left the window and one more may go.
	assert ReservationLimits.usersRefusal(ReservationLimits.recentReservations(times, HOUR), set, HOUR) == null;
	assert ReservationLimits.recentReservations(times, HOUR).size() + 1 == cap;
	// Two hours on, none count.
	assert ReservationLimits.recentReservations(times, 2 * HOUR) == [];

	// A platform admin raises the cap: the same hour takes more.
	assert ReservationLimits.usersRefusal(times, ?(cap + 1), at) == null;
	// Lowers it: the newest of what the window holds count, so the wait is
	// for the oldest of those to leave.
	refusedWith(ReservationLimits.usersRefusal(times, ?10, at), "reserve again in 3590 seconds");
	// Lifts it: nothing refuses, and nothing is kept.
	assert ReservationLimits.usersRefusal(times, null, at) == null;
	assert ReservationLimits.noteReservation(times, null, at) == [];
	// What it may be set to: at least one an hour, or none.
	assert ReservationLimits.validateUsersCap(?1) == #ok(());
	assert ReservationLimits.validateUsersCap(?10_000) == #ok(());
	assert ReservationLimits.validateUsersCap(null) == #ok(());
	switch (ReservationLimits.validateUsersCap(?0)) {
		case (#err(#BadRequest _)) ();
		case other Runtime.trap("a cap of 0 was taken: " # debug_show (other));
	};
	// A 0 that got through anyway refuses rather than traps.
	refusedWith(ReservationLimits.usersRefusal([at], ?0, at), "too many engines");
};

// --- what a platform admin may set ---
assert ReservationLimits.validate(limits) == #ok(());
assert ReservationLimits.validate({ limits with max_open_reservations = 0 }) == #ok(());
switch (ReservationLimits.validate({ limits with max_nodes = 3 })) {
	case (#err(#BadRequest _)) ();
	case other Runtime.trap("a node limit below an engine was taken: " # debug_show (other));
};
switch (ReservationLimits.validate({ limits with max_open_nodes = 3 })) {
	case (#err(#BadRequest _)) ();
	case other Runtime.trap("a node limit below an engine was taken: " # debug_show (other));
};

// --- a reservation's own fields, bounded for every caller ---
do {
	let principal = Principal.fromText("aaaaa-aa");
	let args : Types.ReserveEngineArgs = {
		id = "engine-00000000-0000-4000-8000-000000000001";
		metadata = { name = "shop"; slug = "abc" };
		node_ids = [];
		replica_version = "";
		extra_subnet_admins = [];
	};
	assert ReservationLimits.argsRefusal(args) == null;
	let tenAdmins = Array.tabulate<Principal>(ReservationLimits.MAX_EXTRA_SUBNET_ADMINS, func(_) = principal);
	assert ReservationLimits.argsRefusal({ args with extra_subnet_admins = tenAdmins }) == null;
	refusedWith(
		ReservationLimits.argsRefusal({
			args with extra_subnet_admins = Array.concat(tenAdmins, [principal])
		}),
		"at most 10 extra subnet admins"
	);
	// An elected version is a 40-character commit id.
	assert ReservationLimits.argsRefusal({
		args with replica_version = "3333333333333333333333333333333333333333"
	}) == null;
	let longest = Text.join(Array.tabulate<Text>(ReservationLimits.MAX_REPLICA_VERSION_CHARS, func(_) = "a").values(), "");
	assert ReservationLimits.argsRefusal({ args with replica_version = longest }) == null;
	refusedWith(ReservationLimits.argsRefusal({ args with replica_version = longest # "a" }), "at most 128 characters");
};

Debug.print("ENGINE CANISTER RESERVATION LIMITS OK");
