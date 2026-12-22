/// App records: which canisters form an app, what the app is called, which canister is its main one, and the links and icon the
/// console shows for it.
///
/// They used to live only in each canister's `__META_*` environment variables, which whoever controls a canister can set to
/// anything: a member could stamp a canister of their own with another app's key, join that app and become its main canister, and
/// so its domain target. Here only the operator writes, after checking the caller (`main.mo`), so the console takes a record as it
/// is.
///
/// Until `icp deploy` and Caffeine write records themselves, the operator also imports the variables (`applyImport`). It accepts
/// what they ask for when the app's canisters agree (`disagreement`), the rule the console used to apply on every read, and keeps the
/// rest as requests an owner or admin decides on (`resolve`).
///
/// An app is `#direct` once `setApp` wrote it: its canisters' variables are ignored from then on. An `#imported` app is a function
/// of its canisters' variables, rebuilt from them whenever they change (`rebuild`).
///
/// Every function here is pure over `State`; the caller checks who may write.

import Array "mo:core/Array";
import Char "mo:core/Char";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Principal "mo:core/Principal";
import Set "mo:core/Set";
import Text "mo:core/Text";

import Types "./Types";

module {

	public let MAX_APPS : Nat = 1_000;
	public let MAX_CANISTERS_PER_APP : Nat = 50;
	/// Canisters with an entry: a member of an app, or named on its own.
	public let MAX_CANISTERS : Nat = 2_000;
	public let MAX_REQUESTS : Nat = 2_000;
	/// The most canisters one `importAppRecords` call reads.
	public let MAX_IMPORT_BATCH : Nat = 100;
	/// The most canisters of other apps one import reads besides the ones it was asked about.
	public let MAX_IMPORT_MEMBER_READS : Nat = 200;

	/// The project Caffeine stamps on a draft it took back into its pool. Not an app: every reclaimed draft carries it.
	public let CAFFEINE_DRAFT_POOL : Text = "Draft pool for caffeine.ai";

	public let MAX_SUITES : Nat = 200;
	public let MAX_APPS_PER_SUITE : Nat = 100;
	/// A manifest is written in one call, which checks each canister with a call of its own.
	public let MAX_CANISTERS_PER_MANIFEST : Nat = 100;

	public let MAX_KEY_CHARS : Nat = 200;
	public let MAX_NAME_CHARS : Nat = 100;
	public let MAX_DESCRIPTION_CHARS : Nat = 500;
	public let MAX_URL_CHARS : Nat = 2_048;
	public let MAX_PATH_CHARS : Nat = 512;

	/// The largest picture `setApp` takes as an app's icon.
	public let MAX_ICON_BYTES : Nat = 65_536;
	/// Where the operator serves the icons it holds: this, then the hex of the picture's SHA-256.
	public let ICONS_PATH : Text = "/icons/";

	public type Source = Types.AppSource;

	/// What one canister's `__META_*` variables say.
	public type Claim = {
		/// `__META_PROJECT_ID`, else `__META_PROJECT`: the app it belongs to. `null` when it only names itself.
		key : ?Text;
		project : ?Text;
		name : ?Text;
		main : Bool;
		base_url : ?Text;
		open_url : ?Text;
		icon_path : ?Text;
		site_protection_secret_path : ?Text;
		caffeine_chat_url : ?Text;
		description : ?Text;
	};

	/// An app's own fields, without its canisters.
	public type Fields = {
		name : ?Text;
		base_url : ?Text;
		open_url : ?Text;
		icon_path : ?Text;
		site_protection_secret_path : ?Text;
		caffeine_chat_url : ?Text;
		description : ?Text;
	};

	public type App = {
		name : Text;
		main_canister : ?Principal;
		base_url : ?Text;
		open_url : ?Text;
		icon_path : ?Text;
		site_protection_secret_path : ?Text;
		caffeine_chat_url : ?Text;
		description : ?Text;
		source : Source;
		updated_by : Principal;
		updated_at : Nat64;
	};

	/// A canister's place: its app, its own name, and what its variables said when last read.
	public type Entry = {
		app : ?Text;
		name : ?Text;
		claim : ?Claim;
	};

	/// What a canister's variables ask for, when the import could not accept it.
	public type Request = {
		claim : Claim;
		reason : Text;
		/// An owner or admin said no. It stays so until the canister's variables change.
		denied : Bool;
		seen_at : Nat64;
	};

	/// Apps shown together under one name, such as a suite of apps that sign in through one canister.
	public type Suite = {
		name : Text;
		/// App keys, in the order given. An app belongs to one suite at most.
		apps : [Text];
		base_url : ?Text;
		icon_path : ?Text;
		/// The app of `apps` the others sign in through, so a person has one
		/// Internet Identity principal in every app of the suite. `null`: each
		/// app signs in on its own.
		sign_in_app : ?Text;
		/// Each app of the suite asks for a platform subdomain made from its
		/// key and the suite's. The operator only keeps the answer: the
		/// platform, which owns those names, reads it here and maps them.
		subdomain : Bool;
		updated_by : Principal;
		updated_at : Nat64;
	};

	public type State = {
		suites : Map.Map<Text, Suite>;
		apps : Map.Map<Text, App>;
		canisters : Map.Map<Principal, Entry>;
		requests : Map.Map<Principal, Request>;
	};

	public type Outcome<T> = { #ok : T; #err : Text };

	// --- text rules ---------------------------------------------------------------------------------------------------------

	/// `raw` with its ends trimmed, or `null` when it is absent or blank. Refused with a control character or past `max` characters.
	public func cleanText(raw : ?Text, what : Text, max : Nat) : Outcome<?Text> {
		let ?t = raw else return #ok(null);
		let trimmed = t.trim(#predicate(func c = c.isWhitespace()));
		if (trimmed == "") return #ok(null);
		for (c in trimmed.chars()) {
			let code = c.toNat32();
			if (code < 0x20 or code == 0x7F) return #err(what # " holds a control character");
		};
		if (trimmed.size() > max) return #err(what # " must be at most " # max.toText() # " characters");
		#ok(?trimmed);
	};

	/// `cleanText`, and an absolute `https://` address. The console checks each address again before it links to it.
	public func cleanHttps(raw : ?Text, what : Text) : Outcome<?Text> {
		switch (cleanText(raw, what, MAX_URL_CHARS)) {
			case (#ok(?t)) if (t.toLower().startsWith(#text "https://")) #ok(?t) else #err(what # " must start with https://");
			case other other;
		};
	};

	/// The fields cleaned, or what is wrong with the first one that is not.
	public func cleanFields(f : Fields) : Outcome<Fields> {
		let name = switch (cleanText(f.name, "name", MAX_NAME_CHARS)) {
			case (#ok(v)) v;
			case (#err(m)) return #err(m);
		};
		let base_url = switch (cleanHttps(f.base_url, "base_url")) {
			case (#ok(v)) v;
			case (#err(m)) return #err(m);
		};
		let open_url = switch (cleanText(f.open_url, "open_url", MAX_URL_CHARS)) {
			case (#ok(v)) v;
			case (#err(m)) return #err(m);
		};
		let icon_path = switch (cleanText(f.icon_path, "icon_path", MAX_PATH_CHARS)) {
			case (#ok(v)) v;
			case (#err(m)) return #err(m);
		};
		let site_protection_secret_path = switch (cleanText(f.site_protection_secret_path, "site_protection_secret_path", MAX_PATH_CHARS)) {
			case (#ok(v)) v;
			case (#err(m)) return #err(m);
		};
		let caffeine_chat_url = switch (cleanHttps(f.caffeine_chat_url, "caffeine_chat_url")) {
			case (#ok(v)) v;
			case (#err(m)) return #err(m);
		};
		let description = switch (cleanText(f.description, "description", MAX_DESCRIPTION_CHARS)) {
			case (#ok(v)) v;
			case (#err(m)) return #err(m);
		};
		#ok({
			name;
			base_url;
			open_url;
			icon_path;
			site_protection_secret_path;
			caffeine_chat_url;
			description;
		});
	};

	// --- the variables ------------------------------------------------------------------------------------------------------

	/// What `vars` ask for, or `null` when they name neither an app nor the canister. A value the rules refuse is left out, as the
	/// console left out one it could not use. Caffeine's draft pool is no app.
	public func claimOf(vars : [{ name : Text; value : Text }]) : ?Claim {
		func get(n : Text) : ?Text {
			switch (vars.find(func v = v.name == n)) {
				case (?v) ?v.value;
				case null null;
			};
		};
		func soft(n : Text, max : Nat) : ?Text {
			switch (cleanText(get(n), n, max)) {
				case (#ok(v)) v;
				case (#err(_)) null;
			};
		};
		func softHttps(n : Text) : ?Text {
			switch (cleanHttps(get(n), n)) {
				case (#ok(v)) v;
				case (#err(_)) null;
			};
		};
		let id = soft("__META_PROJECT_ID", MAX_KEY_CHARS);
		let stamped = soft("__META_PROJECT", MAX_NAME_CHARS);
		// A reclaimed Caffeine draft belongs to no app.
		let pooled = id == ?CAFFEINE_DRAFT_POOL or stamped == ?CAFFEINE_DRAFT_POOL;
		let project = if (pooled) null else stamped;
		let key = if (pooled) null else switch (id) {
			case (?i) ?i;
			case null project;
		};
		let name = soft("__META_NAME", MAX_NAME_CHARS);
		if (key == null and name == null) return null;
		let main = switch (get("__META_MAIN_CANISTER")) {
			case (?v) v.trim(#predicate(func c = c.isWhitespace())).toLower() == "true";
			case null false;
		};
		?{
			key;
			project;
			name;
			main;
			base_url = softHttps("__META_BASE_URL");
			open_url = soft("__META_OPEN_URL", MAX_URL_CHARS);
			icon_path = soft("__META_ICON_PATH", MAX_PATH_CHARS);
			site_protection_secret_path = soft("__META_SITE_PROTECTION_SECRET_PATH", MAX_PATH_CHARS);
			caffeine_chat_url = softHttps("__META_CAFFEINE_CHAT_URL");
			description = soft("__META_DESCRIPTION", MAX_DESCRIPTION_CHARS);
		};
	};

	// --- who agrees ---------------------------------------------------------------------------------------------------------

	/// What the operator knows of one canister when it decides: who controls it, and who asked the operator for it.
	public type Facts = {
		canister : Principal;
		controllers : [Principal];
		creator : ?Principal;
	};

	func controllerKey(controllers : [Principal], operator : Principal) : Text {
		controllers.filter(func c = c != operator).sort().map(func c = c.toText()).values().join(" ");
	};

	/// Why `members` cannot form one app, or `null` when they can. They must have the same controllers; the ones the operator
	/// created must share one creator; and one it did not create must list that creator among its controllers. A controller can
	/// hand a canister to anyone, but only the operator writes the creator. The operator is left out of every controller list: it
	/// joins the main canister to write its domain files.
	public func disagreement(members : [Facts], operator : Principal) : ?Text {
		let keys = Set.empty<Text>();
		for (m in members.values()) keys.add(controllerKey(m.controllers, operator));
		if (keys.size() > 1) return ?"their controllers differ";
		let creators = Set.empty<Principal>();
		for (m in members.values()) {
			switch (m.creator) {
				case (?c) creators.add(c);
				case null ();
			};
		};
		if (creators.size() > 1) return ?"they were created by different principals";
		for (creator in creators.values()) {
			for (m in members.values()) {
				if (m.creator == null and not m.controllers.contains(creator)) {
					return ?(m.canister.toText() # " was not created through this engine and its creator does not control it");
				};
			};
		};
		null;
	};

	public type MainCandidate = { canister : Principal; main : Bool; creator : ?Principal };

	/// The main canister, chosen as the console chose it from the variables. Once any canister has a creator, only those that do may
	/// be main: another may have been created outside the operator and handed over. The one that claims it wins; with no claim, the
	/// first that may be; none when only a canister that may not claims it.
	public func chooseMain(candidates : [MainCandidate]) : ?Principal {
		let recorded = candidates.filter(func c = c.creator != null);
		let eligible = if (recorded.size() > 0) recorded else candidates;
		switch (eligible.find(func c = c.main)) {
			case (?c) return ?c.canister;
			case null ();
		};
		if (candidates.any(func c = c.main)) return null;
		if (eligible.size() > 0) ?eligible[0].canister else null;
	};

	// --- icons --------------------------------------------------------------------------------------------------------------

	/// The picture type `data` starts with: PNG, JPEG or WebP. Nothing else, SVG included: the operator serves icons on its own
	/// origin, which agents sign in through, so it serves nothing a browser could run a script from.
	public func iconType(data : Blob) : ?Text {
		let head = List.empty<Nat8>();
		label reading for (b in data.values()) {
			if (head.size() == 12) break reading;
			head.add(b);
		};
		let h = head.toArray();
		let starts = func(bytes : [Nat8], at : Nat) : Bool {
			if (h.size() < at + bytes.size()) return false;
			for (i in bytes.keys()) if (h[at + i] != bytes[i]) return false;
			true;
		};
		if (starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], 0)) return ?"image/png";
		if (starts([0xFF, 0xD8, 0xFF], 0)) return ?"image/jpeg";
		// "RIFF", the chunk size, then "WEBP".
		if (starts([0x52, 0x49, 0x46, 0x46], 0) and starts([0x57, 0x45, 0x42, 0x50], 8)) return ?"image/webp";
		null;
	};

	/// `bytes` in lowercase hex.
	public func hexOf(bytes : Blob) : Text {
		let digits = "0123456789abcdef".chars().toArray();
		var out = "";
		for (b in bytes.values()) {
			let n = b.toNat();
			out #= digits[n / 16].toText() # digits[n % 16].toText();
		};
		out;
	};

	/// The hash of the operator icon `path` names: the 64 lowercase hex digits it ends with after `/icons/`. `null` for any other
	/// path, such as an icon on the app's own address.
	public func iconHashIn(path : Text) : ?Text {
		let parts = path.split(#text ICONS_PATH).toArray();
		if (parts.size() < 2) return null;
		let hash = parts[parts.size() - 1];
		if (hash.size() != 64) return null;
		for (c in hash.chars()) {
			if (not ((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return null;
		};
		?hash;
	};

	/// The operator icons an app or a suite shows: the ones the operator keeps.
	public func iconsNamed(state : State) : Set.Set<Text> {
		let named = Set.empty<Text>();
		let note = func(path : ?Text) {
			switch (path) {
				case (?p) switch (iconHashIn(p)) {
					case (?hash) named.add(hash);
					case null ();
				};
				case null ();
			};
		};
		for (app in state.apps.values()) note(app.icon_path);
		for (suite in state.suites.values()) note(suite.icon_path);
		named;
	};

	// --- reading ------------------------------------------------------------------------------------------------------------

	public func empty() : State = {
		suites = Map.empty();
		apps = Map.empty();
		canisters = Map.empty();
		requests = Map.empty();
	};

	/// The canisters of `key`, in principal order.
	public func membersOf(state : State, key : Text) : [Principal] {
		state.canisters.entries().filter(func p = p.1.app == ?key).map(func p = p.0).toArray();
	};

	public func appOf(state : State, canister : Principal) : ?Text {
		switch (state.canisters.get(canister)) {
			case (?e) e.app;
			case null null;
		};
	};

	/// The canisters that a delete of `ids` leaves behind in a group it touches, in principal order. An app is deleted whole, and an
	/// app of a suite only with the whole suite, so the group of an id is every canister of its app, or of every app of its suite.
	public func partialDelete(state : State, ids : [Principal]) : [Principal] {
		let asked = Set.fromIter(ids.values(), Principal.compare);
		let groups = Set.empty<Text>();
		for (id in ids.values()) {
			switch (appOf(state, id)) {
				case (?key) {
					let suite = switch (suiteOf(state, key)) {
						case (?s) state.suites.get(s);
						case null null;
					};
					switch (suite) {
						case (?s) for (app in s.apps.values()) groups.add(app);
						case null groups.add(key);
					};
				};
				case null ();
			};
		};
		let missing = Set.empty<Principal>();
		for (key in groups.values()) {
			for (c in membersOf(state, key).values()) {
				if (not asked.contains(c)) missing.add(c);
			};
		};
		missing.values().toArray();
	};

	// --- writing ------------------------------------------------------------------------------------------------------------

	/// Take `canister` out of its app, keeping nothing of it. A `#direct` app loses its main canister if that was it, and goes when it
	/// is left empty; an `#imported` one is added to `touched`, for `rebuild` to settle.
	func leave(state : State, canister : Principal, touched : Set.Set<Text>) {
		let ?entry = state.canisters.get(canister) else return;
		let ?key = entry.app else return;
		state.canisters.add(canister, { entry with app = null });
		switch (state.apps.get(key)) {
			case (?app) {
				switch (app.source) {
					case (#imported) touched.add(key);
					case (#direct) {
						if (membersOf(state, key).size() == 0) {
							forgetApp(state, key);
						} else if (app.main_canister == ?canister) {
							state.apps.add(key, { app with main_canister = null });
						};
					};
				};
			};
			case null ();
		};
	};

	/// Rebuild each `#imported` app in `keys` from its canisters' variables: the main canister by `chooseMain`, the fields from its
	/// claim, the name from its `__META_PROJECT` (else another canister's, else the key). An app left with no canisters goes. A
	/// rebuild that changes nothing keeps the last writer.
	public func rebuild(state : State, keys : Set.Set<Text>, creatorOf : Principal -> ?Principal, by : Principal, now : Nat64) {
		for (key in keys.values()) {
			let current = state.apps.get(key);
			let imported = switch (current) {
				case (?app) app.source == #imported;
				case null true;
			};
			if (imported) {
				let members = membersOf(state, key);
				if (members.size() == 0) {
					forgetApp(state, key);
				} else {
					func claimOfMember(c : Principal) : ?Claim {
						switch (state.canisters.get(c)) {
							case (?e) e.claim;
							case null null;
						};
					};
					let main = chooseMain(
						members.map(
							func c = ({
								canister = c;
								main = switch (claimOfMember(c)) { case (?cl) cl.main; case null false };
								creator = creatorOf(c);
							})
						)
					);
					let mainClaim = switch (main) { case (?m) claimOfMember(m); case null null };
					let firstProject = members.values().filterMap(
						func c = switch (claimOfMember(c)) { case (?cl) cl.project; case null null }
					).next();
					let name = switch (mainClaim) {
						case (?{ project = ?p }) p;
						case _ switch (firstProject) { case (?p) p; case null key };
					};
					let fields : App = switch (mainClaim) {
						case (?cl) {
							{
								name;
								main_canister = main;
								base_url = cl.base_url;
								open_url = cl.open_url;
								icon_path = cl.icon_path;
								site_protection_secret_path = cl.site_protection_secret_path;
								caffeine_chat_url = cl.caffeine_chat_url;
								description = cl.description;
								source = #imported;
								updated_by = by;
								updated_at = now;
							};
						};
						case null {
							{
								name;
								main_canister = main;
								base_url = null;
								open_url = null;
								icon_path = null;
								site_protection_secret_path = null;
								caffeine_chat_url = null;
								description = null;
								source = #imported;
								updated_by = by;
								updated_at = now;
							};
						};
					};
					switch (current) {
						case (?app) {
							if (not sameFields(app, fields)) state.apps.add(key, fields);
						};
						case null state.apps.add(key, fields);
					};
				};
			};
		};
	};

	func sameFields(a : App, b : App) : Bool {
		a.name == b.name and a.main_canister == b.main_canister and a.base_url == b.base_url and a.open_url == b.open_url and a.icon_path == b.icon_path and a.site_protection_secret_path == b.site_protection_secret_path and a.caffeine_chat_url == b.caffeine_chat_url and a.description == b.description and a.source == b.source;
	};

	public type Member = { canister : Principal; name : ?Text };

	/// Write `key` as given: its fields, its whole list of canisters and its main canister. Canisters it lists leave the app they were
	/// in; canisters it no longer lists leave it. The app is `#direct` from then on.
	public func setApp(
		state : State,
		key : Text,
		fields : Fields,
		members : [Member],
		main : ?Principal,
		creatorOf : Principal -> ?Principal,
		by : Principal,
		now : Nat64
	) : Outcome<()> {
		let ?cleanKey = switch (cleanText(?key, "key", MAX_KEY_CHARS)) {
			case (#ok(k)) k;
			case (#err(m)) return #err(m);
		} else return #err("key is required");
		let f = switch (cleanFields(fields)) {
			case (#ok(f)) f;
			case (#err(m)) return #err(m);
		};
		if (members.size() > MAX_CANISTERS_PER_APP) return #err("an app holds at most " # MAX_CANISTERS_PER_APP.toText() # " canisters");
		let listed = Set.empty<Principal>();
		let names = List.empty<(Principal, ?Text)>();
		for (m in members.values()) {
			if (listed.contains(m.canister)) return #err(m.canister.toText() # " is listed twice");
			listed.add(m.canister);
			switch (cleanText(m.name, "the name of " # m.canister.toText(), MAX_NAME_CHARS)) {
				case (#ok(n)) names.add((m.canister, n));
				case (#err(msg)) return #err(msg);
			};
		};
		switch (main) {
			case (?m) if (not listed.contains(m)) return #err("main_canister must be one of the app's canisters");
			case null ();
		};
		if (not state.apps.containsKey(cleanKey) and state.apps.size() >= MAX_APPS) {
			return #err("the engine has " # MAX_APPS.toText() # " apps already");
		};
		var added = 0;
		for (c in listed.values()) if (not state.canisters.containsKey(c)) added += 1;
		if (state.canisters.size() + added > MAX_CANISTERS) {
			return #err("the engine has " # MAX_CANISTERS.toText() # " canisters with a record already");
		};

		let touched = Set.empty<Text>();
		// Those it no longer lists leave first, so a canister moved in from another app is not taken out again. They keep their
		// entry, out of any app: their variables still name this app, and the import must not put them back.
		for (c in membersOf(state, cleanKey).values()) {
			if (not listed.contains(c)) {
				switch (state.canisters.get(c)) {
					case (?e) state.canisters.add(c, { e with app = null });
					case null ();
				};
			};
		};
		for ((c, name) in names.values()) {
			let previous = state.canisters.get(c);
			switch (appOf(state, c)) {
				case (?other) if (other != cleanKey) leave(state, c, touched);
				case null ();
			};
			let claim = switch (previous) { case (?e) e.claim; case null null };
			state.canisters.add(c, { app = ?cleanKey; name; claim });
			state.requests.remove(c);
		};
		state.apps.add(
			cleanKey,
			{
				name = switch (f.name) { case (?n) n; case null cleanKey };
				main_canister = main;
				base_url = f.base_url;
				open_url = f.open_url;
				icon_path = f.icon_path;
				site_protection_secret_path = f.site_protection_secret_path;
				caffeine_chat_url = f.caffeine_chat_url;
				description = f.description;
				source = #direct;
				updated_by = by;
				updated_at = now;
			}
		);
		touched.remove(cleanKey);
		rebuild(state, touched, creatorOf, by, now);
		#ok(());
	};

	/// Take every canister out of `key` and drop it. `false` when there is no such app.
	public func removeApp(state : State, key : Text) : Bool {
		if (not state.apps.containsKey(key)) return false;
		for (c in membersOf(state, key).values()) state.canisters.remove(c);
		forgetApp(state, key);
		true;
	};

	/// Drop the app `key` and take it out of its suite; a suite left with no app goes too.
	func forgetApp(state : State, key : Text) {
		state.apps.remove(key);
		switch (suiteOf(state, key)) {
			case (?suiteKey) {
				switch (state.suites.get(suiteKey)) {
					case (?suite) {
						let rest = suite.apps.filter(func a = a != key);
						if (rest.size() == 0) state.suites.remove(suiteKey) else state.suites.add(suiteKey, { suite with apps = rest; sign_in_app = keptSignIn(suite.sign_in_app, rest) });
					};
					case null ();
				};
			};
			case null ();
		};
	};

	// --- suites -------------------------------------------------------------------------------------------------------------

	/// The suite the app `key` belongs to, if any.
	public func suiteOf(state : State, key : Text) : ?Text {
		for ((suiteKey, suite) in state.suites.entries()) {
			if (suite.apps.contains(key)) return ?suiteKey;
		};
		null;
	};

	/// Write the suite `key`: its name, its whole list of apps and its links. An app it lists leaves the suite it was in; a suite
	/// left with no app goes. Every app must exist.
	public func setSuite(
		state : State,
		key : Text,
		name : ?Text,
		apps : [Text],
		base_url : ?Text,
		icon_path : ?Text,
		sign_in_app : ?Text,
		subdomain : Bool,
		by : Principal,
		now : Nat64
	) : Outcome<()> {
		let ?cleanKey = switch (cleanText(?key, "key", MAX_KEY_CHARS)) {
			case (#ok(k)) k;
			case (#err(m)) return #err(m);
		} else return #err("key is required");
		let cleanName = switch (cleanText(name, "name", MAX_NAME_CHARS)) {
			case (#ok(n)) n;
			case (#err(m)) return #err(m);
		};
		let cleanBase = switch (cleanHttps(base_url, "base_url")) {
			case (#ok(v)) v;
			case (#err(m)) return #err(m);
		};
		let cleanIcon = switch (cleanText(icon_path, "icon_path", MAX_PATH_CHARS)) {
			case (#ok(v)) v;
			case (#err(m)) return #err(m);
		};
		if (apps.size() == 0) return #err("a suite holds at least one app");
		if (apps.size() > MAX_APPS_PER_SUITE) return #err("a suite holds at most " # MAX_APPS_PER_SUITE.toText() # " apps");
		let listed = Set.empty<Text>();
		for (a in apps.values()) {
			if (listed.contains(a)) return #err(a # " is listed twice");
			if (not state.apps.containsKey(a)) return #err("there is no app " # a);
			listed.add(a);
		};
		switch (sign_in_app) {
			case (?s) if (not listed.contains(s)) return #err("sign_in_app names " # s # ", which is not one of the suite's apps");
			case null ();
		};
		if (not state.suites.containsKey(cleanKey) and state.suites.size() >= MAX_SUITES) {
			return #err("the engine has " # MAX_SUITES.toText() # " suites already");
		};
		// The listed apps leave the suites they were in.
		for ((otherKey, other) in state.suites.toArray().values()) {
			if (otherKey != cleanKey) {
				let rest = other.apps.filter(func a = not listed.contains(a));
				if (rest.size() == 0) state.suites.remove(otherKey) else if (rest.size() != other.apps.size()) state.suites.add(otherKey, { other with apps = rest; sign_in_app = keptSignIn(other.sign_in_app, rest) });
			};
		};
		state.suites.add(
			cleanKey,
			{
				name = switch (cleanName) { case (?n) n; case null cleanKey };
				apps;
				base_url = cleanBase;
				icon_path = cleanIcon;
				sign_in_app;
				subdomain;
				updated_by = by;
				updated_at = now;
			}
		);
		#ok(());
	};

	/// A suite's sign-in app while it is still one of `apps`, else none.
	func keptSignIn(signIn : ?Text, apps : [Text]) : ?Text {
		switch (signIn) {
			case (?s) if (apps.find(func(a : Text) : Bool = a == s) != null) ?s else null;
			case null null;
		};
	};

	/// Drop the suite `key`; its apps stay. `false` when there is no such suite.
	public func removeSuite(state : State, key : Text) : Bool {
		if (not state.suites.containsKey(key)) return false;
		state.suites.remove(key);
		true;
	};

	/// Take each canister out of its app and forget it, its request included: a deleted canister, a reclaimed draft.
	public func release(state : State, canisters : [Principal], creatorOf : Principal -> ?Principal, by : Principal, now : Nat64) {
		let touched = Set.empty<Text>();
		for (c in canisters.values()) {
			leave(state, c, touched);
			state.canisters.remove(c);
			state.requests.remove(c);
		};
		rebuild(state, touched, creatorOf, by, now);
	};

	// --- manifests ----------------------------------------------------------------------------------------------------------

	public type ManifestApp = {
		key : Text;
		name : ?Text;
		description : ?Text;
		icon_path : ?Text;
		members : [Member];
		main : ?Principal;
	};

	public type Manifest = {
		apps : [ManifestApp];
		suite : ?{ key : Text; name : ?Text; sign_in : ?Text; subdomain : Bool };
	};

	/// What `args` asks for, with each `main` and the suite's `sign_in` resolved, or what is wrong with it. Only what the manifest
	/// says of itself is checked here; `setApp` and `setSuite` check each record when it is written.
	public func manifestOf(args : Types.ApplyManifestArgs) : Outcome<Manifest> {
		let listed = switch (args.apps) { case (?a) a; case null [] };
		if (listed.size() == 0) return #err("the manifest lists no app");
		if (args.suite != null and listed.size() > MAX_APPS_PER_SUITE) {
			return #err("a suite holds at most " # MAX_APPS_PER_SUITE.toText() # " apps");
		};
		let apps = List.empty<ManifestApp>();
		let keys = Set.empty<Text>();
		let owners = Map.empty<Principal, Text>();
		for (a in listed.values()) {
			let key = switch (cleanText(a.key, "key", MAX_KEY_CHARS)) {
				case (#ok(?k)) k;
				case (#ok(null)) return #err("every app needs a key");
				case (#err(m)) return #err(m);
			};
			if (keys.contains(key)) return #err("the app " # key # " is listed twice");
			keys.add(key);
			let canisters = switch (a.canisters) { case (?c) c; case null [] };
			if (canisters.size() == 0) return #err("the app " # key # " lists no canister");
			if (canisters.size() > MAX_CANISTERS_PER_APP) {
				return #err("the app " # key # ": an app holds at most " # MAX_CANISTERS_PER_APP.toText() # " canisters");
			};
			let named = Map.empty<Text, Principal>();
			let members = List.empty<Member>();
			for (c in canisters.values()) {
				let ?id = c.canister_id else return #err("the app " # key # ": every canister needs a canister_id");
				switch (owners.get(id)) {
					case (?other) {
						return #err(if (other == key) "the app " # key # " lists " # id.toText() # " twice" else id.toText() # " is in two apps, " # other # " and " # key);
					};
					case null owners.add(id, key);
				};
				switch (cleanText(c.name, "the name of " # id.toText(), MAX_NAME_CHARS)) {
					case (#ok(?n)) {
						if (named.containsKey(n)) return #err("the app " # key # " names two canisters " # n);
						named.add(n, id);
					};
					case (#ok(null)) ();
					case (#err(m)) return #err(m);
				};
				members.add({ canister = id; name = c.label_ });
			};
			if (owners.size() > MAX_CANISTERS_PER_MANIFEST) {
				return #err("a manifest lists at most " # MAX_CANISTERS_PER_MANIFEST.toText() # " canisters");
			};
			let main = switch (cleanText(a.main, "main", MAX_NAME_CHARS)) {
				case (#ok(?m)) switch (named.get(m)) {
					case (?id) ?id;
					case null return #err("the app " # key # ": main names " # m # ", which is not one of its canisters");
				};
				case (#ok(null)) null;
				case (#err(m)) return #err(m);
			};
			apps.add({
				key;
				name = a.name;
				description = a.description;
				icon_path = a.icon_path;
				members = members.toArray();
				main;
			});
		};
		let suite = switch (args.suite) {
			case (?s) {
				let key = switch (cleanText(s.key, "the suite's key", MAX_KEY_CHARS)) {
					case (#ok(?k)) k;
					case (#ok(null)) return #err("the suite needs a key");
					case (#err(m)) return #err(m);
				};
				let sign_in = switch (cleanText(s.sign_in, "sign_in", MAX_KEY_CHARS)) {
					case (#ok(?k)) if (keys.contains(k)) ?k else return #err("sign_in names " # k # ", which is not one of the manifest's apps");
					case (#ok(null)) null;
					case (#err(m)) return #err(m);
				};
				?{ key; name = s.name; sign_in; subdomain = s.subdomain == ?true };
			};
			case null null;
		};
		#ok({ apps = apps.toArray(); suite });
	};

	/// A copy that later writes to `state` leave as it is. The records themselves are immutable, so the maps are all there is to copy.
	public func clone(state : State) : State = {
		suites = state.suites.clone();
		apps = state.apps.clone();
		canisters = state.canisters.clone();
		requests = state.requests.clone();
	};

	/// Make `state` hold what `saved` holds: `state` is the one the actor keeps, so it is refilled where it stands.
	public func restore(state : State, saved : State) {
		state.suites.clear();
		for ((k, v) in saved.suites.entries()) state.suites.add(k, v);
		state.apps.clear();
		for ((k, v) in saved.apps.entries()) state.apps.add(k, v);
		state.canisters.clear();
		for ((k, v) in saved.canisters.entries()) state.canisters.add(k, v);
		state.requests.clear();
		for ((k, v) in saved.requests.entries()) state.requests.add(k, v);
	};

	/// Put every app `state` still holds back into the suite it had in `saved`. An app that loses its last canister goes, and its
	/// place in a suite with it; one that is written again in the same batch is the same app and keeps that place.
	public func keepSuites(state : State, saved : State) {
		state.suites.clear();
		for ((key, suite) in saved.suites.entries()) {
			let rest = suite.apps.filter(func a = state.apps.containsKey(a));
			if (rest.size() == suite.apps.size()) {
				state.suites.add(key, suite);
			} else if (rest.size() > 0) {
				state.suites.add(key, { suite with apps = rest; sign_in_app = keptSignIn(suite.sign_in_app, rest) });
			};
		};
	};

	// --- the import ---------------------------------------------------------------------------------------------------------

	public type Observation = {
		canister : Principal;
		/// `#gone`: the management canister no longer knows it.
		seen : {
			#gone;
			#status : { vars : [{ name : Text; value : Text }]; controllers : [Principal] };
		};
	};

	public type ImportOutcome = {
		accepted : [Principal];
		pending : [Principal];
		released : [Principal];
		failed : [(Principal, Text)];
	};

	/// Whether `next` differs from `previous` in the canister's own name alone, which names nothing but that canister.
	func onlyNameDiffers(previous : ?Claim, next : Claim) : Bool {
		switch (previous) {
			case (?p) ({ p with name = null } : Claim) == ({ next with name = null } : Claim);
			case null false;
		};
	};

	/// Apply what the observed canisters' variables ask for. `observations` must hold every canister of each app a newcomer asks to
	/// join, and of each imported app an observed member belongs to, besides the canisters asked about: the rule weighs them all. A
	/// member whose variables change more than its own name is weighed with its app again, as a newcomer is.
	public func applyImport(
		state : State,
		observations : [Observation],
		operator : Principal,
		creatorOf : Principal -> ?Principal,
		by : Principal,
		now : Nat64
	) : ImportOutcome {
		let accepted = List.empty<Principal>();
		let pending = List.empty<Principal>();
		let released = List.empty<Principal>();
		let failed = List.empty<(Principal, Text)>();
		let touched = Set.empty<Text>();
		let controllersOf = Map.empty<Principal, [Principal]>();
		let newcomers = Map.empty<Text, List.List<(Principal, Claim)>>();
		// Members of an imported app whose variables now say more than their own name: the app is weighed again before it takes them.
		let changed = Map.empty<Text, List.List<(Principal, Claim)>>();

		for (o in observations.values()) {
			if (o.canister == operator) {
				// The console shows the operator on its own row.
			} else switch (o.seen) {
				case (#gone) {
					if (state.canisters.containsKey(o.canister) or state.requests.containsKey(o.canister)) {
						leave(state, o.canister, touched);
						state.canisters.remove(o.canister);
						state.requests.remove(o.canister);
						released.add(o.canister);
					};
				};
				case (#status(s)) {
					controllersOf.add(o.canister, s.controllers);
					let claim = claimOf(s.vars);
					let entry = state.canisters.get(o.canister);
					let currentApp = switch (entry) { case (?e) e.app; case null null };
					let direct = switch (currentApp) {
						case (?k) switch (state.apps.get(k)) { case (?a) a.source == #direct; case null false };
						case null false;
					};
					if (direct) {
						// Its app was written with `setApp`: the variables are only remembered.
						switch (entry) {
							case (?e) state.canisters.add(o.canister, { e with claim = claim });
							case null ();
						};
						state.requests.remove(o.canister);
					} else switch (claim) {
						case null {
							if (entry != null) {
								leave(state, o.canister, touched);
								state.canisters.remove(o.canister);
								released.add(o.canister);
							};
							state.requests.remove(o.canister);
						};
						case (?cl) {
							switch (cl.key) {
								case (?k) {
									if (currentApp == ?k) {
										let previous = switch (entry) { case (?e) e.claim; case null null };
										if (previous == claim) {
											// Back to what the app holds: a change it asked for earlier is withdrawn, so an approval
											// can't apply it later.
											state.requests.remove(o.canister);
										} else if (onlyNameDiffers(previous, cl)) {
											state.canisters.add(o.canister, { app = ?k; name = cl.name; claim });
											state.requests.remove(o.canister);
											touched.add(k);
										} else {
											let list = switch (changed.get(k)) {
												case (?l) l;
												case null {
													let l = List.empty<(Principal, Claim)>();
													changed.add(k, l);
													l;
												};
											};
											list.add((o.canister, cl));
										};
									} else if (currentApp == null and (switch (entry) { case (?e) e.claim == claim; case null false })) {
										// Its variables say what they said when it was last read: still waiting, denied, or taken out of
										// the app by `setApp`. Nothing new to decide.
									} else {
										leave(state, o.canister, touched);
										if (entry != null or state.canisters.size() < MAX_CANISTERS) {
											state.canisters.add(o.canister, { app = null; name = cl.name; claim });
										};
										let list = switch (newcomers.get(k)) {
											case (?l) l;
											case null {
												let l = List.empty<(Principal, Claim)>();
												newcomers.add(k, l);
												l;
											};
										};
										list.add((o.canister, cl));
									};
								};
								case null {
									// It names only itself.
									leave(state, o.canister, touched);
									if (entry != null or state.canisters.size() < MAX_CANISTERS) {
										state.canisters.add(o.canister, { app = null; name = cl.name; claim });
									} else {
										failed.add((o.canister, "the engine has " # MAX_CANISTERS.toText() # " canisters with a record already"));
									};
									state.requests.remove(o.canister);
								};
							};
						};
					};
				};
			};
		};

		func request(c : Principal, cl : Claim, reason : Text) {
			if (state.requests.containsKey(c) or state.requests.size() < MAX_REQUESTS) {
				state.requests.add(c, { claim = cl; reason; denied = false; seen_at = now });
				pending.add(c);
			} else {
				failed.add((c, "the engine has " # MAX_REQUESTS.toText() # " requests waiting already"));
			};
		};

		func factsOf(canisters : [Principal]) : { #facts : [Facts]; #unread : Principal } {
			let facts = List.empty<Facts>();
			for (c in canisters.values()) {
				switch (controllersOf.get(c)) {
					case (?cs) facts.add({ canister = c; controllers = cs; creator = creatorOf(c) });
					case null return #unread(c);
				};
			};
			#facts(facts.toArray());
		};

		for ((key, changes) in changed.entries()) {
			let live = changes.filter(
				func p = switch (state.requests.get(p.0)) {
					case (?r) not (r.denied and r.claim == p.1);
					case null true;
				}
			).toArray();
			if (live.size() > 0) {
				let verdict = switch (factsOf(membersOf(state, key))) {
					case (#unread(c)) ?("the operator could not read " # c.toText() # ", a canister of the app");
					case (#facts(f)) disagreement(f, operator);
				};
				switch (verdict) {
					case (?reason) for ((c, cl) in live.values()) request(c, cl, reason);
					case null {
						for ((c, cl) in live.values()) {
							state.canisters.add(c, { app = ?key; name = cl.name; claim = ?cl });
							state.requests.remove(c);
						};
						touched.add(key);
					};
				};
			};
		};

		for ((key, asking) in newcomers.entries()) {
			let live = asking.filter(
				func p = switch (state.requests.get(p.0)) {
					case (?r) not (r.denied and r.claim == p.1);
					case null true;
				}
			).toArray();
			if (live.size() > 0) {
				func ask(reason : Text) {
					for ((c, cl) in live.values()) request(c, cl, reason);
				};
				let current = state.apps.get(key);
				let members = membersOf(state, key);
				switch (current) {
					case (?{ source = #direct }) ask("the app was set directly; an owner or admin can add it");
					case _ {
						if (current == null and state.apps.size() >= MAX_APPS) {
							ask("the engine has " # MAX_APPS.toText() # " apps already");
						} else if (members.size() + live.size() > MAX_CANISTERS_PER_APP) {
							ask("an app holds at most " # MAX_CANISTERS_PER_APP.toText() # " canisters");
						} else {
							let facts = List.empty<Facts>();
							var unread : ?Principal = null;
							for (c in members.values()) {
								switch (controllersOf.get(c)) {
									case (?cs) facts.add({ canister = c; controllers = cs; creator = creatorOf(c) });
									case null unread := ?c;
								};
							};
							for ((c, _) in live.values()) {
								switch (controllersOf.get(c)) {
									case (?cs) facts.add({ canister = c; controllers = cs; creator = creatorOf(c) });
									case null unread := ?c;
								};
							};
							switch (unread) {
								case (?c) ask("the operator could not read " # c.toText() # ", a canister of the app");
								case null {
									switch (disagreement(facts.toArray(), operator)) {
										case (?reason) ask(reason);
										case null {
											for ((c, cl) in live.values()) {
												if (state.canisters.containsKey(c) or state.canisters.size() < MAX_CANISTERS) {
													state.canisters.add(c, { app = ?key; name = cl.name; claim = ?cl });
													state.requests.remove(c);
													accepted.add(c);
												} else {
													failed.add((c, "the engine has " # MAX_CANISTERS.toText() # " canisters with a record already"));
												};
											};
											touched.add(key);
										};
									};
								};
							};
						};
					};
				};
			};
		};

		rebuild(state, touched, creatorOf, by, now);
		{
			accepted = accepted.toArray();
			pending = pending.toArray();
			released = released.toArray();
			failed = failed.toArray();
		};
	};

	/// Decide the requests that ask to join `key`. Accepted, they join it (an app made for them is `#imported`); denied, they stay
	/// denied until their canisters' variables change. `#err` when none is waiting.
	public func resolve(
		state : State,
		key : Text,
		accept : Bool,
		creatorOf : Principal -> ?Principal,
		by : Principal,
		now : Nat64
	) : Outcome<Nat> {
		let waiting = state.requests.entries().filter(func p = p.1.claim.key == ?key and not p.1.denied).toArray();
		if (waiting.size() == 0) return #err("no request asks to join " # key);
		if (not accept) {
			for ((c, r) in waiting.values()) state.requests.add(c, { r with denied = true });
			return #ok(waiting.size());
		};
		let current = state.apps.get(key);
		if (current == null and state.apps.size() >= MAX_APPS) return #err("the engine has " # MAX_APPS.toText() # " apps already");
		// A member asking for a change is counted once, as a member.
		let joining = waiting.filter(
			func p = switch (state.canisters.get(p.0)) {
				case (?e) e.app != ?key;
				case null true;
			}
		).size();
		if (membersOf(state, key).size() + joining > MAX_CANISTERS_PER_APP) {
			return #err("an app holds at most " # MAX_CANISTERS_PER_APP.toText() # " canisters");
		};
		let unrecorded = waiting.filter(func p = not state.canisters.containsKey(p.0)).size();
		if (state.canisters.size() + unrecorded > MAX_CANISTERS) {
			return #err("the engine has " # MAX_CANISTERS.toText() # " canisters with a record already");
		};
		let touched = Set.empty<Text>();
		for ((c, r) in waiting.values()) {
			leave(state, c, touched);
			state.canisters.add(c, { app = ?key; name = r.claim.name; claim = ?r.claim });
			state.requests.remove(c);
		};
		switch (current) {
			case (?{ source = #direct }) ();
			case _ touched.add(key);
		};
		rebuild(state, touched, creatorOf, by, now);
		#ok(waiting.size());
	};

	// --- views --------------------------------------------------------------------------------------------------------------

	public func view(state : State) : Types.GetAppsResult {
		let apps = state.apps.entries().map(
			func p = (
				{
					key = ?p.0;
					name = ?p.1.name;
					canisters = ?membersOf(state, p.0).map(
						func c = (
							{
								canister_id = ?c;
								name = switch (state.canisters.get(c)) { case (?e) e.name; case null null };
							} : Types.AppCanister
						)
					);
					main_canister = p.1.main_canister;
					base_url = p.1.base_url;
					open_url = p.1.open_url;
					icon_path = p.1.icon_path;
					site_protection_secret_path = p.1.site_protection_secret_path;
					caffeine_chat_url = p.1.caffeine_chat_url;
					description = p.1.description;
					source = ?p.1.source;
					updated_by = ?p.1.updated_by;
					updated_at = ?p.1.updated_at;
				} : Types.App
			)
		).toArray();
		let named = state.canisters.entries().filter(func p = p.1.app == null).map(
			func p = ({ canister_id = ?p.0; name = p.1.name } : Types.AppCanister)
		).toArray();
		let requests = state.requests.entries().map(
			func p = (
				{
					canister_id = ?p.0;
					key = p.1.claim.key;
					name = p.1.claim.project;
					canister_name = p.1.claim.name;
					main = ?p.1.claim.main;
					base_url = p.1.claim.base_url;
					open_url = p.1.claim.open_url;
					icon_path = p.1.claim.icon_path;
					site_protection_secret_path = p.1.claim.site_protection_secret_path;
					caffeine_chat_url = p.1.claim.caffeine_chat_url;
					description = p.1.claim.description;
					reason = ?p.1.reason;
					denied = ?p.1.denied;
					seen_at = ?p.1.seen_at;
				} : Types.AppRequest
			)
		).toArray();
		let suites = state.suites.entries().map(
			func p = (
				{
					key = ?p.0;
					name = ?p.1.name;
					apps = ?p.1.apps;
					base_url = p.1.base_url;
					icon_path = p.1.icon_path;
					sign_in_app = p.1.sign_in_app;
					subdomain = ?p.1.subdomain;
					updated_by = ?p.1.updated_by;
					updated_at = ?p.1.updated_at;
				} : Types.AppSuite
			)
		).toArray();
		{ apps = ?apps; canisters = ?named; requests = ?requests; suites = ?suites };
	};

};
