/// Pins the provider rules (`Inference.mo`, `Json.mo`, the
/// `InferenceDefaultModel` migration): one provider is on at a time, and a
/// request that names no model gets the provider's default model, when it has
/// one. Driven by the backend integration test
/// `engine_operator_iig_registration_tests` through `moc -r`; not part of the
/// canister build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Text "mo:core/Text";

import Inference "../src/Inference";
import Json "../src/Json";
import Migration "../src/migrations/20261105_000000_InferenceDefaultModel";

func repeat(c : Text, n : Nat) : Text {
	var t = "";
	var i = 0;
	while (i < n) { t #= c; i += 1 };
	t;
};

func config(id : Text, model : ?Text) : {
	id : Text;
	name : Text;
	base_url : Text;
	default_model : ?Text;
} = {
	id;
	name = id;
	base_url = "https://" # id # ".example/v1";
	default_model = model;
};

let iig = config("iig", ?"class/default");
let caffeine = config("caffeine", ?"router");
let other = config("other", ?"gpt-x");

let providers = Map.empty<Text, Inference.Provider>();

func isOn(id : Text) : Bool {
	switch (Inference.get(providers, id)) {
		case (?p) p.enabled;
		case null false;
	};
};

func onId() : ?Text {
	switch (Inference.enabledProvider(providers)) {
		case (?(id, _)) ?id;
		case null null;
	};
};

// --- the default model -------------------------------------------------------

// A model is 1 to 64 characters, not all whitespace.
assert Inference.isValidModel("class/default");
assert Inference.isValidModel("router");
assert Inference.isValidModel(repeat("m", 64));
assert not Inference.isValidModel("");
assert not Inference.isValidModel("   ");
assert not Inference.isValidModel(repeat("m", 65));

// A bad one is refused, and changes nothing.
for (bad in [config("iig", ?""), config("iig", ?"   "), config("iig", ?repeat("m", 65))].vals()) {
	switch (Inference.configure(providers, [bad])) {
		case (#err(message)) assert Text.contains(message, #text "default_model");
		case (#ok) assert false;
	};
};
assert Map.size(providers) == 0;

// A provider without one is valid: its requests go as they are.
assert Inference.configure(providers, [config("iig", null)]) == #ok;
switch (Inference.get(providers, "iig")) {
	case (?p) {
		assert p.defaultModel == "";
		let body = Text.encodeUtf8("{\"messages\":[]}");
		assert Inference.withModel(body, p.defaultModel) == body;
	};
	case null assert false;
};

assert Inference.configure(providers, [iig, caffeine]) == #ok;
switch (Inference.get(providers, "iig")) {
	case (?p) assert p.defaultModel == "class/default";
	case null assert false;
};
switch (Inference.get(providers, "caffeine")) {
	case (?p) assert p.defaultModel == "router";
	case null assert false;
};

// --- one provider on at a time ----------------------------------------------

// Every provider starts off: the owner picks one.
assert onId() == null;

// On turns the one that was on off.
assert Inference.setEnabled(providers, "iig", true);
assert onId() == ?"iig";
assert Inference.setEnabled(providers, "caffeine", true);
assert onId() == ?"caffeine";
assert not isOn("iig");
assert Inference.setEnabled(providers, "iig", true);
assert onId() == ?"iig";
assert not isOn("caffeine");

// Off leaves none on; an unknown provider changes nothing.
assert Inference.setEnabled(providers, "iig", false);
assert onId() == null;
assert not Inference.setEnabled(providers, "openai", true);
assert onId() == null;

// A provider listed again keeps its switch, so none stays on.
assert Inference.configure(providers, [iig, caffeine, other]) == #ok;
assert onId() == null;
assert not isOn("other");

// A provider listed anew starts off, `iig` included, next to a provider that
// is on or alone.
assert Inference.setEnabled(providers, "caffeine", true);
assert Inference.configure(providers, [caffeine]) == #ok;
assert Inference.configure(providers, [iig, caffeine]) == #ok;
assert onId() == ?"caffeine";
assert not isOn("iig");
assert Inference.configure(providers, [caffeine]) == #ok;
assert Inference.configure(providers, [iig]) == #ok;
assert onId() == null;

// --- the headers ------------------------------------------------------------

// The caller's `Content-Length` goes, like its `Authorization`: the body may
// change, so the client measures it. Other headers stay, and `set` comes last.
let auth = { name = "Authorization"; value = "Bearer k" };
assert Inference.withHeaders(
	[
		{ name = "content-length"; value = "2" },
		{ name = "Content-Type"; value = "application/json" },
		{ name = "authorization"; value = "Bearer mine" }
	],
	[auth]
) == [{ name = "Content-Type"; value = "application/json" }, auth];

// --- the model fill ---------------------------------------------------------

func filled(body : Text, model : Text) : ?Text = Text.decodeUtf8(Inference.withModel(Text.encodeUtf8(body), model));

// A JSON object without a model gets it first; the rest stays as written.
assert filled("{\"messages\":[]}", "router") == ?"{\"model\":\"router\",\"messages\":[]}";
assert filled(" \n{ \"messages\" : [ ] }", "class/default") == ?" \n{\"model\":\"class/default\", \"messages\" : [ ] }";
assert filled("{}", "router") == ?"{\"model\":\"router\"}";
assert filled("{ }", "router") == ?"{\"model\":\"router\" }";

// The model is a JSON string, whatever it holds.
assert filled("{}", "a\"b") == ?"{\"model\":\"a\\\"b\"}";

// A body with a model, of any type, is untouched; so is one whose model sits
// in a nested object or array, since that is not the request's model.
assert filled("{\"model\":\"m\",\"messages\":[]}", "router") == ?"{\"model\":\"m\",\"messages\":[]}";
assert filled("{\"messages\":[],\"model\":null}", "router") == ?"{\"messages\":[],\"model\":null}";
assert filled("{\"messages\":[], \"model\" : 1}", "router") == ?"{\"messages\":[], \"model\" : 1}";
assert filled("{\"input\":{\"model\":\"m\"}}", "router") == ?"{\"model\":\"router\",\"input\":{\"model\":\"m\"}}";
assert filled("{\"messages\":[{\"model\":\"m\"}]}", "router") == ?"{\"model\":\"router\",\"messages\":[{\"model\":\"m\"}]}";
assert filled("{\"text\":\"model\"}", "router") == ?"{\"model\":\"router\",\"text\":\"model\"}";

// A key written with an escape could decode to `model`, so the body goes as
// it is.
assert filled("{\"mo\\u0064el\":\"m\"}", "router") == ?"{\"mo\\u0064el\":\"m\"}";
assert filled("{\"x\\ny\":1}", "router") == ?"{\"x\\ny\":1}";

// A body that is not a JSON object goes as it is: an array, text, nothing,
// and bytes that are not UTF-8.
for (body in ["[]", "[{\"model\":\"m\"}]", "model=m", "", "   ", "\"model\""].vals()) {
	assert filled(body, "router") == ?body;
};
let bytes : Blob = "\FF\FE\00";
assert Inference.withModel(bytes, "router") == bytes;

// No model fills nothing.
assert filled("{\"messages\":[]}", "") == ?"{\"messages\":[]}";

// `Json.insertField` underneath takes any literal, and refuses a non-object or
// a field already there.
assert Json.insertField("{\"a\":1}", "n", "2") == ?"{\"n\":2,\"a\":1}";
assert Json.insertField("{\"a\":1}", "a", "2") == null;
assert Json.insertField("[]", "a", "2") == null;
assert Json.insertField("", "a", "2") == null;

// `Json.plainStringField` still reads a top-level string field, and nothing
// else.
assert Json.plainStringField("{\"key\":\"cic_1\",\"n\":2}", "key") == ?"cic_1";
assert Json.plainStringField("{\"n\":{\"key\":\"cic_1\"}}", "key") == null;
assert Json.plainStringField("{\"key\":1}", "key") == null;
assert Json.plainStringField("{\"key\":\"a\\\"b\"}", "key") == null;
assert Json.plainStringField("{\"key\":\"unterminated", "key") == null;

// --- the migration ----------------------------------------------------------

func v1(enabled : Bool) : { name : Text; baseUrl : Text; enabled : Bool } = {
	name = "n";
	baseUrl = "https://p.example/v1";
	enabled;
};

func migrated(entries : [(Text, Bool)]) : Map.Map<Text, Migration.V2Provider> {
	let old = Map.empty<Text, { name : Text; baseUrl : Text; enabled : Bool }>();
	for ((id, enabled) in entries.vals()) Map.add(old, Text.compare, id, v1(enabled));
	Migration.migration({ inferenceProviders = old }).inferenceProviders;
};

func onIds(providers : Map.Map<Text, Migration.V2Provider>) : [Text] {
	var ids : [Text] = [];
	for ((id, p) in Map.entries(providers)) if (p.enabled) ids := Array.concat(ids, [id]);
	ids;
};

// The known providers get their models; an unknown one gets none.
let models = migrated([("iig", true), ("caffeine", false), ("other", false)]);
func modelOf(id : Text) : ?Text {
	switch (Map.get(models, Text.compare, id)) {
		case (?p) ?p.defaultModel;
		case null null;
	};
};
assert modelOf("iig") == ?"class/default";
assert modelOf("caffeine") == ?"router";
assert modelOf("other") == ?"";
assert onIds(models) == ["iig"];

// A provider the owner turned on over `iig` stays on, and `iig` goes off.
assert onIds(migrated([("iig", true), ("caffeine", true)])) == ["caffeine"];

// Two providers on besides `iig`: the first by id stays, the others go off.
assert onIds(migrated([("iig", true), ("other", true), ("caffeine", true)])) == ["caffeine"];

// None on stays none on; `iig` off alone stays off.
assert onIds(migrated([("iig", false), ("caffeine", false)])) == [];
assert onIds(migrated([])) == [];

Debug.print("INFERENCE PROVIDERS OK");
