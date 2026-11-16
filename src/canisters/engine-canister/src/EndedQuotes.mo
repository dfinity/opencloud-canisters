/// What a quote leaves behind once it ended unpaid — it lapsed, was
/// cancelled, or its engine was deleted before anyone bought it: a
/// never-built engine record (soft-deleted), its metadata, ACL and labels,
/// and its subscription with its log. Nothing reads them once the quote has
/// ended: the engine is left out of every list, and its funding read answers
/// `#NotFound` as for an engine never seen. Anyone signed in may make a
/// quote, so the tick pass removes them, [KEEP_NS] after the quote ended and
/// at most [PER_PASS] a pass, keeping what the canister holds proportional to
/// the quotes of the last days rather than to every quote ever made.
///
/// Only a quote nobody paid goes: its row went from `#Pending` straight to
/// `#Terminated` and never opened a billing cycle, and the record has no
/// subnet. The checks against the other stores — payments, purchases,
/// proxies, the account's balance — are `main.mo`'s
/// ([pruneEndedQuotes]).

import Option "mo:core/Option";

import Types "./Types";

module {

	/// How long after its quote ended a record is kept: well past the
	/// cycles ledger's deduplication window and the two days `buyEngine`
	/// keeps a purchase that bought nothing ([Purchases.KEEP_NS]), so a
	/// purchase asked again under the engine id after it is removed is
	/// refused by its age before anything is read or moved, whoever holds
	/// the id by then.
	public let KEEP_NS : Types.Timestamp = 604_800_000_000_000; // 7 days

	/// The most records one pass removes: each costs a read of its account's
	/// balance first. What users may make in an hour together
	/// ([ReservationLimits.USERS_PER_WINDOW]) is sized against it, so the
	/// removal keeps ahead of them.
	public let PER_PASS : Nat = 100;

	/// The most rows one pass looks at, from where the last one stopped, so
	/// the walk stays bounded however many rows the canister holds.
	public let SCAN_PER_PASS : Nat = 5_000;

	/// The most payment records one pass reads to learn which rows a payment
	/// named, from where the last one stopped: nothing is removed until they
	/// are read to the end, which a backlog after an upgrade takes a few
	/// passes to reach.
	public let RECORDS_PER_PASS : Nat = 20_000;

	/// When the quote of `sub`'s engine ended unpaid, read off the record,
	/// the row and the row's log (`log`, from its genesis): never built,
	/// soft-deleted, and the row `#Terminated` straight from the `#Pending`
	/// it was born in. `null` for anything else — a row that was funded, built
	/// or is still moving, another engine's row, a record with a subnet.
	public func endedUnpaid(
		engine : Types.Engine,
		sub : Types.Subscription,
		log : [Types.Transition]
	) : ?Types.Timestamp {
		if (engine.id != sub.engine_id) return null;
		if (Option.isSome(engine.subnet_id) or Option.isNull(engine.deleted_at)) return null;
		let at = switch (sub.state) {
			case (#Terminated { at }) at;
			case _ return null;
		};
		if (log.size() != 2) return null;
		switch (log[0].to, log[1].to) {
			case (#Pending, #Terminated _) ?at;
			case _ null;
		};
	};

	/// Whether a quote that ended at `endedAt` has been kept long enough at
	/// `now`.
	public func due(endedAt : Types.Timestamp, now : Types.Timestamp) : Bool = now - endedAt >= KEEP_NS;
};
