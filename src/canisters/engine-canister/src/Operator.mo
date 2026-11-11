/// Typed actor reference for a per-engine **engine-operator** canister
/// (`src/canisters/engine-operator/`), mirroring the methods this canister
/// calls.
///
/// Unlike `Controller.mo` — one shell for the whole platform, configured once
/// — an operator is per engine: its id lives on the engine row
/// (`Engine.engine_operator_id`), so there is no `require`-style accessor to
/// wire in. Callers resolve the engine, then `at(id)`.
///
/// `getHttpGatewayConfig` and `getRole` are declared `shared` (update-flavoured)
/// here even though the operator declares them `query`: that is how an inter-canister
/// call reaches it. Motoko emits an update entry point for a query function as
/// well, so the call simply executes replicated. A composite query would keep
/// it non-replicated but cannot be used — composite queries may not cross
/// subnets, and the operator lives on the engine's OWN subnet while this
/// canister does not.
///
/// Only the fields consumed are declared. Candid matches record fields by
/// name, so the operator's `dns_api_urls` — which the DNS load balancer does
/// not need — is simply dropped on decode.

import Principal "mo:core/Principal";

module {

	/// Mirror of the operator's `Error`. The payload-carrying cases are
	/// declared so a rejection can be reported verbatim.
	public type OperatorError = {
		#Unauthorized;
		#NotFound;
		#BadRequest : Text;
		#Internal : Text;
	};

	public type GetHttpGatewayConfigResult = {
		base_domains : ?[Text];
		dns_api_key : ?Text;
	};

	public type GetHttpGatewayConfigResponse = {
		#ok : GetHttpGatewayConfigResult;
		#err : OperatorError;
	};

	/// Mirror of the operator's `Role`: the team it keeps.
	public type Role = {
		#PlatformAdmin;
		#EngineOwner;
		#EngineAdmin;
		#EngineDeveloper;
	};

	public type GetRoleArgs = { principal_id : ?Principal };

	public type RoleResult = { role : ?Role };

	/// Mirror of the operator's `EnrollMemberArgs` (`engine-operator.did`).
	public type EnrollMemberArgs = {
		owner : ?Principal;
		principal_id : ?Principal;
	};

	/// Mirror of the operator's `UnitResult` (`{ #ok : (); #err : Error }`).
	public type UnitResponse = {
		#ok : ();
		#err : OperatorError;
	};

	/// Whether the operator's answer lets its holder rename the engine: its
	/// owner or one of its admins, as the console means them. Its developers
	/// may not, and its `#PlatformAdmin` (the backend) renames as this
	/// canister's platform admin instead.
	public func mayRename(role : ?Role) : Bool {
		switch (role) {
			case (?#EngineOwner or ?#EngineAdmin) true;
			case _ false;
		};
	};

	/// Bounded-wait timeout, in seconds, for calls to an operator.
	///
	/// Load-bearing, not a nicety: an operator lives on the engine's
	/// **CloudEngine** subnet, and such subnets reject unbounded-wait
	/// inbound calls outright ("Unbounded-wait calls and calls with cycles are
	/// not allowed to CloudEngine subnets"). So every call here must be
	/// `await (with timeout = CALL_TIMEOUT_SECONDS) …`. Matches the operator's
	/// own `Registry.CALL_TIMEOUT_SECONDS`.
	public let CALL_TIMEOUT_SECONDS : Nat32 = 30;

	public type Operator = actor {
		getHttpGatewayConfig : () -> async GetHttpGatewayConfigResponse;
		getRole : GetRoleArgs -> async RoleResult;
		enrollDeveloperFromRegistry : EnrollMemberArgs -> async UnitResponse;
	};

	public func at(id : Principal) : Operator = actor (Principal.toText(id));

	/// A human-readable form of an operator rejection, for folding into this
	/// canister's own error text. `#Unauthorized` is the one worth naming
	/// precisely: it almost always means the operator has not been told who
	/// the engine-canister is (see its `setEngineCanister`).
	public func errorText(e : OperatorError) : Text {
		switch (e) {
			case (#Unauthorized) "operator refused the call; is the engine-canister recorded on it (setEngineCanister)?";
			case (#NotFound) "operator reported not found";
			case (#BadRequest msg) "operator rejected the call: " # msg;
			case (#Internal msg) "operator failed internally: " # msg;
		};
	};
};
