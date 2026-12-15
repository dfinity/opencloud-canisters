/// Writing a canister's `/.well-known/ic-domains`, `/.well-known/ii-alternative-origins` and `/.well-known/ii-auth-callbacks`
/// with certified-assets' `upload_asset`: the engine's entries after the ones the app ships, never in their place. Also reads the
/// app's `/.well-known/ii-derivation-origin`, which names the canister whose list Internet Identity reads for it.

import Array "mo:core/Array";
import Char "mo:core/Char";
import Error "mo:core/Error";
import Int "mo:core/Int";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Nat32 "mo:core/Nat32";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import Time "mo:core/Time";

import Prim "mo:⛔";
import Sha256 "mo:sha2/Sha256";

import Inference "./Inference";
import Json "./Json";
import Management "./Management";
import Proxy "./Proxy";
import Types "./Types";

module {

	public let IC_DOMAINS_KEY : Text = "/.well-known/ic-domains";
	public let ALTERNATIVE_ORIGINS_KEY : Text = "/.well-known/ii-alternative-origins";
	public let AUTH_CALLBACKS_KEY : Text = "/.well-known/ii-auth-callbacks";
	public let DERIVATION_ORIGIN_KEY : Text = "/.well-known/ii-derivation-origin";

	/// The first certified-assets release with `upload_asset`.
	public let MIN_VERSION : Version = { major = 0; minor = 4; patch = 3 };

	/// Bounds a call to the tenant's canister, which may never answer.
	public let CALL_TIMEOUT_SECONDS : Nat32 = 10;

	/// 10 min: a deploy without `_preserve` deletes the files.
	public let SWEEP_PERIOD_NS : Nat = 600_000_000_000;

	/// 1 h before asking an unsupported canister again.
	public let UNSUPPORTED_RECHECK_NS : Int = 3_600_000_000_000;

	/// 1 min between the starts of two passes `refreshCanister` forces on one canister.
	public let REFRESH_INTERVAL_NS : Int = 60_000_000_000;

	/// Internet Identity refuses a longer list, and with it every origin the list names.
	public let MAX_ALTERNATIVE_ORIGINS : Nat = 100;

	/// The most origins the operator wrote before it kept the app's entries.
	let LEGACY_MAX_ORIGINS : Nat = 10;

	/// A list of the most origins Internet Identity takes fits in a fraction of this.
	let MAX_FETCH_BYTES : Nat64 = 65_536;

	/// The gateway domains a canister address is spelled with; Internet Identity takes the three as one origin.
	public let GATEWAY_DOMAINS : [Text] = ["icp.net", "icp0.io", "ic0.app"];

	/// How long a refresh at `now` waits for its pass, the last forced one having started at `last`: none once a minute has gone by.
	public func refreshDelay(last : ?Int, now : Int) : Nat {
		switch (last) {
			case (?at) if (now - at < REFRESH_INTERVAL_NS) Int.abs(at + REFRESH_INTERVAL_NS - now) else 0;
			case null 0;
		};
	};

	// --- the asset canister, as the operator calls it --------------------------

	public type Version = { major : Nat32; minor : Nat32; patch : Nat32 };

	public type UploadAssetArguments = {
		key : Text;
		content_type : Text;
		headers : [(Text, Text)];
		content : Blob;
	};

	public type Encoding = { #Identity; #Gzip; #Brotli };

	public type AssetEncodingDetails = { encoding : Encoding; sha256 : Blob };

	public type AssetDetails = {
		key : Text;
		content_type : Text;
		encodings : [AssetEncodingDetails];
		headers : [(Text, Text)];
	};

	/// `version`, `governance` and `get_asset_details` are queries there; an inter-canister call reaches them as updates.
	/// `http_request` is not here: it needs a data certificate, which a call from a canister never has.
	public type AssetCanister = actor {
		version : shared () -> async Version;
		/// The approver of by-proposal deploys; `null` while they are off.
		governance : shared () -> async ?Principal;
		/// All zeros before the first sync and while one is open.
		state_hash : shared () -> async Blob;
		/// A page of the assets after `start_after`, in key order.
		get_asset_details : shared (?Text) -> async [AssetDetails];
		upload_asset : shared UploadAssetArguments -> async Blob;
	};

	public func at(id : Principal) : AssetCanister = actor (Principal.toText(id));

	public func supportsUploadAsset(v : Version) : Bool {
		if (v.major != MIN_VERSION.major) return v.major > MIN_VERSION.major;
		if (v.minor != MIN_VERSION.minor) return v.minor > MIN_VERSION.minor;
		v.patch >= MIN_VERSION.patch;
	};

	// --- principals and origins ----------------------------------------------

	func base32Value(c : Char) : ?Nat32 {
		let n = Char.toNat32(c);
		if (c >= 'a' and c <= 'z') return ?(n - Char.toNat32('a'));
		if (c >= '2' and c <= '7') return ?(26 + n - Char.toNat32('2'));
		null;
	};

	/// The principal `t` spells, checksum and all; `null` for anything else. `Principal.fromText` traps instead, and the text comes
	/// from a file the app ships.
	public func principalOfText(t : Text) : ?Principal {
		let bytes = List.empty<Nat8>();
		var bits : Nat32 = 0;
		var count : Nat32 = 0;
		for (c in t.chars()) {
			if (c != '-') {
				let ?v = base32Value(c) else return null;
				bits := (bits << 5) | v;
				count += 5;
				if (count >= 8) {
					count -= 8;
					List.add(bytes, Nat8.fromNat32((bits >> count) & 0xff));
					bits := bits & ((1 << count) - 1);
				};
			};
		};
		let all = List.toArray(bytes);
		if (all.size() < 4 or all.size() > 33) return null;
		let crc = (Nat8.toNat32(all[0]) << 24) | (Nat8.toNat32(all[1]) << 16) | (Nat8.toNat32(all[2]) << 8) | Nat8.toNat32(all[3]);
		let body = Array.toBlob(Array.sliceToArray<Nat8>(all, 4, all.size()));
		if (Prim.hashBlob(body) != crc) return null;
		let p = Principal.fromBlob(body);
		if (Principal.toText(p) != t) return null;
		?p;
	};

	/// The lowercased host and the path (empty or from its `/`) of an `https://` URL; `null` for anything else.
	public func splitUrl(url : Text) : ?(Text, Text) {
		let chars = Text.toArray(url);
		let scheme = "https://";
		if (chars.size() <= scheme.size()) return null;
		if (Text.toLower(Text.fromIter(Array.sliceToArray<Char>(chars, 0, scheme.size()).values())) != scheme) return null;
		var host = "";
		var path = "";
		for (c in Array.sliceToArray<Char>(chars, scheme.size(), chars.size()).values()) {
			if (path != "" or c == '/') path #= Char.toText(c) else host #= Char.toText(c);
		};
		if (host == "") null else ?(Text.toLower(host), path);
	};

	/// The canister `origin` is the address of under one of `hosts`, as `https://<canister-id>.<host>`.
	public func canisterOfOrigin(origin : Text, hosts : [Text]) : ?Principal {
		let ?(host, path) = splitUrl(origin) else return null;
		if (path != "") return null;
		for (h in hosts.values()) {
			switch (Text.stripEnd(host, #text("." # Text.toLower(h)))) {
				case (?label_) if (not Text.contains(label_, #char '.')) return principalOfText(label_);
				case null ();
			};
		};
		null;
	};

	/// Whether one of `entries` is the address of `canisterId` under one of `hosts`.
	public func namesCanister(entries : [Text], canisterId : Principal, hosts : [Text]) : Bool {
		Array.any<Text>(entries, func(e) = canisterOfOrigin(e, hosts) == ?canisterId);
	};

	func isBlank(c : Char) : Bool = c == ' ' or c == '\t' or c == '\r' or c == '\n';

	/// The origin a `ii-derivation-origin` file names: one `https://host` line, the trailing slash aside.
	public func parseDerivationOrigin(body : Text) : ?Text {
		let line = Text.trim(body, #predicate(isBlank));
		if (Text.contains(line, #char '\n')) return null;
		let ?(host, path) = splitUrl(line) else return null;
		if (path != "" and path != "/") return null;
		?("https://" # host);
	};

	// --- the files -----------------------------------------------------------

	public type Kind = { #icDomains; #alternativeOrigins; #authCallbacks };

	public let KINDS : [Kind] = [#icDomains, #alternativeOrigins, #authCallbacks];

	public func keyOf(kind : Kind) : Text {
		switch (kind) {
			case (#icDomains) IC_DOMAINS_KEY;
			case (#alternativeOrigins) ALTERNATIVE_ORIGINS_KEY;
			case (#authCallbacks) AUTH_CALLBACKS_KEY;
		};
	};

	func contentTypeOf(kind : Kind) : Text {
		switch (kind) {
			case (#icDomains) "text/plain";
			case (#alternativeOrigins or #authCallbacks) "application/json";
		};
	};

	public func icDomainsBody(domains : [Text]) : Text {
		var body = "";
		for (d in domains.values()) body #= d # "\n";
		body;
	};

	func jsonList(field : Text, entries : [Text]) : Text {
		var list = "";
		for (e in entries.values()) {
			list #= (if (list == "") "" else ",") # Json.quote(e);
		};
		"{\"" # field # "\":[" # list # "]}\n";
	};

	public func alternativeOriginsBody(origins : [Text]) : Text = jsonList("alternativeOrigins", origins);

	public func bodyOf(kind : Kind, entries : [Text]) : Text {
		switch (kind) {
			case (#icDomains) icDomainsBody(entries);
			case (#alternativeOrigins) alternativeOriginsBody(entries);
			case (#authCallbacks) jsonList("callbacks", entries);
		};
	};

	/// The domains as origins, then `<canister-id>.<base domain>` on an all-in-one engine.
	public func alternativeOrigins(domains : [Text], canisterId : Principal, baseDomains : [Text]) : [Text] {
		let id = Principal.toText(canisterId);
		Array.concat<Text>(
			Array.map<Text, Text>(domains, func(d) = "https://" # d),
			Array.map<Text, Text>(baseDomains, func(b) = "https://" # id # "." # b)
		);
	};

	/// The entries of a file the app shipped; `null` when it is not the shape the gateway or Internet Identity reads.
	public func entriesOf(kind : Kind, body : Text) : ?[Text] {
		switch (kind) {
			case (#icDomains) {
				let lines = Iter.map<Text, Text>(Text.split(body, #char '\n'), func(line) = Text.trim(line, #predicate(isBlank)));
				?Iter.toArray(Iter.filter<Text>(lines, func(line) = line != ""));
			};
			case (#alternativeOrigins) Json.plainStringArrayField(body, "alternativeOrigins");
			case (#authCallbacks) Json.plainStringArrayField(body, "callbacks");
		};
	};

	/// The host an entry names: the entry itself for a domain, a URL's host otherwise.
	public func hostOf(kind : Kind, entry : Text) : Text {
		switch (kind) {
			case (#icDomains) Text.toLower(entry);
			case (#alternativeOrigins or #authCallbacks) switch (splitUrl(entry)) {
				case (?(host, _)) host;
				case null Text.toLower(entry);
			};
		};
	};

	/// For each callback the app ships on its own address, the same path on each of `domains`: a redirect sign-in comes back only
	/// to a callback the returning origin itself declares, and a build cannot know the domains.
	public func mirroredCallbacks(shipped : [Text], canisterId : Principal, hosts : [Text], domains : [Text]) : [Text] {
		let out = List.empty<Text>();
		for (entry in shipped.values()) {
			switch (splitUrl(entry)) {
				case (?(host, path)) if (canisterOfOrigin("https://" # host, hosts) == ?canisterId) {
					for (d in domains.values()) {
						let callback = "https://" # d # path;
						if (not List.contains<Text>(out, Text.equal, callback)) List.add(out, callback);
					};
				};
				case null ();
			};
		};
		List.toArray(out);
	};

	/// What the app ships, then what the engine wants that the app does not ship.
	public func merge(shipped : [Text], wanted : [Text]) : [Text] {
		var merged = shipped;
		for (w in wanted.values()) {
			if (not Array.any<Text>(merged, func(e) = e == w)) merged := Array.concat(merged, [w]);
		};
		merged;
	};

	public func sha256(content : Blob) : Blob {
		let digest = Sha256.new(#sha256);
		digest.writeBlob(content);
		digest.sum();
	};

	/// The bytes the operator wrote before it kept what the app ships: the registry's entries alone, at most ten origins. It never
	/// wrote the callbacks.
	public func legacyBody(kind : Kind, domains : [Text], canisterId : Principal, baseDomains : [Text]) : ?Text {
		switch (kind) {
			case (#icDomains) ?icDomainsBody(domains);
			case (#alternativeOrigins) {
				let all = alternativeOrigins(domains, canisterId, baseDomains);
				?alternativeOriginsBody(Array.sliceToArray<Text>(all, 0, Nat.min(all.size(), LEGACY_MAX_ORIGINS)));
			};
			case (#authCallbacks) null;
		};
	};

	// --- what the operator keeps of each file --------------------------------

	/// Stable: what the operator last read and wrote at one of a canister's files.
	public type FileRecord = {
		key : Text;
		/// The app's own entries in the version the operator last read.
		shipped : [Text];
		/// sha256 of that version when the app shipped one, so a deploy of the same build needs no fetch.
		shippedSha : ?Blob;
		/// sha256 of the bytes the operator last wrote, or found already right.
		writtenSha : ?Blob;
		/// The entries the operator added there, in that write and in any it tried since: a write without a clear answer may have
		/// landed, so a file read back is cleared of them.
		added : [Text];
	};

	public type Records = Map.Map<Principal, [FileRecord]>;

	public func recordOf(records : Records, id : Principal, key : Text) : ?FileRecord {
		switch (Map.get(records, Principal.compare, id)) {
			case (?files) Array.find<FileRecord>(files, func(f) = f.key == key);
			case null null;
		};
	};

	func others(records : Records, id : Principal, key : Text) : [FileRecord] {
		switch (Map.get(records, Principal.compare, id)) {
			case (?files) Array.filter<FileRecord>(files, func(f) = f.key != key);
			case null [];
		};
	};

	func putRecord(records : Records, id : Principal, record : FileRecord) {
		Map.add(records, Principal.compare, id, Array.concat(others(records, id, record.key), [record]));
	};

	func removeRecord(records : Records, id : Principal, key : Text) {
		let rest = others(records, id, key);
		if (rest.size() == 0) Map.remove(records, Principal.compare, id) else Map.add(records, Principal.compare, id, rest);
	};

	public func forget(records : Records, id : Principal) = Map.remove(records, Principal.compare, id);

	/// Where the operator found the canister an app signs in through: the app's `ii-derivation-origin`, or the one list naming it.
	public type Via = { #file; #list };

	/// Stable: the canister an app signs in through, whether that one's own list takes the app, and how it was found.
	public type Claim = { canister : Principal; state : Types.LoginState; via : Via };

	/// What the operator wants in one of a canister's files. `entries` takes the app's own entries, which the callbacks follow.
	/// `foreign` names a host the app's own entries may not keep there: a platform name the registry gives no canister of the group.
	public type Want = {
		kind : Kind;
		entries : [Text] -> [Text];
		foreign : Text -> Bool;
	};

	func kept(want : Want, shipped : [Text]) : [Text] {
		Array.filter<Text>(shipped, func(e) = not want.foreign(hostOf(want.kind, e)));
	};

	/// The file's entries as the operator would write it now, from what it last read of the app's own.
	public func plannedEntries(records : Records, id : Principal, want : Want) : [Text] {
		let shipped = switch (recordOf(records, id, keyOf(want.kind))) {
			case (?r) r.shipped;
			case null [];
		};
		merge(kept(want, shipped), want.entries(shipped));
	};

	/// One hash over every file as the operator would write it now.
	public func plannedHash(records : Records, id : Principal, wants : [Want]) : Blob {
		bodiesHash(Array.map<Want, (Kind, Text)>(wants, func(want) = (want.kind, bodyOf(want.kind, plannedEntries(records, id, want)))));
	};

	/// The hash `plannedHash` gives for these bodies, in this order.
	func bodiesHash(bodies : [(Kind, Text)]) : Blob {
		let digest = Sha256.new(#sha256);
		for ((kind, body) in bodies.values()) {
			digest.writeBlob(Text.encodeUtf8(keyOf(kind) # "\n"));
			digest.writeBlob(sha256(Text.encodeUtf8(body)));
		};
		digest.sum();
	};

	// --- per-canister state --------------------------------------------------

	public type Status = Types.DomainFilesStatus;

	/// Transient: an upgrade starts every canister over at `#pending`.
	public type Sync = {
		var status : Status;
		var writtenHash : ?Blob;
		/// The canister's state hash right after the last write.
		var stateHash : ?Blob;
		var writtenAt : ?Int;
		var checkedAt : ?Int;
	};

	public func initSync() : Sync = {
		var status = #pending;
		var writtenHash = null;
		var stateHash = null;
		var writtenAt = null;
		var checkedAt = null;
	};

	public func classify(code : Error.ErrorCode, message : Text) : Status {
		if (Text.contains(message, #text "is in progress")) return #busy;
		if (Text.contains(message, #text "by-proposal mode")) return #governed;
		for (missing in ["has no update method", "has no query method", "no Wasm module", "is empty"].values()) {
			if (Text.contains(message, #text missing)) return #unsupported;
		};
		switch (code) {
			case (#system_unknown) #failed("no answer within " # Nat32.toText(CALL_TIMEOUT_SECONDS) # " s");
			case _ #failed(message);
		};
	};

	/// `#gone`: the canister no longer exists, so its entry can go.
	public type Outcome = { #kept; #gone };

	/// certified-assets' refusal of a caller that is neither a controller nor authorized.
	public func isUnauthorized(message : Text) : Bool = Text.contains(message, #text "not authorized");

	public type Reject = { code : Error.ErrorCode; message : Text };

	func rejectOf(e : Error.Error) : Reject = { code = Error.code(e); message = Error.message(e) };

	func finish(s : Sync, status : Status) : Outcome {
		s.status := status;
		s.checkedAt := ?Time.now();
		#kept;
	};

	func failure(s : Sync, r : Reject) : Outcome {
		if (r.code == #destination_invalid) return #gone;
		finish(s, classify(r.code, r.message));
	};

	/// The upload of each file after the first goes only while the state hash is still the one the last upload left: a deploy
	/// that lands between two uploads would otherwise have the later one replace what it shipped with an older merge.
	///
	/// `uploaded` is told the key of each file the canister took, so a batch that stops halfway still says what it wrote.
	func writeFiles(canister : AssetCanister, files : [UploadAssetArguments], uploaded : Text -> ()) : async* {
		#ok : ?Blob;
		#err : Reject;
		#moved;
	} {
		var last : ?Blob = null;
		for (f in files.values()) {
			try {
				switch (last) {
					case (?expected) if ((await (with timeout = CALL_TIMEOUT_SECONDS) canister.state_hash()) != expected) return #moved;
					case null ();
				};
				last := ?(await (with timeout = CALL_TIMEOUT_SECONDS) canister.upload_asset(f));
				uploaded(f.key);
			} catch (e) {
				return #err(rejectOf(e));
			};
		};
		#ok(last);
	};

	/// At most the IC keeps of a canister's history, and so of what `canister_info` answers.
	public let HISTORY_CHANGES : Nat64 = 20;

	/// What the canister's history says of the operator's write of `written`, made on the controllers it read at change count `before`.
	public type ControllerWrite = {
		/// No other controller change landed between the read and the write.
		#kept;
		/// One did, and the write replaced the `controllers` it set; `latest` while nothing changed them since.
		#replaced : { controllers : [Principal]; latest : Bool };
		/// The history no longer reaches back to the read, or lacks the write.
		#unknown;
	};

	func sameSet(a : [Principal], b : [Principal]) : Bool {
		a.size() == b.size() and Array.all<Principal>(a, func(p) = Array.any<Principal>(b, func(q) = q == p));
	};

	func isFrom(origin : Management.ChangeOrigin, id : Principal) : Bool {
		switch (origin) {
			case (#from_canister({ canister_id })) canister_id == id;
			case (#from_user(_)) false;
		};
	};

	public func checkControllerWrite(info : Management.CanisterInfoResult, before : Nat64, selfId : Principal, written : [Principal]) : ControllerWrite {
		if (info.total_num_changes < before) return #unknown;
		let since = Nat64.toNat(info.total_num_changes - before);
		let recent = info.recent_changes;
		if (since > recent.size()) return #unknown;
		var replaced : ?[Principal] = null;
		var ours = false;
		var after = false;
		for (change in Array.sliceToArray<Management.Change>(recent, recent.size() - since, recent.size()).values()) {
			let set : ?[Principal] = switch (change.details) {
				case (?#controllers_change({ controllers })) ?controllers;
				case (?#settings_change({ controllers })) controllers;
				case null null;
			};
			switch (set) {
				case (?controllers) {
					if (ours) {
						after := true;
					} else if (isFrom(change.origin, selfId) and sameSet(controllers, written)) {
						ours := true;
					} else {
						replaced := ?controllers;
					};
				};
				case null ();
			};
		};
		if (not ours) return #unknown;
		switch (replaced) {
			case (?controllers) #replaced({ controllers; latest = not after });
			case null #kept;
		};
	};

	let CONTROLLERS_MOVED = "the canister's controllers changed while the operator joined them; it tries again at the next sweep";

	let CONTROLLERS_KEPT_MOVING = "the canister's controllers kept changing while the operator put back what its write replaced; check them";

	/// How many times the operator puts back a list its own write replaced before it stops and reports.
	let MAX_WRITES_BACK = 3;

	/// Add `selfId` to the canister's controllers, keeping the others: a subnet admin may, but `ic0.is_controller` counts only the list.
	/// Not to a by-proposal canister, whose controllers change only by proposal.
	/// Holds the canister in `locks` from the read to the check, so a relayed `update_settings` can't land in between. A change made straight
	/// on the management canister still can: the history shows it, and the operator puts back what its write replaced (checking each write back the same way) rather than keep a list
	/// read before it.
	/// `joined` is called when the operator's write of the list went through, before the checks of it, and not when it was on the list already.
	public func becomeController(canister : AssetCanister, canisterId : Principal, selfId : Principal, locks : Proxy.Locks, joined : () -> ()) : async* {
		#ok;
		#err : Status;
	} {
		try {
			if ((await (with timeout = CALL_TIMEOUT_SECONDS) canister.governance()) != null) return #err(#governed);
		} catch (e) {
			return #err(classify(Error.code(e), Error.message(e)));
		};
		if (locks.hold([canisterId], true) != null) return #err(#busy);
		try {
			let read = switch (await* Management.canisterInfo(canisterId, 0)) {
				case (#ok(info)) info;
				case (#err(e)) return #err(cannotJoin(e));
			};
			if (Array.any<Principal>(read.controllers, func(c) = c == selfId)) return #ok;
			let written = Array.concat<Principal>(read.controllers, [selfId]);
			switch (await* Management.setControllers(canisterId, written)) {
				case (#ok(())) joined();
				case (#err(e)) return #err(cannotJoin(e));
			};
			// Each write back is checked like the first: it too can land after a change it then replaces.
			var last = written;
			var before = read.total_num_changes;
			var restoring = false;
			for (writesBack in Nat.range(0, MAX_WRITES_BACK + 1)) {
				let after = switch (await* Management.canisterInfo(canisterId, HISTORY_CHANGES)) {
					case (#ok(info)) info;
					case (#err(e)) return #err(#failed("could not read the canister's history after changing its controllers: " # Types.errorText(e)));
				};
				switch (checkControllerWrite(after, before, selfId, last)) {
					case (#kept) return if (restoring) #err(#failed(CONTROLLERS_MOVED)) else #ok;
					case (#replaced({ latest = false })) return #err(#failed(CONTROLLERS_MOVED));
					case (#unknown) return #err(#failed(CONTROLLERS_MOVED));
					case (#replaced({ controllers; latest = true })) {
						// The last round only checks: a write back after it would go unchecked.
						if (writesBack == MAX_WRITES_BACK) return #err(#failed(CONTROLLERS_KEPT_MOVING));
						switch (await* Management.setControllers(canisterId, controllers)) {
							case (#ok(())) ();
							case (#err(e)) return #err(#failed(CONTROLLERS_MOVED # "; putting them back failed: " # Types.errorText(e)));
						};
						last := controllers;
						before := after.total_num_changes;
						restoring := true;
					};
				};
			};
			#err(#failed(CONTROLLERS_KEPT_MOVING));
		} finally {
			locks.release([canisterId]);
		};
	};

	func cannotJoin(e : Types.Error) : Status = #failed("could not become a controller of the canister: " # Types.errorText(e));

	// --- reading what the canister serves ------------------------------------

	/// Pages read at most before a key counts as absent: keys sort between the cursor and it only in a bundle that names files
	/// almost like it.
	let MAX_DETAIL_PAGES = 10;

	/// The asset at `key`, if the canister has one.
	func detailsOf(canister : AssetCanister, key : Text) : async* {
		#ok : ?AssetDetails;
		#err : Reject;
	} {
		// The pages start after the key less its last character, so the key comes first unless keys in between exist.
		let chars = Text.toArray(key);
		var cursor = Text.fromIter(Array.sliceToArray<Char>(chars, 0, chars.size() - 1 : Nat).values());
		for (_ in Nat.range(0, MAX_DETAIL_PAGES)) {
			let page = try {
				await (with timeout = CALL_TIMEOUT_SECONDS) canister.get_asset_details(?cursor);
			} catch (e) {
				return #err(rejectOf(e));
			};
			switch (Array.find<AssetDetails>(page, func(d) = d.key == key)) {
				case (?d) return #ok(?d);
				case null ();
			};
			if (page.size() == 0) return #ok(null);
			let last = page[page.size() - 1].key;
			if (Text.compare(last, key) == #greater) return #ok(null);
			cursor := last;
		};
		#err({
			code = #canister_error;
			message = "could not find " # key # " in " # Nat.toText(MAX_DETAIL_PAGES) # " pages of the canister's assets";
		});
	};

	func identitySha(details : AssetDetails) : ?Blob {
		switch (Array.find<AssetEncodingDetails>(details.encodings, func(e) = e.encoding == #Identity)) {
			case (?e) ?e.sha256;
			case null null;
		};
	};

	/// Which of `candidates` the canister's own `ii-derivation-origin` names, as `https://<canister-id>.<host>` under one of
	/// `hosts`, with or without a closing newline. Told from the file's hash alone: the canister reports hashes and no content, and
	/// the content would take an HTTPS outcall. `#ok(null)` when it serves no such file or names none of them; `#err` when the
	/// canister could not be asked, which says nothing about the file.
	public func derivationAmong(canisterId : Principal, candidates : [Principal], hosts : [Text]) : async* {
		#ok : ?Principal;
		#err : Reject;
	} {
		let details = switch (await* detailsOf(at(canisterId), DERIVATION_ORIGIN_KEY)) {
			case (#ok(?d)) d;
			case (#ok(null)) return #ok(null);
			case (#err(r)) return #err(r);
		};
		let ?sha = identitySha(details) else return #ok(null);
		for (candidate in candidates.values()) {
			for (host in hosts.values()) {
				let origin = "https://" # Principal.toText(candidate) # "." # host;
				if (sha256(Text.encodeUtf8(origin)) == sha or sha256(Text.encodeUtf8(origin # "\n")) == sha) return #ok(?candidate);
			};
		};
		#ok(null);
	};

	/// The file from the gateway, at the first of `hosts` that serves the bytes whose sha256 the canister reports. Certified-assets
	/// gives a canister no content, only hashes, and the hash is what makes one replica's answer trustworthy.
	func fetch(canisterId : Principal, key : Text, hosts : [Text], sha : Blob) : async* ?Text {
		for (host in hosts.values()) {
			try {
				let response = await Inference.outcall({
					url = "https://" # Principal.toText(canisterId) # "." # host # key;
					max_response_bytes = ?MAX_FETCH_BYTES;
					method = #get;
					headers = [{ name = "Accept-Encoding"; value = "identity" }];
					body = null;
					is_replicated = ?false;
				});
				if (response.status == 200 and sha256(response.body) == sha) return Text.decodeUtf8(response.body);
			} catch (_) {};
		};
		null;
	};

	/// What the app's `ii-derivation-origin` names.
	public type Derivation = {
		/// The app serves none: it signs in as itself.
		#none;
		#origin : Text;
		/// It serves one the operator cannot read or that is not one `https://` origin.
		#unreadable : Text;
	};

	func readDerivation(canister : AssetCanister, canisterId : Principal, records : Records, hosts : [Text]) : async* {
		#ok : Derivation;
		#err : Reject;
	} {
		let key = DERIVATION_ORIGIN_KEY;
		let details = switch (await* detailsOf(canister, key)) {
			case (#ok(d)) d;
			case (#err(r)) return #err(r);
		};
		let ?d = details else {
			removeRecord(records, canisterId, key);
			return #ok(#none);
		};
		let ?sha = identitySha(d) else return #ok(#unreadable("it has no uncompressed copy"));
		switch (recordOf(records, canisterId, key)) {
			case (?r) if (r.shippedSha == ?sha and r.shipped.size() == 1) return #ok(#origin(r.shipped[0]));
			case _ ();
		};
		let ?body = await* fetch(canisterId, key, hosts, sha) else return #ok(#unreadable("the gateway did not serve it"));
		let ?origin = parseDerivationOrigin(body) else return #ok(#unreadable("it is not one https:// origin on one line"));
		putRecord(records, canisterId, { key; shipped = [origin]; shippedSha = ?sha; writtenSha = null; added = [] });
		#ok(#origin(origin));
	};

	func unreadable(key : Text, why : Text) : Status = #failed("can't read the app's own " # key # ": " # why # "; the engine writes nothing over it");

	/// The app's own entries in the file the canister serves, and the sha256 of the version they come from when the app shipped it.
	/// Read back, a file is cleared of what the operator may have added.
	func shippedOf(canisterId : Principal, kind : Kind, legacy : [Text], record : ?FileRecord, details : ?AssetDetails, hosts : [Text]) : async* {
		#ok : ([Text], ?Blob);
		#err : Status;
	} {
		let key = keyOf(kind);
		let ?d = details else return #ok(([], null));
		let ?sha = identitySha(d) else return #err(unreadable(key, "it has no uncompressed copy"));
		switch (record) {
			case (?r) if (r.writtenSha == ?sha or r.shippedSha == ?sha) return #ok((r.shipped, r.shippedSha));
			// What the operator wrote before it kept the app's entries is all its own.
			case null if (Array.any<Text>(legacy, func(l) = sha256(Text.encodeUtf8(l)) == sha)) return #ok(([], null));
		};
		let ?body = await* fetch(canisterId, key, hosts, sha) else return #err(unreadable(key, "the gateway did not serve it"));
		let added = switch (record) { case (?r) r.added; case null [] };
		switch (entriesOf(kind, body)) {
			case (?entries) {
				let own = Array.filter<Text>(entries, func(e) = not Array.any<Text>(added, func(a) = a == e));
				// Only a file with nothing of the operator's in it is a version the app shipped.
				#ok((own, if (own.size() == entries.size()) ?sha else null));
			};
			case null #err(
				unreadable(
					key,
					switch (kind) {
						case (#icDomains) "it is not one domain per line";
						case (#alternativeOrigins) "it is not {\"alternativeOrigins\":[...]} with plain strings";
						case (#authCallbacks) "it is not {\"callbacks\":[...]} with plain strings";
					}
				)
			);
		};
	};

	/// The headers the app set on the file, with the one Internet Identity needs on the JSON files: it reads them cross-origin, and
	/// `_headers` never reaches an upload.
	func headersFor(kind : Kind, details : ?AssetDetails) : [(Text, Text)] {
		let shipped = switch (details) { case (?d) d.headers; case null [] };
		switch (kind) {
			case (#icDomains) shipped;
			case (#alternativeOrigins or #authCallbacks) Array.concat(
				Array.filter<(Text, Text)>(shipped, func((name, _)) = Text.toLower(name) != "access-control-allow-origin"),
				[("Access-Control-Allow-Origin", "*")]
			);
		};
	};

	func sameHeaders(a : [(Text, Text)], b : [(Text, Text)]) : Bool {
		a.size() == b.size() and Array.all<(Text, Text)>(a, func(h) = Array.any<(Text, Text)>(b, func(g) = g == h));
	};

	func stateHashOf(canister : AssetCanister) : async* { #ok : Blob; #err : Reject } {
		try { #ok(await (with timeout = CALL_TIMEOUT_SECONDS) canister.state_hash()) } catch (e) {
			#err(rejectOf(e));
		};
	};

	/// What one pass over a canister is to do.
	public type Pass = {
		/// Whether to read the app's `ii-derivation-origin`.
		readDerivation : Bool;
		/// The apps whose `ii-derivation-origin` names this canister.
		claimants : [Principal];
		/// The ones its list named at the last pass, which the files the operator last wrote follow.
		confirmed : [Principal];
		/// A claimant this canister takes without naming it: one of the bundle that signs in through it.
		consents : Principal -> Bool;
		/// The files, given the claimants the app's own list names.
		wants : [Principal] -> [Want];
		/// The file as the operator wrote it before it kept the app's entries: from the registry now, and as it was at the
		/// upgrade, before a change since could make the two differ.
		legacy : Kind -> [Text];
		/// The gateway domains to read a file the app shipped from.
		fetchHosts : [Text];
		/// The domains a canister address is spelled with.
		addressHosts : [Text];
		/// Called when the pass added the operator to the canister's controllers.
		joinedControllers : () -> ();
	};

	public type Result = {
		outcome : Outcome;
		/// What the app's `ii-derivation-origin` names, when this pass read it.
		derivation : ?Derivation;
		/// The claimants the app's own list names, when this pass read it.
		consented : ?[Principal];
		/// The keys of the files this pass uploaded.
		written : [Text];
	};

	func merged(want : Want, shipped : [Text]) : [Text] = merge(kept(want, shipped), want.entries(shipped));

	/// Bring `canisterId`'s files in line with `pass`, as `selfId`, keeping what the app ships; never traps.
	public func sync(canisterId : Principal, selfId : Principal, locks : Proxy.Locks, s : Sync, records : Records, pass : Pass) : async* Result {
		let canister = at(canisterId);
		var derivation : ?Derivation = null;
		var consented : ?[Principal] = null;
		var written : [Text] = [];
		func uploaded(key : Text) {
			written := Array.concat(written, [key]);
		};
		func result(outcome : Outcome) : Result = { outcome; derivation; consented; written };

		if (s.status == #unsupported) {
			switch (s.checkedAt) {
				case (?at) if (Time.now() - at < UNSUPPORTED_RECHECK_NS) return result(#kept);
				case null ();
			};
		};

		if (s.writtenHash == null) {
			try {
				let v = await (with timeout = CALL_TIMEOUT_SECONDS) canister.version();
				if (not supportsUploadAsset(v)) return result(finish(s, #unsupported));
			} catch (e) {
				return result(failure(s, rejectOf(e)));
			};
		};

		// Read before the files, so a deploy that replaces them while they are read shows as a change.
		let before = switch (await* stateHashOf(canister)) {
			case (#ok(h)) h;
			case (#err(r)) return result(failure(s, r));
		};
		// The same files, and nothing deployed since the last write. A new claimant clears `writtenHash`, so it is read for.
		if (s.writtenHash == ?plannedHash(records, canisterId, pass.wants(pass.confirmed)) and s.stateHash == ?before) return result(finish(s, #synced));

		if (pass.readDerivation) {
			switch (await* readDerivation(canister, canisterId, records, pass.fetchHosts)) {
				case (#ok(d)) derivation := ?d;
				case (#err(r)) return result(failure(s, r));
			};
		};

		var read : [(Kind, ?AssetDetails, [Text], ?Blob)] = [];
		for (kind in KINDS.values()) {
			let key = keyOf(kind);
			let details = switch (await* detailsOf(canister, key)) {
				case (#ok(d)) d;
				case (#err(r)) return result(failure(s, r));
			};
			let (shipped, shippedSha) = switch (await* shippedOf(canisterId, kind, pass.legacy(kind), recordOf(records, canisterId, key), details, pass.fetchHosts)) {
				case (#ok(v)) v;
				case (#err(status)) return result(finish(s, status));
			};
			read := Array.concat(read, [(kind, details, shipped, shippedSha)]);
		};

		// The app's own list says which claimants it takes, or its bundle does: never an entry the operator added.
		let ownOrigins = switch (Array.find<(Kind, ?AssetDetails, [Text], ?Blob)>(read, func((k, _, _, _)) = k == #alternativeOrigins)) {
			case (?(_, _, shipped, _)) shipped;
			case null [];
		};
		let taken = Array.filter<Principal>(pass.claimants, func(m) = pass.consents(m) or namesCanister(ownOrigins, m, pass.addressHosts));
		consented := ?taken;
		let wants = pass.wants(taken);

		var uploads : [UploadAssetArguments] = [];
		var planned : [FileRecord] = [];
		var bodies : [(Kind, Text)] = [];
		for ((kind, details, shipped, shippedSha) in read.values()) {
			let key = keyOf(kind);
			let ?want = Array.find<Want>(wants, func(w) = w.kind == kind) else return result(finish(s, #failed("no plan for " # key)));
			let entries = merged(want, shipped);
			if (kind == #alternativeOrigins and entries.size() > MAX_ALTERNATIVE_ORIGINS) {
				return result(finish(s, #failed(key # " would list " # Nat.toText(entries.size()) # " origins, and Internet Identity refuses more than " # Nat.toText(MAX_ALTERNATIVE_ORIGINS) # "; the engine writes nothing over it")));
			};
			let added = Array.filter<Text>(entries, func(e) = not Array.any<Text>(shipped, func(o) = o == e));
			bodies := Array.concat(bodies, [(kind, bodyOf(kind, entries))]);
			let content = Text.encodeUtf8(bodyOf(kind, entries));
			let sha = sha256(content);
			let headers = headersFor(kind, details);
			let current = switch (details) { case (?d) identitySha(d); case null null };
			let served = switch (details) {
				case (?d) d.content_type == contentTypeOf(kind) and sameHeaders(d.headers, headers);
				case null false;
			};
			// The app's own file, with nothing to add or drop and served as it must be: its bytes stay as it shipped them.
			let asShipped = served and current == shippedSha and Array.equal<Text>(entries, shipped, Text.equal);
			let right = served and current == ?sha;
			// Nothing to write where nothing is: the callbacks follow a file only the app creates.
			let nothing = details == null and (entries.size() == 0 or kind == #authCallbacks);
			if (asShipped or nothing) {
				planned := Array.concat(planned, [{ key; shipped; shippedSha; writtenSha = current; added = [] }]);
			} else {
				planned := Array.concat(planned, [{ key; shipped; shippedSha; writtenSha = ?sha; added }]);
				if (not right) uploads := Array.concat(uploads, [{ key; content_type = contentTypeOf(kind); headers; content }]);
			};
		};

		// A deploy since `before` may have replaced what was read; the next pass reads again. `upload_asset` itself refuses during one,
		// which is also all an open sync shows: its state hash is all zeros, as before the first.
		func unchangedSince() : async* ?Outcome {
			switch (await* stateHashOf(canister)) {
				case (#ok(now)) if (now == before) null else ?finish(s, #busy);
				case (#err(r)) ?failure(s, r);
			};
		};

		var last : ?Blob = ?before;
		if (uploads.size() > 0) {
			switch (await* unchangedSince()) { case (?o) return result(o); case null () };
			// Before any upload, since one may land without an answer: what it adds is the operator's whatever comes back.
			for (r in planned.values()) {
				let pending : FileRecord = switch (recordOf(records, canisterId, r.key)) {
					case (?e) ({ e with added = merge(e.added, r.added) });
					case null ({ r with writtenSha = null });
				};
				putRecord(records, canisterId, pending);
			};
			var wrote = await* writeFiles(canister, uploads, uploaded);
			switch (wrote) {
				case (#err(r)) if (isUnauthorized(r.message)) {
					switch (await* becomeController(canister, canisterId, selfId, locks, pass.joinedControllers)) {
						case (#ok) {
							switch (await* unchangedSince()) { case (?o) return result(o); case null () };
							wrote := await* writeFiles(canister, uploads, uploaded);
						};
						case (#err(status)) return result(finish(s, status));
					};
				};
				case (#ok(_) or #moved) ();
			};
			last := switch (wrote) {
				case (#ok(l)) l;
				case (#err(r)) {
					// An upload with no clear answer may have landed, so what the canister serves is unknown.
					s.writtenHash := null;
					return result(failure(s, r));
				};
				// A deploy came in between: the next pass reads what it shipped.
				case (#moved) {
					s.writtenHash := null;
					return result(finish(s, #busy));
				};
			};
		};
		for (r in planned.values()) putRecord(records, canisterId, r);
		// The plan as it was written: the registry may have moved during the uploads, and then the next pass writes again.
		let byWant = Array.map<Want, (Kind, Text)>(
			wants,
			func(w) = switch (Array.find<(Kind, Text)>(bodies, func((k, _)) = k == w.kind)) {
				case (?b) b;
				case null (w.kind, "");
			}
		);
		s.writtenHash := ?bodiesHash(byWant);
		s.stateHash := last;
		s.writtenAt := ?Time.now();
		result(finish(s, #synced));
	};
};
