/// Migration 12 — the processor may authorize a page's card first.
///
/// With `authorize_payments` on, a Checkout page only authorizes the card,
/// and the processor takes the payment once a purchase's nodes are held and
/// its account can send the cycles. It starts off: every processor keeps
/// taking a page's payment at once, as before, until a controller turns it
/// on (`setSettings`).
///
/// - `settings` gains `authorize_payments = false`; every other field is
///   carried as it was.
/// - An order's state gains `#authorized` (a card authorized, its payment
///   not taken yet), and a job's kind `#capture` and
///   `#releaseAuthorization`. Both widen a variant, which is a supertype, but
///   the orders and the jobs live in `Map`s, whose element type moc holds
///   invariant: every order and every job is re-emitted at the widened type,
///   and nothing else about it changes.
///
/// Reads `RateFromEngineCanister.V4Settings`, `Init.V1OrderStore` and
/// `Init.V1JobStore`, the shapes every release since the processor priced at
/// the engine canister's rate stored, and writes `V5Settings`,
/// `V2OrderStore` and `V2JobStore`, **frozen** here as every step of the
/// chain is: change `Types.Settings`, `Types.OrderRecord` or `Jobs.Job`
/// again and the actor no longer matches what this step produces, so the
/// build fails here.

import Map "mo:core/Map";

import Init "20261014_000000_Init";
import RateFromEngineCanister "20261026_000000_RateFromEngineCanister";

module {

	public type V5Settings = {
		name : Text;
		processor_id : ?Text;
		cycles_ledger : ?Principal;
		engine_canister : ?Principal;
		withdraw_account : ?{ owner : Principal; subaccount : ?Blob };
		stripe_api_base : Text;
		stripe_version : Text;
		fee_bps : Nat;
		fee_fixed_cents : Nat;
		return_origins : [Text];
		checkout_expiry_seconds : Nat;
		webhook_tolerance_seconds : Nat;
		emails : Bool;
		authorize_payments : Bool;
	};

	public type V2OrderState = {
		#open;
		#requiresAction;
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

	public type V2OrderRecord = {
		id : Text;
		kind : Init.V1OrderKind;
		target : Init.V1Target;
		payer : Principal;
		request : Init.V1OrderRequest;
		price_cents : Nat;
		fee_cents : Nat;
		discount_cents : Nat;
		total_cents : Nat;
		cycles : Nat;
		cycles_per_usd : Nat;
		memo : Blob;
		state : V2OrderState;
		opened_at : Int64;
		updated_at : Int64;
		stripe : Init.V1StripeRefs;
		promotion_code_id : ?Text;
		code_allows_nano : Bool;
		page_expires_at : ?Int64;
		page_url : ?Text;
		invoice_url : ?Text;
		receipt_url : ?Text;
		coupon : ?Text;
		card : ?Text;
		card_saved : Bool;
		payer_email : ?Text;
		card_brand : ?Text;
		card_last4 : ?Text;
		card_country : ?Text;
		decline : ?Init.V1Decline;
		invoice_stage : Init.V1InvoiceStage;
		funded_block : ?Nat;
		funded_at : ?Int64;
		refunds : [Init.V1Refund];
		dispute : ?Init.V1Dispute;
		review_reason : ?Text;
	};

	public type V2OrderStore = Map.Map<Text, V2OrderRecord>;

	public type V2JobKind = {
		#confirmEvent : {
			event_id : Text;
			event_type : Text;
			object_id : Text;
			handled : Init.V1EventHandled;
		};
		#collectInvoice : { order_id : Text };
		#voidInvoice : { order_id : Text };
		#transfer : { intent_id : Nat };
		#fundOrder : { order_id : Text };
		#refund : { order_id : Text };
		#setDefaultIfNone : { order_id : Text };
		#capture : { order_id : Text };
		#releaseAuthorization : { order_id : Text };
	};

	public type V2Job = {
		id : Nat;
		kind : V2JobKind;
		attempts : Nat;
		next_at : Int64;
		created_at : Int64;
		last_error : ?Text;
	};

	public type V2JobStore = Map.Map<Nat, V2Job>;

	public func migration(
		old : {
			var settings : RateFromEngineCanister.V4Settings;
			var orders : Init.V1OrderStore;
			var jobs : Init.V1JobStore;
		}
	) : {
		var settings : V5Settings;
		var orders : V2OrderStore;
		var jobs : V2JobStore;
	} {
		{
			var settings = { old.settings with authorize_payments = false };
			// Each value as it was: an old order is an order, an old job a job,
			// at the widened types.
			var orders = Map.map<Text, Init.V1OrderRecord, V2OrderRecord>(old.orders, func(_, order) = order);
			var jobs = Map.map<Nat, Init.V1Job, V2Job>(old.jobs, func(_, job) = job);
		};
	};
};
