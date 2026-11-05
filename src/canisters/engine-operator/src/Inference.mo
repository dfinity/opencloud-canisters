/// engine-operator — one inference endpoint for every provider.
///
/// A canister on this engine calls `inference_request` (`main.mo`) with a
/// provider id and an OpenAI request, which the operator sends under the
/// provider's base URL with the provider's key. The platform admin sets where
/// each provider is; the engine owner turns it on or off. See the README,
/// "Inference".

import Array "mo:core/Array";
import Char "mo:core/Char";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Text "mo:core/Text";

import Types "./Types";

module {

	/// The provider whose key is the engine's IIG account key (`Iig.mo`).
	public let IIG : Text = "iig";

	/// `baseUrl` is normalized (`normalizeBaseUrl`).
	public type Provider = { name : Text; baseUrl : Text; enabled : Bool };

	/// Provider id → its settings.
	public type Providers = Map.Map<Text, Provider>;

	// --- validation -----------------------------------------------------------

	let ID_CHARS : Text = "abcdefghijklmnopqrstuvwxyz0123456789-";

	/// `host[:port]`.
	let AUTHORITY_CHARS : Text = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-:";

	/// A base URL's path: unreserved characters, `:` and `/`.
	let BASE_PATH_CHARS : Text = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-:_~/";

	/// A request path: RFC 3986's path characters, `/`, and `?` for a query.
	/// No space and no `#`.
	let REQUEST_PATH_CHARS : Text = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@%/?";

	public let MAX_ID_SIZE : Nat = 32;
	public let MAX_NAME_SIZE : Nat = 64;

	func allIn(t : Text, alphabet : Text) : Bool {
		for (c in t.chars()) {
			if (not alphabet.contains(#char c)) return false;
		};
		true;
	};

	/// 1 to 32 lowercase letters, digits and `-`, not starting with `-`.
	public func isValidId(id : Text) : Bool {
		id.size() > 0 and id.size() <= MAX_ID_SIZE and not id.startsWith(#char '-') and allIn(id, ID_CHARS);
	};

	/// 1 to 64 characters, not all whitespace.
	public func isValidName(name : Text) : Bool {
		name.size() <= MAX_NAME_SIZE and Text.trim(name, #predicate(Char.isWhitespace)) != "";
	};

	/// `https://host[:port]` plus an optional path (`/v1`), with no query,
	/// fragment, userinfo or empty segment. Stored without a trailing `/`, so a
	/// request path is appended as it is.
	public func normalizeBaseUrl(url : Text) : { #ok : Text; #err : Text } {
		let invalid = #err("base URL must be https://host[:port] with an optional path, and no query, fragment or userinfo: " # url);
		let ?rest = Text.stripStart(url, #text "https://") else return invalid;
		let trimmed = switch (Text.stripEnd(rest, #text "/")) {
			case (?r) r;
			case null rest;
		};
		var authority = "";
		var path = "";
		for (c in trimmed.chars()) {
			if (path != "" or c == '/') path #= Char.toText(c) else authority #= Char.toText(c);
		};
		if (authority == "" or not allIn(authority, AUTHORITY_CHARS)) return invalid;
		if (not allIn(path, BASE_PATH_CHARS) or path.contains(#text "//") or path.endsWith(#char '/')) return invalid;
		#ok("https://" # authority # path);
	};

	/// Starts with `/`, so the request stays on the provider's host.
	public func isValidPath(path : Text) : Bool {
		path.startsWith(#char '/') and allIn(path, REQUEST_PATH_CHARS);
	};

	// --- the providers --------------------------------------------------------

	/// IIG bills the engine's own account, so it starts on; every other
	/// provider waits for the owner.
	func startsOn(id : Text) : Bool = id == IIG;

	/// Make `configs` the providers, as a whole: a provider left out is removed,
	/// one still listed keeps its switch. Checked first, so a bad entry changes
	/// nothing.
	public func configure(providers : Providers, configs : [Types.InferenceProviderConfig]) : {
		#ok;
		#err : Text;
	} {
		let next = Map.empty<Text, Provider>();
		for (config in configs.vals()) {
			if (not isValidId(config.id)) {
				return #err("provider id must be 1 to " # Nat.toText(MAX_ID_SIZE) # " lowercase letters, digits and -: " # config.id);
			};
			if (Map.containsKey(next, Text.compare, config.id)) return #err("provider listed twice: " # config.id);
			if (not isValidName(config.name)) {
				return #err("provider " # config.id # " needs a name of 1 to " # Nat.toText(MAX_NAME_SIZE) # " characters");
			};
			let baseUrl = switch (normalizeBaseUrl(config.base_url)) {
				case (#ok(u)) u;
				case (#err(message)) return #err(message);
			};
			let enabled = switch (Map.get(providers, Text.compare, config.id)) {
				case (?p) p.enabled;
				case null startsOn(config.id);
			};
			Map.add(next, Text.compare, config.id, { name = config.name; baseUrl; enabled });
		};
		Map.clear(providers);
		for ((id, provider) in Map.entries(next)) Map.add(providers, Text.compare, id, provider);
		#ok;
	};

	public func get(providers : Providers, id : Text) : ?Provider = Map.get(providers, Text.compare, id);

	/// `false` when no such provider is configured.
	public func setEnabled(providers : Providers, id : Text, enabled : Bool) : Bool {
		switch (Map.get(providers, Text.compare, id)) {
			case (?p) { Map.add(providers, Text.compare, id, { p with enabled }); true };
			case null false;
		};
	};

	/// Every provider, `ready` when `hasKey`.
	public func list(providers : Providers, hasKey : Text -> Bool) : [Types.InferenceProviderView] {
		Iter.toArray(
			Iter.map<(Text, Provider), Types.InferenceProviderView>(
				Map.entries(providers),
				func((id, p)) = {
					id = ?id;
					name = ?p.name;
					base_url = ?p.baseUrl;
					enabled = ?p.enabled;
					ready = ?hasKey(id);
				}
			)
		);
	};

	// --- the keys of the providers other than IIG -----------------------------

	/// `inferenceKey` goes out as `Authorization: Bearer`. `accountKey` manages the
	/// provider account (Caffeine: the engine's `cek_`); it never goes out on
	/// an inference call.
	public type Keys = { inferenceKey : ?Text; accountKey : ?Text };

	/// Provider id → its keys. Apart from `Providers`, so keys can arrive
	/// before the provider is listed and outlive a change to the list.
	public type ProviderKeys = Map.Map<Text, Keys>;

	public let MAX_KEY_SIZE : Nat = 512;

	/// 1 to 512 visible ASCII characters (0x21 to 0x7E). No whitespace, so a
	/// key cannot break the `Authorization` header.
	public func isValidKey(key : Text) : Bool {
		if (key.size() == 0 or key.size() > MAX_KEY_SIZE) return false;
		for (c in key.chars()) {
			let code = Char.toNat32(c);
			if (code < 0x21 or code > 0x7E) return false;
		};
		true;
	};

	/// The last 4 characters.
	public func keyHint(key : Text) : Text {
		let chars = Text.toArray(key);
		if (chars.size() <= 4) return key;
		Text.fromIter(chars.sliceToArray(-4, chars.size()).values());
	};

	/// `null` keeps the key, `""` removes it, and other text sets it.
	func changed(current : ?Text, change : ?Text) : ?Text {
		switch (change) {
			case null current;
			case (?"") null;
			case (?key) ?key;
		};
	};

	/// For each key, `null` keeps it, `""` removes it, and other text sets it.
	/// Both are checked first, so a bad one changes nothing. IIG's key has
	/// its own methods (`setIigApiKey`).
	public func setKeys(keys : ProviderKeys, id : Text, inferenceKey : ?Text, accountKey : ?Text) : {
		#ok;
		#err : Text;
	} {
		if (id == IIG) return #err("iig keeps its key apart: use setIigApiKey");
		if (not isValidId(id)) {
			return #err("provider id must be 1 to " # Nat.toText(MAX_ID_SIZE) # " lowercase letters, digits and -: " # id);
		};
		for ((field, change) in [("inference_key", inferenceKey), ("account_key", accountKey)].vals()) {
			switch (change) {
				case (?key) if (key != "" and not isValidKey(key)) {
					return #err(field # " must be 1 to " # Nat.toText(MAX_KEY_SIZE) # " visible ASCII characters, with no whitespace");
				};
				case null ();
			};
		};
		let current = getKeys(keys, id);
		let next = {
			inferenceKey = changed(current.inferenceKey, inferenceKey);
			accountKey = changed(current.accountKey, accountKey);
		};
		if (next.inferenceKey == null and next.accountKey == null) {
			Map.remove(keys, Text.compare, id);
		} else {
			Map.add(keys, Text.compare, id, next);
		};
		#ok;
	};

	/// Both `null` for a provider with no keys.
	public func getKeys(keys : ProviderKeys, id : Text) : Keys {
		switch (Map.get(keys, Text.compare, id)) {
			case (?k) k;
			case null ({ inferenceKey = null; accountKey = null });
		};
	};

	// --- the request ----------------------------------------------------------

	public type HttpHeader = { name : Text; value : Text };

	/// `inference_request` argument. `provider` and `path` are required;
	/// `method` defaults to `#post` with a body and `#get` without.
	public type RequestArgs = {
		provider : ?Text;
		method : ?{ #get; #post };
		path : ?Text;
		headers : ?[HttpHeader];
		body : ?Blob;
		max_response_bytes : ?Nat64;
	};

	/// The provider's answer as it came, any status included.
	public type Response = {
		status : ?Nat;
		headers : ?[HttpHeader];
		body : ?Blob;
	};

	/// `headers` without `Authorization` or any header in `set`, then `set`.
	/// Names compare case-insensitively.
	public func withHeaders(headers : [HttpHeader], set : [HttpHeader]) : [HttpHeader] {
		func isSet(name : Text) : Bool {
			let lower = name.toLower();
			if (lower == "authorization") return true;
			for (h in set.vals()) {
				if (h.name.toLower() == lower) return true;
			};
			false;
		};
		headers.filter(func(h) = not isSet(h.name)).concat(set);
	};

	// --- the outcall (the management canister's `http_request`) ---------------

	public type OutcallArgs = {
		url : Text;
		max_response_bytes : ?Nat64;
		method : { #get; #head; #post };
		headers : [HttpHeader];
		body : ?Blob;
		is_replicated : ?Bool;
	};

	public type OutcallResult = { status : Nat; headers : [HttpHeader]; body : Blob };

	/// Same subnet, so unbounded-wait, and no cycles: engine subnets charge
	/// none.
	let management : actor {
		http_request : OutcallArgs -> async OutcallResult;
	} = actor ("aaaaa-aa");

	/// A reject propagates to the caller.
	public func outcall(args : OutcallArgs) : async OutcallResult {
		await management.http_request(args);
	};
};
