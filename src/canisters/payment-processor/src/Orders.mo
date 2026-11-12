/// The orders and the one transition table every state change goes through.
/// An order is the processor's own record of what the backend asked for under
/// its order id; nothing funds what is not here.

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Char "mo:core/Char";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Text "mo:core/Text";

import Hex "./Hex";
import Hmac "./Hmac";
import Types "./Types";

module {

	public type Store = Map.Map<Types.OrderId, Types.OrderRecord>;
	/// Stripe object id (session, invoice, payment intent) → the order it
	/// belongs to, so a webhook's object finds its order.
	public type Refs = Map.Map<Text, Types.OrderId>;
	/// `engine|day` → the engine's top-up order of that UTC day, the last one
	/// opened; and `engine|day|payment method` → an earlier top-up order that
	/// day tried on that card, recorded when a later one replaces it. A
	/// payment method id has no `|` and a day key ends in a date, so the two
	/// kinds never meet.
	public type TopupDays = Map.Map<Text, Types.OrderId>;

	/// Orders a `listOrders` page holds at most.
	public let MAX_PAGE : Nat = 200;

	public func topupDayKey(engineId : Types.EngineId, day : Types.Day) : Text = engineId # "|" # day;

	/// Which state changes exist. Everything else is refused, so a bug
	/// cannot fund a cancelled order or expire a funded one.
	public func allowed(from : Types.OrderState, to : Types.OrderState) : Bool {
		switch (from, to) {
			case (#open, (#paid or #expired or #cancelled or #needsReview or #requiresAction or #declined or #authorized)) true;
			case (#requiresAction, (#paid or #declined or #expired or #cancelled or #needsReview)) true;
			// Taken, or released. Never to review: a person's `fund` there sends
			// cycles, and an authorization is not a payment yet.
			case (#authorized, (#paid or #cancelled)) true;
			case (#paid, (#funded or #needsReview or #undeliverable or #refunded)) true;
			case (#undeliverable, (#refunded or #needsReview)) true;
			case (#funded, #refunded) true;
			case (#needsReview, (#paid or #cancelled or #funded)) true;
			// A payment that lands after the page expired, the order was
			// cancelled or the charge declined: the money is in, and it is
			// delivered or refunded.
			case ((#expired or #cancelled or #declined), #paid) true;
			case _ false;
		};
	};

	public func isTerminal(state : Types.OrderState) : Bool {
		switch (state) {
			case (#funded or #refunded or #cancelled or #expired or #declined) true;
			case _ false;
		};
	};

	/// Waiting on the payer or on Stripe: what the confirmation pass reads.
	public func isOpen(state : Types.OrderState) : Bool = state == #open or state == #requiresAction;

	/// A Checkout page whose payment is not taken yet: open, or its card
	/// only authorized.
	public func isUnpaidPage(order : Types.OrderRecord) : Bool {
		(isOpen(order.state) or order.state == #authorized) and (switch (order.request) { case (#page _) true; case (#charge _) false });
	};

	/// Promised cycles: paid and not yet funded, or a charge under way (on a
	/// saved card, or an invoice waiting on its owner). An unpaid page is
	/// promised only while pages hold the float (`pagesHold`): a processor
	/// that authorizes payments first holds none, since opening one costs its
	/// payer nothing and held pages could keep the float from every paying
	/// buyer. One paid when the float no longer covers it waits for a refill
	/// (`fundOrder`).
	public func holdsCycles(order : Types.OrderRecord, pagesHold : Bool) : Bool {
		order.state == #paid or (isOpen(order.state) and not isUnpaidPage(order)) or (pagesHold and isUnpaidPage(order));
	};

	/// Something a person should look at: a refund, a dispute, an order in
	/// review or undeliverable, and one a job left for a person
	/// (`review_reason`). A person's decision clears the reason.
	public func flagged(order : Types.OrderRecord) : Bool {
		order.refunds.size() > 0 or order.dispute != null or order.review_reason != null or order.state == #needsReview or order.state == #undeliverable;
	};

	/// `order-` and a lowercase, hyphenated v4 UUID: what the backend's
	/// `new_order_id` mints.
	public func isValidId(id : Text) : Bool {
		let ?rest = Text.stripStart(id, #text "order-") else return false;
		let chars = Text.toArray(rest);
		if (chars.size() != 36) return false;
		for ((i, c) in Array.enumerate(chars)) {
			switch (i) {
				case (8 or 13 or 18 or 23) { if (c != '-') return false };
				case (14) { if (c != '4') return false };
				case (19) { if (c != '8' and c != '9' and c != 'a' and c != 'b') return false };
				case _ { if (not (Char.isDigit(c) or (c >= 'a' and c <= 'f'))) return false };
			};
		};
		true;
	};

	/// An order id of the processor's own minting, `order-<uuid v4>`, from the
	/// first 16 bytes of `digest`: the version and variant bits set as RFC 9562
	/// sets them, so it is an id `isValidId` takes and every path that keys on
	/// an order id (idempotency keys, metadata, the memo) treats it as one.
	public func idOfDigest(digest : Blob) : Types.OrderId {
		let bytes = Blob.toArray(digest);
		let uuid = Array.tabulate<Nat8>(
			16,
			func i = switch (i) {
				case 6 (bytes[i] & 0x0f) | 0x40;
				case 8 (bytes[i] & 0x3f) | 0x80;
				case _ bytes[i];
			}
		);
		let hex = Text.toArray(Hex.encode(Array.toBlob(uuid)));
		func part(from : Nat, to : Nat) : Text = Text.fromIter(hex.sliceToArray(from, to).vals());
		"order-" # part(0, 8) # "-" # part(8, 12) # "-" # part(12, 16) # "-" # part(16, 20) # "-" # part(20, 32);
	};

	/// The transfer's memo: sha256 of the order id's UTF-8 bytes, as the
	/// backend's `funding_memo`.
	public func memo(id : Types.OrderId) : Blob = Hmac.sha256(Text.encodeUtf8(id));

	/// Idempotency key of one operation of the order, `<order>:<op>`. The
	/// order id is the backend's and unique across processors, so processors
	/// sharing a Stripe account never share a key.
	public func idempotencyKey(order : Types.OrderRecord, operation : Text) : Text = order.id # ":" # operation;

	public func refundedCents(order : Types.OrderRecord) : Nat {
		var total = 0;
		for (r in order.refunds.vals()) total += r.amount_cents;
		total;
	};

	/// The order as the backend reads it.
	public func status(order : Types.OrderRecord) : Types.OrderStatus = {
		order_id = order.id;
		kind = order.kind;
		target = order.target;
		payer = order.payer;
		state = order.state;
		price_cents = order.price_cents;
		fee_cents = order.fee_cents;
		discount_cents = order.discount_cents;
		total_cents = order.total_cents;
		cycles = order.cycles;
		cycles_per_usd = order.cycles_per_usd;
		coupon = order.coupon;
		url = if (order.state == #open) order.page_url else null;
		card = order.card;
		card_saved = order.card_saved;
		decline = order.decline;
		receipt_url = order.receipt_url;
		invoice_url = order.invoice_url;
		funded_block = order.funded_block;
		funded_at = order.funded_at;
		refunded_cents = refundedCents(order);
		disputed = order.dispute != null;
		opened_at = order.opened_at;
		updated_at = order.updated_at;
	};

	/// The order as an auditor reads it: Stripe ids, who paid and what with.
	public func view(order : Types.OrderRecord) : Types.Order = {
		status = status(order);
		stripe = order.stripe;
		memo = order.memo;
		payer_email = order.payer_email;
		card_brand = order.card_brand;
		card_last4 = order.card_last4;
		card_country = order.card_country;
		refunds = order.refunds;
		dispute = order.dispute;
		review_reason = order.review_reason;
		promotion_code = switch (order.request) {
			case (#page args) args.promotion_code;
			case (#charge _) null;
		};
		promotion_code_id = order.promotion_code_id;
	};

	/// The payer's email of an order, as a confirmation records it: what
	/// `openPage` named (the buyer the page was opened for), else what Stripe
	/// said on the read that confirmed the payment, else what is already
	/// recorded. Nothing is guessed: all three may be absent.
	public func payerEmail(order : Types.OrderRecord, fromStripe : ?Text) : ?Text {
		switch (order.request) {
			case (#page args) switch (args.email) { case (?e) return ?e; case null {} };
			case (#charge _) {};
		};
		switch (fromStripe) { case (?e) ?e; case null order.payer_email };
	};

	public class Service(orders : Store, refs : Refs, topupDays : TopupDays) {

		/// Orders that hold their cycles whatever the pages do
		/// (`holdsCycles`), and unpaid pages, each with its cycles; and the
		/// open ones. Transient: rebuilt from the store on upgrade.
		let promised = Map.empty<Types.OrderId, Nat>();
		let unpaidPages = Map.empty<Types.OrderId, Nat>();
		let open = Map.empty<Types.OrderId, ()>();

		func index(order : Types.OrderRecord) {
			if (holdsCycles(order, false)) Map.add(promised, Text.compare, order.id, order.cycles) else Map.remove(promised, Text.compare, order.id);
			if (isUnpaidPage(order)) Map.add(unpaidPages, Text.compare, order.id, order.cycles) else Map.remove(unpaidPages, Text.compare, order.id);
			if (isOpen(order.state)) Map.add(open, Text.compare, order.id, ()) else Map.remove(open, Text.compare, order.id);
		};

		for (order in Map.values(orders)) index(order);

		public func get(id : Types.OrderId) : ?Types.OrderRecord = Map.get(orders, Text.compare, id);

		public func put(order : Types.OrderRecord) {
			Map.add(orders, Text.compare, order.id, order);
			index(order);
		};

		/// Forget an order nothing was ever asked of Stripe for.
		public func remove(id : Types.OrderId) {
			Map.remove(orders, Text.compare, id);
			Map.remove(promised, Text.compare, id);
			Map.remove(unpaidPages, Text.compare, id);
			Map.remove(open, Text.compare, id);
		};

		public func size() : Nat = Map.size(orders);

		/// Record a Stripe object as the order's, for the webhook's lookup.
		public func refer(stripeId : Text, orderId : Types.OrderId) = Map.add(refs, Text.compare, stripeId, orderId);

		public func referred(stripeId : Text) : Bool = Map.containsKey(refs, Text.compare, stripeId);

		public func byRef(stripeId : Text) : ?Types.OrderRecord {
			let ?id = Map.get(refs, Text.compare, stripeId) else return null;
			get(id);
		};

		/// The order moved to `to`, when the table allows it.
		public func transition(order : Types.OrderRecord, to : Types.OrderState, now : Types.Timestamp) : ?Types.OrderRecord {
			if (not allowed(order.state, to)) return null;
			let moved = { order with state = to; updated_at = now };
			put(moved);
			?moved;
		};

		/// The top-up order of the engine on `day`, if one was opened.
		public func topupOn(engineId : Types.EngineId, day : Types.Day) : ?Types.OrderId = Map.get(topupDays, Text.compare, topupDayKey(engineId, day));

		public func recordTopup(engineId : Types.EngineId, day : Types.Day, orderId : Types.OrderId) = Map.add(topupDays, Text.compare, topupDayKey(engineId, day), orderId);

		/// Record that the engine's top-up order of `day` was tried on `paymentMethod`.
		public func recordTopupCard(engineId : Types.EngineId, day : Types.Day, paymentMethod : Text, orderId : Types.OrderId) = Map.add(topupDays, Text.compare, topupDayKey(engineId, day) # "|" # paymentMethod, orderId);

		/// Whether a top-up of the engine was charged on `paymentMethod` on `day`.
		public func toppedUpWith(engineId : Types.EngineId, day : Types.Day, paymentMethod : Text) : Bool = Map.containsKey(topupDays, Text.compare, topupDayKey(engineId, day) # "|" # paymentMethod);

		/// Cycles promised and not yet delivered whatever the pages do, each
		/// with the `fee` its transfer will cost on top. A paid order whose
		/// transfer is in flight is counted here and in the journal both, which
		/// only ever over-reserves.
		public func committedCycles(fee : Nat) : Nat {
			var total = 0;
			for (cycles in Map.values(promised)) total += cycles + fee;
			total;
		};

		/// The cycles of the pages not paid yet, each with the `fee` its
		/// transfer would cost: promised while pages hold the float, else kept
		/// from a withdrawal only (`Status.withdrawable`).
		public func unpaidPageCycles(fee : Nat) : Nat {
			var total = 0;
			for (cycles in Map.values(unpaidPages)) total += cycles + fee;
			total;
		};

		/// A paid order of the subscription whose cycles have not landed yet:
		/// a delivery in flight, which the engine canister's reading cannot
		/// show.
		public func deliveryInFlight(subscriptionId : Types.SubscriptionId) : Bool {
			for (id in Map.keys(promised)) {
				switch (get(id)) {
					case (?o) if (o.state == #paid and o.target.subscription_id == subscriptionId) return true;
					case null {};
				};
			};
			false;
		};

		/// The pages whose card is authorized and not taken yet.
		public func authorizedOrders() : [Types.OrderRecord] {
			let out = List.empty<Types.OrderRecord>();
			for (id in Map.keys(unpaidPages)) {
				switch (get(id)) {
					case (?o) if (o.state == #authorized) List.add(out, o);
					case null {};
				};
			};
			List.toArray(out);
		};

		/// The orders waiting on the payer or on Stripe.
		public func openOrders() : [Types.OrderRecord] {
			let out = List.empty<Types.OrderRecord>();
			for (id in Map.keys(open)) {
				switch (get(id)) {
					case (?o) List.add(out, o);
					case null {};
				};
			};
			List.toArray(out);
		};

		public func page(start : ?Types.OrderId, limit : ?Nat, flaggedOnly : Bool) : Types.OrdersPage {
			let max = switch (limit) {
				case (?n) if (n == 0 or n > MAX_PAGE) MAX_PAGE else n;
				case null MAX_PAGE;
			};
			let out = List.empty<Types.Order>();
			var next : ?Types.OrderId = null;
			var last : ?Types.OrderId = null;
			let iter = switch (start) {
				case (?from) Map.entriesFrom(orders, Text.compare, from);
				case null Map.entries(orders);
			};
			// `start` is the last id of the page before, so it is left out;
			// `next` is this page's last id, for the page after.
			label walk for ((id, order) in iter) {
				if (start == ?id) continue walk;
				if (flaggedOnly and not flagged(order)) continue walk;
				if (List.size(out) == max) {
					next := last;
					break walk;
				};
				List.add(out, view(order));
				last := ?id;
			};
			{ orders = List.toArray(out); next };
		};

		public func all() : Iter.Iter<Types.OrderRecord> = Map.values(orders);
	};
};
