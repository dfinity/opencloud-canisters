/// Migration 1 — subscriptions.
///
/// Adds the subscription stores and the id counter, and backfills a
/// subscription for every existing **non-deleted** engine: each gets an
/// `#Active` subscription (id assigned from 0 upward), a genesis
/// `#Backfill` log entry, and its `subscription_id` linked. Deleted
/// engines are skipped — they are never processed again.
///
/// Reads `engines` and re-emits it (with `subscription_id` set on the
/// backfilled rows). Built with raw `mo:core/Map` ops: moc rejects a
/// migration that pulls in the stateful `class Api()` helpers.
///
/// The subscription row and transition entry are **frozen** here as
/// `V1Subscription` / `V1Transition`, at the state set this step knew (no
/// `#Deleting`): `20260918_000000_ManagedLifecycle` consumes them as its
/// input. Same convention as `Init.V1Engine`.

import Int "mo:core/Int";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Option "mo:core/Option";
import Text "mo:core/Text";
import Time "mo:core/Time";

import Init "20260101_000000_Init";
import Log "../Log";
import Subscriptions "../Subscriptions";
import Types "../Types";

module {

	// The engine store as produced by the `Init` migration (v1 shape, no
	// `subscription_id`). The input must match what was actually stored;
	// the output adds `subscription_id`.

	/// The engine record this migration produces (v1 + `subscription_id`).
	/// **Frozen** — like `Init.V1Engine`, later migrations import it as
	/// their `engines` input type; never retype it to the evolving
	/// `Types.Engine`/`Engines.Store` aliases.
	public type V2Engine = {
		id : Types.EngineId;
		owner : Principal;
		subnet_id : ?Principal;
		node_ids : [Principal];
		created_at : Types.Timestamp;
		deleted_at : ?Types.Timestamp;
		subscription_id : ?Types.SubscriptionId;
	};
	public type V2EngineStore = Map.Map<Types.EngineId, V2Engine>;

	/// The subscription state, row, and transition entry as this migration
	/// wrote them. **Frozen** — later migrations import them as their
	/// `subscriptions` / `transitionLog` input types; never retype them to
	/// the evolving `Types.*`, `Subscriptions.Store` or `Log.Store` aliases.
	public type V1TerminationReason = {
		#Cancelled;
		#Deleted;
	};
	public type V1SubscriptionState = {
		#Pending;
		#ReadyToCreate;
		#Active;
		#Canceling;
		#Frozen;
		#Terminated : { reason : V1TerminationReason; at : Types.Timestamp };
	};
	public type V1Subscription = {
		id : Types.SubscriptionId;
		engine_id : Types.EngineId;
		state : V1SubscriptionState;
		state_since : Types.Timestamp;
		created_at : Types.Timestamp;
	};
	public type V1SubscriptionStore = Map.Map<Types.SubscriptionId, V1Subscription>;
	public type V1TransitionReason = {
		#PaymentReceived;
		#RenewalFailed;
		#UserCanceled;
		#TimerExpiry;
		#FreezeDeadline;
		#AdminOverride;
		#Backfill;
		#Created;
	};
	public type V1Transition = {
		seq : Nat64;
		at : Types.Timestamp;
		from : ?V1SubscriptionState;
		to : V1SubscriptionState;
		reason : V1TransitionReason;
		caller : Principal;
		note : ?Text;
	};
	public type V1LogStore = {
		entries : Map.Map<Log.Key, V1Transition>;
		nextSeq : Map.Map<Types.SubscriptionId, Nat64>;
		archivedBefore : Map.Map<Types.SubscriptionId, Nat64>;
	};

	public func migration(old : { var engines : Init.V1EngineStore }) : {
		var engines : V2EngineStore;
		var subscriptions : V1SubscriptionStore;
		var subscriptionsByEngine : Subscriptions.ByEngine;
		var transitionLog : V1LogStore;
		var nextSubscriptionId : Types.SubscriptionId;
	} {
		let now = Int.toInt64(Time.now());

		// Rebuild the engines store with the v2 `Engine` shape,
		// carrying every old field and adding `subscription_id`.
		let engines = Map.empty<Types.EngineId, V2Engine>();
		for ((id, e) in Map.entries(old.engines)) {
			Map.add(
				engines,
				Text.compare,
				id,
				{
					id = e.id;
					owner = e.owner;
					subnet_id = e.subnet_id;
					node_ids = e.node_ids;
					created_at = e.created_at;
					deleted_at = e.deleted_at;
					subscription_id = null;
				}
			);
		};
		let subscriptions = Map.empty<Types.SubscriptionId, V1Subscription>();
		let subscriptionsByEngine = Map.empty<Types.EngineId, Types.SubscriptionId>();
		let logEntries = Map.empty<Log.Key, V1Transition>();
		let nextSeq = Map.empty<Types.SubscriptionId, Nat64>();

		var nextId : Types.SubscriptionId = 0;

		// Snapshot first — we mutate `engines` in the loop.
		for (engine in Iter.toArray(Map.values(engines)).vals()) {
			if (Option.isNull(engine.deleted_at)) {
				let id = nextId;
				nextId += 1;

				let sub : V1Subscription = {
					id;
					engine_id = engine.id;
					state = #Active;
					state_since = now;
					created_at = now;
				};
				Map.add(subscriptions, Nat.compare, id, sub);
				Map.add(subscriptionsByEngine, Text.compare, engine.id, id);

				let entry : V1Transition = {
					seq = 0;
					at = now;
					from = null;
					to = #Active;
					reason = #Backfill;
					caller = engine.owner;
					note = null;
				};
				Map.add(logEntries, Log.compareKey, (id, 0 : Nat64), entry);
				Map.add(nextSeq, Nat.compare, id, 1 : Nat64);

				// Link the engine to its new subscription.
				Map.add(engines, Text.compare, engine.id, { engine with subscription_id = ?id });
			};
		};

		{
			var engines = engines;
			var subscriptions = subscriptions;
			var subscriptionsByEngine = subscriptionsByEngine;
			var transitionLog = {
				entries = logEntries;
				nextSeq;
				archivedBefore = Map.empty<Types.SubscriptionId, Nat64>();
			};
			var nextSubscriptionId = nextId;
		};
	};
};
