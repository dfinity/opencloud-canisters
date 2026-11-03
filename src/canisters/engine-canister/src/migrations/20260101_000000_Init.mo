/// Migration 0 — initialize every persistent field to its empty value.
///
/// With `--enhanced-migration` the actor declares its stable vars
/// without initializers; their initial values come from this chain. The
/// first migration takes `{}` (no prior state, no access to install
/// args) and produces the empty stores. Install-arg-derived seeding
/// (platform admins, engine controller) happens in the actor body after
/// this runs — see `main.mo`.
///
/// This migration's output types are **frozen** to the v1 schema — the
/// engine record as it existed before subscriptions (`V1Engine`, no
/// `subscription_id`). Later migrations transform v1 → current. Never
/// retype these to the evolving `Types.*`/`Engines.*` aliases: that
/// would rewrite what an already-deployed Init produced and break the
/// upgrade compatibility check. The next migration
/// (`20260714_000000_Subscriptions`) consumes `V1Engine` and produces
/// the current shape.

import Map "mo:core/Map";

import Acl "../Acl";
import Auth "../Auth";
import Metadata "../Metadata";
import NameSlugIndex "../NameSlugIndex";
import Types "../Types";

module {

	/// The engine record as stored by v1 (pre-subscriptions). Frozen —
	/// downstream migrations import this as their `engines` input type.
	public type V1Engine = {
		id : Types.EngineId;
		owner : Principal;
		subnet_id : ?Principal;
		node_ids : [Principal];
		created_at : Types.Timestamp;
		deleted_at : ?Types.Timestamp;
	};
	public type V1EngineStore = Map.Map<Types.EngineId, V1Engine>;

	public func migration(_ : {}) : {
		var engines : V1EngineStore;
		var metadata : Metadata.Store;
		var acls : Acl.Store;
		var nameSlugIndex : NameSlugIndex.Store;
		var platformAdmins : Auth.PlatformAdmins;
		var engineController : ?Principal;
	} {
		{
			var engines = Map.empty<Types.EngineId, V1Engine>();
			var metadata = Map.empty<Types.EngineId, Types.Metadata>();
			var acls = Map.empty<Types.EngineId, Acl.EngineAcl>();
			var nameSlugIndex = Map.empty<NameSlugIndex.Key, Types.EngineId>();
			var platformAdmins = Map.empty<Principal, ()>();
			var engineController = null;
		};
	};
};
