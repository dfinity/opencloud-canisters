/// The engine canister as the operator calls it: where it learns which engine
/// it serves (`getEngineBySubnet`, when its install did not say) and where it
/// reports the engine's members (`reportMembers`), so the engine canister can
/// list the engine for every member without asking each operator.
///
/// Only the fields read are declared; candid skips the rest of a record, so
/// this stays decodable as the engine canister grows. Errors are declared
/// `opt`, so a tag added on the engine canister decodes as `null` rather than
/// failing the call.
///
/// `getEngineBySubnet` is a query on the engine canister. It is declared
/// `shared` here because an inter-canister call reaches a query as an update,
/// and a composite query could not cross from this subnet to the engine
/// canister's anyway.

import Principal "mo:core/Principal";

module {

	/// The engine canister's `EngineId`.
	public type EngineId = Text;

	/// The refusals the operator names. Any other decodes as `null`.
	public type EngineError = {
		#NotFound;
		#Unauthorized;
		#BadRequest : Text;
		#Internal : Text;
	};

	/// The part of an engine record the operator reads.
	public type Engine = {
		id : EngineId;
		engine_operator_id : ?Principal;
	};

	public type EngineResult = {
		#ok : Engine;
		#err : ?EngineError;
	};

	public type ReportMembersArgs = {
		engine_id : EngineId;
		members : [Principal];
	};

	public type UnitResult = {
		#ok;
		#err : ?EngineError;
	};

	public type EngineCanister = actor {
		getEngineBySubnet : shared Principal -> async EngineResult;
		reportMembers : shared ReportMembersArgs -> async UnitResult;
	};

	/// How long the operator waits on the engine canister. Load-bearing: the
	/// engine canister is off this CloudEngine subnet, which rejects
	/// unbounded-wait calls across its boundary, so every call here is
	/// `await (with timeout = CALL_TIMEOUT_SECONDS) …`.
	public let CALL_TIMEOUT_SECONDS : Nat32 = 30;

	public func at(id : Principal) : EngineCanister = actor (Principal.toText(id));

	/// The engine id in a `getEngineBySubnet` answer, if the engine it names
	/// is the one this operator (`selfId`) serves. Another operator recorded
	/// for the engine means this one is not the engine's, and reporting for it
	/// would be refused anyway.
	public func engineIdOf(result : EngineResult, subnetId : Principal, selfId : Principal) : {
		#ok : EngineId;
		#err : Text;
	} {
		switch (result) {
			case (#ok(engine)) {
				if (engine.engine_operator_id == ?selfId) #ok(engine.id) else #err("engine " # engine.id # " on subnet " # Principal.toText(subnetId) # " does not record this canister as its operator");
			};
			case (#err(e)) #err("the engine canister would not name the engine on subnet " # Principal.toText(subnetId) # ": " # errorText(e));
		};
	};

	public func errorText(e : ?EngineError) : Text {
		switch (e) {
			case (?#NotFound) "not found";
			case (?#Unauthorized) "unauthorized";
			case (?#BadRequest(m)) "bad request: " # m;
			case (?#Internal(m)) "internal: " # m;
			case null "refused";
		};
	};
};
