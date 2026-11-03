/// Pins `ReservationLimits`: what a user's own reservations may hold, how
/// many cancels an owner keeps and when they refuse the next reservation, and
/// which limits a platform admin may set. Driven by
/// `engine_canister_reservation_limits_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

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

Debug.print("ENGINE CANISTER RESERVATION LIMITS OK");
