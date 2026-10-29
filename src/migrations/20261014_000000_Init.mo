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
import Jobs "../Jobs";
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
		var orders : Orders.Store;
		var orderRefs : Orders.Refs;
		var topupDays : Orders.TopupDays;
		var intents : V1IntentStore;
		var payers : Map.Map<Principal, Types.Payer>;
		var cardStore : Cards.Store;
		var cardIndex : Cards.ByMethod;
		var seenEvents : Webhooks.Seen;
		var seenEventsByTime : Webhooks.SeenByTime;
		var deliveries : Map.Map<Types.SubscriptionId, Types.Timestamp>;
		var jobs : Jobs.Store;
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
			var orders = Map.empty<Types.OrderId, Types.OrderRecord>();
			var orderRefs = Map.empty<Text, Types.OrderId>();
			var topupDays = Map.empty<Text, Types.OrderId>();
			var intents = Map.empty<Nat, V1Intent>();
			var payers = Map.empty<Principal, Types.Payer>();
			var cardStore = Map.empty<Types.CardHandle, Types.CardRecord>();
			var cardIndex = Map.empty<Text, Types.CardHandle>();
			var seenEvents = Map.empty<Text, Types.Timestamp>();
			var seenEventsByTime = Map.empty<(Types.Timestamp, Text), ()>();
			var deliveries = Map.empty<Types.SubscriptionId, Types.Timestamp>();
			var jobs = Map.empty<Nat, Jobs.Job>();
			var counters = { var intent = 1; var job = 1; var card = 1 };
			var balanceReading = null;
		};
	};
};
