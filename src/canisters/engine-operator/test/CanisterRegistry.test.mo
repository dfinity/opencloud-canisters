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

// Tenant domains: idempotent adds, one canister per domain, at most ten per
// canister, and only tenant domains can be removed one by one.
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

	let changed = ok(CanisterRegistry.setPlatformDomains(r, [(app, ["www.shop.example", "blog.shop.example"])]));
	assert changed == [app, other] or changed == [other, app];
	assert CanisterRegistry.domainsOf(r, app) == [("blog.shop.example", #platform), ("www.shop.example", #platform)];
	assert CanisterRegistry.domainNamesOf(r, other) == [];

	// The same set again changes nothing.
	assert ok(CanisterRegistry.setPlatformDomains(r, [(app, ["www.shop.example", "blog.shop.example"])])) == [];

	// A platform domain cannot be removed as the tenant's own.
	assert isErr(CanisterRegistry.removeOwnerDomain(r, app, "www.shop.example"));

	// Moving one: both canisters change; dropping all: the holder changes, and
	// its entry stays.
	let moved = ok(CanisterRegistry.setPlatformDomains(r, [(app, ["blog.shop.example"]), (other, ["www.shop.example"])]));
	assert moved == [app, other] or moved == [other, app];
	assert ok(CanisterRegistry.setPlatformDomains(r, [])).size() == 2;
	assert CanisterRegistry.contains(r, app) and CanisterRegistry.domainNamesOf(r, app) == [];
};

// A refused platform set changes nothing.
do {
	let r = CanisterRegistry.empty();
	ignore ok(CanisterRegistry.addOwnerDomain(r, app, "app.example.com"));
	assert isErr(CanisterRegistry.setPlatformDomains(r, [(app, ["a.shop.example"]), (other, ["a.shop.example"])]));
	let eleven = [
		"p0.shop.example",
		"p1.shop.example",
		"p2.shop.example",
		"p3.shop.example",
		"p4.shop.example",
		"p5.shop.example",
		"p6.shop.example",
		"p7.shop.example",
		"p8.shop.example",
		"p9.shop.example"
	];
	// Ten platform domains plus the tenant's one is eleven.
	assert isErr(CanisterRegistry.setPlatformDomains(r, [(app, eleven)]));
	assert CanisterRegistry.domainsOf(r, app) == [("app.example.com", #owner)];
};

// The files: one domain per line; the origins as JSON, the engine's
// `<canister-id>.<base domain>` after the domains, at most ten.
do {
	assert DomainFiles.icDomainsBody([]) == "";
	assert DomainFiles.icDomainsBody(["a.example.com", "b.example.com"]) == "a.example.com\nb.example.com\n";

	assert DomainFiles.alternativeOriginsBody(DomainFiles.alternativeOrigins([], app, [])) == "{\"alternativeOrigins\":[]}\n";
	assert DomainFiles.alternativeOriginsBody(DomainFiles.alternativeOrigins(["a.example.com"], app, ["shop--ab1.opencloud.me"])) == "{\"alternativeOrigins\":[\"https://a.example.com\",\"https://ryjl3-tyaaa-aaaaa-aaaba-cai.shop--ab1.opencloud.me\"]}\n";

	let ten = ["d0.x", "d1.x", "d2.x", "d3.x", "d4.x", "d5.x", "d6.x", "d7.x", "d8.x", "d9.x"];
	let capped = DomainFiles.alternativeOrigins(ten, app, ["base.example"]);
	assert capped.size() == CanisterRegistry.MAX_DOMAINS_PER_CANISTER;
	assert capped[9] == "https://d9.x";

	let files = DomainFiles.uploads(["a.example.com"], app, []);
	assert files[0].key == "/.well-known/ic-domains" and files[0].content_type == "text/plain" and files[0].headers == [];
	assert files[1].key == "/.well-known/ii-alternative-origins" and files[1].content_type == "application/json";
	assert files[1].headers == [("Access-Control-Allow-Origin", "*")];

	// The content hash follows the content.
	assert DomainFiles.contentHash(files) == DomainFiles.contentHash(DomainFiles.uploads(["a.example.com"], app, []));
	assert DomainFiles.contentHash(files) != DomainFiles.contentHash(DomainFiles.uploads(["b.example.com"], app, []));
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

Debug.print("CANISTER REGISTRY OK");
