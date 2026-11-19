/// How often a refresh may force a pass, what a canister's history says of the operator's controller write, and how the files the app
/// ships are read and merged; run by `engine_operator_canister_domains_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import DomainFiles "../src/DomainFiles";
import Management "../src/Management";

let operator = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
let owner = Principal.fromText("r7inp-6aaaa-aaaaa-aaabq-cai");
let member = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");

let minute = DomainFiles.REFRESH_INTERVAL_NS;

// The first refresh, or one a minute after the last, runs now; one in between waits for the rest of the minute.
do {
	assert DomainFiles.refreshDelay(null, 5 * minute) == 0;
	assert DomainFiles.refreshDelay(?(5 * minute), 6 * minute) == 0;
	assert DomainFiles.refreshDelay(?(5 * minute), 7 * minute) == 0;
	assert DomainFiles.refreshDelay(?(5 * minute), 5 * minute) == 60_000_000_000;
	assert DomainFiles.refreshDelay(?(5 * minute), 5 * minute + 45_000_000_000) == 15_000_000_000;
};

func byUser(controllers : [Principal]) : Management.Change = {
	origin = #from_user({ user_id = owner });
	details = ?#controllers_change({ controllers });
};

func byOperator(controllers : [Principal]) : Management.Change = {
	origin = #from_canister({ canister_id = operator; canister_version = null });
	details = ?#controllers_change({ controllers });
};

let deploy : Management.Change = { origin = #from_user({ user_id = owner }); details = null };

func info(total : Nat64, recent : [Management.Change]) : Management.CanisterInfoResult = {
	total_num_changes = total;
	recent_changes = recent;
	controllers = [];
};

let written = [owner, member, operator];

// Nothing but the operator's write since its read (a deploy does not count): the write stands.
do {
	assert DomainFiles.checkControllerWrite(info(4, [byUser([owner, member]), byOperator(written)]), 3, operator, written) == #kept;
	assert DomainFiles.checkControllerWrite(info(5, [byOperator(written), deploy]), 3, operator, [operator, member, owner]) == #kept;
	assert DomainFiles.checkControllerWrite(info(5, [deploy, byOperator(written)]), 3, operator, written) == #kept;
};

// The owner dropped the member between the read and the write: the write put the member back, so the owner's list is what to restore.
do {
	assert DomainFiles.checkControllerWrite(info(5, [byUser([owner]), byOperator(written)]), 3, operator, written) == #replaced({
		controllers = [owner];
		latest = true;
	});
	// Changed again since: that list is someone's later decision, not the operator's to undo.
	assert DomainFiles.checkControllerWrite(info(6, [byUser([owner]), byOperator(written), byUser([owner])]), 3, operator, written) == #replaced({
		controllers = [owner];
		latest = false;
	});
};

// A write back is checked the same way: one more change before it is found, and is what to put back next.
do {
	assert DomainFiles.checkControllerWrite(info(7, [byOperator(written), byUser([owner, member]), byOperator([owner])]), 5, operator, [owner]) == #replaced({
		controllers = [owner, member];
		latest = true;
	});
	assert DomainFiles.checkControllerWrite(info(6, [byUser([owner]), byOperator([owner])]), 5, operator, [owner]) == #kept;
};

// A `settings_change` counts when it sets the controllers, and not when it leaves them.
do {
	let settings = func(controllers : ?[Principal]) : Management.Change = {
		origin = #from_user({ user_id = owner });
		details = ?#settings_change({ controllers });
	};
	let ownSettings : Management.Change = {
		origin = #from_canister({ canister_id = operator; canister_version = null });
		details = ?#settings_change({ controllers = ?written });
	};
	assert DomainFiles.checkControllerWrite(info(5, [settings(null), ownSettings]), 3, operator, written) == #kept;
	assert DomainFiles.checkControllerWrite(info(5, [settings(?[owner]), ownSettings]), 3, operator, written) == #replaced({
		controllers = [owner];
		latest = true;
	});
	assert DomainFiles.checkControllerWrite(info(5, [byOperator(written), settings(?[owner])]), 3, operator, written) == #kept;
};

// A history that no longer reaches back to the read, or that lacks the write, says nothing for certain.
do {
	assert DomainFiles.checkControllerWrite(info(30, [byOperator(written)]), 3, operator, written) == #unknown;
	assert DomainFiles.checkControllerWrite(info(4, [byUser(written)]), 3, operator, written) == #unknown;
	assert DomainFiles.checkControllerWrite(info(2, []), 3, operator, written) == #unknown;
};

// A principal only as its exact text: the checksum, the case and the dashes all count, and nothing traps.
do {
	assert DomainFiles.principalOfText("ryjl3-tyaaa-aaaaa-aaaba-cai") == ?operator;
	assert DomainFiles.principalOfText("aaaaa-aa") == ?Principal.fromText("aaaaa-aa");
	assert DomainFiles.principalOfText("ryjl3-tyaaa-aaaaa-aaaba-caa") == null;
	assert DomainFiles.principalOfText("RYJL3-TYAAA-AAAAA-AAABA-CAI") == null;
	assert DomainFiles.principalOfText("ryjl3tyaaaaaaaaaaabacai") == null;
	assert DomainFiles.principalOfText("launchpad") == null;
	assert DomainFiles.principalOfText("") == null;
};

let hosts = DomainFiles.GATEWAY_DOMAINS;
let launchpad = owner;
let app = member;

// A canister address in any of the three gateway spellings, with or without the trailing slash of a derivation origin.
do {
	assert DomainFiles.canisterOfOrigin("https://ryjl3-tyaaa-aaaaa-aaaba-cai.icp.net", hosts) == ?operator;
	assert DomainFiles.canisterOfOrigin("https://ryjl3-tyaaa-aaaaa-aaaba-cai.icp0.io", hosts) == ?operator;
	assert DomainFiles.canisterOfOrigin("HTTPS://RYJL3-TYAAA-AAAAA-AAABA-CAI.IC0.APP", hosts) == ?operator;
	assert DomainFiles.canisterOfOrigin("https://ryjl3-tyaaa-aaaaa-aaaba-cai.raw.icp0.io", hosts) == null;
	assert DomainFiles.canisterOfOrigin("https://ryjl3-tyaaa-aaaaa-aaaba-cai.icp.net/reauth", hosts) == null;
	assert DomainFiles.canisterOfOrigin("http://ryjl3-tyaaa-aaaaa-aaaba-cai.icp.net", hosts) == null;
	assert DomainFiles.canisterOfOrigin("https://launchpad.example.com", hosts) == null;
	assert DomainFiles.canisterOfOrigin("https://ryjl3-tyaaa-aaaaa-aaaba-cai.engine.example", ["engine.example"]) == ?operator;

	assert DomainFiles.parseDerivationOrigin("https://ryjl3-tyaaa-aaaaa-aaaba-cai.icp.net\n") == ?"https://ryjl3-tyaaa-aaaaa-aaaba-cai.icp.net";
	assert DomainFiles.parseDerivationOrigin("  https://Launchpad.Example.com/ ") == ?"https://launchpad.example.com";
	assert DomainFiles.parseDerivationOrigin("https://a.icp.net\nhttps://b.icp.net") == null;
	assert DomainFiles.parseDerivationOrigin("https://a.icp.net/app") == null;
	assert DomainFiles.parseDerivationOrigin("<!doctype html><html></html>") == null;
	assert DomainFiles.parseDerivationOrigin("") == null;
};

// The files as the gateway and Internet Identity read them; anything else is not the app's to merge into.
do {
	assert DomainFiles.entriesOf(#icDomains, "a.example.com\r\n\n  b.example.com \n") == ?["a.example.com", "b.example.com"];
	assert DomainFiles.entriesOf(#alternativeOrigins, "{ \"alternativeOrigins\": [\"https://a.example.com\", \"https://b.example.com\"] }") == ?["https://a.example.com", "https://b.example.com"];
	assert DomainFiles.entriesOf(#alternativeOrigins, "{\"alternativeOrigins\":[]}") == ?[];
	assert DomainFiles.entriesOf(#alternativeOrigins, "<!doctype html>") == null;
	assert DomainFiles.entriesOf(#alternativeOrigins, "{\"alternativeOrigins\":\"https://a.example.com\"}") == null;
	assert DomainFiles.entriesOf(#authCallbacks, "{\"callbacks\":[\"https://a.example.com/reauth\"]}") == ?["https://a.example.com/reauth"];
	assert DomainFiles.entriesOf(#authCallbacks, "{\"alternativeOrigins\":[]}") == null;
	assert DomainFiles.hostOf(#authCallbacks, "https://A.example.com/reauth") == "a.example.com";
	assert DomainFiles.hostOf(#icDomains, "A.example.com") == "a.example.com";
};

// The Launchpad's own list takes an app by its canister address, in any spelling; a custom domain or an unrelated id is no consent.
do {
	let shipped = ["https://rrkah-fqaaa-aaaaa-aaaaq-cai.icp0.io", "https://chat.example.com"];
	assert DomainFiles.namesCanister(shipped, app, hosts);
	assert not DomainFiles.namesCanister(shipped, launchpad, hosts);
	assert not DomainFiles.namesCanister(["https://app.example.com"], app, hosts);
};

// Each callback on the app's own address comes back on each domain, once; one elsewhere does not.
do {
	let shipped = [
		"https://rrkah-fqaaa-aaaaa-aaaaq-cai.icp.net/reauth",
		"https://rrkah-fqaaa-aaaaa-aaaaq-cai.icp0.io/reauth",
		"https://rrkah-fqaaa-aaaaa-aaaaq-cai.icp.net/auth/back",
		"https://other.example.com/reauth"
	];
	assert DomainFiles.mirroredCallbacks(shipped, app, hosts, ["hr.example.com", "people.example.com"]) == [
		"https://hr.example.com/reauth",
		"https://people.example.com/reauth",
		"https://hr.example.com/auth/back",
		"https://people.example.com/auth/back"
	];
	assert DomainFiles.mirroredCallbacks(shipped, launchpad, hosts, ["hr.example.com"]) == [];
	assert DomainFiles.mirroredCallbacks(shipped, app, hosts, []) == [];
};

// The app's entries keep their order and come first; the engine's follow, once.
do {
	assert DomainFiles.merge(["https://b.example.com", "https://a.example.com"], ["https://a.example.com", "https://c.example.com"]) == [
		"https://b.example.com",
		"https://a.example.com",
		"https://c.example.com"
	];
	assert DomainFiles.merge([], []) == [];
};

// What the operator would write: the app's entries less the foreign ones, then the engine's, which may follow the app's.
do {
	let records : DomainFiles.Records = Map.empty();
	let none = func(_ : Text) : Bool = false;
	let alternative : DomainFiles.Want = {
		kind = #alternativeOrigins;
		entries = func(_) = ["https://hr.example.com"];
		foreign = func(host) = host == "old.engine.example";
	};
	assert DomainFiles.plannedEntries(records, launchpad, alternative) == ["https://hr.example.com"];
	let callbacks : DomainFiles.Want = {
		kind = #authCallbacks;
		entries = func(shipped) = DomainFiles.mirroredCallbacks(shipped, app, hosts, ["hr.example.com"]);
		foreign = none;
	};
	assert DomainFiles.plannedEntries(records, app, callbacks) == [];
	let before = DomainFiles.plannedHash(records, launchpad, [alternative]);
	assert before == DomainFiles.plannedHash(records, launchpad, [alternative]);
	assert before != DomainFiles.plannedHash(records, launchpad, [{ alternative with entries = func(_ : [Text]) : [Text] = [] }]);
};

// What the operator wrote before it kept the app's entries: the registry's names, at most ten origins, and never the callbacks.
do {
	let domains = ["a.example.com", "b.example.com", "c.example.com", "d.example.com", "e.example.com", "f.example.com", "g.example.com", "h.example.com", "i.example.com", "j.example.com", "k.example.com"];
	assert DomainFiles.legacyBody(#icDomains, ["a.example.com"], app, []) == ?"a.example.com\n";
	switch (DomainFiles.legacyBody(#alternativeOrigins, domains, app, [])) {
		case (?body) {
			assert Text.contains(body, #text "https://j.example.com");
			assert not Text.contains(body, #text "https://k.example.com");
		};
		case null assert false;
	};
	assert DomainFiles.legacyBody(#authCallbacks, domains, app, []) == null;
	assert DomainFiles.alternativeOrigins(domains, app, []).size() == 11;
};

Debug.print("DOMAIN FILES OK");
