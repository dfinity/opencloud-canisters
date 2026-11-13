/// Writing a canister's `/.well-known/ic-domains` and `/.well-known/ii-alternative-origins` with certified-assets' `upload_asset`.

import Array "mo:core/Array";
import Error "mo:core/Error";
import Int "mo:core/Int";
import Nat "mo:core/Nat";
import Nat32 "mo:core/Nat32";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import Time "mo:core/Time";

import Sha256 "mo:sha2/Sha256";

import CanisterRegistry "./CanisterRegistry";
import Json "./Json";
import Management "./Management";
import Proxy "./Proxy";
import Types "./Types";

module {

	public let IC_DOMAINS_KEY : Text = "/.well-known/ic-domains";
	public let ALTERNATIVE_ORIGINS_KEY : Text = "/.well-known/ii-alternative-origins";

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

	/// `version` and `governance` are queries there; an inter-canister call reaches them as updates.
	public type AssetCanister = actor {
		version : shared () -> async Version;
		/// The approver of by-proposal deploys; `null` while they are off.
		governance : shared () -> async ?Principal;
		state_hash : shared () -> async Blob;
		upload_asset : shared UploadAssetArguments -> async Blob;
	};

	public func at(id : Principal) : AssetCanister = actor (Principal.toText(id));

	public func supportsUploadAsset(v : Version) : Bool {
		if (v.major != MIN_VERSION.major) return v.major > MIN_VERSION.major;
		if (v.minor != MIN_VERSION.minor) return v.minor > MIN_VERSION.minor;
		v.patch >= MIN_VERSION.patch;
	};

	// --- the files -----------------------------------------------------------

	public func icDomainsBody(domains : [Text]) : Text {
		var body = "";
		for (d in domains.values()) body #= d # "\n";
		body;
	};

	/// The domains as origins, then `<canister-id>.<base domain>` on an all-in-one engine, at most Internet Identity's limit.
	public func alternativeOrigins(domains : [Text], canisterId : Principal, baseDomains : [Text]) : [Text] {
		let id = Principal.toText(canisterId);
		let all = Array.concat<Text>(
			Array.map<Text, Text>(domains, func(d) = "https://" # d),
			Array.map<Text, Text>(baseDomains, func(b) = "https://" # id # "." # b)
		);
		let max = CanisterRegistry.MAX_DOMAINS_PER_CANISTER;
		Array.sliceToArray<Text>(all, 0, if (all.size() < max) all.size() else max);
	};

	public func alternativeOriginsBody(origins : [Text]) : Text {
		var list = "";
		for (o in origins.values()) {
			list #= (if (list == "") "" else ",") # Json.quote(o);
		};
		"{\"alternativeOrigins\":[" # list # "]}\n";
	};

	/// Internet Identity fetches the origins cross-origin, and `_headers` never reaches an upload: hence the header here.
	public func uploads(domains : [Text], canisterId : Principal, baseDomains : [Text]) : [UploadAssetArguments] {
		[
			{
				key = IC_DOMAINS_KEY;
				content_type = "text/plain";
				headers = [];
				content = Text.encodeUtf8(icDomainsBody(domains));
			},
			{
				key = ALTERNATIVE_ORIGINS_KEY;
				content_type = "application/json";
				headers = [("Access-Control-Allow-Origin", "*")];
				content = Text.encodeUtf8(alternativeOriginsBody(alternativeOrigins(domains, canisterId, baseDomains)));
			}
		];
	};

	public func contentHash(files : [UploadAssetArguments]) : Blob {
		let digest = Sha256.new(#sha256);
		for (f in files.values()) {
			var head = f.key # "\n" # f.content_type # "\n";
			for ((name, value) in f.headers.values()) head #= name # ": " # value # "\n";
			digest.writeBlob(Text.encodeUtf8(head # "\n"));
			digest.writeBlob(f.content);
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

	func writeFiles(canister : AssetCanister, files : [UploadAssetArguments]) : async* {
		#ok : ?Blob;
		#err : Reject;
	} {
		var last : ?Blob = null;
		for (f in files.values()) {
			try {
				last := ?(await (with timeout = CALL_TIMEOUT_SECONDS) canister.upload_asset(f));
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
	func becomeController(canister : AssetCanister, canisterId : Principal, selfId : Principal, locks : Proxy.Locks) : async* {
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
				case (#ok(())) ();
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

	/// Bring `canisterId`'s files in line with `domains`, as `selfId`; never traps.
	public func sync(canisterId : Principal, selfId : Principal, locks : Proxy.Locks, s : Sync, domains : [Text], baseDomains : [Text]) : async* Outcome {
		let canister = at(canisterId);

		if (s.status == #unsupported) {
			switch (s.checkedAt) {
				case (?at) if (Time.now() - at < UNSUPPORTED_RECHECK_NS) return #kept;
				case null ();
			};
		};

		if (s.writtenHash == null) {
			try {
				let v = await (with timeout = CALL_TIMEOUT_SECONDS) canister.version();
				if (not supportsUploadAsset(v)) return finish(s, #unsupported);
			} catch (e) {
				return failure(s, rejectOf(e));
			};
		};

		let files = uploads(domains, canisterId, baseDomains);
		let hash = contentHash(files);

		// The same files, and nothing deployed since the last write.
		if (s.writtenHash == ?hash) {
			try {
				let now = await (with timeout = CALL_TIMEOUT_SECONDS) canister.state_hash();
				if (s.stateHash == ?now) return finish(s, #synced);
			} catch (e) {
				return failure(s, rejectOf(e));
			};
		};

		var written = await* writeFiles(canister, files);
		switch (written) {
			case (#err(r)) if (isUnauthorized(r.message)) {
				switch (await* becomeController(canister, canisterId, selfId, locks)) {
					case (#ok) written := await* writeFiles(canister, files);
					case (#err(status)) return finish(s, status);
				};
			};
			case (#ok(_)) ();
		};
		let last = switch (written) {
			case (#ok(l)) l;
			case (#err(r)) {
				// An upload with no clear answer may have landed, so what the canister serves is unknown.
				s.writtenHash := null;
				return failure(s, r);
			};
		};
		s.writtenHash := ?hash;
		s.stateHash := last;
		s.writtenAt := ?Time.now();
		finish(s, #synced);
	};
};
