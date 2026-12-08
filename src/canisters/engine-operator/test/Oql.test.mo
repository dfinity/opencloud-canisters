/// Pins the OQL surface (`Oql.mo`): who reads which entity, and that each
/// entity's rows are the operator's reads reshaped, edges included. A denied
/// `execute` traps, which the interpreter cannot catch: the backend
/// integration test `engine_operator_oql_tests` covers it on a real install,
/// and drives this file through `moc -r`. Not part of the canister build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import OqlTypes "mo:caffeineai-oql/Types";

import Oql "../src/Oql";
import Types "../src/Types";

let owner = Principal.fromBlob("\01\01");
let admin = Principal.fromBlob("\01\02");
let platform = Principal.fromBlob("\01\03");
let shop = Principal.fromBlob("\02\01");
let broken = Principal.fromBlob("\02\02");
let vault = Principal.fromBlob("\02\03");
let subnet = Principal.fromBlob("\03\01");
let node1 = Principal.fromBlob("\03\02");
let node2 = Principal.fromBlob("\03\03");

func proposal(id : Nat, proposer : Principal, status : Types.ProposalStatus, ballots : [Types.BallotView]) : Types.ProposalView = {
	id = ?id;
	proposer = ?proposer;
	kind = ?"DeleteCanisters";
	summary = ?("proposal " # debug_show (id));
	action = null;
	policy = null;
	status = ?status;
	created_at_ns = ?(id * 10);
	deadline_ns = ?(id * 10 + 5);
	decided_at_ns = if (status == #open) null else ?(id * 10 + 1);
	approvals = ?ballots.size();
	rejects = ?0;
	ballots = ?ballots;
	my_ballot = null;
	failure_reason = null;
};

let registry = Oql.registry({
	members = func() = [
		{ principal_id = owner; role = #EngineOwner },
		{ principal_id = admin; role = #EngineAdmin },
		{ principal_id = platform; role = #PlatformAdmin }
	];
	canisters = func() = [
		{
			canister_id = ?shop;
			domains = ?[
				{ domain = ?"shop.example.com"; source = ?#owner },
				{ domain = ?"shop.eng.opencloud.org"; source = ?#platform }
			];
			domain_files = ?{ status = ?#synced; written_at = ?5; checked_at = ?6; current = ?true };
			login = ?{ canister_id = ?vault; state = ?#confirmed };
			sign_in_canister = ?false;
			config = null;
		},
		{
			canister_id = ?broken;
			domains = ?[];
			domain_files = ?{
				status = ?#failed("no certified assets");
				written_at = null;
				checked_at = ?7;
				current = ?false;
			};
			login = null;
			sign_in_canister = ?true;
			config = null;
		}
	];
	protectedCanisters = func() = [broken, vault];
	customDomains = func() = ["eng.opencloud.org"];
	baseDomains = func() = ["eng.example.net"];
	nodes = func() = {
		subnet_id = ?subnet;
		node_ids = ?[node1, node2];
		last_success_at = ?1;
		last_error = null;
	};
	proposals = func() = [
		proposal(1, admin, #open, [{ voter = owner; ballot = #approve }]),
		proposal(2, owner, #executed, [])
	];
	inferenceProviders = func() = [{
		id = ?"iig";
		name = ?"IIG";
		base_url = ?"https://iig.example/v1";
		enabled = ?true;
		ready = ?false;
	}];
});

let member = Oql.access(true);
let outsider = Oql.access(false);

type Row = [{ name : Text; value : OqlTypes.Value }];

func rows(json : Text, a : Oql.Access) : [Row] = Oql.execute(registry, json, a).rows;

func cell(row : Row, name : Text) : OqlTypes.Value {
	switch (Array.find<{ name : Text; value : OqlTypes.Value }>(row, func(c) = c.name == name)) {
		case (?c) c.value;
		case null Runtime.trap("no cell " # name);
	};
};

func text(p : Principal) : OqlTypes.Value = #text(Principal.toText(p));

func lists(schema : Text, entity : Text) : Bool = Text.contains(schema, #text("{\"name\":\"" # entity # "\","));

// --- who reads what ---------------------------------------------------------

let all = Oql.schema(registry, member);
for (e in ["member", "canister", "canister_domain", "base_domain", "proposal", "ballot", "custom_domain", "node", "inference_provider"].values()) {
	assert lists(all, e);
};
assert Text.contains(all, #text("{\"edge\":{\"to\":\"member\"}}"));
assert Text.contains(all, #text("{\"edge\":{\"to\":\"canister\"}}"));
assert Text.contains(all, #text("{\"edge\":{\"to\":\"proposal\"}}"));

// A non-member sees the public entities only, as their read methods allow.
let open = Oql.schema(registry, outsider);
for (e in ["custom_domain", "node", "inference_provider"].values()) {
	assert lists(open, e);
};
for (e in ["member", "canister", "canister_domain", "base_domain", "proposal", "ballot"].values()) {
	assert not lists(open, e);
};
assert rows("{\"start\":\"node\"}", outsider).size() == 2;
assert rows("{\"start\":\"custom_domain\"}", outsider).size() == 1;
assert rows("{\"start\":\"inference_provider\"}", outsider).size() == 1;

// --- rows ---------------------------------------------------------------------

let owners = rows("{\"start\":\"member\",\"where\":{\"eq\":{\"field\":\"role\",\"value\":\"EngineOwner\"}}}", member);
assert owners.size() == 1;
assert cell(owners[0], "principal_id") == text(owner);

// A protected canister the registry does not hold is a row too, without
// domain files.
let guarded = rows("{\"start\":\"canister\",\"where\":{\"eq\":{\"field\":\"protected\",\"value\":true}},\"orderBy\":[{\"field\":\"canister_id\",\"dir\":\"asc\"}]}", member);
assert guarded.size() == 2;
let vaultRow = switch (Array.find<Row>(guarded, func(r) = cell(r, "canister_id") == text(vault))) {
	case (?r) r;
	case null Runtime.trap("vault is protected");
};
assert cell(vaultRow, "domain_files") == #null_;
let failed = rows("{\"start\":\"canister\",\"where\":{\"eq\":{\"field\":\"domain_files\",\"value\":\"failed\"}}}", member);
assert failed.size() == 1;
assert cell(failed[0], "canister_id") == text(broken);
assert cell(failed[0], "domain_files_error") == #text("no certified assets");
// The canister an app signs in through, and whether its list takes the app.
let linked = rows("{\"start\":\"canister\",\"where\":{\"eq\":{\"field\":\"login_state\",\"value\":\"confirmed\"}}}", member);
assert linked.size() == 1;
assert cell(linked[0], "canister_id") == text(shop);
assert cell(linked[0], "login_canister") == text(vault);
let synced = rows("{\"start\":\"canister\",\"where\":{\"eq\":{\"field\":\"domain_files\",\"value\":\"synced\"}}}", member);
assert cell(synced[0], "protected") == #bool(false);
assert cell(synced[0], "domain_files_written_at") == #int(5);

// Edges: a canister's domains with the canister's own columns, a ballot with
// its voter's role and its proposal's status.
let shopDomains = rows("{\"start\":\"canister_domain\",\"where\":{\"eq\":{\"field\":\"source\",\"value\":\"owner\"}},\"select\":[\"domain\",\"canister_id.domain_files\"]}", member);
assert shopDomains.size() == 1;
assert cell(shopDomains[0], "domain") == #text("shop.example.com");
assert cell(shopDomains[0], "canister_id.domain_files") == #text("synced");

let votes = rows("{\"start\":\"ballot\",\"select\":[\"ballot\",\"voter.role\",\"proposal_id.status\"]}", member);
assert votes.size() == 1;
assert cell(votes[0], "ballot") == #text("approve");
assert cell(votes[0], "voter.role") == #text("EngineOwner");
assert cell(votes[0], "proposal_id.status") == #text("open");

let byAdmins = rows("{\"start\":\"proposal\",\"where\":{\"eq\":{\"field\":\"proposer.role\",\"value\":\"EngineAdmin\"}}}", member);
assert byAdmins.size() == 1;
assert cell(byAdmins[0], "id") == #nat(1);
assert cell(byAdmins[0], "decided_at_ns") == #null_;

let settled = rows("{\"start\":\"proposal\",\"where\":{\"ne\":{\"field\":\"status\",\"value\":\"open\"}},\"aggregate\":[{\"fn\":\"count\",\"as\":\"n\"}]}", member);
assert cell(settled[0], "n") == #nat(1);

let nodeRows = rows("{\"start\":\"node\"}", member);
assert cell(nodeRows[0], "subnet_id") == text(subnet);

assert cell(rows("{\"start\":\"base_domain\"}", member)[0], "domain") == #text("eng.example.net");

Debug.print("OQL OK");
