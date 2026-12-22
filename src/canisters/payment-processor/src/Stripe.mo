/// The Stripe client: each operation as the request it sends (so a test can
/// read the form a flow builds), and `send`, which makes it through a
/// replicated outcall and reads the answer into one of three outcomes.
///
/// Every object made for an order carries the order's metadata: `order_id`
/// (the backend's), `processor` (this processor's id), `kind`, `engine_id`,
/// `subscription_id`, `memo` in hex and `cycles_per_usd`. Several processors,
/// and the backend itself, may share one Stripe account, whose every webhook
/// endpoint receives every event: `processor` and `order_id` are how each tells
/// its own objects from the others'.

import Array "mo:core/Array";
import Int "mo:core/Int";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import Time "mo:core/Time";

import Form "./Form";
import Hex "./Hex";
import Http "./Http";
import Json "./Json";
import Orders "./Orders";
import Types "./Types";

module {

	public type Config = {
		api_base : Text;
		version : Text;
		api_key : Text;
		transform : Http.TransformFn;
		/// Told of every call `send` makes, as it is answered: the canister
		/// counts it for `/metrics` and logs its line (`callLine`).
		called : Call -> ();
	};

	public type Method = { #get; #post };

	/// One call as `send` made it.
	public type Call = {
		method : Method;
		/// Without the query string: a GET's carries what the call reads,
		/// never needed to time it.
		path : Text;
		/// Stripe's status, as the transform kept it; `null` when the call
		/// was rejected.
		status : ?Nat;
		/// Block time from the send to the answer.
		nanos : Nat;
	};

	public func methodText(method : Method) : Text = switch (method) {
		case (#get) "GET";
		case (#post) "POST";
	};

	/// Every method and status class a call is counted under, so `/metrics`
	/// lists each at 0 before its first call.
	public let METHODS : [Method] = [#get, #post];
	public let STATUS_CLASSES : [Text] = ["2xx", "3xx", "4xx", "5xx", "rejected"];

	/// `2xx`, `3xx`, `4xx`, `5xx`, or `rejected` for a call with no answer.
	public func statusClass(status : ?Nat) : Text = switch (status) {
		case (?s) if (s < 300) "2xx" else if (s < 400) "3xx" else if (s < 500) "4xx" else "5xx";
		case null "rejected";
	};

	/// The line each call logs, after the canister's prefix:
	/// `stripe <METHOD> <path> <status> in <ms> ms`. Each outcall costs a
	/// couple of seconds on the IC, and what sets a flow's time is how many
	/// run one after another: one line a call says which, and how long it
	/// took in block time.
	public func callLine(call : Call) : Text = "stripe " # methodText(call.method) # " " # call.path # " " # (
		switch (call.status) {
			case (?s) Nat.toText(s);
			case null "rejected";
		}
	) # " in " # Nat.toText(call.nanos / 1_000_000) # " ms";

	public type Request = {
		method : Method;
		path : Text;
		fields : [Form.Field];
		idempotency_key : ?Text;
		max_response_bytes : Nat64;
		/// What the answer is read for. It travels as the transform's context,
		/// and decides which of Stripe's fields the nodes compare: see
		/// `Http.Shape`.
		shape : Http.Shape;
	};

	public type ApiError = {
		status : Nat;
		code : ?Text;
		decline_code : ?Text;
		advice_code : ?Text;
		message : ?Text;
		param : ?Text;
		/// The invoice's payment intent a declined `pay` answers with.
		payment_intent : ?Json.Value;
	};

	public type Failure = {
		/// Not settled: a lock refusal, no consensus, a rejected call. Send
		/// the same request again later, under the same key.
		#retry : Text;
		/// Stripe answered with an error. Nothing more to send.
		#api : ApiError;
		/// A body that is not Stripe's JSON.
		#malformed : Text;
	};

	public type Outcome = {
		#ok : Json.Value;
		#err : Failure;
	};

	// Response budgets. The system checks them twice — against the bytes
	// Stripe sends, before the transform, and against the transform's own
	// output — so each is sized for the **raw** answer, headers included:
	// Stripe's run to about a kilobyte, a plain object to a few, an object
	// with the expansions a confirmation asks for to a few tens. What the
	// transform leaves is a couple of kilobytes at most, well under any of
	// them. A raw answer past its budget is not rescued by a smaller output:
	// the call is refused before the transform runs, and retried.
	let SMALL : Nat64 = 16_384;
	let MEDIUM : Nat64 = 32_768;
	let LARGE : Nat64 = 65_536;
	/// A session or an invoice read with everything a confirmation needs
	/// expanded: the payment intent, its card and its charge, the invoice, the
	/// discounts' promotion codes.
	let EXPANDED : Nat64 = 98_304;

	/// Whether the request should be sent again, under the same key: the
	/// lock was taken, the nodes disagreed, the call was rejected, Stripe
	/// answered a server error, or a gateway answered something that is not
	/// Stripe's JSON. A client error (4xx) is final.
	public func isTransient(f : Failure) : Bool {
		switch (f) {
			case (#retry _) true;
			case (#malformed _) true;
			case (#api e) e.status >= 500;
		};
	};

	public func failureText(f : Failure) : Text {
		switch (f) {
			case (#retry reason) "retry: " # reason;
			case (#api e) {
				"stripe " # Nat.toText(e.status) # (switch (e.code) { case (?c) " " # c; case null "" }) # (switch (e.decline_code) { case (?d) " (" # d # ")"; case null "" }) # (switch (e.message) { case (?m) ": " # m; case null "" });
			};
			case (#malformed reason) "malformed: " # reason;
		};
	};

	// --- sending ----------------------------------------------------------------

	/// One node sends the request (`is_replicated = false`, slim payments
	/// §14): no consensus on Stripe's answer, so no answer can fail one, and
	/// Stripe sees one request rather than one a node. That trusts the node,
	/// which the processor's subnet makes sound: on a confidential (SEV)
	/// subnet such as prod's re2t4 the node operator can neither read the
	/// canister's memory (the Stripe key, the webhook secret) nor see inside
	/// the TLS session to Stripe, which ends in the protected VM. A processor
	/// on an ordinary subnet would send what decides money, or sends a person
	/// to a URL, through consensus again. Cycles still go only on Stripe's
	/// signed event or a read of the order's own invoice or session, checked
	/// against the order, and the idempotency key makes one of a retry.
	public func send(config : Config, req : Request) : async* Outcome {
		let (url, body) = switch (req.method) {
			case (#get) (config.api_base # req.path # (if (req.fields.size() == 0) "" else "?" # Form.encode(req.fields)), null);
			case (#post) (config.api_base # req.path, ?Form.body(req.fields));
		};
		var headers : [Http.Header] = [
			{ name = "Authorization"; value = "Bearer " # config.api_key },
			{ name = "Stripe-Version"; value = config.version }
		];
		switch (req.method) {
			case (#post) {
				headers := headers.concat([{
					name = "Content-Type";
					value = "application/x-www-form-urlencoded";
				}]);
				switch (req.idempotency_key) {
					case (?key) headers := headers.concat([{ name = "Idempotency-Key"; value = key }]);
					case null {};
				};
			};
			case (#get) {};
		};
		let args : Http.RequestArgs = {
			url;
			max_response_bytes = ?req.max_response_bytes;
			headers;
			body;
			method = switch (req.method) { case (#get) #get; case (#post) #post };
			transform = ?{
				function = config.transform;
				context = Http.shapeContext(req.shape);
			};
			is_replicated = ?false;
		};
		let started = Time.now();
		let answer = await* Http.send(args);
		config.called({
			method = req.method;
			path = req.path;
			status = switch (answer) {
				case (#ok response) ?response.status;
				case (#rejected _) null;
			};
			nanos = Int.abs(Time.now() - started);
		});
		switch (answer) {
			case (#ok response) read(response);
			case (#rejected reason) #err(#retry(reason));
		};
	};

	/// The outcome a (canonical) response carries.
	public func read(response : Http.ResponsePayload) : Outcome {
		if (response.status == Http.RETRY_STATUS and Http.isRetryMarker(response.body)) {
			return #err(#retry("idempotency key in use"));
		};
		if (Http.isMalformedMarker(response.body)) return #err(#malformed("body is not Stripe's JSON"));
		let ?text = Text.decodeUtf8(response.body) else return #err(#malformed("body is not UTF-8"));
		let ?json = Json.parse(text) else return #err(#malformed("body is not JSON"));
		if (response.status >= 200 and response.status < 300) return #ok(json);
		#err(#api({ status = response.status; code = Json.text(json, ["error", "code"]); decline_code = Json.text(json, ["error", "decline_code"]); advice_code = Json.text(json, ["error", "advice_code"]); message = Json.text(json, ["error", "message"]); param = Json.text(json, ["error", "param"]); payment_intent = Json.get(json, ["error", "payment_intent"]) }));
	};

	// --- metadata ---------------------------------------------------------------

	public let META_ORDER_ID : Text = "order_id";
	public let META_PROCESSOR : Text = "processor";
	public let META_PAYER : Text = "payer";

	/// `metadata.kind` as the reconciliation dashboard prices a funding: a
	/// reserved engine's `purchase`, funds added by hand (`deposit`), an
	/// automatic top-up (`auto_topup`).
	public func kindText(kind : Types.OrderKind) : Text {
		switch (kind) {
			case (#purchase) "purchase";
			case (#addFunds) "deposit";
			case (#topup) "auto_topup";
		};
	};

	/// Every object of the order carries these.
	public func orderMetadata(order : Types.OrderRecord, processor : Text) : [(Text, Text)] = [
		(META_ORDER_ID, order.id),
		(META_PROCESSOR, processor),
		("kind", kindText(order.kind)),
		("engine_id", order.target.engine_id),
		("subscription_id", Nat.toText(order.target.subscription_id)),
		("memo", Hex.encode(order.memo)),
		("cycles_per_usd", Nat.toText(order.cycles_per_usd)),
		("cycles", Nat.toText(order.cycles))
	];

	/// `prefix[metadata][key]=value` for every entry.
	public func metadataFields(prefix : [Text], entries : [(Text, Text)]) : [Form.Field] {
		entries.map<(Text, Text), Form.Field>(func((k, v)) = (Form.key(prefix.concat(["metadata", k])), v));
	};

	// --- customers --------------------------------------------------------------

	/// The payer's customer on this processor's account, made on first use. The
	/// key names the processor and the payer, so processors sharing an account
	/// never answer each other's, and the email, so a retry with another
	/// email is a request of its own rather than a key reused with other
	/// parameters.
	public func createCustomer(payer : Principal, email : ?Text, processor : Text, key : Text) : Request {
		let meta : [(Text, Text)] = [(META_PROCESSOR, processor), (META_PAYER, Principal.toText(payer))];
		{
			method = #post;
			path = "/v1/customers";
			fields = [("description", "OpenCloud payer " # Principal.toText(payer))].concat(
				switch (email) {
					case (?e) [("email", e)];
					case null [];
				}
			).concat(metadataFields([], meta));
			idempotency_key = ?key;
			max_response_bytes = SMALL;
			shape = #customer;
		};
	};

	/// The customer with its default payment method expanded, and its
	/// discount's coupon: what Stripe takes off a top-up's invoice
	/// (`customerDiscountOf`).
	public func retrieveCustomer(id : Text) : Request = {
		method = #get;
		path = "/v1/customers/" # id;
		fields = [("expand[]", "invoice_settings.default_payment_method"), ("expand[]", "discount.source.coupon")];
		idempotency_key = null;
		max_response_bytes = SMALL;
		shape = #customer;
	};

	/// The card a page saved becomes the customer's default, which only
	/// happens when the customer had none.
	public func setDefaultPaymentMethod(order : Types.OrderRecord, customer : Text, paymentMethod : Text) : Request = {
		method = #post;
		path = "/v1/customers/" # customer;
		fields = [("invoice_settings[default_payment_method]", paymentMethod)];
		idempotency_key = ?Orders.idempotencyKey(order, "default-card");
		max_response_bytes = SMALL;
		shape = #customer;
	};

	/// A Customer Portal session. `key` makes the copies every node sends one
	/// session.
	public func createPortalSession(customer : Text, returnUrl : Text, key : Text) : Request = {
		method = #post;
		path = "/v1/billing_portal/sessions";
		fields = [("customer", customer), ("return_url", returnUrl)];
		idempotency_key = ?key;
		max_response_bytes = SMALL;
		shape = #portal;
	};

	// --- pages ------------------------------------------------------------------

	/// The hosted page: one line at the subtotal (the cycles' price and the
	/// processor's fee), the promotion code the backend quoted applied, the card saved for
	/// off-session charges when asked, an invoice made, the order's metadata
	/// on the session, its payment intent and its invoice. A page that only
	/// authorizes the card has no invoice of Stripe's: Stripe makes none for
	/// a payment it does not take at once, so the processor makes it after the
	/// capture, as a record (`createRecordInvoice`).
	public type SessionArgs = {
		success_url : Text;
		cancel_url : Text;
		customer : Text;
		subtotal_cents : Nat;
		name : Text;
		/// Shown under the name: the fee, when there is one.
		detail : ?Text;
		/// Stripe's id of the code (`promo_…`).
		promotion_code : ?Text;
		save_card : Bool;
		/// The code takes the whole subtotal off: Stripe completes the page
		/// with no payment intent and collects no card, so neither is asked
		/// for.
		free : Bool;
		/// Unix seconds.
		expires_at : Int;
	};

	public func createSession(order : Types.OrderRecord, processor : Text, args : SessionArgs) : Request {
		let meta = orderMetadata(order, processor);
		if (args.free and args.save_card) return createSetupSession(order, meta, args);
		var fields : [Form.Field] = [
			("mode", "payment"),
			("customer", args.customer),
			("success_url", args.success_url),
			("cancel_url", args.cancel_url),
			("client_reference_id", order.id),
			("expires_at", Int.toText(args.expires_at)),
			("line_items[0][quantity]", "1"),
			("line_items[0][price_data][currency]", "usd"),
			("line_items[0][price_data][unit_amount]", Nat.toText(args.subtotal_cents)),
			("line_items[0][price_data][product_data][name]", args.name)
		];
		// A paying page only authorizes the card (`capture_method=manual`):
		// the processor takes the payment later (`capturePaymentIntent`), or
		// releases it (`cancelPaymentIntent`).
		let authorizeOnly = not args.free;
		if (not authorizeOnly) fields := fields.concat([("invoice_creation[enabled]", "true")]);
		switch (args.detail) {
			case (?d) fields := fields.concat([("line_items[0][price_data][product_data][description]", d)]);
			case null {};
		};
		if (args.save_card and not args.free) fields := fields.concat([("payment_intent_data[setup_future_usage]", "off_session")]);
		if (authorizeOnly) fields := fields.concat([("payment_intent_data[capture_method]", "manual")]);
		switch (args.promotion_code) {
			case (?promo) fields := fields.concat([("discounts[0][promotion_code]", promo)]);
			case null {};
		};
		fields := fields.concat(metadataFields([], meta));
		if (not args.free) fields := fields.concat(metadataFields(["payment_intent_data"], meta));
		if (not authorizeOnly) fields := fields.concat(metadataFields(["invoice_creation", "invoice_data"], meta));
		{
			method = #post;
			path = "/v1/checkout/sessions";
			fields;
			idempotency_key = ?Orders.idempotencyKey(order, "session");
			max_response_bytes = LARGE;
			shape = #sessionCreated;
		};
	};

	/// A free page that saves the card, for the automatic top-ups that follow
	/// what the code paid: Checkout in setup mode, because a
	/// payment-mode page with nothing to pay collects no card. It charges
	/// nothing and takes no code, which setup mode does not apply: the order
	/// holds the code, and the record invoice made after delivery applies it,
	/// so Stripe counts the redemption (`createRecordInvoice`).
	func createSetupSession(order : Types.OrderRecord, meta : [(Text, Text)], args : SessionArgs) : Request {
		let fields : [Form.Field] = [
			("mode", "setup"),
			("currency", "usd"),
			("customer", args.customer),
			("success_url", args.success_url),
			("cancel_url", args.cancel_url),
			("client_reference_id", order.id),
			("expires_at", Int.toText(args.expires_at)),
			// The card is what automatic top-ups charge off-session; a wallet
			// such as Apple Pay or Google Pay saves a card too.
			("payment_method_types[0]", "card"),
			("custom_text[submit][message]", setupMessage(args.name))
		];
		{
			method = #post;
			path = "/v1/checkout/sessions";
			fields = fields.concat(metadataFields([], meta)).concat(metadataFields(["setup_intent_data"], meta));
			idempotency_key = ?Orders.idempotencyKey(order, "session");
			max_response_bytes = LARGE;
			shape = #sessionCreated;
		};
	};

	/// What a setup page tells the buyer above its button: Checkout shows no
	/// line on it, so this says what the code pays and what the card is for.
	/// The page saves the card whether or not the buyer turned automatic
	/// top-up on (added funds save it either way), so it promises no charge.
	public func setupMessage(name : Text) : Text = "Nothing is charged today: your code pays for " # name # ". Your card is saved for automatic top-up, which charges it only while top-up is on.";

	/// Whether a session read is a setup page's (`createSetupSession`).
	public func isSetupSession(session : Json.Value) : Bool = Json.text(session, ["mode"]) == ?"setup";

	/// The card a setup page saved, off its setup intent's payment method.
	public func setupCard(session : Json.Value) : CardDetails {
		let path = ["setup_intent", "payment_method", "card"];
		{
			brand = Json.text(session, path.concat(["brand"]));
			last4 = Json.text(session, path.concat(["last4"]));
			country = Json.text(session, path.concat(["country"]));
		};
	};

	/// With its payment intent expanded (the card it was paid with, whose
	/// customer says whether it was saved, and its charge, whose receipt the
	/// order shows), a setup page's setup intent and the card it saved, its
	/// discounts' promotion codes (where the coupon is on
	/// `2026-04-22.dahlia`) and its invoice.
	public func retrieveSession(id : Text) : Request = {
		method = #get;
		path = "/v1/checkout/sessions/" # id;
		fields = [("expand[]", "payment_intent.payment_method"), ("expand[]", "payment_intent.latest_charge"), ("expand[]", "setup_intent.payment_method"), ("expand[]", "discounts.promotion_code"), ("expand[]", "invoice")];
		idempotency_key = null;
		max_response_bytes = EXPANDED;
		shape = #session;
	};

	public func expireSession(order : Types.OrderRecord, id : Text) : Request = {
		method = #post;
		path = "/v1/checkout/sessions/" # id # "/expire";
		fields = [];
		idempotency_key = ?Orders.idempotencyKey(order, "expire");
		max_response_bytes = LARGE;
		shape = #session;
	};

	/// A promotion code as the buyer typed it, looked up by its code (Stripe
	/// matches it case-insensitively), active ones only, its coupon expanded:
	/// on `2026-04-22.dahlia` the terms live on the coupon alone.
	public func listPromotionCodes(code : Text) : Request = {
		method = #get;
		path = "/v1/promotion_codes";
		fields = [("code", code), ("active", "true"), ("limit", "1"), ("expand[]", "data.promotion.coupon"), ("expand[]", "data.promotion.coupon.applies_to")];
		idempotency_key = null;
		max_response_bytes = SMALL;
		shape = #promotionCodes;
	};

	/// A promotion code by its id, its coupon expanded: whether Stripe still
	/// redeems it (`active`; a code that reached its `max_redemptions` is
	/// inactive for good) and the coupon it is for.
	public func retrievePromotionCode(id : Text) : Request = {
		method = #get;
		path = "/v1/promotion_codes/" # id;
		fields = [("expand[]", "promotion.coupon"), ("expand[]", "promotion.coupon.applies_to")];
		idempotency_key = null;
		max_response_bytes = SMALL;
		shape = #promotionCode;
	};

	/// What a code asks of a purchase beyond its coupon, as the code it
	/// replaces asked it: a replacement is no easier to redeem, and lasts no
	/// longer (`expires_at`, Unix seconds). A first-time-only rule is not
	/// carried: the replacement is its payer's alone, and a payment refunded
	/// since would make it unusable for them.
	public type CodeRestrictions = {
		minimum_amount : ?(Nat, Text);
		expires_at : ?Nat;
	};

	/// The restrictions of a code read with `retrievePromotionCode`.
	public func promotionCodeRestrictions(json : Json.Value) : CodeRestrictions {
		{
			minimum_amount = switch (Json.nat(json, ["restrictions", "minimum_amount"]), Json.text(json, ["restrictions", "minimum_amount_currency"])) {
				case (?amount, ?currency) ?(amount, currency);
				case (?amount, null) ?(amount, "usd");
				case _ null;
			};
			expires_at = Json.nat(json, ["expires_at"]);
		};
	};

	/// A code of the payer's own for the coupon of one an order used up and
	/// did not deliver on: one redemption, for their customer alone, with the
	/// used code's restrictions, its text Stripe's to pick. Its coupon comes
	/// back expanded, so it prices at once. The key is the order's: a retry is
	/// the same code.
	public func createReplacementCode(order : Types.OrderRecord, processor : Text, customer : Text, coupon : Text, replaced : Text, restrictions : CodeRestrictions) : Request = {
		method = #post;
		path = "/v1/promotion_codes";
		fields = [
			("promotion[type]", "coupon"),
			("promotion[coupon]", coupon),
			("customer", customer),
			("max_redemptions", "1"),
			("expand[]", "promotion.coupon"),
			("expand[]", "promotion.coupon.applies_to")
		].concat(
			switch (restrictions.minimum_amount) {
				case (?(amount, currency)) [("restrictions[minimum_amount]", Nat.toText(amount)), ("restrictions[minimum_amount_currency]", currency)];
				case null [];
			}
		).concat(
			switch (restrictions.expires_at) {
				case (?at) [("expires_at", Nat.toText(at))];
				case null [];
			}
		).concat(metadataFields([], [(META_PROCESSOR, processor), (META_ORDER_ID, order.id), (META_PAYER, Principal.toText(order.payer)), ("replaces", replaced)]));
		idempotency_key = ?Orders.idempotencyKey(order, "replace-code");
		max_response_bytes = SMALL;
		shape = #promotionCode;
	};

	/// Whether a code read with `retrievePromotionCode` can still be redeemed.
	public func promotionCodeActive(json : Json.Value) : Bool = Json.bool(json, ["active"]) == ?true;

	/// The coupon of a code read or made, expanded or not.
	public func promotionCodeCoupon(json : Json.Value) : ?Text {
		switch (Json.idOrObjectId(json, ["promotion", "coupon"])) {
			case (?c) ?c;
			case null Json.idOrObjectId(json, ["coupon"]);
		};
	};

	/// A single code as `promotionCodeOf` reads one off a list.
	public func promotionCodeOfObject(item : Json.Value) : ?PromotionCode = promotionCodeItem(item);

	public type PromotionCode = {
		id : Text;
		code : Text;
		coupon : Text;
		/// Whether the coupon came expanded, so its terms below are known.
		terms_known : Bool;
		percent_bp : ?Nat;
		amount_off_cents : ?Nat;
		currency : ?Text;
		/// Stripe's own verdict on the coupon (not expired, redemptions left,
		/// not deleted).
		coupon_valid : Bool;
		minimum_amount_cents : ?Nat;
		/// The one customer the code is restricted to, if any (`customer`).
		customer : ?Text;
		/// Only for a customer's first payment
		/// (`restrictions.first_time_transaction`).
		first_time_only : Bool;
		/// The coupon applies to some products only (`applies_to.products`,
		/// expanded): none of them is the processor's, which prices its lines
		/// with no product.
		product_restricted : Bool;
		/// When the code stops being redeemable, Unix seconds: the earlier of
		/// the code's `expires_at` and its coupon's `redeem_by`.
		expires_at : ?Int;
		/// The code itself was redeemed as often as it may be (`times_redeemed`
		/// reached `max_redemptions`, as the response's transform judged it).
		used_up : Bool;
		/// The coupon's `metadata.allow_nano` is `true` (trimmed, any case):
		/// the code opens nano nodes, which are in limited early access. The
		/// same key the backend read on its own Stripe account.
		allows_nano : Bool;
	};

	/// Every active promotion code of the account, a page at a time, oldest
	/// last, each coupon expanded: what the processor API's `price` — a
	/// query, which can ask Stripe nothing — reads a code off.
	public func listPromotionCatalogue(startingAfter : ?Text) : Request = {
		method = #get;
		path = "/v1/promotion_codes";
		fields = [("active", "true"), ("limit", Nat.toText(CATALOGUE_PAGE)), ("expand[]", "data.promotion.coupon"), ("expand[]", "data.promotion.coupon.applies_to")].concat(
			switch (startingAfter) {
				case (?id) [("starting_after", id)];
				case null [];
			}
		);
		idempotency_key = null;
		max_response_bytes = CATALOGUE;
		shape = #promotionCatalogue;
	};

	/// Codes a catalogue page lists. An outcall is billed on its cap, so a
	/// small page keeps a short catalogue cheap; a long one costs about the
	/// same per code either way.
	public let CATALOGUE_PAGE : Nat = 25;
	/// A page of a hundred codes, each with its coupon expanded, runs to a
	/// couple of hundred kilobytes raw: a quarter of that, with room to spare.
	let CATALOGUE : Nat64 = 131_072;

	/// Every code a `/v1/promotion_codes` page lists that reads as one; the
	/// id the next page starts after — the page's last item, read as a code
	/// or not — while Stripe has more.
	public func promotionCodesOf(list : Json.Value) : { codes : [PromotionCode]; next : ?Text } {
		let items = switch (Json.array(list, ["data"])) { case (?a) a; case null [] };
		var codes : [PromotionCode] = [];
		for (item in items.vals()) {
			switch (promotionCodeItem(item)) {
				case (?code) codes := codes.concat([code]);
				case null {};
			};
		};
		let next = if (Json.bool(list, ["has_more"]) != ?true or items.size() == 0) null else Json.text(items[items.size() - 1], ["id"]);
		{ codes; next };
	};

	/// The first code of a `/v1/promotion_codes` list; `null` when it lists
	/// none. The coupon is read where `2026-04-22.dahlia` puts it,
	/// `promotion.coupon`, and where earlier versions did, `coupon`.
	public func promotionCodeOf(list : Json.Value) : ?PromotionCode {
		let ?items = Json.array(list, ["data"]) else return null;
		if (items.size() == 0) return null;
		promotionCodeItem(items[0]);
	};

	func promotionCodeItem(item : Json.Value) : ?PromotionCode {
		let ?id = Json.text(item, ["id"]) else return null;
		let ?code = Json.text(item, ["code"]) else return null;
		let (coupon, at) : (Text, [Text]) = switch (Json.idOrObjectId(item, ["promotion", "coupon"]), Json.idOrObjectId(item, ["coupon"])) {
			case (?c, _) (c, ["promotion", "coupon"]);
			case (null, ?c) (c, ["coupon"]);
			case (null, null) return null;
		};
		let terms_known = switch (Json.get(item, at)) {
			case (?#obj _) true;
			case _ false;
		};
		let deleted = Json.bool(item, at.concat(["deleted"])) == ?true;
		?{
			id;
			code;
			coupon;
			terms_known;
			percent_bp = Json.hundredths(item, at.concat(["percent_off"]));
			amount_off_cents = Json.nat(item, at.concat(["amount_off"]));
			currency = Json.text(item, at.concat(["currency"]));
			coupon_valid = not deleted and (switch (Json.bool(item, at.concat(["valid"]))) { case (?v) v; case null true });
			minimum_amount_cents = Json.nat(item, ["restrictions", "minimum_amount"]);
			customer = Json.idOrObjectId(item, ["customer"]);
			first_time_only = Json.bool(item, ["restrictions", "first_time_transaction"]) == ?true;
			product_restricted = Json.bool(item, at.concat(["applies_to", "restricted"])) == ?true;
			used_up = Json.bool(item, ["used_up"]) == ?true;
			expires_at = switch (Json.nat(item, ["expires_at"]), Json.nat(item, at.concat(["redeem_by"]))) {
				case (?a, ?b) ?Nat.min(a, b);
				case (?a, null) ?a;
				case (null, ?b) ?b;
				case (null, null) null;
			};
			allows_nano = switch (Json.text(item, at.concat(["metadata", "allow_nano"]))) {
				case (?v) Text.toLower(Text.trim(v, #char ' ')) == "true";
				case null false;
			};
		};
	};

	// --- payment intents ------------------------------------------------------

	/// A charge's payment intent read back: one charged by a payment intent
	/// alone, before invoices.
	public func retrievePaymentIntent(id : Text) : Request = {
		method = #get;
		path = "/v1/payment_intents/" # id;
		fields = [("expand[]", "latest_charge")];
		idempotency_key = null;
		max_response_bytes = LARGE;
		shape = #paymentIntent;
	};

	/// Take an authorized page's payment, all of it, its charge expanded for
	/// the receipt. `attempt` names the key: a capture refused for its state
	/// (taken already, or released) is read back rather than sent again, and
	/// a fresh key keeps a server error Stripe saved under the last one from
	/// answering every retry.
	public func capturePaymentIntent(order : Types.OrderRecord, id : Text, attempt : Nat) : Request = {
		method = #post;
		path = "/v1/payment_intents/" # id # "/capture";
		fields = [("expand[]", "latest_charge")];
		idempotency_key = ?Orders.idempotencyKey(order, "capture:" # Nat.toText(attempt));
		max_response_bytes = LARGE;
		shape = #paymentIntent;
	};

	/// Release an authorized page's card: Stripe cancels a Checkout
	/// Session's payment intent directly only while it is `requires_capture`.
	public func cancelPaymentIntent(order : Types.OrderRecord, id : Text, attempt : Nat) : Request = {
		method = #post;
		path = "/v1/payment_intents/" # id # "/cancel";
		fields = [];
		idempotency_key = ?Orders.idempotencyKey(order, "release:" # Nat.toText(attempt));
		max_response_bytes = LARGE;
		shape = #paymentIntent;
	};

	// --- charges on a saved card, through an invoice ------------------------------

	/// A charge's invoice: a draft advanced by nothing but our own calls, so
	/// Stripe's own retries and dunning stay out of it. Charged automatically
	/// on the customer's card. A top-up takes the customer's coupon, as
	/// Stripe applies it to their invoices (a platform-paid customer's top-up
	/// comes to $0 and needs no card); funds the payer adds take none
	/// (`discounts` empty), so a coupon meant for top-ups pays for nothing
	/// else.
	public func createInvoice(order : Types.OrderRecord, processor : Text, customer : Text, description : Text) : Request = {
		method = #post;
		path = "/v1/invoices";
		fields = [
			("customer", customer),
			("auto_advance", "false"),
			("collection_method", "charge_automatically"),
			("pending_invoice_items_behavior", "exclude"),
			("description", description)
		].concat(if (order.kind == #topup)[] else [("discounts", "")]).concat(metadataFields([], orderMetadata(order, processor)));
		idempotency_key = ?Orders.idempotencyKey(order, "invoice");
		max_response_bytes = LARGE;
		shape = #invoice;
	};

	/// The one line: the cycles' price and the processor's fee.
	public func createInvoiceItem(order : Types.OrderRecord, processor : Text, invoice : Text, customer : Text, description : Text) : Request = {
		method = #post;
		path = "/v1/invoiceitems";
		fields = [
			("customer", customer),
			("invoice", invoice),
			("amount", Nat.toText(order.price_cents + order.fee_cents)),
			("currency", "usd"),
			("description", description)
		].concat(metadataFields([], orderMetadata(order, processor)));
		idempotency_key = ?Orders.idempotencyKey(order, "item");
		max_response_bytes = SMALL;
		shape = #ack;
	};

	public func finalizeInvoice(order : Types.OrderRecord, invoice : Text) : Request = {
		method = #post;
		path = "/v1/invoices/" # invoice # "/finalize";
		// A $0 invoice is applied off this answer: its coupon is read here.
		fields = [("auto_advance", "false"), ("expand[]", "discounts")];
		idempotency_key = ?Orders.idempotencyKey(order, "finalize");
		max_response_bytes = LARGE;
		shape = #invoice;
	};

	/// What an invoice is read with: its payments' intent expanded, where the
	/// decline is read, and its discounts, where a customer coupon is.
	/// `payments.data.payment.payment_intent` is four levels, Stripe's limit.
	let INVOICE_EXPANSIONS : [Form.Field] = [("expand[]", "payments.data.payment.payment_intent"), ("expand[]", "discounts")];

	/// The one attempt, off-session, on the card read for the charge, or on
	/// the customer's default when none is named (a $0 invoice needs none).
	/// A retry replays Stripe's answer rather than charging again. Stripe
	/// answers with the invoice, expanded as a read of it is: the answer
	/// every node agreed on decides, and no read follows it.
	public func payInvoice(order : Types.OrderRecord, invoice : Text, paymentMethod : ?Text) : Request = pay(order, invoice, paymentMethod, "pay");

	/// A top-up's open invoice paid again on a later UTC day `day`, on the
	/// card read for that attempt: one key a day (`<reference>:pay:<day>`),
	/// so the day's attempt is one charge however often it is sent, and the
	/// next day's is a new one.
	public func payInvoiceAgain(order : Types.OrderRecord, invoice : Text, paymentMethod : Text, day : Types.Day) : Request = pay(order, invoice, ?paymentMethod, "pay:" # day);

	func pay(order : Types.OrderRecord, invoice : Text, paymentMethod : ?Text, operation : Text) : Request = {
		method = #post;
		path = "/v1/invoices/" # invoice # "/pay";
		fields = [("off_session", "true")].concat(
			switch (paymentMethod) {
				case (?pm) [("payment_method", pm)];
				case null [];
			}
		).concat(INVOICE_EXPANSIONS);
		idempotency_key = ?Orders.idempotencyKey(order, operation);
		max_response_bytes = EXPANDED;
		shape = #invoice;
	};

	public func retrieveInvoice(id : Text) : Request = {
		method = #get;
		path = "/v1/invoices/" # id;
		fields = INVOICE_EXPANSIONS;
		idempotency_key = null;
		max_response_bytes = EXPANDED;
		shape = #invoice;
	};

	/// The payment intent an invoice's first payment holds, as expanded.
	public func invoicePaymentIntent(invoice : Json.Value) : ?Json.Value {
		let ?payments = Json.array(invoice, ["payments", "data"]) else return null;
		for (payment in payments.vals()) {
			switch (Json.get(payment, ["payment", "payment_intent"])) {
				case (?intent) return ?intent;
				case null {};
			};
		};
		null;
	};

	// --- the invoice a charge gets after it, as a record ------------------------

	/// `metadata.record` on a record invoice: Stripe sends `invoice.paid` for
	/// it too, and that is not a payment.
	public let META_RECORD : Text = "record";

	/// A draft no one but these calls advances, charged automatically so
	/// Stripe sends no payment request for it, with the order's metadata. It
	/// takes none of the customer's discounts: it states what the payment
	/// took, and a coupon meant for top-ups took nothing off it. A setup
	/// page's record takes the page's own code (`code`, `promo_…`) instead,
	/// which brings it to $0 and has Stripe count the redemption that
	/// Checkout in setup mode did not.
	public func createRecordInvoice(order : Types.OrderRecord, processor : Text, customer : Text, description : Text, code : ?Text) : Request = {
		method = #post;
		path = "/v1/invoices";
		fields = [
			("customer", customer),
			("auto_advance", "false"),
			("collection_method", "charge_automatically"),
			("pending_invoice_items_behavior", "exclude"),
			("description", description),
			switch (code) {
				case (?promo) ("discounts[0][promotion_code]", promo);
				case null ("discounts", "");
			}
		].concat(metadataFields([], orderMetadata(order, processor).concat([(META_RECORD, "true")])));
		idempotency_key = ?Orders.idempotencyKey(order, "record");
		max_response_bytes = LARGE;
		shape = #invoice;
	};

	/// Its one line: what the charge took, the cycles' price and the fee.
	public func createRecordLine(order : Types.OrderRecord, processor : Text, invoice : Text, customer : Text, description : Text) : Request = {
		method = #post;
		path = "/v1/invoiceitems";
		fields = [
			("customer", customer),
			("invoice", invoice),
			("amount", Nat.toText(order.price_cents + order.fee_cents)),
			("currency", "usd"),
			("description", description)
		].concat(metadataFields([], orderMetadata(order, processor)));
		idempotency_key = ?Orders.idempotencyKey(order, "record-line");
		max_response_bytes = SMALL;
		shape = #ack;
	};

	/// What a page's code took off, as a line of its own below the price:
	/// the record then comes to what the payment took.
	public func createRecordDiscountLine(order : Types.OrderRecord, processor : Text, invoice : Text, customer : Text, cents : Nat) : Request = {
		method = #post;
		path = "/v1/invoiceitems";
		fields = [
			("customer", customer),
			("invoice", invoice),
			("amount", "-" # Nat.toText(cents)),
			("currency", "usd"),
			("description", "Discount")
		].concat(metadataFields([], orderMetadata(order, processor)));
		idempotency_key = ?Orders.idempotencyKey(order, "record-discount");
		max_response_bytes = SMALL;
		shape = #ack;
	};

	/// Paid out of band straight from the draft: Stripe numbers it and makes
	/// its PDF, and it is never open, so never payable.
	public func payRecordOutOfBand(order : Types.OrderRecord, invoice : Text) : Request = {
		method = #post;
		path = "/v1/invoices/" # invoice # "/pay";
		fields = [("paid_out_of_band", "true")];
		idempotency_key = ?Orders.idempotencyKey(order, "record-paid");
		max_response_bytes = LARGE;
		shape = #invoice;
	};

	/// So it cannot be paid later: a declined charge's invoice (add funds, a
	/// purchase), or a top-up's open invoice that nothing wants any more.
	public func voidInvoice(order : Types.OrderRecord, invoice : Text) : Request = {
		method = #post;
		path = "/v1/invoices/" # invoice # "/void";
		fields = [];
		idempotency_key = ?Orders.idempotencyKey(order, "void");
		max_response_bytes = LARGE;
		shape = #invoice;
	};

	// --- refunds and disputes ---------------------------------------------------

	public func createRefund(order : Types.OrderRecord, processor : Text, paymentIntent : Text) : Request = {
		method = #post;
		path = "/v1/refunds";
		fields = [("payment_intent", paymentIntent)].concat(metadataFields([], orderMetadata(order, processor)));
		idempotency_key = ?Orders.idempotencyKey(order, "refund");
		max_response_bytes = SMALL;
		shape = #refund;
	};

	/// With its payment intent expanded: a charge's own metadata is its
	/// intent's, which an invoice's intent does not carry.
	public func retrieveCharge(id : Text) : Request = {
		method = #get;
		path = "/v1/charges/" # id;
		fields = [("expand[]", "payment_intent")];
		idempotency_key = null;
		max_response_bytes = MEDIUM;
		shape = #charge;
	};

	/// With its payment intent expanded: a dispute carries no metadata, its
	/// payment intent names the order.
	public func retrieveDispute(id : Text) : Request = {
		method = #get;
		path = "/v1/disputes/" # id;
		fields = [("expand[]", "payment_intent")];
		idempotency_key = null;
		max_response_bytes = SMALL;
		shape = #dispute;
	};

	// --- reading objects ------------------------------------------------------

	/// Stripe's `metadata` map, as text pairs.
	public func metadataOf(obj : Json.Value) : [(Text, Text)] {
		switch (Json.get(obj, ["metadata"])) {
			case (?#obj fields) {
				var out : [(Text, Text)] = [];
				for ((k, v) in fields.vals()) {
					switch (v) {
						case (#str s) out := out.concat([(k, s)]);
						case _ {};
					};
				};
				out;
			};
			case _ [];
		};
	};

	public func metadataValue(obj : Json.Value, key : Text) : ?Text {
		for ((k, v) in metadataOf(obj).vals()) if (k == key) return ?v;
		null;
	};

	/// The order an object is stamped with, when it is stamped as this
	/// processor's: `metadata.processor` is `processor` and `metadata.order_id` names
	/// an order. Anything else (another processor's, the backend's own, one
	/// made by hand) is not this processor's to act on.
	public func ownOrderId(obj : Json.Value, processor : Text) : ?Text {
		if (metadataValue(obj, META_PROCESSOR) != ?processor) return null;
		metadataValue(obj, META_ORDER_ID);
	};

	/// The id of the coupon a session or invoice was discounted with, if
	/// any: a session's `discounts[].coupon`, or its promotion code's
	/// (`promotion_code.promotion.coupon` on `2026-04-22.dahlia`,
	/// `promotion_code.coupon` before); an invoice's expanded discount's
	/// `source.coupon` (`coupon` before).
	public func couponOf(obj : Json.Value) : ?Text {
		let paths : [[Text]] = [["coupon"], ["promotion_code", "promotion", "coupon"], ["promotion_code", "coupon"], ["source", "coupon"], ["discount", "coupon"], ["discount", "source", "coupon"]];
		switch (Json.array(obj, ["discounts"])) {
			case (?items) {
				for (item in items.vals()) {
					for (path in paths.vals()) {
						switch (Json.idOrObjectId(item, path)) {
							case (?id) return ?id;
							case null {};
						};
					};
				};
				null;
			};
			case null {
				for (path in [["discount", "coupon"], ["discount", "source", "coupon"]].vals()) {
					switch (Json.idOrObjectId(obj, path)) {
						case (?id) return ?id;
						case null {};
					};
				};
				null;
			};
		};
	};

	/// The discount a customer read with `retrieveCustomer` carries, as the
	/// processor keeps it: its id, its coupon's terms (expanded where
	/// `2026-04-22.dahlia` puts it, `discount.source.coupon`; `discount.coupon`
	/// before) and, for a `repeating` coupon, when it ends. `null` when there
	/// is none, the customer is deleted, or the terms did not come with it —
	/// the coupon not expanded, no percent or amount off, a duration this
	/// reader does not know: a discount not known is priced as none.
	public func customerDiscountOf(customer : Json.Value, customerId : Text, readAt : Int64) : ?Types.CustomerDiscount {
		if (Json.bool(customer, ["deleted"]) == ?true) return null;
		let ?discount = Json.get(customer, ["discount"]) else return null;
		let ?id = Json.text(discount, ["id"]) else return null;
		let couponAt : [Text] = switch (Json.get(discount, ["source", "coupon"])) {
			case (?#obj _) ["source", "coupon"];
			case _ ["coupon"];
		};
		// An id alone, not expanded, has no `id` of its own: no terms.
		let ?coupon = Json.get(discount, couponAt) else return null;
		let ?couponId = Json.text(coupon, ["id"]) else return null;
		let off : Types.CouponOff = switch (Json.hundredths(coupon, ["percent_off"]), Json.nat(coupon, ["amount_off"]), Json.text(coupon, ["currency"])) {
			case (?bp, _, _) #percent_bp(bp);
			case (null, ?cents, ?currency) #amount({ cents; currency = Text.toLower(currency) });
			case _ return null;
		};
		let duration : Types.CouponDuration = switch (Json.text(coupon, ["duration"])) {
			case (?"once") #once;
			case (?"repeating") #repeating;
			case (?"forever") #forever;
			case _ return null;
		};
		?{
			customer = customerId;
			id;
			coupon = couponId;
			name = Json.text(coupon, ["name"]);
			off;
			duration;
			duration_in_months = Json.nat(coupon, ["duration_in_months"]);
			end = switch (Json.nat(discount, ["end"])) {
				case (?seconds) nanosOfSeconds(seconds);
				case null null;
			};
			used_by = null;
			read_at = readAt;
		};
	};

	/// Unix seconds as a `Types.Timestamp`; `null` past what one holds.
	func nanosOfSeconds(seconds : Nat) : ?Int64 {
		let nanos = seconds * 1_000_000_000;
		if (nanos > 9_223_372_036_854_775_807) null else ?Int.toInt64(nanos);
	};

	/// The ids of the discounts an invoice took off, read with its
	/// `discounts` expanded: a customer's discount among them is one the
	/// invoice used.
	public func discountIdsOf(invoice : Json.Value) : [Text] {
		let ?items = Json.array(invoice, ["discounts"]) else return [];
		items.filterMap(func item = Json.idOrObjectId(item, []));
	};

	/// The payment method a payment intent was last tried on: the one its
	/// failure names (a declined intent's own is cleared), else its own.
	public func attemptedMethod(paymentIntent : Json.Value) : ?Text {
		switch (Json.idOrObjectId(paymentIntent, ["last_payment_error", "payment_method"])) {
			case (?pm) ?pm;
			case null Json.idOrObjectId(paymentIntent, ["payment_method"]);
		};
	};

	/// The decline a payment intent carries: `decline_code`, else `code`,
	/// and the advice.
	public func declineOf(paymentIntent : Json.Value) : ?(Text, ?Text) {
		let ?last = Json.get(paymentIntent, ["last_payment_error"]) else return null;
		let code = switch (Json.text(last, ["decline_code"])) {
			case (?d) d;
			case null switch (Json.text(last, ["code"])) { case (?c) c; case null return null };
		};
		?(code, Json.text(last, ["advice_code"]));
	};

	/// The decline a refused `pay` answers with: its payment intent's, else
	/// the error's own codes.
	public func declineOfError(e : ApiError) : (Text, ?Text) {
		switch (e.payment_intent) {
			case (?pi) switch (declineOf(pi)) {
				case (?d) return d;
				case null {};
			};
			case null {};
		};
		let code = switch (e.decline_code, e.code) {
			case (?d, _) d;
			case (null, ?c) c;
			case (null, null) "payment_failed";
		};
		(code, e.advice_code);
	};

	/// The default payment method's id of a customer read with it expanded
	/// (or not); `null` with none set or a deleted customer.
	public func defaultMethodOf(customer : Json.Value) : ?Text {
		if (Json.bool(customer, ["deleted"]) == ?true) return null;
		Json.idOrObjectId(customer, ["invoice_settings", "default_payment_method"]);
	};

	/// The default payment method of a customer read with it expanded; `null`
	/// with none set, a deleted customer, or one read without the expansion.
	public func defaultMethodObject(customer : Json.Value) : ?Json.Value {
		if (Json.bool(customer, ["deleted"]) == ?true) return null;
		switch (Json.get(customer, ["invoice_settings", "default_payment_method"])) {
			case (?#obj fields) ?#obj fields;
			case _ null;
		};
	};

	/// Whether the customer has no default set at all, neither a default
	/// payment method nor a legacy default source.
	public func hasNoDefault(customer : Json.Value) : Bool {
		if (Json.bool(customer, ["deleted"]) == ?true) return false;
		Json.get(customer, ["invoice_settings", "default_payment_method"]) == null and Json.get(customer, ["default_source"]) == null;
	};

	/// A payment method as a card listing shows it: a card's brand, last four,
	/// expiry and the wallet it came from (`card.wallet.type`); a Link
	/// method as `link`. `null` for any other kind: what an off-session
	/// charge does not take.
	public type MethodSummary = {
		id : Text;
		brand : Text;
		last4 : ?Text;
		exp_month : ?Nat;
		exp_year : ?Nat;
		wallet : ?Text;
	};

	public func methodSummary(pm : Json.Value) : ?MethodSummary {
		let ?id = Json.text(pm, ["id"]) else return null;
		switch (Json.text(pm, ["type"])) {
			case (?"card") {
				let ?brand = Json.text(pm, ["card", "brand"]) else return null;
				?{
					id;
					brand;
					last4 = Json.text(pm, ["card", "last4"]);
					exp_month = Json.nat(pm, ["card", "exp_month"]);
					exp_year = Json.nat(pm, ["card", "exp_year"]);
					wallet = Json.text(pm, ["card", "wallet", "type"]);
				};
			};
			case (?"link") ?{
				id;
				brand = "link";
				last4 = null;
				exp_month = null;
				exp_year = null;
				wallet = null;
			};
			case _ null;
		};
	};

	/// The customer a payment method is attached to, expanded or not.
	public func customerOfMethod(pm : Json.Value) : ?Text = Json.idOrObjectId(pm, ["customer"]);

	// --- who paid, and with what ------------------------------------------------

	/// The card a payment was taken on, as Stripe describes it. Every field is
	/// optional on its own: what Stripe does not say is not recorded.
	public type CardDetails = {
		brand : ?Text;
		last4 : ?Text;
		country : ?Text;
	};

	public let NO_CARD : CardDetails = { brand = null; last4 = null; country = null };

	/// The email the buyer gave Checkout, off a session read.
	public func sessionEmail(session : Json.Value) : ?Text = Json.text(session, ["customer_details", "email"]);

	/// The email an invoice was sent to, off an invoice read.
	public func invoiceEmail(invoice : Json.Value) : ?Text = Json.text(invoice, ["customer_email"]);

	/// The card a session's payment was taken on, off the charge its payment
	/// intent expands (`payment_intent.latest_charge`). Nothing where the
	/// charge is not there — a page a code made free has no payment at all.
	public func sessionCard(session : Json.Value) : CardDetails {
		let path = ["payment_intent", "latest_charge", "payment_method_details", "card"];
		{
			brand = Json.text(session, path.concat(["brand"]));
			last4 = Json.text(session, path.concat(["last4"]));
			country = Json.text(session, path.concat(["country"]));
		};
	};
};
