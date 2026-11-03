/// What a user's own reservations may hold, and how soon a user who keeps
/// cancelling them may reserve again (`reserveEngine`): what keeps one
/// principal from holding the marketplace's nodes behind quotes it never
/// pays. The limits are a platform admin's setting (`setReservationLimits`);
/// a platform admin reserving for an owner is not bound by them.
///
/// The cancels are counted here, per owner, in a transient map like the tick
/// cooldowns: an upgrade forgets them. An owner keeps at most
/// `cancel_allowance + 1` of them, and none older than the window; the rest
/// can no longer refuse anything.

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
			return ?#BadRequest("you cancelled " # Nat.toText(cancels.size()) # " reservations within " # Nat.toText(limits.cancel_window_seconds) # " seconds; reserve again in " # Int.toText(waitSeconds) # " seconds");
		};
		null;
	};
};
