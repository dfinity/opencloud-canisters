/// What a verified webhook delivery is reduced to, whether it is this
/// processor's at all, and the memory of the event ids already taken. A
/// delivery never changes anything by itself: it names an object, and the
/// canister reads that object from Stripe before deciding.
///
/// Processors may share a Stripe account with each other and with the
/// backend, and every endpoint on an account receives every event. One that
/// names no order of this processor's is acknowledged and dropped before any
/// read: `mentionsOurs` reads the signed body for this processor's stamp
/// (`metadata.processor` and an `order_id` it holds) or, for a refund or a
/// dispute, a payment intent it already knows.

import Int64 "mo:core/Int64";
import Map "mo:core/Map";
import Order "mo:core/Order";
import Text "mo:core/Text";

import Json "./Json";
import Stripe "./Stripe";
import Types "./Types";

module {

	/// A delivery larger than this is refused before it is read.
	public let MAX_BODY_BYTES : Nat = 65_536;

	/// How long an event id is remembered.
	public let TTL_NANOS : Int = 604_800_000_000_000;

	/// Entries swept per delivery, at most, so a burst of deliveries never
	/// spends its time on housekeeping.
	let SWEEP_PER_INSERT : Nat = 100;

	public type Seen = Map.Map<Text, Types.Timestamp>;
	public type SeenByTime = Map.Map<(Types.Timestamp, Text), ()>;

	public type Handled = {
		#sessionCompleted;
		#sessionAsyncSucceeded;
		#sessionAsyncFailed;
		#sessionExpired;
		#invoicePaid;
		#invoicePaymentFailed;
		#chargeRefunded;
		#disputeCreated;
	};

	public func classify(eventType : Text) : ?Handled {
		switch (eventType) {
			case ("checkout.session.completed") ?#sessionCompleted;
			case ("checkout.session.async_payment_succeeded") ?#sessionAsyncSucceeded;
			case ("checkout.session.async_payment_failed") ?#sessionAsyncFailed;
			case ("checkout.session.expired") ?#sessionExpired;
			case ("invoice.paid") ?#invoicePaid;
			case ("invoice.payment_failed") ?#invoicePaymentFailed;
			case ("charge.refunded") ?#chargeRefunded;
			case ("charge.dispute.created") ?#disputeCreated;
			case _ null;
		};
	};

	/// The envelope of a delivery: Stripe's event id and type, and the object
	/// the event is about.
	public type Envelope = {
		id : Text;
		event_type : Text;
		object_id : Text;
		object_type : ?Text;
		livemode : ?Bool;
	};

	public func envelope(body : Json.Value) : ?Envelope {
		let ?id = Json.text(body, ["id"]) else return null;
		let ?event_type = Json.text(body, ["type"]) else return null;
		let ?object_id = Json.text(body, ["data", "object", "id"]) else return null;
		if (not Text.startsWith(id, #text "evt_")) return null;
		?{
			id;
			event_type;
			object_id;
			object_type = Json.text(body, ["data", "object", "object"]);
			livemode = Json.bool(body, ["livemode"]);
		};
	};

	/// Whether the delivery's object is plausibly this processor's, read off the
	/// signed body alone: a session or an invoice stamped with `processor` and
	/// naming an order `held`; a charge or a dispute whose payment intent is
	/// `known` (or, expanded, is stamped as ours). The object is read again
	/// from Stripe before anything moves; this only spares the reads of
	/// everyone else's events.
	public func mentionsOurs(body : Json.Value, handled : Handled, processor : Text, held : Text -> Bool, known : Text -> Bool) : Bool {
		let ?target = Json.get(body, ["data", "object"]) else return false;
		func stamped(v : Json.Value) : Bool {
			switch (Stripe.ownOrderId(v, processor)) {
				case (?id) held(id);
				case null false;
			};
		};
		switch (handled) {
			case (#sessionCompleted or #sessionAsyncSucceeded or #sessionAsyncFailed or #sessionExpired or #invoicePaid or #invoicePaymentFailed) stamped(target);
			case (#chargeRefunded or #disputeCreated) {
				let intentKnown = switch (Json.idOrObjectId(target, ["payment_intent"])) {
					case (?pi) known(pi);
					case null false;
				};
				let intentStamped = switch (Json.get(target, ["payment_intent"])) {
					case (?#obj fields) stamped(#obj fields);
					case _ false;
				};
				intentKnown or intentStamped or stamped(target);
			};
		};
	};

	public func compareSeenKey(a : (Types.Timestamp, Text), b : (Types.Timestamp, Text)) : Order.Order {
		switch (Int64.compare(a.0, b.0)) {
			case (#equal) Text.compare(a.1, b.1);
			case other other;
		};
	};

	public class Dedup(seen : Seen, seenByTime : SeenByTime) {

		/// Whether `id` is new; records it when it is, and forgets ids past
		/// their time.
		public func firstSeen(id : Text, now : Types.Timestamp) : Bool {
			sweep(now);
			if (Map.containsKey(seen, Text.compare, id)) return false;
			Map.add(seen, Text.compare, id, now);
			Map.add(seenByTime, compareSeenKey, (now, id), ());
			true;
		};

		public func sweep(now : Types.Timestamp) {
			var swept = 0;
			label run loop {
				if (swept >= SWEEP_PER_INSERT) break run;
				let ?((at, id), _) = Map.minEntry(seenByTime) else break run;
				if (Int64.toInt(now) - Int64.toInt(at) <= TTL_NANOS) break run;
				Map.remove(seenByTime, compareSeenKey, (at, id));
				Map.remove(seen, Text.compare, id);
				swept += 1;
			};
		};

		public func size() : Nat = Map.size(seen);
	};
};
