/// Migration 12 — a proxy relays for the canisters on its engine's subnet.
///
/// A proxy was told its callers' canister-ID ranges, which only the backend
/// could read off the registry's routing table, so only a platform admin could
/// make one. It is told its engine's subnet now and asks the NNS registry
/// where each caller is, so an engine's owner can make one too. Every proxy's
/// `allowed_ranges` gives way to `caller_subnet`: its engine's subnet when the
/// proxy draws from that engine's current subscription — the rule
/// `reachesProxy` keeps an engine's users to — and `null` otherwise, for a
/// proxy left from an earlier engine under the id. A proxy keeps relaying for
/// the ranges it was installed with until `upgradeProxies` installs it again,
/// with the subnet.
///
/// Also adds `proxySubnet`, `null`: the cycles minting canister places new
/// proxies until a platform admin names a subnet (`setProxySubnet`).
///
/// Reads the proxies at `Proxies.V1EngineProxy` and writes them at
/// `V2EngineProxy`, frozen here, for a later step changing them to read. Reads
/// the engines at the shape they have had since `AllInOne`, frozen here as
/// `V4Engine`, and the subscription index, and carries both through unchanged.

import Map "mo:core/Map";
import Text "mo:core/Text";

import ProxiesMigration "20261005_000000_Proxies";

module {
	public type V4Engine = {
		id : Text;
		owner : Principal;
		subnet_id : ?Principal;
		node_ids : [Principal];
		created_at : Int64;
		deleted_at : ?Int64;
		subscription_id : ?Nat;
		engine_operator_id : ?Principal;
		all_in_one : ?Bool;
	};

	public type V2EngineProxy = {
		engine_id : Text;
		proxy_id : Text;
		subscription_id : Nat;
		state : ProxiesMigration.V1ProxyState;
		initial_cycles : Nat;
		allowance : Nat;
		low_threshold : Nat;
		top_up_amount : Nat;
		caller_subnet : ?Principal;
		subnet_id : ?Principal;
		hour_started_at : ?Int64;
		sent_this_hour : Nat;
		drawn : Nat;
		created_by : Principal;
		created_at : Int64;
	};

	/// Engine → proxy id → proxy.
	public type V2Store = Map.Map<Text, Map.Map<Text, V2EngineProxy>>;

	/// The subnet whose canisters `proxy` relays for: its engine's, while the
	/// proxy draws from that engine's current subscription.
	public func callerSubnetOf(
		proxy : ProxiesMigration.V1EngineProxy,
		engines : Map.Map<Text, V4Engine>,
		subscriptionsByEngine : Map.Map<Text, Nat>
	) : ?Principal {
		if (Map.get(subscriptionsByEngine, Text.compare, proxy.engine_id) != ?proxy.subscription_id) return null;
		switch (Map.get(engines, Text.compare, proxy.engine_id)) {
			case (?engine) engine.subnet_id;
			case null null;
		};
	};

	public func migration(
		old : {
			var proxies : ProxiesMigration.V1Store;
			var engines : Map.Map<Text, V4Engine>;
			var subscriptionsByEngine : Map.Map<Text, Nat>;
		}
	) : {
		var proxies : V2Store;
		var engines : Map.Map<Text, V4Engine>;
		var subscriptionsByEngine : Map.Map<Text, Nat>;
		var proxySubnet : ?Principal;
	} {
		let proxies = Map.empty<Text, Map.Map<Text, V2EngineProxy>>();
		for ((engineId, ofEngine) in Map.entries(old.proxies)) {
			let moved = Map.empty<Text, V2EngineProxy>();
			for ((proxyId, p) in Map.entries(ofEngine)) {
				Map.add(
					moved,
					Text.compare,
					proxyId,
					{
						engine_id = p.engine_id;
						proxy_id = p.proxy_id;
						subscription_id = p.subscription_id;
						state = p.state;
						initial_cycles = p.initial_cycles;
						allowance = p.allowance;
						low_threshold = p.low_threshold;
						top_up_amount = p.top_up_amount;
						caller_subnet = callerSubnetOf(p, old.engines, old.subscriptionsByEngine);
						subnet_id = p.subnet_id;
						hour_started_at = p.hour_started_at;
						sent_this_hour = p.sent_this_hour;
						drawn = p.drawn;
						created_by = p.created_by;
						created_at = p.created_at;
					}
				);
			};
			Map.add(proxies, Text.compare, engineId, moved);
		};
		{
			var proxies = proxies;
			var engines = old.engines;
			var subscriptionsByEngine = old.subscriptionsByEngine;
			var proxySubnet = null;
		};
	};
};
