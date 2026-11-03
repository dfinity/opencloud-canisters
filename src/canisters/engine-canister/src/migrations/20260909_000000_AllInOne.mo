/// Migration 4 — all-in-one node flag.
///
/// Adds `Engine.all_in_one`: whether the engine's nodes run their own
/// `ic-gateway` and terminate TLS for it. Every existing engine row is
/// rewritten carrying its old fields plus a `null` flag — no engine is
/// all-in-one until the platform says so via `setAllInOne`, and `null`
/// reads the same as `?false`.
///
/// Reads `engines` at the v3 shape (post-`EngineOperator`) and re-emits it
/// at the current shape. Built with raw `mo:core/Map` ops: moc rejects a
/// migration that pulls in the stateful `class Api()` helpers.
///
/// The v3 input shape is the **frozen** `EngineOperator.V3Engine` — reusing
/// it (rather than redeclaring) keeps a single source of truth for that
/// step's output shape.

import Map "mo:core/Map";
import Text "mo:core/Text";

import EngineOperator "20260908_000000_EngineOperator";
import Engines "../Engines";
import Types "../Types";

module {

	public func migration(old : { var engines : EngineOperator.V3EngineStore }) : {
		var engines : Engines.Store;
	} {
		let engines = Map.empty<Types.EngineId, Types.Engine>();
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
					engine_operator_id = e.engine_operator_id;
					all_in_one = null;
				}
			);
		};
		{ var engines };
	};
};
