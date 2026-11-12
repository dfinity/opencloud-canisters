/// engine-operator — the engine's IIG account.
///
/// The operator registers its own engine with IIG (the Internet Intelligence
/// Gateway) from a timer, and IIG checks the caller against the
/// engine-canister's `getEngineOperatorBySubnet`. It also asks IIG for the
/// engine owner's claim link, and reads the account's view over HTTP. The
/// contract is `../iig-engine-registration.did`, mirrored below. See the
/// README, "IIG registration", "IIG claim" and "IIG account".

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Char "mo:core/Char";
import Error "mo:core/Error";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Nat8 "mo:core/Nat8";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import Time "mo:core/Time";

import Inference "./Inference";

module {

	// --- contract (mirror of iig-engine-registration.did) -----------------

	public type RegisterEngineAccountArgs = {
		engineOwner : Principal;
		subnetId : Principal;
		apiKey : Text;
	};

	public type RegisterEngineAccountReply = {
		ok : Bool;
		status : Text;
		accountId : Text;
	};

	public type SetEngineAccountKeyArgs = {
		subnetId : Principal;
		apiKey : Text;
	};

	public type SetEngineAccountKeyReply = {
		ok : Bool;
		status : Text;
		accountId : Text;
	};

	public type CreateEngineClaimArgs = { subnetId : Principal };

	public type CreateEngineClaimReply = {
		ok : Bool;
		status : Text;
		accountId : Text;
		code : Text;
		url : Text;
		expiresAtNs : Nat64;
	};

	public type EngineClaimStatusArgs = { subnetId : Principal };

	public type EngineClaimStatusReply = {
		ok : Bool;
		status : Text;
		accountId : Text;
		claimedAtNs : Nat64;
	};

	public type Iig = actor {
		iig_register_engine_account : RegisterEngineAccountArgs -> async RegisterEngineAccountReply;
		iig_set_engine_account_key : SetEngineAccountKeyArgs -> async SetEngineAccountKeyReply;
		iig_create_engine_claim : CreateEngineClaimArgs -> async CreateEngineClaimReply;
		iig_engine_claim_status : EngineClaimStatusArgs -> async EngineClaimStatusReply;
	};

	// --- API keys -------------------------------------------------------------
	//
	// IIG's key formats (its router's `security.go`): "sk-iig-v1-" + unpadded
	// base64url of 24 random bytes, which the operator mints, and the legacy
	// "iig_sk_" + 48 lowercase hex, which the IIG canister still mints. Both are
	// accepted when one is set.

	public let API_KEY_PREFIX : Text = "sk-iig-v1-";
	let LEGACY_API_KEY_PREFIX : Text = "iig_sk_";

	public let API_KEY_ENTROPY_BYTES : Nat = 24;

	/// RFC 4648 §5. `Text`, because a module-level `let` must be static.
	let BASE64URL : Text = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
	let LOWER_HEX : Text = "0123456789abcdef";

	/// A new-format key from the first 24 bytes of `entropy` (`raw_rand`'s 32).
	/// `#err` on fewer, rather than a weaker key. 24 bytes encode without
	/// padding, as Go's `RawURLEncoding` does.
	public func apiKeyFromEntropy(entropy : Blob) : { #ok : Text; #err : Text } {
		let bytes = Blob.toArray(entropy);
		if (bytes.size() < API_KEY_ENTROPY_BYTES) {
			return #err(
				"expected at least " # Nat.toText(API_KEY_ENTROPY_BYTES)
				# " bytes of entropy, got " # Nat.toText(bytes.size())
			);
		};
		let alphabet = Text.toArray(BASE64URL);
		let sym = func(n : Nat) : Text = Char.toText(alphabet[n]);
		var key = API_KEY_PREFIX;
		var i = 0;
		while (i < API_KEY_ENTROPY_BYTES) {
			let b0 = Nat8.toNat(bytes[i]);
			let b1 = Nat8.toNat(bytes[i + 1]);
			let b2 = Nat8.toNat(bytes[i + 2]);
			key #= sym(b0 / 4) # sym((b0 % 4) * 16 + b1 / 16) # sym((b1 % 16) * 4 + b2 / 64) # sym(b2 % 64);
			i += 3;
		};
		#ok(key);
	};

	func allIn(t : Text, alphabet : Text) : Bool {
		for (c in t.chars()) {
			if (not alphabet.contains(#char c)) return false;
		};
		true;
	};

	public func isValidApiKey(key : Text) : Bool {
		switch (key.stripStart(#text API_KEY_PREFIX)) {
			case (?rest) return rest.size() == 32 and allIn(rest, BASE64URL);
			case null ();
		};
		switch (key.stripStart(#text LEGACY_API_KEY_PREFIX)) {
			case (?rest) rest.size() == 48 and allIn(rest, LOWER_HEX);
			case null false;
		};
	};

	/// IIG's own masked form (its `Mask`): the first 10 characters, `…`, the
	/// last 4.
	public func apiKeyHint(key : Text) : Text {
		let chars = Text.toArray(key);
		if (chars.size() <= 14) return key;
		Text.fromIter(chars.sliceToArray(0, 10).values()) # "…" # Text.fromIter(chars.sliceToArray(-4, chars.size()).values());
	};

	/// The header IIG's routers read usage tags (`key=value`) from.
	public let TAGS_HEADER : Text = "x-iig-tags";

	// --- the account view ---------------------------------------------------

	/// Under the `iig` provider's base URL, which ends in `/v1`.
	let ACCOUNT_PATH : Text = "/account";

	/// The view lists the last 50 calls, about 20 KB.
	let ACCOUNT_MAX_RESPONSE_BYTES : Nat64 = 65_536;

	/// Non-replicated: the view changes with every call, so replicas would not agree.
	public func accountRequest(baseUrl : Text, apiKey : Text) : Inference.OutcallArgs {
		{
			url = baseUrl # ACCOUNT_PATH;
			max_response_bytes = ?ACCOUNT_MAX_RESPONSE_BYTES;
			method = #get;
			headers = [{ name = "Authorization"; value = "Bearer " # apiKey }];
			body = null;
			is_replicated = ?false;
		};
	};

	// --- timing -------------------------------------------------------------

	/// Deadline for calls to IIG. Bounded-wait, because an engine subnet
	/// rejects unbounded-wait calls that leave it; a timed-out call may still
	/// have taken effect (`#unknown`).
	public let CALL_TIMEOUT_SECONDS : Nat32 = 60;

	/// The registration timer's period; a tick attempts once the back-off has
	/// elapsed.
	public let TICK_NS : Nat = 30_000_000_000; // 30 s

	/// Back-off after a failed attempt, doubled per consecutive failure.
	public let FIRST_RETRY_NS : Nat = 60_000_000_000; // 1 min
	public let MAX_RETRY_NS : Nat = 3_600_000_000_000; // 1 h

	/// The wait after `failures` consecutive failed attempts.
	public func retryDelayNs(failures : Nat) : Nat {
		var delay = FIRST_RETRY_NS;
		var n = 1;
		while (n < failures and delay < MAX_RETRY_NS) {
			delay *= 2;
			n += 1;
		};
		Nat.min(delay, MAX_RETRY_NS);
	};

	// --- state --------------------------------------------------------------

	/// A successful registration, persisted. It counts only for the IIG
	/// canister it was made with (`isRegisteredWith`).
	public type Registration = {
		iigCanister : Principal;
		accountId : Text;
		registeredAt : Int;
	};

	/// Attempt bookkeeping; transient, so it starts over after an upgrade.
	public type State = {
		var attempts : Nat;
		var failures : Nat;
		var lastAttemptAt : ?Int;
		var lastError : ?Text;
		/// No attempt before this time (ns since epoch).
		var nextAttemptAt : Int;
		var inFlight : Bool;
		/// Registration and other key changes wait for this one.
		var keyChangeInFlight : Bool;
	};

	public func initState() : State = {
		var attempts = 0;
		var failures = 0;
		var lastAttemptAt = null;
		var lastError = null;
		var nextAttemptAt = 0;
		var inFlight = false;
		var keyChangeInFlight = false;
	};

	/// Whether a registration attempt or a key change is awaiting IIG.
	public func busy(state : State) : Bool = state.inFlight or state.keyChangeInFlight;

	/// Forget the back-off, so the next tick attempts at once.
	public func reset(state : State) {
		state.failures := 0;
		state.lastError := null;
		state.nextAttemptAt := 0;
	};

	public func recordAttempt(state : State) {
		state.attempts += 1;
		state.lastAttemptAt := ?Time.now();
	};

	public func recordSuccess(state : State) {
		state.failures := 0;
		state.lastError := null;
	};

	public func recordFailure(state : State, reason : Text) {
		state.failures += 1;
		state.lastError := ?reason;
		state.nextAttemptAt := Time.now() + retryDelayNs(state.failures);
	};

	public func isRegisteredWith(registration : ?Registration, iigCanister : ?Principal) : Bool {
		switch (registration, iigCanister) {
			case (?r, ?id) r.iigCanister == id;
			case _ false;
		};
	};

	// --- the calls ------------------------------------------------------------

	/// A call that got no yes from IIG.
	public type Failure = {
		/// IIG's refusal status, or the reject: nothing changed on IIG's side.
		#refused : Text;
		/// No answer in time: IIG may or may not have made the change.
		#unknown : Text;
	};

	public type Outcome = {
		/// IIG accepted, with the account id and its status code.
		#accepted : { accountId : Text; status : Text };
		#refused : Text;
		#unknown : Text;
	};

	func failed(e : Error.Error) : Failure {
		switch (Error.code(e)) {
			case (#system_unknown) #unknown("no answer from IIG in time: " # Error.message(e));
			case _ #refused("call failed: " # Error.message(e));
		};
	};

	/// An existing account keeps its key (the contract), so the operator then
	/// pushes its own with `setKey`.
	public let STATUS_ALREADY_REGISTERED : Text = "already_registered";

	// Both replies have this shape.
	func outcome(reply : RegisterEngineAccountReply) : Outcome {
		if (reply.ok) #accepted({ accountId = reply.accountId; status = reply.status }) else #refused(reply.status);
	};

	/// Never throws: a reject is `#refused` or `#unknown`, so the caller's
	/// bookkeeping runs.
	public func register(iigCanister : Principal, args : RegisterEngineAccountArgs) : async Outcome {
		let iig : Iig = actor (Principal.toText(iigCanister));
		try {
			outcome(await (with timeout = CALL_TIMEOUT_SECONDS) iig.iig_register_engine_account(args));
		} catch (e) {
			failed(e);
		};
	};

	/// Never throws, like `register`.
	public func setKey(iigCanister : Principal, args : SetEngineAccountKeyArgs) : async Outcome {
		let iig : Iig = actor (Principal.toText(iigCanister));
		try {
			outcome(await (with timeout = CALL_TIMEOUT_SECONDS) iig.iig_set_engine_account_key(args));
		} catch (e) {
			failed(e);
		};
	};

	// --- claims ---------------------------------------------------------------

	/// IIG made no link, because the account is claimed.
	public let STATUS_ALREADY_CLAIMED : Text = "already_claimed";

	/// The link carries the one-time code, so it is never stored or logged.
	public type ClaimLink = { url : Text; expiresAt : Int };

	public type CreateClaimOutcome = {
		#created : ClaimLink;
		#refused : Text;
		#unknown : Text;
	};

	/// `claimedAt` is null while the account is unclaimed.
	public type ClaimStatusOutcome = {
		#checked : { claimedAt : ?Int };
		#refused : Text;
		#unknown : Text;
	};

	/// IIG's last answer on the account's claim. Transient: IIG holds the
	/// claim, so an upgrade only loses the copy.
	public type ClaimCopy = {
		iigCanister : Principal;
		accountId : Text;
		claimedAt : ?Int;
		checkedAt : Int;
		/// The operator's number for the call IIG answered (see `main.mo`).
		call : Nat;
	};

	/// Never throws, like `register`. A new link replaces IIG's earlier one.
	public func createClaim(iigCanister : Principal, subnetId : Principal) : async CreateClaimOutcome {
		let iig : Iig = actor (Principal.toText(iigCanister));
		try {
			let reply = await (with timeout = CALL_TIMEOUT_SECONDS) iig.iig_create_engine_claim({
				subnetId;
			});
			if (reply.ok) #created({ url = reply.url; expiresAt = Nat64.toNat(reply.expiresAtNs) }) else #refused(reply.status);
		} catch (e) {
			failed(e);
		};
	};

	/// Never throws, like `register`.
	public func claimStatus(iigCanister : Principal, subnetId : Principal) : async ClaimStatusOutcome {
		let iig : Iig = actor (Principal.toText(iigCanister));
		try {
			let reply = await (with timeout = CALL_TIMEOUT_SECONDS) iig.iig_engine_claim_status({
				subnetId;
			});
			switch (reply.ok, reply.status) {
				case (true, "claimed") #checked({ claimedAt = ?Nat64.toNat(reply.claimedAtNs) });
				case (true, "unclaimed") #checked({ claimedAt = null });
				case (_, status) #refused(status);
			};
		} catch (e) {
			failed(e);
		};
	};
};
