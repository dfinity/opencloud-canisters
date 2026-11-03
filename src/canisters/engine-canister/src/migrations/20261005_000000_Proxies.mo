/// Migration 8 — the proxies engines draw cycles through.
///
/// Two new stable fields, both empty on introduction:
///   * `proxies` — every proxy canister this canister created for an engine,
///     out of the engine's billing account (`Proxies.mo`);
///   * `proxyWasm` — the proxy canister's wasm, which `createProxy` installs.
///     `null` until a platform admin uploads one with `setProxyWasm`, and
///     `createProxy` is refused until then.
///
/// Output-only, so existing state carries through unchanged. The proxy shape
/// is frozen here (`V1EngineProxy`), so a later step changing it has the shape
/// this one wrote to read. It was changed in place once — the approval fields
/// gave way to the hourly top-up count — while the step had reached no
/// environment that was kept.

import Map "mo:core/Map";

module {
	public type V1CanisterIdRange = { start : Principal; end : Principal };

	public type V1ProxyState = {
		#Creating;
		#Created : { canister_id : Principal };
		#Ready : { canister_id : Principal };
	};

	public type V1EngineProxy = {
		engine_id : Text;
		proxy_id : Text;
		subscription_id : Nat;
		state : V1ProxyState;
		initial_cycles : Nat;
		allowance : Nat;
		low_threshold : Nat;
		top_up_amount : Nat;
		allowed_ranges : [V1CanisterIdRange];
		subnet_id : ?Principal;
		hour_started_at : ?Int64;
		sent_this_hour : Nat;
		drawn : Nat;
		created_by : Principal;
		created_at : Int64;
	};

	/// Engine → proxy id → proxy.
	public type V1Store = Map.Map<Text, Map.Map<Text, V1EngineProxy>>;

	public func migration(_ : {}) : {
		var proxies : V1Store;
		var proxyWasm : ?Blob;
	} {
		{
			var proxies = Map.empty();
			var proxyWasm = null;
		};
	};
};
