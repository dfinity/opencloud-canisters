/// Pins the bundle rules (`Bundles.mo`): what a bundle may list, that a
/// canister is in one bundle only, who is together, and what goes when a
/// canister leaves the engine. Driven by the backend integration test
/// `engine_operator_bundles_tests` through `moc -r`; not part of the
/// canister build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Nat "mo:core/Nat";
import Runtime "mo:core/Runtime";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Bundles "../src/Bundles";

let launcher = Principal.fromBlob("\01\01");
let team = Principal.fromBlob("\01\02");
let hr = Principal.fromBlob("\01\03");
let other = Principal.fromBlob("\01\04");
let writer = Principal.fromBlob("\02\01");

func c(name : Text, id : Principal) : Bundles.Canister = {
	name;
	canister_id = id;
	domains = [];
	display_name = null;
	icon = null;
};

func ok(r : { #ok; #err : Text }) : Bool {
	switch (r) { case (#ok) true; case (#err(_)) false };
};

let suite = [c("launchpad/frontend", launcher), c("open-team/backend", team), c("open-hr/backend", hr)];

do {
	let s = Bundles.empty();
	assert ok(Bundles.set(s, "open-saas", ?"launchpad/frontend", suite, writer, 1));

	// Who is together.
	assert Bundles.together(s, team, hr);
	assert Bundles.together(s, hr, launcher);
	assert not Bundles.together(s, team, other);
	assert not Bundles.together(s, other, other);

	// The canister the others sign in through, and not itself.
	assert Bundles.signInFor(s, team) == ?launcher;
	assert Bundles.signInFor(s, launcher) == null;
	assert Bundles.signInFor(s, other) == null;
	assert Bundles.isSignIn(s, launcher);
	assert not Bundles.isSignIn(s, team);

	// The sign-in canister lists every canister's address, its own too: Internet Identity follows its custom domain to it.
	let address = func(id : Principal) : Text = "https://" # Principal.toText(id) # ".icp.net";
	assert Bundles.signInAddresses(s, launcher) == [address(launcher), address(team), address(hr)];
	assert Bundles.signInAddresses(s, team) == [];
	assert Bundles.signInAddresses(s, other) == [];

	// Finding a canister by name: from inside, by bundle, and from outside
	// when one bundle has the name.
	let ?own = Bundles.scope(s, team, null, "open-hr/backend") else Runtime.trap("no scope for a member");
	assert Bundles.idOf(own, "open-hr/backend") == ?hr;
	assert Bundles.idOf(own, "nothing") == null;
	let ?named = Bundles.scope(s, other, ?"open-saas", "open-hr/backend") else Runtime.trap("no scope by name");
	assert named.name == "open-saas";
	assert Bundles.scope(s, other, ?"absent", "open-hr/backend") == null;
	let ?only = Bundles.scope(s, other, null, "open-hr/backend") else Runtime.trap("no scope for a stranger");
	assert only.name == "open-saas";
	assert Bundles.scope(s, other, null, "nothing") == null;

	// A canister is in one bundle only.
	assert not ok(Bundles.set(s, "second", null, [c("backend", hr)], writer, 2));
	assert ok(Bundles.set(s, "second", null, [c("open-hr/backend", other)], writer, 2));
	// Two bundles have the name: a stranger must say which.
	assert Bundles.scope(s, writer, null, "open-hr/backend") == null;

	// Writing a bundle again replaces its list: a canister left out is free.
	assert ok(Bundles.set(s, "open-saas", null, [c("launchpad/frontend", launcher), c("open-team/backend", team)], writer, 3));
	assert not Bundles.together(s, team, hr);
	assert Bundles.signInFor(s, team) == null;
	assert ok(Bundles.set(s, "third", null, [c("backend", hr)], writer, 4));

	assert Bundles.remove(s, "third");
	assert not Bundles.remove(s, "third");
	assert Bundles.of(s, hr) == null;
	assert Bundles.list(s).size() == 2;
};

// What a bundle may not list.
do {
	let s = Bundles.empty();
	assert Bundles.refusal(s, "", null, suite) != null;
	assert Bundles.refusal(s, "Open SaaS", null, suite) != null;
	assert Bundles.refusal(s, "-x", null, suite) != null;
	assert Bundles.refusal(s, "x", null, []) != null;
	assert Bundles.refusal(s, "x", ?"absent", suite) != null;
	assert Bundles.refusal(s, "x", null, [c("a", team), c("a", hr)]) != null;
	assert Bundles.refusal(s, "x", null, [c("a", team), c("b", team)]) != null;
	assert Bundles.refusal(s, "x", null, [c("a//b", team)]) != null;
	assert Bundles.refusal(s, "x", null, [c("A", team)]) != null;
	assert Bundles.refusal(s, "x", null, [c("", team)]) != null;
	assert Bundles.refusal(s, "x", ?"open-team/backend", suite) == null;
	// A display name, when given, is not empty and not long.
	assert Bundles.refusal(s, "x", null, [{ c("a", team) with display_name = ?"" }]) != null;
	assert Bundles.refusal(s, "x", null, [{ c("a", team) with display_name = ?Text.join(Array.repeat("x", 65).values(), "") }]) != null;
	assert Bundles.refusal(s, "x", null, [{ c("a", team) with display_name = ?"OpenTeams" }]) == null;
	// An icon is an https address or a path the canister serves, nothing a page could run.
	let icon = func(i : Text) : ?Text = Bundles.refusal(s, "x", null, [{ c("a", team) with icon = ?i }]);
	assert icon("/icon.svg") == null;
	assert icon("https://team.example.com/icon.png") == null;
	for (bad in ["", "icon.svg", "//evil.example/i.svg", "http://team.example.com/i.png", "javascript:alert(1)", "data:image/svg+xml,<svg/>", "/a b.svg", "https://", "/x\">"].values()) {
		assert icon(bad) != null;
	};
	assert icon("/" # Text.join(Array.repeat("x", 512).values(), "")) != null;
};

// What every canister of a bundle is sent in `on_config_update`: each
// canister's domains as they stand and its own address, its display name and
// icon, and the address of the one they all sign in through.
do {
	let s = Bundles.empty();
	let canisters = [
		{
			c("launchpad/frontend", launcher) with display_name = ?"Launchpad";
			icon = ?"/icon.svg";
		},
		{
			c("open-team/frontend", team) with domains = ["team.example.com"];
			display_name = ?"OpenTeams";
			icon = ?"https://cdn.example.com/team.png";
		},
		c("open-hr/backend", hr)
	];
	assert ok(Bundles.set(s, "open-saas", ?"launchpad/frontend", canisters, writer, 1));
	let ?b = Bundles.get(s, "open-saas") else Runtime.trap("no bundle");
	let served = func(id : Principal) : [Text] = if (id == team)["team.example.com", "team.mydomain.com"] else [];
	let sent = Bundles.configUpdate(b, served);
	assert sent.size() == 3;
	// A path icon is served by the canister itself.
	let launcherIcon = "https://" # Principal.toText(launcher) # ".icp0.io/icon.svg";
	let host = Bundles.hostOf;
	assert host(launcher) == Principal.toText(launcher) # ".icp.net";
	// Every canister derives principals for the sign-in canister's address,
	// which that canister serves: it is the last of its domains.
	assert sent[0] == ("launchpad/frontend", { canister_id = launcher; domains = [host(launcher)]; derivation_origin = ?host(launcher); display_name = ?"Launchpad"; icon = ?launcherIcon });
	assert sent[1] == ("open-team/frontend", { canister_id = team; domains = ["team.example.com", "team.mydomain.com", host(team)]; derivation_origin = ?host(launcher); display_name = ?"OpenTeams"; icon = ?"https://cdn.example.com/team.png" });
	assert sent[2] == ("open-hr/backend", { canister_id = hr; domains = [host(hr)]; derivation_origin = ?host(launcher); display_name = null; icon = null });

	// A canister that leaves is sent its own entry alone, deriving principals for its own address.
	assert Bundles.leaverConfig(hr, ["hr.example.com"]) == [(Principal.toText(hr), { canister_id = hr; domains = ["hr.example.com", host(hr)]; derivation_origin = ?host(hr); display_name = null; icon = null })];

	// With no sign-in canister, each canister derives principals for its own address.
	assert ok(Bundles.set(s, "open-saas", null, canisters, writer, 2));
	let ?b2 = Bundles.get(s, "open-saas") else Runtime.trap("no bundle");
	for ((_, entry) in Bundles.configUpdate(b2, served).vals()) {
		assert entry.derivation_origin == ?host(entry.canister_id);
	};

	// A canister's own address is listed once, even when its domains name it too.
	assert Bundles.entryOf(team, [host(team), "team.example.com"], null, null, null).domains == ["team.example.com", host(team)];
};

// How a canister's refusal of `on_config_update` reads.
do {
	assert Bundles.refusalStatus("Canister abc has no update method 'on_config_update'") == #unsupported;
	assert Bundles.refusalStatus("Canister abc contains no Wasm module.") == #unsupported;
	assert Bundles.refusalStatus("Canister abc is empty") == #unsupported;
	assert Bundles.refusalStatus("Caller is not authorized to sync assets and is not a controller.") == #failed;
	// certified-assets' code for a sync or another upload under way.
	assert Bundles.refusalStatus("CAC-007: a sync by abc is in progress; retry once it finishes") == #busy;
	assert Bundles.refusalStatus("CAC-005: abc would have to list 101 alternative origins") == #failed;
};

// A bundle whose sign-in canister would list more alternative origins than
// Internet Identity takes is refused, as certified-assets would refuse it.
do {
	let s = Bundles.empty();
	let many = func(prefix : Text, n : Nat) : [Text] = Array.tabulate<Text>(n, func(i) = prefix # Nat.toText(i) # ".example.com");
	// The sign-in canister lists both canisters' addresses and every domain: 2 + 98 + 1.
	let over = [{ c("launchpad/frontend", launcher) with domains = many("a", 98) }, { c("open-team/frontend", team) with domains = ["team.example.com"] }];
	assert not ok(Bundles.set(s, "open-saas", ?"launchpad/frontend", over, writer, 1));
	let atLimit = [{ c("launchpad/frontend", launcher) with domains = many("a", 97) }, { c("open-team/frontend", team) with domains = ["team.example.com"] }];
	assert ok(Bundles.set(s, "open-saas", ?"launchpad/frontend", atLimit, writer, 1));
	// A canister's own address among its domains is sent once, so it counts once: 98 + 2.
	let named = [{ c("launchpad/frontend", launcher) with domains = Array.concat([Bundles.hostOf(launcher)], many("a", 97)) }, { c("open-team/frontend", team) with domains = ["team.example.com"] }];
	assert ok(Bundles.set(s, "open-saas", ?"launchpad/frontend", named, writer, 1));
	// Without one, each canister lists its own address and domains only.
	assert ok(Bundles.set(s, "open-saas", null, over, writer, 2));
};

// A canister that leaves the engine leaves its bundle.
do {
	let s = Bundles.empty();
	assert ok(Bundles.set(s, "open-saas", ?"launchpad/frontend", suite, writer, 1));
	Bundles.forget(s, hr);
	assert not Bundles.together(s, team, hr);
	assert Bundles.signInFor(s, team) == ?launcher;
	// The one the others signed in through: they sign in through nothing.
	Bundles.forget(s, launcher);
	assert Bundles.signInFor(s, team) == null;
	let ?b = Bundles.get(s, "open-saas") else Runtime.trap("the bundle went with a canister left");
	assert b.sign_in == null and b.canisters.size() == 1;
	// The last one takes the bundle with it.
	Bundles.forget(s, team);
	assert Bundles.get(s, "open-saas") == null;
	Bundles.forget(s, team);
};

// The domains a bundle asked for.
do {
	let s = Bundles.empty();
	assert ok(Bundles.set(s, "open-saas", null, [{ name = "open-team/frontend"; canister_id = team; domains = ["team.example.com"]; display_name = null; icon = null }], writer, 1));
	assert Bundles.domainsOf(s, "open-saas", team) == ["team.example.com"];
	assert Bundles.domainsOf(s, "open-saas", hr) == [];
	assert Bundles.domainsOf(s, "absent", team) == [];
};

Debug.print("BUNDLES OK");
