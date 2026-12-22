/// engine-operator: bundles, the canisters that trust each other.
///
/// A bundle is a named list of canisters already on the engine, with one of
/// them optionally marked as the canister the others sign in through. The
/// operator installs nothing for it: it only keeps the list, so a canister
/// can ask who else is in its bundle instead of being told canister by
/// canister. A canister is in at most one bundle.

import Array "mo:core/Array";
import Char "mo:core/Char";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Option "mo:core/Option";
import Principal "mo:core/Principal";
import Set "mo:core/Set";
import Text "mo:core/Text";

module {

	public let MAX_BUNDLES : Nat = 50;
	public let MAX_CANISTERS_PER_BUNDLE : Nat = 200;
	public let MAX_NAME_CHARS : Nat = 64;
	public let MAX_CANISTER_NAME_CHARS : Nat = 128;
	public let MAX_DISPLAY_NAME_CHARS : Nat = 64;
	public let MAX_ICON_CHARS : Nat = 512;

	/// A canister of a bundle under the name the others find it by
	/// ("open-team/backend"), the domains the bundle asked for it, and the
	/// name and icon people see for it ("OpenHR"), which the operator passes
	/// on in `on_config_update` and the console shows. `icon` is an https
	/// address or a path the canister serves ("/icon.svg").
	public type Canister = {
		name : Text;
		canister_id : Principal;
		domains : [Text];
		display_name : ?Text;
		icon : ?Text;
	};

	/// One canister's entry in `on_config_update`, as certified-assets takes
	/// it from 1.1.0, as 1.1.0-beta.5 did (`CanisterConfig` in its
	/// `certified-assets.did`). Those releases write only what the payload
	/// lists, so `domains` ends with the canister's own address
	/// (`<id>.icp.net`), after the domains a reader such as a backend takes
	/// the first of, and `derivation_origin` is the hostname the canister's
	/// pages derive their Internet Identity principals for: the address of
	/// the canister the group signs in through, else its own. The canister
	/// that serves that hostname lists the domains of every canister that
	/// names it. Releases before 1.1.0-beta.5 read the field as another type
	/// or not at all, and take every canister as its own origin.
	/// `display_name` and `icon` are for a canister that shows its siblings,
	/// such as a launcher; certified-assets does not declare them, so Candid
	/// drops them.
	public type CanisterConfig = {
		canister_id : Principal;
		domains : [Text];
		derivation_origin : ?Text;
		display_name : ?Text;
		icon : ?Text;
	};

	/// The argument of `on_config_update`: every canister of the bundle under
	/// its name in the bundle, so each one finds its own entry by id and may
	/// read its siblings'.
	public type ConfigUpdate = [(Text, CanisterConfig)];

	/// What certified-assets answers `on_config_update`; `#Err` says why it
	/// wrote nothing, under a `CAC-` code that keeps its meaning across
	/// releases.
	public type ConfigUpdateResult = { #Ok; #Err : { code : Text; message : Text } };

	/// certified-assets' code for a write refused while a sync or another
	/// upload holds the canister; the same call goes through later.
	let BUSY_CODE : Text = "CAC-007";

	/// Internet Identity reads at most this many `ii-alternative-origins`,
	/// and certified-assets refuses a config that would list more.
	public let MAX_ALTERNATIVE_ORIGINS : Nat = 100;

	public type Bundle = {
		name : Text;
		/// The name of one of `canisters`.
		sign_in : ?Text;
		canisters : [Canister];
		updated_by : Principal;
		updated_at : Nat64;
	};

	/// `byCanister` is the bundle each canister is in, kept beside the
	/// bundles so a membership question costs one lookup.
	public type State = {
		byName : Map.Map<Text, Bundle>;
		byCanister : Map.Map<Principal, Text>;
	};

	public func empty() : State = {
		byName = Map.empty<Text, Bundle>();
		byCanister = Map.empty<Principal, Text>();
	};

	func nameChar(c : Char) : Bool = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.';

	func startsPlain(t : Text) : Bool {
		switch (t.chars().next()) {
			case (?c) Char.isAlphabetic(c) or Char.isDigit(c);
			case null false;
		};
	};

	/// Why `name` cannot name a bundle, or `null`.
	public func nameRefusal(name : Text) : ?Text {
		if (name.size() == 0) return ?"name is required";
		if (name.size() > MAX_NAME_CHARS) return ?("name is longer than " # Nat.toText(MAX_NAME_CHARS) # " characters");
		for (c in name.chars()) {
			if (not nameChar(c)) return ?"name holds only a-z, 0-9, '-', '_' and '.'";
		};
		if (not startsPlain(name)) return ?"name starts with a letter or a digit";
		null;
	};

	/// `text` as a name a bundle takes: lowercase, a character a name may not
	/// hold as `-`, from its first letter or digit, at most 60 characters.
	/// "Open Team" becomes "open-team"; an empty result is "app".
	public func slug(text : Text) : Text {
		var out = "";
		var started = false;
		for (c in Text.toLower(text).chars()) {
			if (Text.size(out) < 60) {
				let plain = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
				if (plain or started) {
					out #= if (nameChar(c)) Char.toText(c) else "-";
					started := true;
				};
			};
		};
		if (out == "") "app" else out;
	};

	/// A canister's name is plain parts joined by `/` ("open-team/backend").
	func canisterNameRefusal(name : Text) : ?Text {
		if (name.size() == 0) return ?"every canister needs a name";
		if (name.size() > MAX_CANISTER_NAME_CHARS) return ?(name # ": the name is longer than " # Nat.toText(MAX_CANISTER_NAME_CHARS) # " characters");
		for (part in Text.split(name, #char '/')) {
			if (part.size() == 0 or not startsPlain(part)) return ?(name # ": each part of a name starts with a letter or a digit");
			for (c in part.chars()) {
				if (not nameChar(c)) return ?(name # ": a name holds only a-z, 0-9, '-', '_', '.' and '/'");
			};
		};
		null;
	};

	/// An icon is an https address, or a path the canister serves. Anything
	/// else (`http:`, `data:`, `javascript:`) would reach every page that
	/// draws it.
	func iconRefusal(icon : Text) : ?Text {
		if (icon.size() == 0) return ?"the icon is empty";
		if (icon.size() > MAX_ICON_CHARS) return ?("the icon is longer than " # Nat.toText(MAX_ICON_CHARS) # " characters");
		for (c in icon.chars()) {
			if (Char.isWhitespace(c) or Char.toNat32(c) < 0x20 or c == '\"' or c == '<' or c == '>') return ?"the icon holds a space or a character a URL may not";
		};
		let path = Text.startsWith(icon, #char '/') and not Text.startsWith(icon, #text "//");
		let https = Text.startsWith(icon, #text "https://") and icon.size() > 8;
		if (not path and not https) return ?"the icon is an https:// address or a path such as /icon.svg";
		null;
	};

	/// The icon as an address: a path is served by the canister itself.
	/// An icon the operator keeps is already an address, on the operator.
	public func iconUrl(id : Principal, icon : Text) : Text {
		if (Text.startsWith(icon, #char '/')) "https://" # Principal.toText(id) # ".icp0.io" # icon else icon;
	};

	/// Why the bundle `name` cannot be written as given, or `null`.
	public func refusal(state : State, name : Text, signIn : ?Text, canisters : [Canister]) : ?Text {
		switch (nameRefusal(name)) {
			case (?m) return ?m;
			case null ();
		};
		if (canisters.size() == 0) return ?"a bundle lists at least one canister";
		if (canisters.size() > MAX_CANISTERS_PER_BUNDLE) return ?("a bundle holds at most " # Nat.toText(MAX_CANISTERS_PER_BUNDLE) # " canisters");
		if (not Map.containsKey(state.byName, Text.compare, name) and Map.size(state.byName) >= MAX_BUNDLES) {
			return ?("an engine holds at most " # Nat.toText(MAX_BUNDLES) # " bundles");
		};
		let names = Set.empty<Text>();
		let ids = Set.empty<Principal>();
		for (c in canisters.vals()) {
			switch (canisterNameRefusal(c.name)) {
				case (?m) return ?m;
				case null ();
			};
			switch (c.display_name) {
				case (?d) {
					if (d.size() == 0) return ?(c.name # ": the display name is empty");
					if (d.size() > MAX_DISPLAY_NAME_CHARS) return ?(c.name # ": the display name is longer than " # Nat.toText(MAX_DISPLAY_NAME_CHARS) # " characters");
				};
				case null ();
			};
			switch (c.icon) {
				case (?i) switch (iconRefusal(i)) {
					case (?m) return ?(c.name # ": " # m);
					case null ();
				};
				case null ();
			};
			if (Set.contains(names, Text.compare, c.name)) return ?(c.name # " is listed twice");
			if (Set.contains(ids, Principal.compare, c.canister_id)) return ?(Principal.toText(c.canister_id) # " is listed twice");
			Set.add(names, Text.compare, c.name);
			Set.add(ids, Principal.compare, c.canister_id);
			switch (Map.get(state.byCanister, Principal.compare, c.canister_id)) {
				case (?other) if (other != name) return ?(Principal.toText(c.canister_id) # " is in the bundle " # other);
				case null ();
			};
		};
		switch (signIn) {
			case (?s) if (not Set.contains(names, Text.compare, s)) return ?("sign_in names " # s # ", which is not one of the canisters");
			case null ();
		};
		originsRefusal(signIn != null, Array.map<Canister, Nat>(canisters, func(c) = listedOf(c.canister_id, c.domains).size()));
	};

	/// Why certified assets would refuse a config in which the canisters list
	/// these many names each (`listedOf`), counted as it counts them: signing
	/// in through one canister, that one lists them all; without, each lists
	/// its own.
	public func originsRefusal(together : Bool, listed : [Nat]) : ?Text {
		var origins = 0;
		for (n in listed.vals()) origins := if (together) origins + n else Nat.max(origins, n);
		if (origins > MAX_ALTERNATIVE_ORIGINS) {
			return ?("Internet Identity takes at most " # Nat.toText(MAX_ALTERNATIVE_ORIGINS) # " alternative origins, and this one would list " # Nat.toText(origins));
		};
		null;
	};

	/// Write the bundle `name` as given, replacing its whole list.
	public func set(state : State, name : Text, signIn : ?Text, canisters : [Canister], by : Principal, now : Nat64) : {
		#ok;
		#err : Text;
	} {
		switch (refusal(state, name, signIn, canisters)) {
			case (?m) return #err(m);
			case null ();
		};
		drop(state, name);
		Map.add(state.byName, Text.compare, name, { name; sign_in = signIn; canisters; updated_by = by; updated_at = now });
		for (c in canisters.vals()) Map.add(state.byCanister, Principal.compare, c.canister_id, name);
		#ok;
	};

	func drop(state : State, name : Text) {
		switch (Map.take(state.byName, Text.compare, name)) {
			case (?b) for (c in b.canisters.vals()) Map.remove(state.byCanister, Principal.compare, c.canister_id);
			case null ();
		};
	};

	/// Whether there was a bundle `name` to remove.
	public func remove(state : State, name : Text) : Bool {
		let had = Map.containsKey(state.byName, Text.compare, name);
		drop(state, name);
		had;
	};

	/// Take a canister that left the engine out of its bundle. A bundle left
	/// with no canister goes; one that signed in through it has no sign-in.
	/// Every canister in a bundle.
	public func canisterIds(state : State) : [Principal] = Iter.toArray(Map.keys(state.byCanister));

	public func forget(state : State, id : Principal) {
		let ?name = Map.take(state.byCanister, Principal.compare, id) else return;
		let ?b = Map.get(state.byName, Text.compare, name) else return;
		let gone = Array.find<Canister>(b.canisters, func(c) = c.canister_id == id);
		let rest = Array.filter<Canister>(b.canisters, func(c) = c.canister_id != id);
		if (rest.size() == 0) {
			Map.remove(state.byName, Text.compare, name);
			return;
		};
		let signIn = switch (gone, b.sign_in) {
			case (?g, ?s) if (g.name == s) null else ?s;
			case _ b.sign_in;
		};
		Map.add(state.byName, Text.compare, name, { b with canisters = rest; sign_in = signIn });
	};

	public func get(state : State, name : Text) : ?Bundle = Map.get(state.byName, Text.compare, name);

	public func list(state : State) : [Bundle] = Iter.toArray(Map.values(state.byName));

	/// The bundle `id` is in.
	public func of(state : State, id : Principal) : ?Bundle {
		let ?name = Map.get(state.byCanister, Principal.compare, id) else return null;
		Map.get(state.byName, Text.compare, name);
	};

	/// Whether `a` and `b` are canisters of one bundle: the trust question.
	public func together(state : State, a : Principal, b : Principal) : Bool {
		switch (Map.get(state.byCanister, Principal.compare, a), Map.get(state.byCanister, Principal.compare, b)) {
			case (?x, ?y) x == y;
			case _ false;
		};
	};

	public func idOf(b : Bundle, name : Text) : ?Principal {
		switch (Array.find<Canister>(b.canisters, func(c) = c.name == name)) {
			case (?c) ?c.canister_id;
			case null null;
		};
	};

	public func signInOf(b : Bundle) : ?Principal {
		let ?s = b.sign_in else return null;
		idOf(b, s);
	};

	/// The canister `id` signs in through: the one its bundle names, unless
	/// that is `id` itself.
	public func signInFor(state : State, id : Principal) : ?Principal {
		let ?b = of(state, id) else return null;
		switch (signInOf(b)) {
			case (?l) if (l == id) null else ?l;
			case null null;
		};
	};

	/// Whether a bundle names `id` as the canister its others sign in through.
	public func isSignIn(state : State, id : Principal) : Bool {
		switch (of(state, id)) {
			case (?b) signInOf(b) == ?id;
			case null false;
		};
	};

	/// What the sign-in canister `id` lists so that Internet Identity accepts a sign-in from any canister of its bundle: every
	/// canister's address, its own included, since Internet Identity follows a custom domain to its canister, the sign-in
	/// canister's own domain too, and looks for that canister's address. Empty when `id` is not a bundle's sign-in canister.
	public func signInAddresses(state : State, id : Principal) : [Text] {
		let ?b = of(state, id) else return [];
		if (signInOf(b) != ?id) return [];
		Array.map<Canister, Text>(b.canisters, func(c) = "https://" # Principal.toText(c.canister_id) # ".icp.net");
	};

	/// The domains the bundle `name` asked for `id`.
	public func domainsOf(state : State, name : Text, id : Principal) : [Text] {
		let ?b = get(state, name) else return [];
		switch (Array.find<Canister>(b.canisters, func(c) = c.canister_id == id)) {
			case (?c) c.domains;
			case null [];
		};
	};

	/// The bundle a question about `name` is answered from: the one named,
	/// else the asker's own, else the only bundle that has `name`.
	public func scope(state : State, asker : Principal, bundle : ?Text, name : Text) : ?Bundle {
		switch (bundle) {
			case (?n) return get(state, n);
			case null ();
		};
		switch (of(state, asker)) {
			case (?own) return ?own;
			case null ();
		};
		var found : ?Bundle = null;
		for (b in Map.values(state.byName)) {
			if (idOf(b, name) != null) {
				if (found != null) return null;
				found := ?b;
			};
		};
		found;
	};

	/// A canister's own address as a bare hostname, the form
	/// `on_config_update` takes names in.
	public func hostOf(id : Principal) : Text = Principal.toText(id) # ".icp.net";

	/// The names a canister with these `domains` lists in `on_config_update`:
	/// each domain, then its own address, the address not twice.
	public func listedOf(id : Principal, domains : [Text]) : [Text] {
		let own = hostOf(id);
		Array.concat(Array.filter<Text>(domains, func(d) = d != own), [own]);
	};

	/// One canister's entry in `on_config_update`. `group` is the canister
	/// every canister of the payload signs in through, when there is one;
	/// without it each canister derives principals for its own address.
	public func entryOf(id : Principal, domains : [Text], group : ?Principal, display_name : ?Text, icon : ?Text) : CanisterConfig {
		{
			canister_id = id;
			domains = listedOf(id, domains);
			derivation_origin = ?hostOf(Option.get(group, id));
			display_name;
			icon;
		};
	};

	/// What the operator sends every canister of `b` in `on_config_update`.
	/// `domainsOf` is what a canister is served at now, whoever gave it the
	/// name, so a domain the platform mapped reaches the canister too.
	public func configUpdate(b : Bundle, domainsOf : Principal -> [Text]) : ConfigUpdate {
		configUpdateWith(b, domainsOf, func(_) = { name = null; icon = null });
	};

	/// `configUpdate`, with the name and icon of the app a canister belongs
	/// to (`appOf`, the icon as an address) for a canister the bundle gives
	/// none: an app's name and icon are set on the app, once, whether or not
	/// it is in a bundle.
	public func configUpdateWith(b : Bundle, domainsOf : Principal -> [Text], appOf : Principal -> { name : ?Text; icon : ?Text }) : ConfigUpdate {
		let signIn = signInOf(b);
		Array.map<Canister, (Text, CanisterConfig)>(
			b.canisters,
			func(c) {
				let app = appOf(c.canister_id);
				(
					c.name,
					entryOf(
						c.canister_id,
						domainsOf(c.canister_id),
						signIn,
						switch (c.display_name) { case (?d) ?d; case null app.name },
						switch (c.icon) {
							case (?i) ?iconUrl(c.canister_id, i);
							case null app.icon;
						}
					)
				);
			}
		);
	};

	/// What a canister that left its bundle is sent once: its own entry
	/// alone, deriving principals for its own address, so a canister that
	/// listed the bundle's apps for sign-in stops listing them. It has no name
	/// in a bundle any more, and certified-assets does not read the name.
	public func leaverConfig(id : Principal, domains : [Text]) : ConfigUpdate {
		[(Principal.toText(id), entryOf(id, domains, null, null, null))];
	};

	/// Why a canister refused `on_config_update`, from its reply, or `null`
	/// if it took it. certified-assets answers `#Err` and writes nothing: a
	/// code and a message, read here as "CAC-005: ...". A canister that
	/// answers anything else, such as a launcher's `()`, took it.
	public func replyRefusal(reply : Blob) : ?Text {
		let result : ?ConfigUpdateResult = from_candid (reply);
		switch (result) {
			case (?#Err({ code; message })) ?(code # ": " # message);
			case _ null;
		};
	};

	/// How a canister's refusal of `on_config_update` reads: a canister
	/// without the method (or without code) does not need the config, and
	/// certified-assets refuses a write while a deploy is under way.
	public func refusalStatus(message : Text) : { #unsupported; #busy; #failed } {
		for (missing in ["has no update method", "no Wasm module", "is empty"].values()) {
			if (Text.contains(message, #text missing)) return #unsupported;
		};
		if (Text.startsWith(message, #text BUSY_CODE)) return #busy;
		#failed;
	};
};
