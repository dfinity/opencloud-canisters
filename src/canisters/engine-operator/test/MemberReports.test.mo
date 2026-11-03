/// Pins the member-report bookkeeping (`MemberReports.mo`) and how the
/// operator reads the engine canister's answers (`EngineCanister.mo`): a
/// roster change arms one report, not one per change; a failure keeps the last
/// success; the report is every member, whatever its role; and the operator
/// keeps an engine id only from an engine that records it as its operator.
/// Driven by the backend integration test
/// `engine_operator_member_reports_tests` through `moc -r`; not part of the
/// canister build.

import Debug "mo:core/Debug";
import Principal "mo:core/Principal";

import EngineCanister "../src/EngineCanister";
import MemberReports "../src/MemberReports";

let operator = Principal.fromText("aaaaa-aa");
let other = Principal.fromText("2vxsx-fae");
let subnet = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");
let owner = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
let admin = Principal.fromText("r7inp-6aaaa-aaaaa-aaabq-cai");
let developer = Principal.fromText("rkp4c-7iaaa-aaaaa-aaaca-cai");

// A roster change arms a report; more changes before it starts ride on it,
// since it reads the roster when it runs. Once it starts, the next change
// arms another.
do {
	let state = MemberReports.initState();
	assert MemberReports.arm(state);
	assert not MemberReports.arm(state);
	assert not MemberReports.arm(state);
	MemberReports.start(state);
	assert MemberReports.arm(state);
};

// A success records when and clears the last failure; a failure keeps the
// last success, which the engine canister still holds.
do {
	let state = MemberReports.initState();
	assert state.reportedAt == null and state.lastError == null;
	MemberReports.failed(state, "no engine canister recorded");
	assert state.reportedAt == null;
	assert state.lastError == ?"no engine canister recorded";
	MemberReports.succeeded(state, 42);
	assert state.reportedAt == ?42 and state.lastError == null;
	MemberReports.failed(state, "the engine canister did not take the report");
	assert state.reportedAt == ?42;
	assert state.lastError == ?"the engine canister did not take the report";
};

// Every member is reported, whatever its role.
assert MemberReports.principals([
	{ principal_id = owner; role = #EngineOwner },
	{ principal_id = operator; role = #PlatformAdmin },
	{ principal_id = admin; role = #EngineAdmin },
	{ principal_id = developer; role = #EngineDeveloper }
]) == [owner, operator, admin, developer];
assert MemberReports.principals([]) == [];

// The engine id is kept only from an engine that records this operator.
assert EngineCanister.engineIdOf(#ok({ id = "e1"; engine_operator_id = ?operator }), subnet, operator) == #ok("e1");
switch (EngineCanister.engineIdOf(#ok({ id = "e1"; engine_operator_id = ?other }), subnet, operator)) {
	case (#err(reason)) assert reason == "engine e1 on subnet " # Principal.toText(subnet) # " does not record this canister as its operator";
	case (#ok(_)) assert false;
};
switch (EngineCanister.engineIdOf(#ok({ id = "e1"; engine_operator_id = null }), subnet, operator)) {
	case (#err(_)) ();
	case (#ok(_)) assert false;
};
switch (EngineCanister.engineIdOf(#err(?#NotFound), subnet, operator)) {
	case (#err(reason)) assert reason == "the engine canister would not name the engine on subnet " # Principal.toText(subnet) # ": not found";
	case (#ok(_)) assert false;
};

// A refusal is named; one the operator does not know still reads as one.
assert EngineCanister.errorText(?#Unauthorized) == "unauthorized";
assert EngineCanister.errorText(?#BadRequest("no such engine")) == "bad request: no such engine";
assert EngineCanister.errorText(?#Internal("boom")) == "internal: boom";
assert EngineCanister.errorText(null) == "refused";

Debug.print("MEMBER REPORTS OK");
