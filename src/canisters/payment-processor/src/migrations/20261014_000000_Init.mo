/// Migration 0 — mints every stable store of the payment processor, empty,
/// and the settings at their defaults: unpaused, no roles, no secrets, no
/// processor id, no ledger, no engine canister, no fee, no return origin. The
/// install argument fills the roles and settings in the actor body, so a
/// canister installed without them fails closed: nothing is priced, nothing
/// is confirmed, nothing moves, no page opens.
///
/// A fresh chain: the processor is installed anew, not upgraded from the
/// treasury canister it was cut from. It mints the stored types as the first
/// release stored them; later migrations evolve them from there.

import Map "mo:core/Map";
import Principal "mo:core/Principal";

import Cards "../Cards";
import Orders "../Orders";
import Types "../Types";
import Webhooks "../Webhooks";

module {

	/// The settings as the first release stored them, before the withdrawal
	/// account. **Frozen** — `20261015_000000_WithdrawAccount` consumes this
	/// shape and writes today's. Never retype it to `Types.Settings`: that
	/// would rewrite what an already-installed Init produced and break the
	/// upgrade's compatibility check.
	public type V1Settings = {
		name : Text;
		processor_id : ?Text;
		cycles_ledger : ?Principal;
		engine_canister : ?Principal;
		stripe_api_base : Text;
		stripe_version : Text;
		fee_bps : Nat;
		fee_fixed_cents : Types.Cents;
		return_origins : [Text];
		checkout_expiry_seconds : Nat;
		webhook_tolerance_seconds : Nat;
	};

	/// A journal entry as the first release stored it: every intent funded an
	/// order. **Frozen**, and written out in full rather than in `Types`'
	/// aliases — `20261015_000100_WithdrawalIntents` consumes this shape and
	/// writes today's, in which `kind` also has `#withdrawal`. Retyping it to
	/// `Journal.Store` is what made v0.18.1 unupgradable: a `Map`'s element
	/// type is invariant, so the canister's intents no longer matched what
	/// Init claimed to have written.
	public type V1Intent = {
		id : Nat;
		kind : { #funding : { order_id : Text } };
		to : { owner : Principal; subaccount : ?Blob };
		amount : Nat;
		fee : ?Nat;
		memo : Blob;
		created_at_time : Nat64;
		created_at : Int64;
		attempts : Nat;
		state : {
			#pending;
			#inFlight;
			#settled : { block : Nat };
			#held : Text;
			#needsReview : Text;
		};
	};

	public type V1IntentStore = Map.Map<Nat, V1Intent>;

	/// An order as every release up to v0.29 stored it. **Frozen**, and written
	/// out in full, for the reason the intents are:
	/// `20261109_000000_AuthorizePayments` consumes this shape and writes
	/// today's, whose state also has `#authorized`. A `Map`'s element type is
	/// invariant, so `Orders.Store` here would claim Init wrote a shape no
	/// installed canister holds.
	public type V1OrderKind = { #purchase; #addFunds; #topup };

	public type V1Target = { engine_id : Text; subscription_id : Nat };

	public type V1Money = { cycles : Nat; price_cents : Nat; cycles_per_usd : Nat };

	public type V1OrderRequest = {
		#page : {
			order_id : Text;
			kind : V1OrderKind;
			target : V1Target;
			payer : Principal;
			email : ?Text;
			money : V1Money;
			description : Text;
			promotion_code : ?Text;
			save_card : Bool;
			success_url : Text;
			cancel_url : Text;
			expires_at : ?Int64;
		};
		#charge : {
			order_id : Text;
			kind : V1OrderKind;
			target : V1Target;
			payer : Principal;
			card : Text;
			money : V1Money;
			description : Text;
		};
	};

	public type V1OrderState = {
		#open;
		#requiresAction;
		#declined;
		#paid;
		#funded;
		#expired;
		#cancelled;
		#undeliverable;
		#refunded;
		#needsReview;
	};

	public type V1StripeRefs = {
		customer : ?Text;
		session : ?Text;
		invoice : ?Text;
		payment_intent : ?Text;
		payment_method : ?Text;
	};

	public type V1Decline = {
		code : Text;
		next_step : { #retryLater; #updateCard; #confirmPayment };
	};

	public type V1InvoiceStage = {
		#none;
		#invoiceCreated;
		#itemAdded;
		#finalized;
		#payAnswered;
	};

	public type V1Refund = { id : Text; amount_cents : Nat; at : Int64 };

	public type V1Dispute = { id : Text; amount_cents : Nat; at : Int64 };

	public type V1OrderRecord = {
		id : Text;
		kind : V1OrderKind;
		target : V1Target;
		payer : Principal;
		request : V1OrderRequest;
		price_cents : Nat;
		fee_cents : Nat;
		discount_cents : Nat;
		total_cents : Nat;
		cycles : Nat;
		cycles_per_usd : Nat;
		memo : Blob;
		state : V1OrderState;
		opened_at : Int64;
		updated_at : Int64;
		stripe : V1StripeRefs;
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
		decline : ?V1Decline;
		invoice_stage : V1InvoiceStage;
		funded_block : ?Nat;
		funded_at : ?Int64;
		refunds : [V1Refund];
		dispute : ?V1Dispute;
		review_reason : ?Text;
	};

	public type V1OrderStore = Map.Map<Text, V1OrderRecord>;

	/// A job as every release up to v0.29 stored it. **Frozen** and written
	/// out in full, as the orders are: the same step widens its kinds.
	public type V1EventHandled = {
		#sessionCompleted;
		#sessionAsyncSucceeded;
		#sessionAsyncFailed;
		#sessionExpired;
		#invoicePaid;
		#invoicePaymentFailed;
		#chargeRefunded;
		#disputeCreated;
	};

	public type V1JobKind = {
		#confirmEvent : {
			event_id : Text;
			event_type : Text;
			object_id : Text;
			handled : V1EventHandled;
		};
		#collectInvoice : { order_id : Text };
		#voidInvoice : { order_id : Text };
		#transfer : { intent_id : Nat };
		#fundOrder : { order_id : Text };
		#refund : { order_id : Text };
		#setDefaultIfNone : { order_id : Text };
	};

	public type V1Job = {
		id : Nat;
		kind : V1JobKind;
		attempts : Nat;
		next_at : Int64;
		created_at : Int64;
		last_error : ?Text;
	};

	public type V1JobStore = Map.Map<Nat, V1Job>;

	public type Counters = {
		var intent : Nat;
		var job : Nat;
		var card : Nat;
	};

	public type BalanceReading = {
		balance : Nat;
		at : Types.Timestamp;
	};

	public func migration(_ : {}) : {
		var paused : Bool;
		var settings : V1Settings;
		var backends : Map.Map<Principal, ()>;
		var admins : Map.Map<Principal, ()>;
		var auditors : Map.Map<Principal, ()>;
		var stripeApiKey : ?Text;
		var webhookSecrets : [Text];
		var orders : V1OrderStore;
		var orderRefs : Orders.Refs;
		var topupDays : Orders.TopupDays;
		var intents : V1IntentStore;
		var payers : Map.Map<Principal, Types.Payer>;
		var cardStore : Cards.Store;
		var cardIndex : Cards.ByMethod;
		var seenEvents : Webhooks.Seen;
		var seenEventsByTime : Webhooks.SeenByTime;
		var deliveries : Map.Map<Types.SubscriptionId, Types.Timestamp>;
		var jobs : V1JobStore;
		var counters : Counters;
		var balanceReading : ?BalanceReading;
	} {
		{
			var paused = false;
			var settings = {
				name = "";
				processor_id = null;
				cycles_ledger = null;
				engine_canister = null;
				stripe_api_base = "https://api.stripe.com";
				stripe_version = "2026-04-22.dahlia";
				fee_bps = 0;
				fee_fixed_cents = 0;
				return_origins = [];
				checkout_expiry_seconds = 3_600;
				webhook_tolerance_seconds = 300;
			};
			var backends = Map.empty<Principal, ()>();
			var admins = Map.empty<Principal, ()>();
			var auditors = Map.empty<Principal, ()>();
			var stripeApiKey = null;
			var webhookSecrets = [];
			var orders = Map.empty<Text, V1OrderRecord>();
			var orderRefs = Map.empty<Text, Types.OrderId>();
			var topupDays = Map.empty<Text, Types.OrderId>();
			var intents = Map.empty<Nat, V1Intent>();
			var payers = Map.empty<Principal, Types.Payer>();
			var cardStore = Map.empty<Types.CardHandle, Types.CardRecord>();
			var cardIndex = Map.empty<Text, Types.CardHandle>();
			var seenEvents = Map.empty<Text, Types.Timestamp>();
			var seenEventsByTime = Map.empty<(Types.Timestamp, Text), ()>();
			var deliveries = Map.empty<Types.SubscriptionId, Types.Timestamp>();
			var jobs = Map.empty<Nat, V1Job>();
			var counters = { var intent = 1; var job = 1; var card = 1 };
			var balanceReading = null;
		};
	};
};
