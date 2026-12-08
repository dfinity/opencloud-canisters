/// The registry's rules and the domain files' bytes; run by `engine_operator_canister_domains_tests` through `moc -r`.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import CanisterRegistry "../src/CanisterRegistry";
import DomainFiles "../src/DomainFiles";

let app = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
let other = Principal.fromText("r7inp-6aaaa-aaaaa-aaabq-cai");

func ok<T>(o : CanisterRegistry.Outcome<T>) : T {
	switch (o) {
		case (#ok(v)) v;
		case (#err(message)) Runtime.trap("expected ok, got: " # message);
	};
};

func isErr<T>(o : CanisterRegistry.Outcome<T>) : Bool {
	switch (o) { case (#err(_)) true; case (#ok(_)) false };
};

func nonePinned(_ : Principal) : Bool = false;

func setPlatform(r : CanisterRegistry.Registry, mappings : [(Principal, [Text])]) : [Principal] {
	let outcome = CanisterRegistry.setPlatformDomains(r, mappings, nonePinned);
	if (outcome.refused.size() > 0) Runtime.trap("expected the whole set, got: " # Text.join(outcome.refused.values(), "; "));
	outcome.changed;
};

func sameIds(a : [Principal], b : [Principal]) : Bool = Array.sort(a, Principal.compare) == Array.sort(b, Principal.compare);

// A domain is lowercased; anything but a plain FQDN is refused.
do {
	assert ok(CanisterRegistry.normalizeDomain("App.Example.COM")) == "app.example.com";
	assert ok(CanisterRegistry.normalizeDomain("xn--bcher-kva.example")) == "xn--bcher-kva.example";
	for (
		bad in [
			"",
			"localhost",
			"https://app.example.com",
			"app.example.com/",
			"app.example.com:443",
			"*.example.com",
			"app..example.com",
			"app.example.com.",
			"-app.example.com",
			"app-.example.com",
			"app_1.example.com",
			"10.0.0.1",
			Text.join(["a.", Text.fromIter(Array.repeat<Char>('a', 64).values()), ".com"].values(), "")
		].values()
	) {
		assert isErr(CanisterRegistry.normalizeDomain(bad));
	};
};

// The engine's own domains and the names under them are the platform's.
do {
	let engine = ["shop--ab1.opencloud.me"];
	assert CanisterRegistry.isPlatformName("shop--ab1.opencloud.me", engine);
	assert CanisterRegistry.isPlatformName("www.shop--ab1.opencloud.me", engine);
	assert not CanisterRegistry.isPlatformName("xshop--ab1.opencloud.me", engine);
	assert not CanisterRegistry.isPlatformName("app.example.com", engine);
	assert CanisterRegistry.isPlatformName("www.shop--ab1.opencloud.me", ["Shop--AB1.opencloud.me"]);
};

// Tenant domains: idempotent adds, one canister per domain, at most
// MAX_DOMAINS_PER_CANISTER per canister, and only tenant domains can be removed
// one by one.
do {
	let r = CanisterRegistry.empty();
	assert ok(CanisterRegistry.addOwnerDomain(r, app, "app.example.com"));
	assert not ok(CanisterRegistry.addOwnerDomain(r, app, "app.example.com"));
	assert isErr(CanisterRegistry.addOwnerDomain(r, other, "app.example.com"));
	assert CanisterRegistry.domainNamesOf(r, app) == ["app.example.com"];

	var i = 1;
	while (i < CanisterRegistry.MAX_DOMAINS_PER_CANISTER) {
		ignore ok(CanisterRegistry.addOwnerDomain(r, app, "d" # debug_show (i) # ".example.com"));
		i += 1;
	};
	assert isErr(CanisterRegistry.addOwnerDomain(r, app, "one-too-many.example.com"));

	assert ok(CanisterRegistry.removeOwnerDomain(r, app, "app.example.com"));
	assert not ok(CanisterRegistry.removeOwnerDomain(r, app, "app.example.com"));
	assert not ok(CanisterRegistry.removeOwnerDomain(r, other, "app.example.com"));
};

// Platform domains: replaced as a whole, a platform domain wins over the same
// name held by another canister as its own, and an owner domain the same
// canister gets as a platform domain only changes source. Only canisters
// whose domains changed are reported.
do {
	let r = CanisterRegistry.empty();
	ignore ok(CanisterRegistry.addOwnerDomain(r, other, "www.shop.example"));
	ignore ok(CanisterRegistry.addOwnerDomain(r, app, "blog.shop.example"));

	let changed = setPlatform(r, [(app, ["www.shop.example", "blog.shop.example"])]);
	assert sameIds(changed, [app, other]);
	assert CanisterRegistry.domainsOf(r, app) == [("blog.shop.example", #platform), ("www.shop.example", #platform)];
	assert CanisterRegistry.domainNamesOf(r, other) == [];

	// The same set again changes nothing.
	assert setPlatform(r, [(app, ["www.shop.example", "blog.shop.example"])]) == [];

	// A platform domain cannot be removed as the tenant's own.
	assert isErr(CanisterRegistry.removeOwnerDomain(r, app, "www.shop.example"));

	// Moving one: both canisters change, the one that lost it first, so its
	// files drop the name before the other's take it; dropping all: the holder
	// changes, and its entry stays.
	assert setPlatform(r, [(app, ["blog.shop.example"]), (other, ["www.shop.example"])]) == [app, other];
	assert setPlatform(r, [(other, ["blog.shop.example"]), (app, ["www.shop.example"])]) == [app, other];
	assert setPlatform(r, []).size() == 2;
	assert CanisterRegistry.contains(r, app) and CanisterRegistry.domainNamesOf(r, app) == [];
};

// A pinned (protected) canister keeps its names: moving or dropping one is
// refused, while the rest of the set applies and it may still gain a name.
do {
	let r = CanisterRegistry.empty();
	let third = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");
	ignore setPlatform(r, [(app, ["www.shop.example"]), (other, ["blog.shop.example"])]);
	ignore ok(CanisterRegistry.addOwnerDomain(r, app, "app.example.com"));
	func appPinned(id : Principal) : Bool = id == app;

	let moved = CanisterRegistry.setPlatformDomains(r, [(other, ["www.shop.example"]), (third, ["new.shop.example"])], appPinned);
	assert moved.refused.size() == 1 and Text.contains(moved.refused[0], #text "www.shop.example");
	assert CanisterRegistry.domainsOf(r, app) == [("app.example.com", #owner), ("www.shop.example", #platform)];
	// The unrelated parts went through: other lost its name, third gained one.
	assert CanisterRegistry.domainNamesOf(r, other) == [];
	assert CanisterRegistry.domainNamesOf(r, third) == ["new.shop.example"];
	assert sameIds(moved.changed, [other, third]);

	// Dropping it is refused too, and so is taking its own domain; third, no
	// longer mapped, loses its name.
	let dropped = CanisterRegistry.setPlatformDomains(r, [(other, ["app.example.com"])], appPinned);
	assert dropped.refused.size() == 2 and dropped.changed == [third];
	assert CanisterRegistry.domainsOf(r, app) == [("app.example.com", #owner), ("www.shop.example", #platform)];
	assert CanisterRegistry.domainNamesOf(r, other) == [] and CanisterRegistry.domainNamesOf(r, third) == [];

	// Gaining a name is fine.
	let gained = CanisterRegistry.setPlatformDomains(r, [(app, ["www.shop.example", "two.shop.example"])], appPinned);
	assert gained.refused == [] and gained.changed == [app];
	assert CanisterRegistry.domainNamesOf(r, app) == ["app.example.com", "two.shop.example", "www.shop.example"];
};

// A refused entry changes nothing of its own, but names leave the canisters
// the set no longer maps them to.
do {
	let r = CanisterRegistry.empty();
	ignore ok(CanisterRegistry.addOwnerDomain(r, app, "app.example.com"));
	ignore setPlatform(r, [(other, ["old.shop.example", "a.shop.example"])]);
	let both = CanisterRegistry.setPlatformDomains(r, [(app, ["a.shop.example"]), (other, ["a.shop.example"])], nonePinned);
	assert both.refused.size() == 1;
	// The contested name stays where it was; the one no longer mapped goes.
	assert CanisterRegistry.domainNamesOf(r, other) == ["a.shop.example"];
	assert CanisterRegistry.domainsOf(r, app) == [("app.example.com", #owner)];
	assert both.changed == [other];
	let full = Array.tabulate<Text>(CanisterRegistry.MAX_DOMAINS_PER_CANISTER, func(i) = "p" # debug_show (i) # ".shop.example");
	// A full set of platform domains plus the tenant's one is over the limit: none
	// is added, while the names other no longer has, a.shop.example among them,
	// still go.
	let over = CanisterRegistry.setPlatformDomains(r, [(app, Array.concat(full, ["a.shop.example"]))], nonePinned);
	assert over.refused.size() == 1 and over.changed == [other];
	assert CanisterRegistry.domainsOf(r, app) == [("app.example.com", #owner)];
	assert CanisterRegistry.domainNamesOf(r, other) == [];
	// Within the limit it all lands.
	assert setPlatform(r, [(app, ["a.shop.example"])]) == [app];
};

// A canister an app signs in through is held without domains, once, within the cap.
do {
	let r = CanisterRegistry.empty();
	assert ok(CanisterRegistry.ensure(r, app));
	assert not ok(CanisterRegistry.ensure(r, app));
	assert CanisterRegistry.contains(r, app) and CanisterRegistry.domainNamesOf(r, app) == [];
	assert ok(CanisterRegistry.addOwnerDomain(r, app, "app.example.com"));
	assert not ok(CanisterRegistry.ensure(r, app));
	assert CanisterRegistry.domainNamesOf(r, app) == ["app.example.com"];
};

// The files: one domain per line; the origins as JSON, the engine's
// `<canister-id>.<base domain>` after the domains, with no cap of their own.
do {
	assert DomainFiles.icDomainsBody([]) == "";
	assert DomainFiles.icDomainsBody(["a.example.com", "b.example.com"]) == "a.example.com\nb.example.com\n";

	assert DomainFiles.alternativeOriginsBody(DomainFiles.alternativeOrigins([], app, [])) == "{\"alternativeOrigins\":[]}\n";
	assert DomainFiles.alternativeOriginsBody(DomainFiles.alternativeOrigins(["a.example.com"], app, ["shop--ab1.opencloud.me"])) == "{\"alternativeOrigins\":[\"https://a.example.com\",\"https://ryjl3-tyaaa-aaaaa-aaaba-cai.shop--ab1.opencloud.me\"]}\n";

	let ten = ["d0.x", "d1.x", "d2.x", "d3.x", "d4.x", "d5.x", "d6.x", "d7.x", "d8.x", "d9.x"];
	let all = DomainFiles.alternativeOrigins(ten, app, ["base.example"]);
	assert all.size() == 11;
	assert all[10] == "https://ryjl3-tyaaa-aaaaa-aaaba-cai.base.example";

	assert DomainFiles.bodyOf(#authCallbacks, ["https://a.example.com/reauth"]) == "{\"callbacks\":[\"https://a.example.com/reauth\"]}\n";
};

// Only certified-assets 0.4.3 and newer take uploads.
do {
	assert not DomainFiles.supportsUploadAsset({ major = 0; minor = 4; patch = 2 });
	assert DomainFiles.supportsUploadAsset({ major = 0; minor = 4; patch = 3 });
	assert DomainFiles.supportsUploadAsset({ major = 0; minor = 5; patch = 0 });
	assert not DomainFiles.supportsUploadAsset({ major = 0; minor = 3; patch = 9 });
	assert DomainFiles.supportsUploadAsset({ major = 1; minor = 0; patch = 0 });
};

// What a reject says about the files.
do {
	assert DomainFiles.classify(#canister_error, "a sync by aaaaa-aa is in progress; retry once it finishes") == #busy;
	assert DomainFiles.classify(#canister_error, "upload_asset is disabled in by-proposal mode: add the file") == #governed;
	assert DomainFiles.classify(#canister_error, "Canister ryjl3-tyaaa-aaaaa-aaaba-cai has no update method 'upload_asset'") == #unsupported;
	assert DomainFiles.classify(#canister_error, "Canister ryjl3-tyaaa-aaaaa-aaaba-cai has no query method 'version'") == #unsupported;
	assert DomainFiles.classify(#canister_error, "Canister ryjl3-tyaaa-aaaaa-aaaba-cai contains no Wasm module.") == #unsupported;
	assert DomainFiles.classify(#system_unknown, "timed out") == #failed("no answer within 10 s");
	assert DomainFiles.isUnauthorized("Caller is not authorized to sync assets and is not a controller.");
	assert not DomainFiles.isUnauthorized("a sync by aaaaa-aa is in progress; retry once it finishes");
	assert DomainFiles.classify(#canister_reject, "nope") == #failed("nope");
};

// A change of several domains is checked whole, before any of it is made.
do {
	let r = CanisterRegistry.empty();
	assert ok(CanisterRegistry.addOwnerDomain(r, app, "app.example.com"));
	ignore setPlatform(r, [(app, ["app.base.example"])]);
	// Nothing to do, a plain addition, and a domain its canister holds already.
	assert CanisterRegistry.changeRefusal(r, [], [], []) == null;
	assert CanisterRegistry.changeRefusal(r, [], [(other, "other.example.com"), (app, "app.example.com")], [other]) == null;
	// A domain moves when its holder gives it up in the same change, and not otherwise.
	assert CanisterRegistry.changeRefusal(r, [], [(other, "app.example.com")], []) != null;
	assert CanisterRegistry.changeRefusal(r, [(app, "app.example.com")], [(other, "app.example.com")], []) == null;
	// A platform subdomain does not move this way.
	assert CanisterRegistry.changeRefusal(r, [(app, "app.base.example")], [(other, "app.base.example")], []) != null;
	// One domain, one canister.
	assert CanisterRegistry.changeRefusal(r, [], [(app, "new.example.com"), (other, "new.example.com")], []) != null;
	// The limit counts what stays, what goes and what comes: app holds two.
	let many = Array.tabulate<(Principal, Text)>(CanisterRegistry.MAX_DOMAINS_PER_CANISTER - 1, func(i) = (app, "d" # debug_show (i) # ".example.com"));
	assert CanisterRegistry.changeRefusal(r, [], many, []) != null;
	assert CanisterRegistry.changeRefusal(r, [(app, "app.example.com")], many, []) == null;
	// Asking changes nothing.
	assert CanisterRegistry.domainNamesOf(r, app).size() == 2;
	assert not CanisterRegistry.contains(r, other);
};

Debug.print("CANISTER REGISTRY OK");
