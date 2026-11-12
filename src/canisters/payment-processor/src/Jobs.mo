/// The work the canister does after answering: confirming a delivery with a
/// GET, sending a charge again until Stripe answers it, sending a journaled
/// transfer, a refund, a saved card made the default. Each is a
/// job with a due time and an attempt count; the worker runs the due ones
/// and backs a failed one off until it gives up.

import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";

import Types "./Types";
import Webhooks "./Webhooks";

module {

	public type Kind = {
		/// Read the object a verified delivery named, and act on it.
		#confirmEvent : {
			event_id : Text;
			event_type : Text;
			object_id : Text;
			handled : Webhooks.Handled;
		};
		/// Send a charge on a saved card again, under the same key, until
		/// Stripe answers it. Named for the invoices charges went through before
		/// one-call charges (slim payments §12).
		#collectInvoice : { order_id : Types.OrderId };
		/// Void an invoice so it cannot be paid later: a declined charge's
		/// (add funds, a purchase), or a top-up's open invoice that nothing
		/// wants any more.
		#voidInvoice : { order_id : Types.OrderId };
		#transfer : { intent_id : Nat };
		/// Fund a paid order whose subscription the engine canister could not
		/// be asked about yet.
		#fundOrder : { order_id : Types.OrderId };
		#refund : { order_id : Types.OrderId };
		/// After a page saved a card: the customer's default, when it has none.
		#setDefaultIfNone : { order_id : Types.OrderId };
		/// Take an authorized page's payment once its purchase's nodes are
		/// held and the account can send its cycles, or release it.
		#capture : { order_id : Types.OrderId };
		/// Release a card authorized for an order that will not take it.
		#releaseAuthorization : { order_id : Types.OrderId };
	};

	public type Job = {
		id : Nat;
		kind : Kind;
		attempts : Nat;
		next_at : Types.Timestamp;
		created_at : Types.Timestamp;
		last_error : ?Text;
	};

	public type Store = Map.Map<Nat, Job>;

	public let MAX_ATTEMPTS : Nat = 10;

	/// Seconds before the next attempt, by attempts made so far, for the job
	/// that confirms a delivery. The first ones are seconds apart: it is what
	/// a buyer waits on at the spinner, and its common failure is a round of
	/// Stripe reads the nodes did not agree on — which the next round, a
	/// moment later, usually does. It is durable, so a fast start shortens no
	/// window it could be given up in.
	let CONFIRM_BACKOFF_SECONDS : [Nat] = [5, 10, 20, 30, 60, 120, 300, 900, 1_800, 3_600];

	/// Every other job's, transfers included: these are given up after their
	/// attempts (`MAX_ATTEMPTS` here, `Journal.MAX_ATTEMPTS` for a transfer),
	/// so the schedule is what decides how long an outage they ride out. A
	/// transfer's seven waits come to about 2 h 50 min, so a ledger outage
	/// shorter than that never sends a paid order to review.
	let BACKOFF_SECONDS : [Nat] = [5, 15, 60, 300, 900, 1_800, 3_600, 3_600, 3_600, 3_600];

	/// How often the worker looks for due jobs. Nothing retries faster.
	public let WORKER_SECONDS : Nat = 10;

	public func backoffSeconds(kind : Kind, attempts : Nat) : Nat {
		let schedule = switch (kind) {
			case (#confirmEvent _) CONFIRM_BACKOFF_SECONDS;
			case _ BACKOFF_SECONDS;
		};
		if (attempts >= schedule.size()) schedule[schedule.size() - 1] else schedule[attempts];
	};

	/// Whether the job is kept until it succeeds: a verified delivery is
	/// answered to Stripe once, so its confirmation cannot be dropped after
	/// a run of transient failures. A card's release is the only thing that
	/// ends an authorized order whose capture gave up, so it is kept too; it
	/// ends because Stripe cancels an uncaptured payment intent on its own
	/// once the authorization lapses, which a later read sees.
	public func isDurable(kind : Kind) : Bool {
		switch (kind) {
			case (#confirmEvent _ or #releaseAuthorization _) true;
			case _ false;
		};
	};

	/// The order a job works on, if any: what a job given up leaves for a
	/// person.
	public func orderOf(kind : Kind) : ?Types.OrderId {
		switch (kind) {
			case (#collectInvoice { order_id } or #voidInvoice { order_id } or #fundOrder { order_id } or #refund { order_id } or #setDefaultIfNone { order_id } or #capture { order_id } or #releaseAuthorization { order_id }) ?order_id;
			case (#confirmEvent _ or #transfer _) null;
		};
	};

	public func describe(kind : Kind) : Text {
		switch (kind) {
			case (#confirmEvent { event_id; event_type }) "confirm " # event_type # " " # event_id;
			case (#collectInvoice { order_id }) "charge for " # order_id;
			case (#voidInvoice { order_id }) "void invoice of " # order_id;
			case (#transfer { intent_id }) "transfer intent " # Nat.toText(intent_id);
			case (#fundOrder { order_id }) "fund " # order_id;
			case (#refund { order_id }) "refund " # order_id;
			case (#setDefaultIfNone { order_id }) "default card of " # order_id;
			case (#capture { order_id }) "capture " # order_id;
			case (#releaseAuthorization { order_id }) "release the authorization of " # order_id;
		};
	};

	public class Service(jobs : Store, nextId : () -> Nat, bumpId : () -> ()) {

		public func add(kind : Kind, now : Types.Timestamp, delaySeconds : Nat) : Job {
			let job : Job = {
				id = nextId();
				kind;
				attempts = 0;
				next_at = Int.toInt64(Int64.toInt(now) + delaySeconds * 1_000_000_000);
				created_at = now;
				last_error = null;
			};
			Map.add(jobs, Nat.compare, job.id, job);
			bumpId();
			job;
		};

		public func due(now : Types.Timestamp, limit : Nat) : [Job] {
			let out = List.empty<Job>();
			label walk for (job in Map.values(jobs)) {
				if (List.size(out) >= limit) break walk;
				if (job.next_at <= now) List.add(out, job);
			};
			List.toArray(out);
		};

		public func done(id : Nat) = Map.remove(jobs, Nat.compare, id);

		/// The job backed off for another attempt; `false` once it is given
		/// up, in which case it is gone from the queue. A durable job is
		/// never given up: past the attempts it keeps coming back at the
		/// longest backoff.
		public func retry(job : Job, now : Types.Timestamp, error : Text) : Bool {
			let attempts = job.attempts + 1;
			if (attempts >= MAX_ATTEMPTS and not isDurable(job.kind)) {
				Map.remove(jobs, Nat.compare, job.id);
				return false;
			};
			let next_at = Int.toInt64(Int64.toInt(now) + backoffSeconds(job.kind, attempts) * 1_000_000_000);
			Map.add(jobs, Nat.compare, job.id, { job with attempts; next_at; last_error = ?error });
			true;
		};

		/// Whether a job of this kind for this order is queued already.
		public func queuedFor(orderId : Types.OrderId, matches : Kind -> Bool) : Bool {
			for (job in Map.values(jobs)) {
				if (orderOf(job.kind) == ?orderId and matches(job.kind)) return true;
			};
			false;
		};

		public func size() : Nat = Map.size(jobs);

		public func get(id : Nat) : ?Job = Map.get(jobs, Nat.compare, id);
	};
};
