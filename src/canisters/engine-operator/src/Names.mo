/// engine-operator principal names.
///
/// One name per principal, so the console can show "GitHub Actions CI"
/// instead of a raw principal. A name does not depend on membership: the
/// principal can be a member, a canister controller, both, or neither. A
/// name stays when its principal leaves the team, so the history keeps it.
///
/// A name is a hint, not an identity: the console shows the principal next
/// to it, and the role comes from the ACL. The text rules keep one name from
/// passing for another: printable ASCII and the Latin letters in
/// `LATIN_FOLDS` only (no look-alike letters from another script, no
/// zero-width or bidi characters), and no two principals whose names match
/// once case, accents, spaces and punctuation are dropped.
///
/// Who may write a name is the role hierarchy in `Acl.canName`; this module
/// holds the text rules and the map. A stable field, from the
/// `AddPrincipalNames` migration.

import Char "mo:core/Char";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Nat32 "mo:core/Nat32";
import Principal "mo:core/Principal";

module {

	/// The longest name, in characters.
	public let MAX_NAME_CHARS : Nat = 50;

	/// The most names on one engine. Above the member caps plus the
	/// controllers of a large engine; it bounds the heap a writer can fill.
	public let MAX_PRINCIPAL_NAMES : Nat = 500;

	/// A stored name and its last write.
	public type Entry = {
		name : Text;
		updated_by : Principal;
		updated_at : Nat64;
	};

	/// `principal -> name`.
	public type Names = Map.Map<Principal, Entry>;

	/// What a `set` did; `#badRequest` carries the reason.
	public type SetResult = {
		#ok;
		#badRequest : Text;
	};

	/// Names that copy a badge the console draws itself (the role badges,
	/// "You", "Engine operator"), as `key`s.
	let RESERVED_KEYS : [Text] = [
		"you",
		"operator",
		"engineoperator",
		"owner",
		"engineowner",
		"admin",
		"engineadmin",
		"developer",
		"enginedeveloper",
		"platformadmin"
	];

	/// The Latin letters a name may hold besides ASCII, as inclusive
	/// code-point ranges, each with the lowercase ASCII it compares as. Both
	/// cases are listed and `key` does not call `Text.toLower`, because under
	/// `moc -r` (the unit test) it leaves `Ö` as it is.
	/// Left out: `×`, `÷`, and the compatibility letters that copy ASCII text
	/// (`Ĳ` `ĳ` `ĸ` `Ŀ` `ŀ` `ŉ` `ſ`). Past Latin Extended-A, only the Romanian
	/// `Ș` `ș` `Ț` `ț`.
	let LATIN_FOLDS : [(Nat32, Nat32, Text)] = [
		(0xC0, 0xC5, "a"),
		(0xC6, 0xC6, "ae"),
		(0xC7, 0xC7, "c"),
		(0xC8, 0xCB, "e"),
		(0xCC, 0xCF, "i"),
		(0xD0, 0xD0, "d"),
		(0xD1, 0xD1, "n"),
		(0xD2, 0xD6, "o"),
		(0xD8, 0xD8, "o"),
		(0xD9, 0xDC, "u"),
		(0xDD, 0xDD, "y"),
		(0xDE, 0xDE, "th"),
		(0xDF, 0xDF, "ss"),
		(0xE0, 0xE5, "a"),
		(0xE6, 0xE6, "ae"),
		(0xE7, 0xE7, "c"),
		(0xE8, 0xEB, "e"),
		(0xEC, 0xEF, "i"),
		(0xF0, 0xF0, "d"),
		(0xF1, 0xF1, "n"),
		(0xF2, 0xF6, "o"),
		(0xF8, 0xF8, "o"),
		(0xF9, 0xFC, "u"),
		(0xFD, 0xFD, "y"),
		(0xFE, 0xFE, "th"),
		(0xFF, 0xFF, "y"),
		(0x100, 0x105, "a"),
		(0x106, 0x10D, "c"),
		(0x10E, 0x111, "d"),
		(0x112, 0x11B, "e"),
		(0x11C, 0x123, "g"),
		(0x124, 0x127, "h"),
		(0x128, 0x131, "i"),
		(0x134, 0x135, "j"),
		(0x136, 0x137, "k"),
		(0x139, 0x13E, "l"),
		(0x141, 0x142, "l"),
		(0x143, 0x148, "n"),
		(0x14A, 0x14B, "n"),
		(0x14C, 0x151, "o"),
		(0x152, 0x153, "oe"),
		(0x154, 0x159, "r"),
		(0x15A, 0x161, "s"),
		(0x162, 0x167, "t"),
		(0x168, 0x173, "u"),
		(0x174, 0x175, "w"),
		(0x176, 0x178, "y"),
		(0x179, 0x17E, "z"),
		(0x218, 0x219, "s"),
		(0x21A, 0x21B, "t")
	];

	/// The lowercase ASCII that the Latin letter `code` compares as, or
	/// `null` if `code` is not in `LATIN_FOLDS`.
	func latinFold(code : Nat32) : ?Text {
		if (code < 0xC0) return null;
		for ((first, last, fold) in LATIN_FOLDS.vals()) {
			if (code >= first and code <= last) return ?fold;
		};
		null;
	};

	/// `raw` with its ends trimmed and each run of inner spaces cut to one
	/// space, or `null` if it holds a character that is neither printable
	/// ASCII (0x20 to 0x7E) nor a letter in `LATIN_FOLDS`.
	public func normalize(raw : Text) : ?Text {
		var out = "";
		var pendingSpace = false;
		for (c in raw.chars()) {
			let code = Char.toNat32(c);
			if ((code < 0x20 or code > 0x7E) and latinFold(code) == null) return null;
			if (c == ' ') {
				pendingSpace := out != "";
			} else {
				if (pendingSpace) out #= " ";
				pendingSpace := false;
				out #= Char.toText(c);
			};
		};
		?out;
	};

	/// What two names are compared by: the letters and digits alone, in
	/// lowercase ASCII, so "Alice B." and "alice b" match, and so do "Björn"
	/// and "BJORN".
	public func key(name : Text) : Text {
		var out = "";
		for (c in name.chars()) {
			if ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9')) {
				out #= Char.toText(c);
			} else if (c >= 'A' and c <= 'Z') {
				out #= Char.toText(Nat32.toChar(Char.toNat32(c) + 0x20));
			} else switch (latinFold(Char.toNat32(c))) {
				case (?fold) out #= fold;
				case null {};
			};
		};
		out;
	};

	/// Set `target`'s name to `raw`, or clear it when `raw` is `null` or
	/// blank. A name equal to the stored one changes nothing, so its last
	/// write stays. The caller checks who may write.
	public func set(names : Names, target : Principal, raw : ?Text, by : Principal, now : Nat64) : SetResult {
		switch (check(names, ?target, raw, 0)) {
			case (#badRequest(reason)) #badRequest(reason);
			case (#clear) {
				Map.remove(names, Principal.compare, target);
				#ok;
			};
			case (#name(name)) {
				switch (Map.get(names, Principal.compare, target)) {
					case (?entry) if (entry.name == name) return #ok;
					case null ();
				};
				Map.add(names, Principal.compare, target, { name; updated_by = by; updated_at = now });
				#ok;
			};
		};
	};

	/// What `check` found: a clear, the name as it would be stored, or why it is refused.
	public type CheckResult = {
		#clear;
		#name : Text;
		#badRequest : Text;
	};

	/// The rules `set` applies, without the write. `target` is `null` for a name that no principal holds yet. `held` counts the
	/// names kept for principals not known yet (open member invites) toward the cap.
	public func check(names : Names, target : ?Principal, raw : ?Text, held : Nat) : CheckResult {
		let ?name = normalize(switch (raw) { case (?t) t; case null "" }) else return #badRequest("name must use only Latin letters, digits, spaces and basic punctuation");
		if (name == "") return #clear;
		if (name.size() > MAX_NAME_CHARS) return #badRequest("name must be at most 50 characters");
		let k = key(name);
		if (k == "") return #badRequest("name must hold a letter or a digit");
		for (reserved in RESERVED_KEYS.vals()) {
			if (k == reserved) return #badRequest("name is reserved");
		};
		for ((p, entry) in Map.entries(names)) {
			if (?p != target and key(entry.name) == k) return #badRequest("name is used by " # Principal.toText(p));
		};
		let hasName = switch (target) {
			case (?t) Map.get(names, Principal.compare, t) != null;
			case null false;
		};
		if (not hasName and Map.size(names) + held >= MAX_PRINCIPAL_NAMES) return #badRequest("the engine has 500 names already");
		#name(name);
	};

	/// Every name, in principal order.
	public func entries(names : Names) : [(Principal, Entry)] = Iter.toArray(Map.entries(names));
};
