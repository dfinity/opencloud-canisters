/// What a user's own reservations may hold, and how soon a user who keeps
/// cancelling or moving them may reserve again (`quoteEngine`): what keeps
/// one principal from holding the marketplace's nodes behind quotes it never
/// pays. The limits are a platform admin's setting (`setReservationLimits`);
/// a platform admin reserving for an owner is not bound by them.
///
/// The cancels are counted here, per owner, in a transient map like the tick
/// cooldowns: an upgrade forgets them. An owner keeps at most
/// `cancel_allowance + 1` of them, and none older than the window; the rest
/// can no longer refuse anything. An owner who ends their own unpaid
/// reservation by deleting its engine has cancelled it as surely as
/// `cancelQuote` would, so that counts the same; so does moving it onto other
/// nodes, which ends the quote it replaces and stands a new one, as the
/// console's cancel and reserve again do.
///
/// Those limits are per principal, and principals are free to mint, so on
/// their own they bound nothing the canister holds. What all users together
/// make within an hour does ([usersRefusal]), and how long one reservation
/// nobody paid may be kept alive by moving it ([moveRefusal]).

import Array "mo:core/Array";
import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";

import Billing "./Billing";
import Types "./Types";

module {

	/// Limits that would refuse every engine on its size alone are a
	/// mistake, not a setting: `max_open_reservations = 0` is how to stop
	/// users reserving.
	public func validate(limits : Types.ReservationLimits) : Types.Result<()> {
		if (limits.max_nodes < Billing.MIN_NODES or limits.max_open_nodes < Billing.MIN_NODES) {
			return #err(#BadRequest("max_nodes and max_open_nodes must be at least " # Nat.toText(Billing.MIN_NODES) # ", an engine's smallest size"));
		};
		#ok(());
	};

	/// The most extra subnet admins one reservation names. The console names
	/// none, and the backend's own creates a developer neuron at most; the
	/// quote keeps them until the build, so the list is bounded for every
	/// caller.
	public let MAX_EXTRA_SUBNET_ADMINS : Nat = 10;

	/// The longest replica version one reservation names, in characters. An
	/// elected version is a 40-character commit id; the quote keeps it until
	/// the build.
	public let MAX_REPLICA_VERSION_CHARS : Nat = 128;

	/// Why a reservation's own fields are refused whoever reserves, before
	/// anything is read or held; `null` when they are not. Unlike the limits
	/// above these are no setting: nothing a console or a backend sends comes
	/// near them.
	public func argsRefusal(args : Types.ReserveEngineArgs) : ?Types.EngineError {
		if (args.extra_subnet_admins.size() > MAX_EXTRA_SUBNET_ADMINS) {
			return ?#BadRequest("a reservation names at most " # Nat.toText(MAX_EXTRA_SUBNET_ADMINS) # " extra subnet admins");
		};
		if (args.replica_version.size() > MAX_REPLICA_VERSION_CHARS) {
			return ?#BadRequest("a replica version has at most " # Nat.toText(MAX_REPLICA_VERSION_CHARS) # " characters");
		};
		null;
	};

	/// What an owner's reservations waiting on their funding hold.
	public type Open = { reservations : Nat; nodes : Nat };

	/// Each owner's cancels, as `noteCancel` records them, oldest first.
	public type Cancels = Map.Map<Principal, [Types.Timestamp]>;

	public func emptyCancels() : Cancels = Map.empty<Principal, [Types.Timestamp]>();

	func windowNs(limits : Types.ReservationLimits) : Int = limits.cancel_window_seconds * 1_000_000_000;

	/// `owner`'s cancels within the window at `now`, oldest first. Older ones
	/// are dropped on the way.
	public func recentCancels(
		cancels : Cancels,
		limits : Types.ReservationLimits,
		owner : Principal,
		now : Types.Timestamp
	) : [Types.Timestamp] {
		let ?times = Map.get(cancels, Principal.compare, owner) else return [];
		let kept = Array.filter<Types.Timestamp>(times, func(t) = Int64.toInt(now) - Int64.toInt(t) < windowNs(limits));
		if (kept.size() == 0) {
			Map.remove(cancels, Principal.compare, owner);
		} else if (kept.size() < times.size()) {
			Map.add(cancels, Principal.compare, owner, kept);
		};
		kept;
	};

	/// Record `owner`'s cancel at `now`, keeping only the cancels that can
	/// still refuse a reservation.
	public func noteCancel(
		cancels : Cancels,
		limits : Types.ReservationLimits,
		owner : Principal,
		now : Types.Timestamp
	) {
		let times = Array.concat(recentCancels(cancels, limits, owner, now), [now]);
		let keep = Nat.min(times.size(), limits.cancel_allowance + 1);
		Map.add(cancels, Principal.compare, owner, Array.sliceToArray<Types.Timestamp>(times, times.size() - keep, times.size()));
	};

	/// Why `limits` refuse an owner a new reservation of `nodes` nodes at
	/// `now`, while `open` waits on their funding and `cancels` are their
	/// cancels within the window, oldest first; `null` when they do not.
	public func refusal(
		limits : Types.ReservationLimits,
		open : Open,
		nodes : Nat,
		cancels : [Types.Timestamp],
		now : Types.Timestamp
	) : ?Types.EngineError {
		if (nodes > limits.max_nodes) {
			return ?#BadRequest("a reservation takes at most " # Nat.toText(limits.max_nodes) # " nodes");
		};
		// Read by the console, which names the refusal by this opening.
		if (open.reservations >= limits.max_open_reservations) {
			return ?#BadRequest("at most " # Nat.toText(limits.max_open_reservations) # " of your engines may wait on their funding at once; pay for one, or let its hour lapse");
		};
		if (open.nodes + nodes > limits.max_open_nodes) {
			return ?#BadRequest("your engines waiting on their funding may hold " # Nat.toText(limits.max_open_nodes) # " nodes together, and already hold " # Nat.toText(open.nodes) # "; pay for one, or cancel it");
		};
		if (cancels.size() > limits.cancel_allowance) {
			// The oldest cancel past the allowance is the one that has to
			// leave the window first.
			let waitNs = Int64.toInt(cancels[cancels.size() - limits.cancel_allowance - 1]) + windowNs(limits) - Int64.toInt(now);
			let waitSeconds = Int.max(1, (waitNs + 999_999_999) / 1_000_000_000);
			return ?#BadRequest("you cancelled or moved " # Nat.toText(cancels.size()) # " reservations within " # Nat.toText(limits.cancel_window_seconds) # " seconds; reserve again in " # Int.toText(waitSeconds) # " seconds");
		};
		null;
	};

	/// How long after it was made a reservation nobody paid may still be
	/// moved onto other nodes. A move stands its quote another hour without
	/// counting against what all users make together, so without this one
	/// reservation could be kept alive, and held as a record, indefinitely. A
	/// day is far more than a buyer choosing their nodes takes; past it,
	/// reserving the engine again is a new reservation. One whose account
	/// covers it is not bound: its owner paid, and moving it is how it gets
	/// built once its nodes were taken.
	public let MOVABLE_FOR_NS : Int = 86_400_000_000_000;

	/// Why a reservation nobody paid, made at `reservedAt`, may not be moved
	/// at `now` ([MOVABLE_FOR_NS]); `null` when it may.
	public func moveRefusal(reservedAt : Types.Timestamp, now : Types.Timestamp) : ?Types.EngineError {
		if (Int64.toInt(now) - Int64.toInt(reservedAt) < MOVABLE_FOR_NS) return null;
		?#BadRequest("a reservation is moved onto other nodes within a day of being made; cancel it and reserve the engine again");
	};

	/// The most new reservations all users together make within
	/// [USERS_WINDOW_NS] by default, until a platform admin sets another
	/// (`setUsersReservationCap`). A platform admin's are not counted, nor are
	/// those of an owner the canister built an engine for: they paid, and
	/// what they reserve is bounded by their own limits, under principals
	/// they paid for — about a dozen new reservations an hour each at the
	/// default limits, so what they add to the records grows with how many
	/// paid, not with principals minted for free, and a platform admin
	/// lowers it with `setReservationLimits`. Not a pool of their own: one
	/// would let a few of them keep the rest from reserving, which the
	/// exemption is there to prevent. Moves are not counted either: a move
	/// adds no record, and how long it keeps one alive is bounded by
	/// [MOVABLE_FOR_NS] and by its owner's own cancel allowance, which counts
	/// it.
	///
	/// Every quote leaves records behind until the tick pass removes them, a
	/// week after it ended unpaid ([EndedQuotes.KEEP_NS]) and at most
	/// [EndedQuotes.PER_PASS] a pass: 1,200 an hour at a pass every five
	/// minutes. Users making a tenth of that keeps the removal ahead of them
	/// however many principals they reserve under, and what the canister holds
	/// of quotes nobody paid under 120 × (24 × 7 + 25), about 23,000 — the
	/// week each is kept once ended, and the day and hour one may be moved
	/// and stand — while staying far above what the console sells in an hour.
	/// A higher cap raises that bound in proportion, and one above 1,200 an
	/// hour outruns the removal; lifting it (`null`) leaves only the
	/// per-principal limits, which bound nothing against principals minted
	/// for free: what it is for is an incident, not a standing setting.
	public let USERS_PER_WINDOW : Nat = 120;

	public let USERS_WINDOW_NS : Int = 3_600_000_000_000;

	/// A cap a platform admin may set: at least one reservation an hour, or
	/// none (`null`, no shared cap). `max_open_reservations = 0` is how to
	/// stop users reserving.
	public func validateUsersCap(cap : ?Nat) : Types.Result<()> {
		if (cap == ?0) return #err(#BadRequest("the users' reservation cap is at least 1 an hour, or null for none; max_open_reservations = 0 stops users reserving"));
		#ok(());
	};

	/// `times`, users' reservations oldest first, still within the window at
	/// `now`.
	public func recentReservations(times : [Types.Timestamp], now : Types.Timestamp) : [Types.Timestamp] {
		Array.filter<Types.Timestamp>(times, func(t) = Int64.toInt(now) - Int64.toInt(t) < USERS_WINDOW_NS);
	};

	/// `times` with a user's new reservation at `now`, keeping only those
	/// that can still refuse one under `cap`; none with no cap.
	public func noteReservation(times : [Types.Timestamp], cap : ?Nat, now : Types.Timestamp) : [Types.Timestamp] {
		let ?perWindow = cap else return [];
		let kept = Array.concat(recentReservations(times, now), [now]);
		let keep = Nat.min(kept.size(), perWindow);
		Array.sliceToArray<Types.Timestamp>(kept, kept.size() - keep, kept.size());
	};

	/// Why users together may not make another reservation at `now` under
	/// `cap`, `recent` being theirs within the window, oldest first; `null`
	/// when they may.
	public func usersRefusal(recent : [Types.Timestamp], cap : ?Nat, now : Types.Timestamp) : ?Types.EngineError {
		let ?set = cap else return null;
		// 0 is refused where it is set ([validateUsersCap]).
		let perWindow = Nat.max(set, 1);
		if (recent.size() < perWindow) return null;
		// The oldest of the last `perWindow` has to leave the window before
		// the count drops below it.
		let waitNs = Int64.toInt(recent[recent.size() - perWindow]) + USERS_WINDOW_NS - Int64.toInt(now);
		let waitSeconds = Int.max(1, (waitNs + 999_999_999) / 1_000_000_000);
		?#BadRequest("too many engines are being reserved right now; reserve again in " # Int.toText(waitSeconds) # " seconds");
	};
};
