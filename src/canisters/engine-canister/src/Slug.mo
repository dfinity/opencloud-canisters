/// Engine-name slugification — the canister half of the DNS label the
/// platform builds an engine's custom domain from.
///
/// The domain is `<slugify(name)>--<slur>.<base-domain>`. This module
/// owns the `slugify(name)` half, the form a slur must have, and the
/// length budget that keeps the whole label inside the 63-char DNS limit.
///
/// The canister enforces the budget because it owns the label: a name
/// whose slug cannot fit would leave the engine permanently without a
/// domain the platform can build, and the backend's endpoint is not the
/// only way in (a platform admin reaches `renameEngine` directly). That
/// endpoint checks the same rules first, so its callers get a 400 naming
/// the limit rather than a 500.
///
/// NOTE: mirrors `slugify_name` in
/// `src/backend/src/custom_domains/slug.rs`, which carries a second copy
/// in `backend_db_migration`'s `m20260622_000039_backfill_custom_domains`
/// (kept dependency-free on purpose). All three must agree — change one,
/// change the others.

import Blob "mo:core/Blob";
import Char "mo:core/Char";
import Nat "mo:core/Nat";
import Nat32 "mo:core/Nat32";
import Nat8 "mo:core/Nat8";
import Text "mo:core/Text";
import Sha256 "mo:sha2/Sha256";

module {

	/// Maximum length of a single DNS label (RFC 1035).
	public let MAX_DNS_LABEL_LEN : Nat = 63;

	/// Length of the random slur the backend appends after the `--`.
	public let SLUR_LEN : Nat = 3;

	/// What is left for the slugified name: `MAX_DNS_LABEL_LEN` minus the
	/// two-character `--` delimiter and `SLUR_LEN`, i.e. 63 - 2 - 3.
	///
	/// Spelled as a literal because Motoko requires library-level `let`
	/// bindings to be static expressions; `RenameTest` pins it against
	/// the arithmetic so the three constants cannot drift apart.
	public let MAX_NAME_SLUG_LEN : Nat = 58;

	/// Stand-in for a name that slugifies to nothing (e.g. `"!!!"`), so
	/// the label is never empty.
	let FALLBACK = "engine";

	func isAsciiAlphanumeric(c : Char) : Bool {
		let n = Char.toNat32(c);
		(n >= 0x30 and n <= 0x39) or (n >= 0x41 and n <= 0x5A) or (n >= 0x61 and n <= 0x7A);
	};

	func toAsciiLower(c : Char) : Char {
		let n = Char.toNat32(c);
		if (n >= 0x41 and n <= 0x5A) Nat32.toChar(n + 0x20) else c;
	};

	/// Lowercase, ASCII alphanumerics kept, every other run of characters
	/// collapsed to a single `-`, leading and trailing `-` trimmed. A
	/// result that collapses to nothing falls back to `engine`.
	///
	/// Non-ASCII is deliberately dropped rather than transliterated:
	/// `"Über Ωmega 42"` slugifies to `"ber-mega-42"`, matching the Rust
	/// implementation byte for byte.
	public func slugifyName(name : Text) : Text {
		var out = "";
		var prevDash = false;
		for (c in Text.toIter(name)) {
			if (isAsciiAlphanumeric(c)) {
				out #= Char.toText(toAsciiLower(c));
				prevDash := false;
			} else if (not prevDash) {
				out #= "-";
				prevDash := true;
			};
		};
		let trimmed = Text.trim(out, #char '-');
		if (trimmed == "") FALLBACK else trimmed;
	};

	/// The engine's platform domain: `<slugify(name)>--<slug>.<baseDomain>`.
	public func platformDomain(name : Text, slug : Text, baseDomain : Text) : Text {
		slugifyName(name) # "--" # slug # "." # baseDomain;
	};

	/// Domain separator for slur derivation, so a digest from this scheme can
	/// never collide with one from another use of Sha256 in this canister
	/// (`Subaccounts.mo` derives account ids the same way).
	let SLUR_DOMAIN_SEP = "engine-canister/slur";

	/// One base36 digit, lowercase: DNS-label safe and case-insensitive.
	func base36(digit : Nat) : Char {
		let d = Nat.toNat32(digit % 36);
		if (d < 10) Nat32.toChar(0x30 + d) else Nat32.toChar(0x61 + (d - 10));
	};

	/// Derive a slur for `engineId` deterministically from `attempt`.
	///
	/// Deterministic rather than random because the canister has no
	/// synchronous source of randomness — `Random.blob()` is an inter-canister
	/// call — and because a pure function is reproducible in tests and in the
	/// migration that re-keys the index. Uniqueness does not rest on the
	/// derivation anyway: the caller walks `attempt` upward until the
	/// `(name-slug, slur)` pair is actually free, so the digest only has to
	/// spread draws evenly, which SHA-256 does.
	///
	/// `engineId` is in the preimage so two engines racing to the same name
	/// walk different sequences instead of colliding at every attempt.
	public func deriveSlur(engineId : Text, name : Text, attempt : Nat) : Text {
		let preimage = SLUR_DOMAIN_SEP # "\u{0}" # engineId # "\u{0}" # name # "\u{0}" # Nat.toText(attempt);
		let digest = Blob.toArray(Sha256.fromBlob(#sha256, Text.encodeUtf8(preimage)));
		var out = "";
		var i = 0;
		while (i < SLUR_LEN) {
			out #= Char.toText(base36(Nat8.toNat(digest[i])));
			i += 1;
		};
		out;
	};

	/// Whether `name` slugifies to something that fits the label budget.
	///
	/// Measured on the slug, not the raw input: slugification collapses
	/// whitespace and punctuation, so a long human name can still produce
	/// a short label. The slug is ASCII by construction, so `Text.size`
	/// (characters) is also its byte length.
	public func fitsLabelBudget(name : Text) : Bool {
		Text.size(slugifyName(name)) <= MAX_NAME_SLUG_LEN;
	};

	func isSlurChar(c : Char) : Bool {
		let n = Char.toNat32(c);
		(n >= 0x30 and n <= 0x39) or (n >= 0x61 and n <= 0x7A) or c == '-';
	};

	/// Whether `slur` may stand after the `--` of a label: lowercase ASCII
	/// letters, digits and single hyphens, neither first nor last.
	///
	/// Unlike the name, a slur reaches the label verbatim, so this is the
	/// whole of what keeps it one DNS label naming one engine: DNS ignores
	/// case, so an uppercase slur would answer on a lowercase engine's
	/// domain, and a dot would put the label under another engine's. A
	/// `--` inside it would move the split the console makes on the label's
	/// last `--`.
	public func isWellFormedSlur(slur : Text) : Bool {
		if (slur == "") return false;
		var prev = '-';
		for (c in Text.toIter(slur)) {
			if (not isSlurChar(c)) return false;
			if (c == '-' and prev == '-') return false;
			prev := c;
		};
		prev != '-';
	};

	/// Whether `<slugify(name)>--<slur>` fits one DNS label.
	public func labelFits(name : Text, slur : Text) : Bool {
		Text.size(slugifyName(name)) + 2 + Text.size(slur) <= MAX_DNS_LABEL_LEN;
	};
};
