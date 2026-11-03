/// Migration 3 — engine-operator link.
///
/// Adds `Engine.engine_operator_id`: the per-engine engine-operator
/// canister id, recorded by the backend via `setEngineOperator` once the
/// operator is installed on the engine's subnet. Every existing engine
/// row is rewritten carrying its old fields plus a `null`
/// `engine_operator_id` — the backend backfills the real id afterwards.
///
/// Reads `engines` at the v2 shape (post-`Subscriptions`, i.e. with
/// `subscription_id` but no `engine_operator_id`) and re-emits it at the
/// current shape. Built with raw `mo:core/Map` ops: moc rejects a
/// migration that pulls in the stateful `class Api()` helpers.
///
/// The v2 input shape is the **frozen** `Subscriptions.V2Engine` — reusing
/// it (rather than redeclaring) keeps a single source of truth for that
/// step's output shape.

import Map "mo:core/Map";
import Text "mo:core/Text";

import Subscriptions "20260714_000000_Subscriptions";
import Types "../Types";

module {

	/// The engine record this migration produces (v2 + `engine_operator_id`).
	/// **Frozen** — later migrations import it as their `engines` input
	/// type; never retype it to the evolving `Types.Engine` / `Engines.Store`
	/// aliases, which now carry fields this step never wrote.
	public type V3Engine = {
		id : Types.EngineId;
		owner : Principal;
		subnet_id : ?Principal;
		node_ids : [Principal];
		created_at : Types.Timestamp;
		deleted_at : ?Types.Timestamp;
		subscription_id : ?Types.SubscriptionId;
		engine_operator_id : ?Principal;
	};
	public type V3EngineStore = Map.Map<Types.EngineId, V3Engine>;

	public func migration(old : { var engines : Subscriptions.V2EngineStore }) : {
		var engines : V3EngineStore;
	} {
		let engines = Map.empty<Types.EngineId, V3Engine>();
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
					subscription_id = e.subscription_id;
					engine_operator_id = null;
				}
			);
		};
		{ var engines };
	};
};
