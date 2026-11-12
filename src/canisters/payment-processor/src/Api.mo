/// The processor API every processor implements (`docs/ai/backend/slim-payments.md`
/// §4): the console calls it as the signed-in user, and the processor prices,
/// takes the payment, runs automatic top-ups and keeps the payment methods.
/// `payment_processor.did` carries these types under the spec's names.
/// `Types.mo` keeps what the stores hold and the operating calls carry.
///
/// The views below read the processor's own order records, so a funding, a
/// top-up's problem and a payment say exactly what the order says. Pure.

import Char "mo:core/Char";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Declines "./Declines";
import Orders "./Orders";
import Pricing "./Pricing";
import Types "./Types";

module {

	public type Timestamp = Types.Timestamp;
	public type EngineId = Types.EngineId;
	public type SubscriptionId = Types.SubscriptionId;

	/// An amount in a currency's smallest unit: USD cents (decimals 2), or
	/// cycles (currency `cycles`, decimals 0).
	public type Money = { currency : Text; amount : Nat; decimals : Nat8 };

	/// `label_` is Candid's `label`: `label` is a Motoko keyword.
	public type Fee = { label_ : Text; amount : Money };

	public type Charge = {
		/// The cycles at the processor's rate.
		subtotal : Money;
		fees : [Fee];
		/// What is charged; a code on the page only lowers it.
		total : Money;
	};

	public type Method = { #card; #sepa_debit; #crypto; #cycles };

	/// A record of flags, not a variant: a new feature is a new field that
	/// older readers ignore.
	public type Features = {
		/// The processor decides and charges each engine's top-ups itself
		/// (`setTopup`): its top-ups are `live`.
		automatic_topup : Bool;
		methods : [Method];
		currencies : [Text];
		min_charge : ?Money;
		/// The most one charge may come to, its fee in, before a discount.
		max_charge : ?Money;
		invoices : Bool;
		payment_history : Bool;
		emails : Bool;
	};

	public type Status = {
		name : Text;
		accepting : Bool;
		features : Features;
		/// What `quote` adds to the cycles' price.
		fee : { percent_bps : Nat; fixed : ?Money };
		/// Cycles a dollar buys at the engine canister's rate as the processor
		/// last fetched it, and when the engine canister read it: what
		/// `processorStatus` says (`Rate.lastRate`). One the processor may not
		/// price with (`Rate.usable`) leaves `accepting` false.
		cycles_per_usd : ?Nat;
		rate_read_at : ?Timestamp;
	};

	public type Refusal = {
		/// The caller fails `canManagePayments`.
		#not_owner;
		/// No such engine, or it ended.
		#not_found;
		/// Paused, or out of cycles to deliver.
		#not_accepting;
		#unsupported : Text;
		#invalid : Text;
		/// Stripe, the rate or the engine canister failed; retry.
		#unavailable : Text;
	};

	public type Result<T> = { #ok : T; #err : Refusal };

	public type QuoteArgs = { cycles : Nat; code : ?Text };

	public type Quote = {
		charge : Charge;
		/// The code exists and was applied.
		code_applied : Bool;
		/// The code allows nano nodes.
		allows_nano : Bool;
	};

	public type FundArgs = {
		engine_id : EngineId;
		cycles : Nat;
		/// A discount code, applied on the page.
		code : ?Text;
		/// Keep the payment method for automatic top-up.
		save_method : Bool;
		return_url : Text;
		/// The engine's automatic top-up, set as `setTopup` would once the
		/// payment is delivered; the method is kept whatever `save_method`
		/// says.
		topup : ?TopupSettings;
		/// Charge the payer's saved method, as an automatic top-up is charged,
		/// rather than open a page: funds for a running engine, with no code.
		/// A charge the bank wants confirmed answers its invoice's page.
		use_saved_method : ?Bool;
	};

	public type FailureCode = {
		#declined;
		#authentication_failed;
		#expired;
		#canceled;
		#not_delivered;
		#expired_method;
		#no_payment_method;
		/// The card was authorized, but another buyer took the purchase's
		/// nodes first: released, nothing charged. Pick other nodes.
		#nodes_taken;
		/// The card was authorized, but the processor could not send the
		/// cycles: released, nothing charged. Try again later.
		#not_accepting;
		#other;
	};

	/// The decline code an order records when the processor released an
	/// authorized card itself, as `fundingOf` reports it.
	public let NODES_TAKEN : Text = "nodes_taken";
	public let NOT_ACCEPTING : Text = "not_accepting";

	public type FundingState = {
		/// Pay or confirm on this page.
		#awaiting_owner : { url : Text };
		/// Paid and cycles on their way, or a slow method clearing.
		#pending;
		/// Cycles on the billing account.
		#done : { block : Nat };
		#failed : { code : FailureCode; message : Text; refunded : Bool };
	};

	public type Funding = {
		/// The processor's own id; the transfer's memo is `sha256(reference)`.
		reference : Text;
		automatic : Bool;
		started_at : Timestamp;
		charge : ?Charge;
		state : FundingState;
	};

	public type TopupSettings = {
		enabled : Bool;
		/// Top up when the runway falls to this (1 to 365, as the backend allows).
		trigger_days : Nat;
		/// Add this many days of the current daily cost (1 to 365).
		amount_days : Nat;
		/// In the processor's currency.
		monthly_cap : ?Money;
	};

	public type ProblemCode = {
		#declined;
		#expired_method;
		#no_payment_method;
		#cap_reached;
		#needs_confirmation;
		#other;
	};

	public type Problem = {
		code : ProblemCode;
		message : Text;
		since : Timestamp;
		/// Where the owner fixes it: a failed top-up's open invoice, its
		/// Stripe hosted page (`problemOfTopup`).
		url : ?Text;
	};

	public type MethodLabel = { label_ : Text };

	public type LastTopup = { at : Timestamp; charge : Charge; block : Nat };

	public type Topup = {
		settings : TopupSettings;
		owner : Principal;
		method : ?MethodLabel;
		spent_this_month : Money;
		last : ?LastTopup;
		problem : ?Problem;
		updated_at : Timestamp;
		/// UTC days in a row whose attempt failed (one attempt a day); 0 once
		/// a funding of the engine pays, or the failed attempt's open invoice
		/// is voided. Funds added leave it while that invoice is open.
		failed_days : Nat;
		last_attempt_at : ?Timestamp;
		/// The next UTC day's pass, while the last attempt failed and the
		/// engine is due.
		next_attempt_at : ?Timestamp;
	};

	public type SetTopupArgs = { engine_id : EngineId; settings : TopupSettings };

	/// What a payment paid for: an engine's purchase, funds added by hand, an
	/// automatic top-up, and, imported from before the processor, a proxy's
	/// deploy or top-up and a legacy subscription's invoice.
	public type PaymentKind = {
		#purchase;
		#deposit;
		#auto_topup;
		#proxy_deploy;
		#proxy_topup;
		#subscription;
	};

	public type Payment = {
		engine_id : EngineId;
		at : Timestamp;
		charge : Charge;
		block : ?Nat;
		automatic : Bool;
		method : ?Text;
		invoice_url : ?Text;
		receipt_url : ?Text;
		refunded : ?Money;
		kind : ?PaymentKind;
		/// The cycles it bought, when known.
		cycles : ?Nat;
	};

	/// A payment the backend's own Stripe path took before the processor, as
	/// an admin imports it (`importPayments`): read-only history. `source_id`
	/// is the backend's id for it, so an import run again replaces it.
	public type ImportedPayment = {
		source_id : Text;
		payer : Principal;
		engine_id : EngineId;
		at : Timestamp;
		kind : PaymentKind;
		charge : Charge;
		cycles : ?Nat;
		block : ?Nat;
		method : ?Text;
		invoice_url : ?Text;
		receipt_url : ?Text;
		refunded : ?Money;
	};

	/// The payment an imported one is, as `payments` answers it.
	public func paymentOfImported(p : ImportedPayment) : Payment = {
		engine_id = p.engine_id;
		at = p.at;
		charge = p.charge;
		block = p.block;
		automatic = p.kind == #auto_topup;
		method = p.method;
		invoice_url = p.invoice_url;
		receipt_url = p.receipt_url;
		refunded = p.refunded;
		kind = ?p.kind;
		cycles = p.cycles;
	};

	/// What an imported payment is refused for, if anything.
	public func importedPaymentProblem(p : ImportedPayment) : ?Text {
		if (p.source_id == "") return ?"a payment with no source id";
		if (Principal.isAnonymous(p.payer)) return ?(p.source_id # ": the anonymous principal paid for nothing");
		if (p.charge.total.currency != "USD" and p.charge.total.currency != "usd") return ?(p.source_id # ": not in USD");
		null;
	};

	public type ManageArgs = { return_url : Text };

	// --- money ------------------------------------------------------------------

	public let USD : Text = "usd";

	public func usd(cents : Nat) : Money = { currency = USD; amount = cents; decimals = 2 };

	/// Whether `m` is an amount in USD cents, the one currency this processor
	/// takes.
	public func isUsd(m : Money) : Bool = m.currency == USD and m.decimals == 2;

	/// `2.9%`, `3%`, `3.05%`: basis points as a buyer reads them.
	public func percent(bps : Nat) : Text {
		let whole = Nat.toText(bps / 100);
		let rest = bps % 100;
		if (rest == 0) return whole # "%";
		let digits = if (rest < 10) "0" # Nat.toText(rest) else Nat.toText(rest);
		whole # "." # Text.trimEnd(digits, #char '0') # "%";
	};

	/// `30¢` below a dollar, `$1.00` from one up.
	public func cents(amount : Nat) : Text = if (amount < 100) Nat.toText(amount) # "¢" else Pricing.dollars(amount);

	/// `Card fee (2.9% + 30¢)`: the processor's fee as the console lists it.
	public func feeLabel(feeBps : Nat, feeFixedCents : Nat) : Text {
		let terms = switch (feeBps, feeFixedCents) {
			case (0, fixed) cents(fixed);
			case (bps, 0) percent(bps);
			case (bps, fixed) percent(bps) # " + " # cents(fixed);
		};
		"Card fee (" # terms # ")";
	};

	/// The price, the fee as its own line (none when there is no fee) and the
	/// total after a code's discount.
	public func charge(
		args : {
			price_cents : Nat;
			fee_cents : Nat;
			total_cents : Nat;
			fee_bps : Nat;
			fee_fixed_cents : Nat;
		}
	) : Charge = {
		subtotal = usd(args.price_cents);
		fees = if (args.fee_cents == 0)[] else [{
			label_ = feeLabel(args.fee_bps, args.fee_fixed_cents);
			amount = usd(args.fee_cents);
		}];
		total = usd(args.total_cents);
	};

	public func chargeOfQuote(q : Types.Quote, feeBps : Nat, feeFixedCents : Nat) : Charge = charge({
		price_cents = q.price_cents;
		fee_cents = q.fee_cents;
		total_cents = q.total_cents;
		fee_bps = feeBps;
		fee_fixed_cents = feeFixedCents;
	});

	public func chargeOfOrder(order : Types.OrderRecord, feeBps : Nat, feeFixedCents : Nat) : Charge = charge({
		price_cents = order.price_cents;
		fee_cents = order.fee_cents;
		total_cents = order.total_cents;
		fee_bps = feeBps;
		fee_fixed_cents = feeFixedCents;
	});

	// --- refusals -------------------------------------------------------------

	/// The internal error as a caller of this API reads it.
	public func refusalOf(e : Types.Error) : Refusal {
		switch (e) {
			case (#Unauthorized) #not_owner;
			case (#NotConfigured _ or #Paused or #InsufficientFunds _) #not_accepting;
			case (#BadRequest r or #CardUnusable r or #AlreadyExists r) #invalid(r);
			case (#AlreadyToppedUp { day }) #invalid("topped up already on " # day);
			case (#NotFound _) #not_found;
			case (#Busy) #unavailable("another call is working on this engine; retry");
			case (#Stripe r or #Ledger r or #Internal r) #unavailable(r);
		};
	};

	// --- methods ----------------------------------------------------------------

	func brandName(brand : Text) : Text {
		switch (brand) {
			case ("visa") "Visa";
			case ("mastercard") "Mastercard";
			case ("amex") "American Express";
			case ("discover") "Discover";
			case ("jcb") "JCB";
			case ("unionpay") "UnionPay";
			case ("diners") "Diners Club";
			case ("cartes_bancaires") "Cartes Bancaires";
			case ("link") "Link";
			case (other) {
				let chars = other.chars();
				switch (chars.next()) {
					case (?first) Text.toUpper(Char.toText(first)) # Text.fromIter(chars);
					case null "Card";
				};
			};
		};
	};

	/// `Visa •• 4242`, `Link`, `Apple Pay (Visa •• 4242)`: a saved method as its
	/// owner recognises it, and never more than a receipt shows.
	public func methodLabel(brand : Text, last4 : ?Text, wallet : ?Text) : Text {
		let card = switch (last4) {
			case (?digits) brandName(brand) # " •• " # digits;
			case null brandName(brand);
		};
		switch (wallet) {
			case (?"apple_pay") "Apple Pay (" # card # ")";
			case (?"google_pay") "Google Pay (" # card # ")";
			case _ card;
		};
	};

	/// The card an order was paid with, as `methodLabel` names it; nothing
	/// where Stripe did not say.
	public func orderMethod(order : Types.OrderRecord) : ?Text {
		let ?brand = order.card_brand else return null;
		?methodLabel(brand, order.card_last4, null);
	};

	// --- fundings ---------------------------------------------------------------

	/// What a decline code means for the payer: a card that wants its holder,
	/// one that ran out, one that is not there to charge, or a decline.
	public func failureOfDecline(code : Text) : FailureCode {
		if (Declines.needsAuthentication(code)) return #authentication_failed;
		switch (code) {
			case ("expired_card") #expired_method;
			case ("no_payment_method" or "missing" or "resource_missing" or "payment_method_unsupported_type") #no_payment_method;
			case _ #declined;
		};
	};

	func declineMessage(order : Types.OrderRecord) : Text {
		switch (order.decline) {
			case (?d) "the payment was declined (" # d.code # ")";
			case null "the payment was declined";
		};
	};

	/// A funding as the console reads it, off the processor's order record.
	public func fundingOf(order : Types.OrderRecord, automatic : Bool, feeBps : Nat, feeFixedCents : Nat) : Funding {
		let refunded = Orders.refundedCents(order) > 0;
		let state : FundingState = switch (order.state) {
			case (#open) switch (order.page_url) {
				case (?url) #awaiting_owner({ url });
				// A charge Stripe has not settled, or a page not made yet.
				case null #pending;
			};
			case (#requiresAction) switch (order.invoice_url) {
				case (?url) #awaiting_owner({ url });
				case null #pending;
			};
			// Paid, its cycles on their way; or held for a person; or a card
			// authorized while the processor secures what it pays for.
			case (#paid or #needsReview or #authorized) #pending;
			case (#funded) switch (order.funded_block) {
				case (?block) #done({ block });
				case null #pending;
			};
			case (#declined) {
				let code = switch (order.decline) {
					case (?d) failureOfDecline(d.code);
					case null #declined;
				};
				#failed({ code; message = declineMessage(order); refunded = false });
			};
			case (#expired) #failed({
				code = #expired;
				message = if (automatic) "the payment was never confirmed" else "the page expired unpaid";
				refunded = false;
			});
			case (#cancelled) switch (order.decline) {
				case (?{ code = "nodes_taken" }) #failed({
					code = #nodes_taken;
					message = "another buyer took these nodes first; the card was not charged, and a promotion code used on it still works";
					refunded = false;
				});
				case (?{ code = "not_accepting" }) #failed({
					code = #not_accepting;
					message = "the processor cannot take this payment now; the card was not charged, and a promotion code used on it still works";
					refunded = false;
				});
				case _ #failed({
					code = #canceled;
					message = "the payment was cancelled";
					refunded = false;
				});
			};
			case (#undeliverable) #failed({
				code = #not_delivered;
				message = "the cycles could not be delivered; the payment is being refunded";
				refunded = false;
			});
			// Delivered, and refunded on Stripe since: the cycles landed.
			case (#refunded) switch (order.funded_block) {
				case (?block) #done({ block });
				case null #failed({
					code = #not_delivered;
					message = "the cycles could not be delivered; the payment was refunded";
					refunded;
				});
			};
		};
		{
			reference = order.id;
			automatic;
			started_at = order.opened_at;
			charge = ?chargeOfOrder(order, feeBps, feeFixedCents);
			state;
		};
	};

	/// Whether an order took money: what a payment history lists.
	public func tookMoney(state : Types.OrderState) : Bool {
		switch (state) {
			case (#paid or #funded or #undeliverable or #refunded) true;
			case _ false;
		};
	};

	/// A payment as the payer's history lists it; `null` for an order that
	/// took no money.
	public func paymentOf(order : Types.OrderRecord, automatic : Bool, feeBps : Nat, feeFixedCents : Nat) : ?Payment {
		if (not tookMoney(order.state)) return null;
		let refunded = Orders.refundedCents(order);
		?{
			engine_id = order.target.engine_id;
			at = switch (order.funded_at) { case (?at) at; case null order.updated_at };
			charge = chargeOfOrder(order, feeBps, feeFixedCents);
			block = order.funded_block;
			automatic;
			method = orderMethod(order);
			invoice_url = order.invoice_url;
			receipt_url = order.receipt_url;
			refunded = if (refunded == 0) null else ?usd(refunded);
			kind = ?(
				switch (order.kind) {
					case (#purchase) #purchase;
					case (#addFunds) #deposit;
					case (#topup) #auto_topup;
				}
			);
			cycles = ?order.cycles;
		};
	};

	/// The problem a decline code is for the owner: a bank that wants the
	/// cardholder, a card that ran out, none to charge, or a decline.
	func problemCodeOf(code : Text) : ProblemCode {
		if (Declines.needsAuthentication(code)) return #needs_confirmation;
		switch (failureOfDecline(code)) {
			case (#expired_method) #expired_method;
			case (#no_payment_method) #no_payment_method;
			case _ #declined;
		};
	};

	/// What an automatic funding left for the owner to fix, if anything. A
	/// top-up whose attempt failed waits on its owner with its invoice open
	/// (`#requiresAction`): the problem's `url` is that invoice's hosted page,
	/// where the owner pays it with any card or wallet, the bank's challenge
	/// included; else it is paid again on their default the next UTC day. One
	/// that ended declined has no page to offer.
	public func problemOfTopup(order : Types.OrderRecord) : ?Problem {
		let confirmation = "the bank asks the cardholder to confirm the payment";
		switch (order.state) {
			case (#requiresAction) {
				// No decline recorded: one from before invoices stayed open,
				// which waited on the bank's challenge.
				let code = switch (order.decline) {
					case (?d) problemCodeOf(d.code);
					case null #needs_confirmation;
				};
				?{
					code;
					message = if (code == #needs_confirmation) confirmation else declineMessage(order);
					since = order.updated_at;
					url = order.invoice_url;
				};
			};
			case (#declined) {
				let code = switch (order.decline) {
					case (?d) problemCodeOf(d.code);
					case null #declined;
				};
				?{
					code;
					message = if (code == #needs_confirmation) confirmation else declineMessage(order);
					since = order.updated_at;
					url = null;
				};
			};
			case (#expired) ?{
				code = #other;
				message = "the payment was never confirmed";
				since = order.updated_at;
				url = null;
			};
			case _ null;
		};
	};
};
