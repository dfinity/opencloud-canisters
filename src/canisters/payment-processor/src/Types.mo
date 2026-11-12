/// Type definitions for the payment processor canister: what the candid
/// interface carries (`payment_processor.did` mirrors this file by hand, and is
/// the contract with the OpenCloud backend) and what the stores hold.
module {

	/// Nanoseconds since the unix epoch, fixed-width like the engine
	/// canister's, so it decodes to a plain `i64`.
	public type Timestamp = Int64;

	/// The backend's order id, `order-<uuid v4>`; the transfer memo is the
	/// sha256 of its UTF-8 bytes.
	public type OrderId = Text;
	public type EngineId = Text;
	/// The engine canister's subscription id: what a billing subaccount is
	/// derived from.
	public type SubscriptionId = Nat;
	public type Cycles = Nat;
	/// Minor units of USD.
	public type Cents = Nat;
	/// A UTC day, `YYYY-MM-DD`.
	public type Day = Text;
	/// An opaque id this canister mints for one saved payment method of one
	/// payer (`card-<n>`); never a Stripe id.
	public type CardHandle = Text;

	public type LedgerAccount = {
		owner : Principal;
		subaccount : ?Blob;
	};

	// --- roles and settings ---------------------------------------------------

	/// Controller-set role lists. A value replaces the whole list, which is
	/// how a principal is revoked; `null` keeps what is stored.
	public type RolesArgs = {
		/// The OpenCloud backend: reads `fundingStatus` and `getTopup` of any
		/// engine. Since v0.19.1 the backend's balance watchdog reads
		/// `getTopup` through this role and halts only the engines whose
		/// top-up is on, so the backend must hold it.
		backends : ?[Principal];
		admins : ?[Principal];
		/// Read-only access to the records, which carry Stripe ids.
		auditors : ?[Principal];
	};

	/// The stored role lists, which `setRoles` replaces whole.
	public type Roles = {
		backends : [Principal];
		admins : [Principal];
		auditors : [Principal];
	};

	/// Every field `opt`: `null` keeps what is stored.
	public type SettingsArgs = {
		name : ?Text;
		/// The processor's id as the backend's config names it (`dfinity`),
		/// stamped as `metadata.processor` on every Stripe object, so processors
		/// sharing one Stripe account each act on their own objects only.
		/// Set once: a different value later is refused.
		processor_id : ?Text;
		cycles_ledger : ?Principal;
		engine_canister : ?Principal;
		/// The one account `withdraw` may send to, nominated by a controller:
		/// a stolen admin key cannot name another. `null` keeps what is
		/// stored, so it is nominated once and changed only by a controller.
		withdraw_account : ?LedgerAccount;
		stripe_api_base : ?Text;
		stripe_version : ?Text;
		fee_bps : ?Nat;
		fee_fixed_cents : ?Cents;
		return_origins : ?[Text];
		checkout_expiry_seconds : ?Nat;
		webhook_tolerance_seconds : ?Nat;
		/// Whether Stripe emails this account's payers (receipts, failed
		/// payments): what `info.features.emails` says.
		emails : ?Bool;
		/// Whether a page only authorizes the card, taken once the purchase's
		/// nodes are held and the account can send the cycles; an open page
		/// then holds nothing of the float. Off, a page takes the payment at
		/// once and holds its cycles from the float while it is open.
		authorize_payments : ?Bool;
	};

	public type Settings = {
		name : Text;
		processor_id : ?Text;
		cycles_ledger : ?Principal;
		engine_canister : ?Principal;
		withdraw_account : ?LedgerAccount;
		stripe_api_base : Text;
		stripe_version : Text;
		fee_bps : Nat;
		fee_fixed_cents : Cents;
		return_origins : [Text];
		checkout_expiry_seconds : Nat;
		webhook_tolerance_seconds : Nat;
		emails : Bool;
		authorize_payments : Bool;
	};

	/// Install and upgrade argument. Roles replace their lists, settings keep
	/// what is `null`. A canister is installed unpaused.
	public type InitArgs = {
		roles : ?RolesArgs;
		settings : ?SettingsArgs;
	};

	public type StripeSecretsArgs = {
		api_key : ?Text;
		webhook_secrets : ?[Text];
	};

	// --- errors ---------------------------------------------------------------

	public type Error = {
		#Unauthorized;
		#NotConfigured : Text;
		#Paused;
		#BadRequest : Text;
		#NotFound : Text;
		#AlreadyExists : Text;
		#InsufficientFunds : { needed : Cycles; available : Cycles };
		#AlreadyToppedUp : { day : Day };
		#CardUnusable : Text;
		#Busy;
		#Stripe : Text;
		#Ledger : Text;
		#Internal : Text;
	};

	public type Result<T> = { #ok : T; #err : Error };

	// --- money ------------------------------------------------------------------

	/// What the backend priced, and at what rate. The processor does not
	/// re-derive it: every processor is locked to our peg, and its fee is the
	/// only difference between them.
	public type Money = {
		/// What the engine must receive.
		cycles : Cycles;
		/// What the backend priced those cycles at.
		price_cents : Cents;
		/// The rate it used; stamped on Stripe for reconciliation.
		cycles_per_usd : Nat;
	};

	// --- quotes ---------------------------------------------------------------

	public type Quote = {
		/// The price as given, echoed.
		price_cents : Cents;
		fee_cents : Cents;
		discount_cents : Cents;
		total_cents : Cents;
		code_valid : Bool;
		code_reason : ?Text;
		/// The code applies and its coupon opens nano nodes.
		code_allows_nano : Bool;
		/// Whether the processor can deliver this quote's cycles: its balance,
		/// less what is already committed, covers them. Advisory — the balance
		/// can move between the quote and the page, so `openPage` and `charge`
		/// check it again, against a balance read then.
		can_fund : Bool;
	};

	// --- orders ---------------------------------------------------------------

	public type OrderKind = {
		#purchase;
		#addFunds;
		#topup;
	};

	public type Target = {
		engine_id : EngineId;
		subscription_id : SubscriptionId;
	};

	public type OpenPageArgs = {
		order_id : OrderId;
		kind : OrderKind;
		target : Target;
		payer : Principal;
		email : ?Text;
		/// What the page delivers, and what the backend priced it at; the page
		/// charges that price plus the processor's fee.
		money : Money;
		description : Text;
		promotion_code : ?Text;
		save_card : Bool;
		success_url : Text;
		cancel_url : Text;
		expires_at : ?Timestamp;
	};

	public type ChargeArgs = {
		order_id : OrderId;
		kind : OrderKind;
		target : Target;
		payer : Principal;
		card : CardHandle;
		/// What the charge delivers, and what the backend priced it at; the
		/// invoice charges that price plus the processor's fee.
		money : Money;
		description : Text;
	};

	public type OrderState = {
		#open;
		#requiresAction;
		/// A page whose card is authorized and not taken yet: the processor
		/// holds the purchase's nodes and checks its account, then takes the
		/// payment (`#paid`) or releases it (`#cancelled`).
		#authorized;
		#declined;
		#paid;
		#funded;
		#expired;
		#cancelled;
		#undeliverable;
		#refunded;
		#needsReview;
	};

	public type NextStep = { #retryLater; #updateCard; #confirmPayment };

	public type Decline = {
		code : Text;
		next_step : NextStep;
	};

	/// An order as the backend reads it: no Stripe id in it.
	public type OrderStatus = {
		order_id : OrderId;
		kind : OrderKind;
		target : Target;
		payer : Principal;
		state : OrderState;
		price_cents : Cents;
		fee_cents : Cents;
		discount_cents : Cents;
		total_cents : Cents;
		cycles : Cycles;
		cycles_per_usd : Nat;
		coupon : ?Text;
		url : ?Text;
		card : ?CardHandle;
		card_saved : Bool;
		decline : ?Decline;
		receipt_url : ?Text;
		invoice_url : ?Text;
		funded_block : ?Nat;
		funded_at : ?Timestamp;
		refunded_cents : Cents;
		disputed : Bool;
		opened_at : Timestamp;
		updated_at : Timestamp;
	};

	// --- cards ----------------------------------------------------------------

	public type PortalArgs = {
		payer : Principal;
		return_url : Text;
	};

	// --- the migration from the backend's Stripe account ----------------------

	public type ImportedPayer = {
		payer : Principal;
		customer : Text;
		/// The customer's email, so an imported payer's records read like one
		/// who paid here; `null` leaves what is stored.
		email : ?Text;
		payment_methods : [Text];
	};

	public type ImportedCard = {
		payer : Principal;
		payment_method : Text;
		handle : CardHandle;
	};

	// --- records (auditors) ---------------------------------------------------

	/// A payer as `listPayers` reads it: the email is personal data, so
	/// only auditors read it.
	public type PayerRow = { payer : Principal; email : ?Text };

	public type PayersArgs = { after : ?Principal; limit : Nat };

	public type PayersPage = { rows : [PayerRow]; next : ?Principal };

	public type StripeRefs = {
		customer : ?Text;
		session : ?Text;
		invoice : ?Text;
		payment_intent : ?Text;
		payment_method : ?Text;
	};

	public type Refund = { id : Text; amount_cents : Cents; at : Timestamp };
	public type Dispute = { id : Text; amount_cents : Cents; at : Timestamp };

	/// An order as an auditor reads it: the backend's view, plus what only a
	/// person reconciling this processor's own books needs — the Stripe ids,
	/// who paid and what they paid with. `forgetPayerEmail` clears the email.
	public type Order = {
		status : OrderStatus;
		stripe : StripeRefs;
		memo : Blob;
		/// Who paid, as the page was opened for or as Stripe named them.
		payer_email : ?Text;
		/// The card the payment was taken on, as Stripe described it.
		card_brand : ?Text;
		card_last4 : ?Text;
		card_country : ?Text;
		refunds : [Refund];
		dispute : ?Dispute;
		review_reason : ?Text;
		/// The code the payer applied on the page, trimmed; null for none.
		promotion_code : ?Text;
		/// Stripe's id of that code (`promo_…`); null for none.
		promotion_code_id : ?Text;
	};

	public type ReviewDecision = { #fund; #cancel };

	public type OrdersArgs = {
		start : ?OrderId;
		limit : ?Nat;
		flagged_only : Bool;
	};

	public type OrdersPage = {
		orders : [Order];
		next : ?OrderId;
	};

	public type ProcessorStatus = {
		paused : Bool;
		account : LedgerAccount;
		balance : ?Cycles;
		balance_read_at : ?Timestamp;
		pending : Cycles;
		committed : Cycles;
		stripe_api_key_set : Bool;
		stripe_api_key_prefix : ?Text;
		webhook_secrets : Nat;
		payers : Nat;
		/// Payments imported from before the processor (`importPayments`).
		imported_payments : Nat;
		/// Charges funded whose invoice is not made yet, as a record (§12).
		record_invoices_due : Nat;
		settings : Settings;
		topup_mode : TopupMode;
		/// Cycles a dollar buys at the engine canister's rate as the processor
		/// last fetched it, and when the engine canister read it.
		cycles_per_usd : ?Nat;
		rate_read_at : ?Timestamp;
	};

	public type PublicStatus = {
		name : Text;
		paused : Bool;
		configured : Bool;
		webhook_ready : Bool;
		accepting_payments : Bool;
		fee_bps : Nat;
		fee_fixed_cents : Cents;
	};

	// --- HTTP, as the gateway calls it ----------------------------------------

	public type HttpHeader = (Text, Text);

	public type HttpRequest = {
		url : Text;
		method : Text;
		headers : [HttpHeader];
		body : Blob;
		certificate_version : ?Nat16;
	};

	public type HttpUpdateRequest = {
		url : Text;
		method : Text;
		headers : [HttpHeader];
		body : Blob;
	};

	public type HttpResponse = {
		status_code : Nat16;
		headers : [HttpHeader];
		body : Blob;
		upgrade : ?Bool;
	};

	public type HttpUpdateResponse = {
		status_code : Nat16;
		headers : [HttpHeader];
		body : Blob;
	};

	// --- what the stores hold -------------------------------------------------

	/// What the backend asked for, kept to tell its retry (the same
	/// arguments, answered with the order as it stands) from a clash (other
	/// arguments under the same id, refused).
	public type Request = {
		#page : OpenPageArgs;
		#charge : ChargeArgs;
	};

	/// How far a charge got through Stripe's invoice writes, so a retry
	/// resumes rather than repeats.
	public type InvoiceStage = {
		#none;
		#invoiceCreated;
		#itemAdded;
		#finalized;
		/// `pay` was answered: paid, declined or awaiting authentication.
		#payAnswered;
	};

	/// The processor's own record of an order. Nothing funds what is not here.
	public type OrderRecord = {
		id : OrderId;
		kind : OrderKind;
		target : Target;
		payer : Principal;
		request : Request;
		/// What the backend priced the cycles at, as given.
		price_cents : Cents;
		fee_cents : Cents;
		/// The discount the quote expected until the payment is confirmed,
		/// then what Stripe took off.
		discount_cents : Cents;
		total_cents : Cents;
		/// The cycles the backend asked for: what the order delivers, whatever
		/// the fee or the discount.
		cycles : Cycles;
		/// The rate the backend priced them at; stamped on Stripe.
		cycles_per_usd : Nat;
		memo : Blob;
		state : OrderState;
		opened_at : Timestamp;
		updated_at : Timestamp;
		stripe : StripeRefs;
		/// Stripe's id of the promotion code the page applies (`promo_…`).
		promotion_code_id : ?Text;
		/// The code's coupon opens nano nodes, as the order was priced.
		code_allows_nano : Bool;
		/// When the page closes, fixed when the order opens so a retry asks
		/// Stripe for exactly the same page.
		page_expires_at : ?Timestamp;
		/// The hosted Checkout page; shown while the order is open.
		page_url : ?Text;
		invoice_url : ?Text;
		receipt_url : ?Text;
		coupon : ?Text;
		card : ?CardHandle;
		card_saved : Bool;
		/// Who paid, for the processor's own reconciliation: the page's email,
		/// else what Stripe said on the read that confirmed the payment.
		/// Cleared by `forgetPayerEmail`.
		payer_email : ?Text;
		/// The card the payment was taken on, as Stripe described it on that
		/// same read; nothing is recorded where Stripe does not say.
		card_brand : ?Text;
		card_last4 : ?Text;
		card_country : ?Text;
		decline : ?Decline;
		invoice_stage : InvoiceStage;
		funded_block : ?Nat;
		funded_at : ?Timestamp;
		refunds : [Refund];
		dispute : ?Dispute;
		review_reason : ?Text;
	};

	/// A paying principal's Stripe customer on this processor's account: made
	/// here on first use, or imported. Never one read off a Stripe object.
	public type Payer = {
		customer : Text;
		/// The latest email seen for them, so a payer with several orders
		/// reads the same on each and `forgetPayerEmail` has one place to
		/// clear.
		email : ?Text;
		updated_at : Timestamp;
	};

	/// What a card handle stands for. Charged only for its payer, and only
	/// while the payer's customer is still `customer`.
	public type CardRecord = {
		payer : Principal;
		customer : Text;
		payment_method : Text;
		minted_at : Timestamp;
	};

	// --- the processor API's own records ------------------------------------

	/// `off` decides nothing; `shadow` records every decision and charges
	/// nothing; `live` charges.
	public type TopupMode = { #off; #shadow; #live };

	/// A payer's default payment method as the processor last read it off
	/// Stripe: what `savedMethod` shows and the top-ups name.
	public type SavedMethod = {
		customer : Text;
		payment_method : ?Text;
		label_ : ?Text;
		read_at : Timestamp;
	};

	/// What a coupon takes off: a percent of the invoice, in basis points,
	/// or an amount in a currency's minor units, which Stripe takes only off
	/// an invoice in that currency.
	public type CouponOff = {
		#percent_bp : Nat;
		#amount : { cents : Nat; currency : Text };
	};

	/// How many invoices a coupon applies to: the first one only, those
	/// until the discount's `end`, or every one.
	public type CouponDuration = { #once; #repeating; #forever };

	/// The discount a payer's Stripe customer carries (`customer.discount`),
	/// as the processor last read it: Stripe takes it off every invoice of
	/// theirs that names no discount of its own, which is what a top-up's
	/// invoice is (`Stripe.createInvoice`). Read on the customer read that
	/// also reads their default method; nothing reads it on a timer of its
	/// own.
	public type CustomerDiscount = {
		/// The customer it was read on: a payer whose customer has changed
		/// since has no discount known.
		customer : Text;
		/// Stripe's id of the discount (`di_…`), which an invoice that took
		/// it off names in its `discounts`.
		id : Text;
		/// The coupon's id, as an order's `coupon` names it, and its name.
		coupon : Text;
		name : ?Text;
		off : CouponOff;
		duration : CouponDuration;
		duration_in_months : ?Nat;
		/// When a `repeating` coupon's discount ends; none for the others.
		end : ?Timestamp;
		/// The order whose invoice used a `once` coupon up: Stripe takes it off
		/// the first invoice it finalizes after it, and off none after that.
		used_by : ?OrderId;
		read_at : Timestamp;
	};

	// --- the journal ----------------------------------------------------------

	public type IntentKind = {
		#funding : { order_id : OrderId };
		/// Cycles going back to the nominated withdrawal account. It belongs
		/// to no order — nothing promised to one is ever withdrawn — so it
		/// carries no order id.
		#withdrawal;
	};

	public type IntentState = {
		#pending;
		#inFlight;
		#settled : { block : Nat };
		/// The account could not cover it; retried once it can.
		#held : Text;
		#needsReview : Text;
	};

	/// A transfer, written before it is sent and replayed identically on a
	/// retry so the ledger deduplicates it.
	public type Intent = {
		id : Nat;
		kind : IntentKind;
		to : LedgerAccount;
		amount : Cycles;
		fee : ?Nat;
		memo : Blob;
		created_at_time : Nat64;
		created_at : Timestamp;
		attempts : Nat;
		state : IntentState;
	};
};
