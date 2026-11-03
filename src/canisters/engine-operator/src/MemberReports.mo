/// Reporting the engine's members to the engine canister (`reportMembers`).
///
/// The engine canister keeps, per principal, the engines it is a member of,
/// so the console can list an engine for its admins and developers without
/// asking every operator. Roles stay here: the report is the whole member
/// list, roles left out, and replaces the engine's previous one wholesale, so
/// a lost report costs nothing the next one does not repair.
///
/// The operator reports after every roster change, once after every install
/// or upgrade, and once an hour, which also retries a report that failed.
/// Each report runs in its own message (a timer), never inside the call that
/// changed the roster, so a failed report can neither undo nor trap it.
///
/// The bookkeeping below is transient: an upgrade reports at once anyway.

import Array "mo:core/Array";

import Types "./Types";

module {

	/// How often the operator reports, changed or not: 1 h
	/// (60 * 60 * 1e9 ns).
	public let PERIOD_NS : Nat = 3_600_000_000_000;

	public type State = {
		/// When the engine canister last accepted a report.
		var reportedAt : ?Int;
		/// Why the last attempt failed; `null` once one succeeds.
		var lastError : ?Text;
		/// A report is armed and has not started yet.
		var armed : Bool;
	};

	public func initState() : State = {
		var reportedAt = null;
		var lastError = null;
		var armed = false;
	};

	/// Whether a roster change needs a new report armed. A report armed and
	/// not started yet reads the roster when it runs, so it carries this
	/// change too.
	public func arm(state : State) : Bool {
		if (state.armed) return false;
		state.armed := true;
		true;
	};

	/// The armed report starts: a change from now on needs another.
	public func start(state : State) {
		state.armed := false;
	};

	public func succeeded(state : State, now : Int) {
		state.reportedAt := ?now;
		state.lastError := null;
	};

	/// Keeps the last success: the engine canister still holds that report.
	public func failed(state : State, reason : Text) {
		state.lastError := ?reason;
	};

	/// Every member's principal, whatever its role: the engine canister lists
	/// the engine for each of them.
	public func principals(members : [Types.Member]) : [Principal] {
		Array.map<Types.Member, Principal>(members, func(m) = m.principal_id);
	};
};
