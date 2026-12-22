/// HTTPS outcalls through the management canister, and the transform that
/// lets every node agree on Stripe's answer.
///
/// A replicated outcall is sent by every node of the subnet, so Stripe sees
/// as many copies of one request as the subnet has nodes, each answered on
/// its own connection, a moment apart, possibly by a different replica of
/// Stripe's own. The answers have to be identical after the transform or the
/// round fails consensus — so the transform keeps **only the fields the
/// canister reads of that answer** and drops the rest: headers (they carry
/// request ids), everything Stripe writes a moment later or varies per
/// request (`created`, `livemode`, a session's `url`, an invoice's
/// `status_transitions`, a coupon's `times_redeemed`, an expanded object we
/// read nothing of), and the key order. What is left is re-serialized with
/// its keys sorted, so two nodes that saw the same object write the same
/// bytes.
///
/// Which fields those are depends on what was asked for, which the request's
/// transform context names (`Shape`). A write carries an idempotency key:
/// Stripe runs the first copy and answers the others with `409
/// idempotency_key_in_use` or `429 lock_timeout` while it runs, and with the
/// saved result once it is done, so every lock refusal is reduced to one
/// marker — a round where some nodes were refused fails consensus and is
/// retried under the same key, when every node gets the saved result.

import Array "mo:core/Array";
import Error "mo:core/Error";
import Nat "mo:core/Nat";
import Prim "mo:prim";
import Text "mo:core/Text";

import Json "./Json";

module {

	public type Header = { name : Text; value : Text };

	public type Method = { #get; #head; #post };

	public type ResponsePayload = {
		status : Nat;
		headers : [Header];
		body : Blob;
	};

	public type TransformArgs = {
		response : ResponsePayload;
		context : Blob;
	};

	public type TransformFn = shared query TransformArgs -> async ResponsePayload;

	public type RequestArgs = {
		url : Text;
		max_response_bytes : ?Nat64;
		headers : [Header];
		body : ?Blob;
		method : Method;
		transform : ?{ function : TransformFn; context : Blob };
		/// `?false`: one node makes the call and its answer comes back with no
		/// consensus. Only for a call whose answer moves no money and sends no
		/// one anywhere (`Stripe.sendOne`).
		is_replicated : ?Bool;
	};

	public type Management = actor {
		http_request : RequestArgs -> async ResponsePayload;
	};

	public func ic() : Management = actor ("aaaaa-aa");

	/// The limit the system applies when a request names none.
	public let DEFAULT_MAX_RESPONSE_BYTES : Nat64 = 2_000_000;

	/// The status every lock refusal is reduced to.
	public let RETRY_STATUS : Nat = 409;

	public func retryMarker() : Blob = Text.encodeUtf8("{\"retry\":\"idempotency_key_in_use\"}");

	public func isRetryMarker(body : Blob) : Bool = body == retryMarker();

	/// What a body that is not Stripe's JSON is reduced to — a gateway's own
	/// error page, say, which no two nodes need receive alike. One marker, so
	/// the nodes agree that much and the request is sent again; `Stripe.read`
	/// answers it as `#malformed`, never as an object it read nothing from.
	public func malformedMarker() : Blob = Text.encodeUtf8("{\"malformed\":\"body is not Stripe's JSON\"}");

	public func isMalformedMarker(body : Blob) : Bool = body == malformedMarker();

	/// The name of the actor's transform method, which the system counts in
	/// the request's size along with the context. `main.mo` has to name its
	/// method exactly this; the PocketIC suite would see the cost fall short
	/// otherwise.
	public let TRANSFORM_METHOD_NAME : Text = "transformStripe";

	/// What the request costs the subnet to send: url, headers, body, and
	/// the transform's method name and context.
	public func requestSize(args : RequestArgs) : Nat {
		var size = Text.encodeUtf8(args.url).size();
		for (h in args.headers.vals()) size += Text.encodeUtf8(h.name).size() + Text.encodeUtf8(h.value).size();
		switch (args.body) {
			case (?b) size += b.size();
			case null {};
		};
		switch (args.transform) {
			case (?t) size += Text.encodeUtf8(TRANSFORM_METHOD_NAME).size() + t.context.size();
			case null {};
		};
		size;
	};

	/// The cycles to attach, from the system's own price for this subnet.
	public func cost(args : RequestArgs) : Nat {
		let maxBytes = switch (args.max_response_bytes) {
			case (?n) n;
			case null DEFAULT_MAX_RESPONSE_BYTES;
		};
		Prim.costHttpRequest(Nat.toNat64(requestSize(args)), maxBytes);
	};

	public type Outcome = {
		#ok : ResponsePayload;
		/// The call was rejected: no consensus, out of cycles, a transient
		/// refusal. Nothing is known about what Stripe did.
		#rejected : Text;
	};

	public func send(args : RequestArgs) : async* Outcome {
		try {
			#ok(await (with cycles = cost(args)) ic().http_request(args));
		} catch (e) {
			#rejected(Error.message(e));
		};
	};

	// --- what each answer is read for -----------------------------------------

	/// What a response is read for, named by the request that asked for it and
	/// carried in the transform's context. Each is a list of fields below;
	/// anything not on it never reaches consensus.
	public type Shape = {
		/// The page a `POST /v1/checkout/sessions` makes: its id and its url,
		/// and nothing else. A session **read back** keeps no url — the only
		/// place one is read is the answer to the write, which Stripe replays
		/// from its idempotency record, byte for byte, to every node.
		#sessionCreated;
		#session;
		#invoice;
		/// A charge on a saved card, created and confirmed in one call, or read
		/// back: what decides whether its cycles go.
		#paymentIntent;
		#customer;
		#promotionCodes;
		/// A page of every active code: the codes as `#promotionCodes` keeps
		/// them, and whether Stripe has more.
		#promotionCatalogue;
		/// One code read or made: as `#promotionCodes` keeps a code, and
		/// whether it can still be redeemed.
		#promotionCode;
		#charge;
		#dispute;
		#refund;
		#portal;
		/// An answer nothing is read from: its id, for the log.
		#ack;
	};

	func shapeName(shape : Shape) : Text {
		switch (shape) {
			case (#sessionCreated) "session.created";
			case (#session) "session";
			case (#invoice) "invoice";
			case (#paymentIntent) "payment_intent";
			case (#customer) "customer";
			case (#promotionCodes) "promotion_codes";
			case (#promotionCatalogue) "promotion_catalogue";
			case (#promotionCode) "promotion_code";
			case (#charge) "charge";
			case (#dispute) "dispute";
			case (#refund) "refund";
			case (#portal) "portal";
			case (#ack) "ack";
		};
	};

	public func shapeContext(shape : Shape) : Blob = Text.encodeUtf8(shapeName(shape));

	/// The shape a context names. A context this version does not know (an
	/// outcall an upgrade left in flight) keeps the id alone: every node still
	/// agrees, and a body read of nothing moves no money.
	public func shapeOf(context : Blob) : Shape {
		let ?name = Text.decodeUtf8(context) else return #ack;
		switch (name) {
			case ("session.created") #sessionCreated;
			case ("session") #session;
			case ("invoice") #invoice;
			case ("payment_intent") #paymentIntent;
			case ("customer") #customer;
			case ("promotion_codes") #promotionCodes;
			case ("promotion_catalogue") #promotionCatalogue;
			case ("promotion_code") #promotionCode;
			case ("charge") #charge;
			case ("dispute") #dispute;
			case ("refund") #refund;
			case ("portal") #portal;
			case _ #ack;
		};
	};

	// --- projecting ------------------------------------------------------------

	type Field = (Text, Json.Value);

	/// A field as Stripe wrote it, when it is there and is a scalar. An
	/// object, an array and a null are not: a null field and a missing one
	/// read the same, so neither is written.
	func scalar(v : Json.Value, key : Text) : [Field] {
		let ?found = Json.get(v, [key]) else return [];
		switch (found) {
			case (#str _ or #num _ or #bool _) [(key, found)];
			case _ [];
		};
	};

	func scalars(v : Json.Value, keys : [Text]) : [Field] {
		var out : [Field] = [];
		for (key in keys.vals()) out := out.concat(scalar(v, key));
		out;
	};

	/// A related object as its id, expanded or not: what `Json.idOrObjectId`
	/// reads either way, and all that is read of it here.
	func idOf(v : Json.Value, key : Text) : [Field] {
		switch (Json.idOrObjectId(v, [key])) {
			case (?id) [(key, #str id)];
			case null [];
		};
	};

	/// A sub-object, projected; nothing where the field is absent or is not one.
	func sub(v : Json.Value, key : Text, project : Json.Value -> [Field]) : [Field] {
		let ?found = Json.get(v, [key]) else return [];
		switch (found) {
			case (#obj _) [(key, #obj(project(found)))];
			case _ [];
		};
	};

	/// A related object kept as its id where Stripe wrote one and projected
	/// where it came expanded — a reader that tells the two apart (a promotion
	/// code's `terms_known`) still tells them apart.
	func idOrSub(v : Json.Value, key : Text, project : Json.Value -> [Field]) : [Field] {
		let ?found = Json.get(v, [key]) else return [];
		switch (found) {
			case (#obj _) [(key, #obj(project(found)))];
			case (#str _) [(key, found)];
			case _ [];
		};
	};

	/// An array, each item projected as an object.
	func each(v : Json.Value, key : Text, project : Json.Value -> [Field]) : [Field] {
		let ?found = Json.get(v, [key]) else return [];
		switch (found) {
			case (#arr items) [(key, #arr(items.map<Json.Value, Json.Value>(func item = #obj(project(item)))))];
			case _ [];
		};
	};

	/// Every string entry of a `metadata` map: this processor's stamp on the
	/// objects it makes (`order_id`, `processor`, `kind`, `engine_id`,
	/// `subscription_id`, `memo`, `cycles_per_usd`, `cycles`), which is how an
	/// answer is matched to its order and how the dashboard reconciles it —
	/// and a coupon's `allow_nano`. Every value Stripe keeps there is a string.
	func metadata(v : Json.Value) : [Field] = sub(v, "metadata", strings);

	func strings(v : Json.Value) : [Field] {
		let #obj fields = v else return [];
		var out : [Field] = [];
		for ((k, item) in fields.vals()) {
			switch (item) {
				case (#str _) out := out.concat([(k, item)]);
				case _ {};
			};
		};
		out;
	};

	/// The coupon a discount older shapes wrote under `discount`.
	func legacyDiscount(v : Json.Value) : [Field] = sub(v, "discount", func d = idOf(d, "coupon").concat(sub(d, "source", func s = idOf(s, "coupon"))));

	/// Every place a coupon can sit on one discount, as `Stripe.couponOf`
	/// reads them; each kept as the id that reader takes. And the discount's
	/// own id, where it came expanded (`Stripe.discountIdsOf`).
	func couponRefs(v : Json.Value) : [Field] = scalars(v, ["id"]).concat(idOf(v, "coupon")).concat(sub(v, "promotion_code", func p = idOf(p, "coupon").concat(sub(p, "promotion", func q = idOf(q, "coupon"))))).concat(sub(v, "source", func s = idOf(s, "coupon"))).concat(legacyDiscount(v));

	/// A session's or an invoice's discounts. `discounts` is kept even when it
	/// is empty: whether Stripe wrote one is what sends `couponOf` to the
	/// older `discount` instead.
	func discounts(v : Json.Value) : [Field] = each(v, "discounts", couponRefs).concat(legacyDiscount(v));

	/// The decline a payment intent carries, as `Stripe.declineOf` reads it,
	/// and the card it was tried on (`Stripe.attemptedMethod`).
	func lastPaymentError(v : Json.Value) : [Field] = sub(v, "last_payment_error", func e = scalars(e, ["advice_code", "code", "decline_code", "message"]).concat(idOf(e, "payment_method")));

	/// A payment intent as a session expands it: its id and status (a card
	/// only authorized reads `requires_capture`, which no session field
	/// says), the card and the customer the card sits on, the charge's
	/// receipt and the card it was taken on, and the decline an async payment
	/// failed with.
	func sessionIntent(v : Json.Value) : [Field] = scalars(v, ["id", "status"]).concat(lastPaymentError(v)).concat(idOrSub(v, "payment_method", func pm = scalars(pm, ["id"]).concat(idOf(pm, "customer")))).concat(idOrSub(v, "latest_charge", func ch = scalars(ch, ["id", "receipt_url"]).concat(sub(ch, "payment_method_details", func d = sub(d, "card", func c = scalars(c, ["brand", "country", "last4"]))))));

	/// A setup intent as a setup page's session expands it: its status, and
	/// the card it saved with the customer the card sits on.
	func sessionSetupIntent(v : Json.Value) : [Field] = scalars(v, ["id", "status"]).concat(idOrSub(v, "payment_method", func pm = scalars(pm, ["id"]).concat(idOf(pm, "customer")).concat(sub(pm, "card", func c = scalars(c, ["brand", "country", "last4"])))));

	/// A Checkout session as `readSession` reads it.
	func session(v : Json.Value) : [Field] = scalars(v, ["amount_subtotal", "amount_total", "currency", "id", "mode", "payment_status", "status"]).concat(sub(v, "total_details", func t = scalars(t, ["amount_discount"]))).concat(idOf(v, "customer")).concat(sub(v, "customer_details", func d = scalars(d, ["email"]))).concat(idOrSub(v, "invoice", func i = scalars(i, ["hosted_invoice_url", "id"]))).concat(idOrSub(v, "payment_intent", sessionIntent)).concat(idOrSub(v, "setup_intent", sessionSetupIntent)).concat(discounts(v)).concat(metadata(v));

	/// An invoice as `readInvoice` reads it. Its payments carry the payment
	/// intent the charge is collected through, its card and the decline it
	/// answered with; nothing reaches the charge itself, as Stripe expands
	/// four levels and `payments.data.payment.payment_intent` is already four.
	func invoice(v : Json.Value) : [Field] = scalars(v, ["currency", "customer_email", "hosted_invoice_url", "id", "status", "subtotal", "total"]).concat(idOf(v, "customer")).concat(sub(v, "payments", func p = each(p, "data", func item = sub(item, "payment", func pay = idOrSub(pay, "payment_intent", func pi = scalars(pi, ["id"]).concat(idOf(pi, "payment_method")).concat(lastPaymentError(pi))))))).concat(discounts(v)).concat(metadata(v));

	/// A payment method as a card listing shows it (`Stripe.methodSummary`).
	func method(v : Json.Value) : [Field] = scalars(v, ["id", "type"]).concat(idOf(v, "customer")).concat(sub(v, "card", func c = scalars(c, ["brand", "exp_month", "exp_year", "last4"]).concat(sub(c, "wallet", func w = scalars(w, ["type"])))));

	/// A customer: its id, whether it is deleted, and the default it is
	/// charged on — as an id where Stripe wrote one, and as the card a listing
	/// shows where it came expanded, so one read names and labels it — and
	/// whether there is one at all (`hasNoDefault`); and its discount, with
	/// its coupon's terms (`Stripe.customerDiscountOf`).
	func customer(v : Json.Value) : [Field] = scalars(v, ["deleted", "id"]).concat(sub(v, "invoice_settings", func s = idOrSub(s, "default_payment_method", method))).concat(idOf(v, "default_source")).concat(sub(v, "discount", customerDiscount));

	/// A customer's discount: its id, when it ends, and its coupon's terms,
	/// where `2026-04-22.dahlia` puts them (`source.coupon`) and where earlier
	/// versions did (`coupon`). Not the coupon's `times_redeemed` nor its
	/// `valid`: the first moves as others redeem it, and a discount applied
	/// stays applied however the coupon fares.
	func customerDiscount(v : Json.Value) : [Field] = scalars(v, ["end", "id"]).concat(sub(v, "source", func s = idOrSub(s, "coupon", couponTerms))).concat(idOrSub(v, "coupon", couponTerms));

	func couponTerms(v : Json.Value) : [Field] = scalars(v, ["amount_off", "currency", "duration", "duration_in_months", "id", "name", "percent_off"]);

	/// A payment intent as a charge's answer or its read: whether it took the
	/// money and how much, whose card it was, the order it is stamped with,
	/// its charge's receipt, card and what was refunded of it, and the
	/// decline it failed with.
	func paymentIntent(v : Json.Value) : [Field] = scalars(v, ["amount", "amount_received", "currency", "id", "status"]).concat(idOf(v, "customer")).concat(idOf(v, "payment_method")).concat(lastPaymentError(v)).concat(idOrSub(v, "latest_charge", func ch = scalars(ch, ["amount_refunded", "id", "receipt_url"]).concat(sub(ch, "payment_method_details", func d = sub(d, "card", func c = scalars(c, ["brand", "country", "last4"])))))).concat(metadata(v));

	/// A coupon's terms, as `Stripe.promotionCodeOf` reads them. Its
	/// `times_redeemed` is not among them: it moves while other buyers use the
	/// same code.
	func coupon(v : Json.Value) : [Field] = scalars(v, ["amount_off", "currency", "deleted", "id", "percent_off", "redeem_by", "valid"]).concat(appliesTo(v)).concat(metadata(v));

	/// A promotion code's `times_redeemed` against its `max_redemptions`, as
	/// whether it is used up: the count moves between the replicas' reads of
	/// the same code, which must agree, where the verdict moves only at the
	/// redemption that uses the code up.
	func usedUp(v : Json.Value) : [Field] {
		switch (Json.nat(v, ["max_redemptions"]), Json.nat(v, ["times_redeemed"])) {
			case (?max, ?times) [("used_up", #bool(times >= max))];
			case _ [];
		};
	};

	/// A coupon's `applies_to`, expanded, as whether it names any product: the
	/// processor's lines carry none, so a coupon that names one is never its.
	func appliesTo(v : Json.Value) : [Field] {
		let ?found = Json.get(v, ["applies_to"]) else return [];
		let restricted = switch (Json.get(found, ["products"])) {
			case (?#arr items) items.size() > 0;
			case _ false;
		};
		[("applies_to", #obj([("restricted", #bool restricted)]))];
	};

	func promotionCode(v : Json.Value) : [Field] = scalars(v, ["code", "expires_at", "id"]).concat(usedUp(v)).concat(idOf(v, "customer")).concat(idOrSub(v, "coupon", coupon)).concat(sub(v, "promotion", func p = idOrSub(p, "coupon", coupon))).concat(sub(v, "restrictions", func r = scalars(r, ["first_time_transaction", "minimum_amount", "minimum_amount_currency"])));

	/// A payment intent as a charge or a dispute expands it: the order it is
	/// stamped with, which is how a refund or a dispute finds one.
	func intentStamp(v : Json.Value) : [Field] = scalars(v, ["id"]).concat(metadata(v));

	func charge(v : Json.Value) : [Field] = scalars(v, ["amount_refunded", "id"]).concat(sub(v, "refunds", func r = each(r, "data", func item = scalars(item, ["id"])))).concat(idOrSub(v, "payment_intent", intentStamp)).concat(metadata(v));

	func dispute(v : Json.Value) : [Field] = scalars(v, ["amount", "id"]).concat(idOrSub(v, "payment_intent", intentStamp)).concat(metadata(v));

	/// A Stripe error, reduced to what is read of it. A nested payment intent
	/// keeps its id, status, card and last error, with the card that was
	/// tried.
	public func canonicalError(body : Json.Value) : Json.Value {
		let ?error = Json.get(body, ["error"]) else return #obj([("error", #obj([]))]);
		var fields = scalars(error, ["type", "code", "decline_code", "advice_code", "message", "param"]);
		switch (Json.get(error, ["payment_intent"])) {
			case (?intent) {
				var intentFields = scalars(intent, ["id", "status"]).concat(idOf(intent, "payment_method"));
				switch (Json.get(intent, ["last_payment_error"])) {
					case (?last) intentFields := intentFields.concat([("last_payment_error", #obj(scalars(last, ["code", "decline_code", "advice_code", "message"]).concat(idOf(last, "payment_method"))))]);
					case null {};
				};
				fields := fields.concat([("payment_intent", #obj(intentFields))]);
			};
			case null {};
		};
		#obj([("error", #obj(fields))]);
	};

	/// The fields the shape is read for, and nothing else. Never larger than
	/// what it was given: every field is dropped, kept as it was, or replaced
	/// by the id it carried.
	public func project(shape : Shape, body : Json.Value) : Json.Value {
		#obj(
			switch (shape) {
				case (#sessionCreated) scalars(body, ["id", "url"]);
				case (#session) session(body);
				case (#invoice) invoice(body);
				case (#paymentIntent) paymentIntent(body);
				case (#customer) customer(body);
				case (#promotionCodes) each(body, "data", promotionCode);
				case (#promotionCatalogue) each(body, "data", promotionCode).concat(scalars(body, ["has_more"]));
				case (#promotionCode) promotionCode(body).concat(scalars(body, ["active"]));
				case (#charge) charge(body);
				case (#dispute) dispute(body);
				case (#refund) scalars(body, ["amount", "id"]);
				case (#portal) scalars(body, ["url"]);
				case (#ack) scalars(body, ["id"]);
			}
		);
	};

	/// The response every node reports: no headers, Stripe's own status, and a
	/// body reduced to the fields the shape is read for, with its keys sorted.
	public func canonical(shape : Shape, response : ResponsePayload) : ResponsePayload {
		if (response.status == 409 or response.status == 429) {
			return { status = RETRY_STATUS; headers = []; body = retryMarker() };
		};
		let body = switch (parsed(response.body)) {
			case (?json) {
				if (response.status >= 200 and response.status < 300) {
					Text.encodeUtf8(Json.stringify(project(shape, json)));
				} else {
					Text.encodeUtf8(Json.stringify(canonicalError(json)));
				};
			};
			case null malformedMarker();
		};
		{ status = response.status; headers = []; body };
	};

	func parsed(body : Blob) : ?Json.Value {
		let ?text = Text.decodeUtf8(body) else return null;
		Json.parse(text);
	};
};
