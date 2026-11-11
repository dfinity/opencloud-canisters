/// Pins which engines the operator pass takes up and which creations it
/// forgets: with a wasm uploaded, a live `#Active` engine on a subnet with no
/// operator, or with one this canister created and has not yet made a subnet
/// admin; never an engine whose operator was recorded some other way, which
/// also makes a creation for it forgotten; an engine with no operator waits
/// out a grace from the first time it is found due; and an engine whose
/// create failed waits, longer after each failure. Also pins the install
/// arguments, which name the engine and carry the inference settings, which
/// inference settings the operator takes, and reading a subnet's admins off
/// its registry record. Driven by the backend integration test
/// `engine_canister_operators_rules_tests` through `moc -r`; not part of the
/// canister build.

import Debug "mo:core/Debug";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import Acl "../src/Acl";
import Controller "../src/Controller";
import Engines "../src/Engines";
import Log "../src/Log";
import Members "../src/Members";
import Metadata "../src/Metadata";
import NameSlugIndex "../src/NameSlugIndex";
import Operators "../src/Operators";
import Registry "../src/Registry";
import Subscriptions "../src/Subscriptions";
import Types "../src/Types";

let owner = Principal.fromText("2vxsx-fae");
let subnet = Principal.fromText("aaaaa-aa");
let operator = Principal.fromText("rwlgt-iiaaa-aaaaa-aaaaa-cai");

var wasm : ?Operators.Wasm = null;
var clock : Int = 0;
let creations = Map.empty<Types.EngineId, Operators.Creation>();
let creation : Operators.Creation = { canister_id = operator; platform_admin = owner };
let acl = Acl.Service(Map.empty<Types.EngineId, Acl.EngineAcl>());
let engines = Engines.Service(
	Map.empty<Types.EngineId, Types.Engine>(),
	acl,
	Metadata.Service(Map.empty<Types.EngineId, Types.Metadata>()),
	NameSlugIndex.Service(Map.empty<NameSlugIndex.Key, Types.EngineId>()),
	Members.Service(Members.empty())
);
var nextId = 1;
let subscriptions = Subscriptions.Service(
	Map.empty<Types.SubscriptionId, Types.Subscription>(),
	Map.empty<Types.EngineId, Types.SubscriptionId>(),
	Log.Service({
		entries = Map.empty<Log.Key, Types.Transition>();
		nextSeq = Map.empty<Types.SubscriptionId, Nat64>();
		archivedBefore = Map.empty<Types.SubscriptionId, Nat64>();
	}),
	func() : Types.SubscriptionId { let id = nextId; nextId += 1; id }
);
let operators = Operators.Service(
	creations,
	engines,
	acl,
	subscriptions,
	{
		controller = func() : Types.Result<Controller.Shell> = #err(#ControllerError("no controller here"));
		wasm = func() : ?Operators.Wasm = wasm;
		inference = func() : Operators.Inference = { iig_canister = null; providers = [] };
		self = func() : Principal = owner;
		now = func() : Int = clock;
	}
);

func seed(id : Types.EngineId, state : ?Types.SubscriptionState, onSubnet : Bool) {
	let args : Types.CreateEngineArgs = {
		id;
		metadata = { name = id; slug = id };
		node_ids = [];
		replica_version = "";
		extra_subnet_admins = [];
		resource_limits = null;
	};
	switch (engines.persistNew(owner, args)) {
		case (#ok _) ();
		case (#err e) Runtime.trap("seed refused: " # debug_show (e));
	};
	if (onSubnet) ignore engines.stampSubnet(id, subnet);
	switch (state) {
		case (?s) ignore engines.linkSubscription(id, subscriptions.mint(id, s, owner, 1));
		case null ();
	};
};

seed("active", ?#Active, true);
seed("created", ?#Active, true);
seed("deleted", ?#Active, true);
seed("frozen", ?#Frozen, true);
seed("pending", ?#Pending, false);
seed("recorded", ?#Active, true);
seed("unbuilt", ?#Active, false);
seed("unbilled", null, true);
ignore engines.setEngineOperator("created", operator);
Map.add(creations, Text.compare, "created", creation);
ignore engines.softDelete("deleted");
ignore engines.setEngineOperator("recorded", operator);

// Nothing is due before a wasm is uploaded.
assert operators.due() == [];

// Then the one whose operator this canister created but has not yet made a
// subnet admin, at once: its create reached the subnet. The engine with no
// operator once the grace from the first time it was found due is over: its
// subnet may not be routable yet. Not one deleted, halted, not yet built or
// not billed, nor one whose operator was recorded some other way.
wasm := ?{ wasm = "\00asm"; platform_admin = owner };
assert operators.due() == ["created"];
clock += Operators.NEW_ENGINE_GRACE_NS - 1;
assert operators.due() == ["created"];
clock += 1;
assert operators.due() == ["active", "created"];

// A creation for an engine deleted or gone is forgotten; a live one is kept.
Map.add(creations, Text.compare, "deleted", creation);
Map.add(creations, Text.compare, "gone", creation);
operators.forgetGone();
assert Iter.toArray(Map.keys(creations)) == ["created"];

// Recording the operator the creation made keeps it; recording another one
// forgets it, and the engine is no longer due.
operators.recorded("created", operator);
assert Iter.toArray(Map.keys(creations)) == ["created"];
let other = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
ignore engines.setEngineOperator("created", other);
operators.recorded("created", other);
assert Iter.toArray(Map.keys(creations)) == [];
assert operators.due() == ["active"];

// A failed create holds the engine off for a while, and twice as long after
// the next failure.
operators.createFailed("active");
assert operators.due() == [];
clock += Operators.FIRST_CREATE_BACKOFF_NS;
assert operators.due() == ["active"];
operators.createFailed("active");
clock += Operators.FIRST_CREATE_BACKOFF_NS;
assert operators.due() == [];
clock += Operators.FIRST_CREATE_BACKOFF_NS;
assert operators.due() == ["active"];

// An engine replaced under the same id starts without the old one's backoff,
// and waits for its own subnet.
operators.createFailed("active");
assert operators.due() == [];
operators.forget("active");
assert operators.due() == [];
clock += Operators.NEW_ENGINE_GRACE_NS;
assert operators.due() == ["active"];

// A subnet record's admins are its `subnet_admins` (field 31), each a
// `PrincipalId` message; the fields around them are skipped.
let subnetRecord : Blob = "\10\07\fa\01\03\0a\01\04\fa\01\0c\0a\0a\00\00\00\00\00\00\00\00\01\01\18\01";
switch (Registry.decodeSubnetAdmins(subnetRecord)) {
	case (#ok admins) assert admins == [owner, operator];
	case (#err e) Runtime.trap("decode refused: " # Registry.failureText(e));
};
switch (Registry.decodeSubnetAdmins("\fa\01\02\0a")) {
	case (#ok _) Runtime.trap("a truncated admin decoded");
	case (#err _) ();
};

// Inference settings the operator takes, or it would trap its install.
assert Operators.isProviderBaseUrl("https://iig.example");
assert Operators.isProviderBaseUrl("https://34-65-228-41.sslip.io/v1");
assert Operators.isProviderBaseUrl("https://iig.example:8443/openai/v1/");
let notBaseUrls = ["http://iig.example", "https://", "https:///", "https://iig.example//", "https://iig.example/v1//", "https://iig.example//v1", "https://iig.example/?x=1", "https://iig.example#frag", "https://user@iig.example", "iig.example"];
for (url in notBaseUrls.vals()) {
	if (Operators.isProviderBaseUrl(url)) Runtime.trap("not a base URL, yet passed: " # url);
};
assert Operators.isProviderId("iig");
assert Operators.isProviderId("caffeine-2");
for (id in ["", "-iig", "IIG", "iig_v1", "a-very-long-provider-id-past-32-chars"].vals()) {
	if (Operators.isProviderId(id)) Runtime.trap("not a provider id, yet passed: " # id);
};
assert Operators.isProviderName("IIG");
assert Operators.isProviderName("Internet Intelligence Gateway");
for (name in ["", "   ", "a name that is far too long to show anywhere in a provider list, sorry"].vals()) {
	if (Operators.isProviderName(name)) Runtime.trap("not a provider name, yet passed: " # name);
};
assert Operators.isProviderModel("class/default");
assert Operators.isProviderModel("router");
for (model in ["", "   ", "a model id that is far too long to be one, by any provider's naming rules"].vals()) {
	if (Operators.isProviderModel(model)) Runtime.trap("not a model, yet passed: " # model);
};
let iig = {
	id = "iig";
	name = "IIG";
	base_url = "https://iig.example/v1";
	default_model = ?"class/default";
};
assert Operators.inferenceError({ iig_canister = null; providers = [iig] }) == null;
assert Operators.inferenceError({ iig_canister = null; providers = [iig, iig] }) != null;
assert Operators.inferenceError({ iig_canister = null; providers = [{ iig with name = "" }] }) != null;
assert Operators.inferenceError({
	iig_canister = null;
	providers = [{ iig with base_url = "http://iig.example" }];
}) != null;
// A default model is optional, and a bad one is refused.
assert Operators.inferenceError({
	iig_canister = null;
	providers = [{ iig with default_model = null }];
}) == null;
assert Operators.inferenceError({
	iig_canister = null;
	providers = [{ iig with default_model = ?"" }];
}) != null;

// An operator is installed knowing its engine, so its first member report
// needs no subnet lookup, with the owner, the uploader, this canister and the
// inference settings.
let installer = Principal.fromText("2ibo7-dia");
let installedId = "active";
let installed : Operators.OperatorInitArgs = {
	engine_owner = ?owner;
	platform_admin = ?installer;
	engine_canister = ?subnet;
	engine_id = ?installedId;
	iig_canister = ?installer;
	inference_providers = ?[iig];
};
assert Operators.initArgs(installedId, owner, installer, subnet, { iig_canister = ?installer; providers = [iig] }) == installed;

Debug.print("ENGINE CANISTER OPERATORS OK");
