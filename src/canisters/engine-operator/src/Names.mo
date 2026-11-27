/// engine-operator principal names.
///
/// One name per principal, so the console can show "GitHub Actions CI"
/// instead of a raw principal. A name does not depend on membership: the
/// principal can be a member, a canister controller, both, or neither. A
/// name stays when its principal leaves the team, so the history keeps it.
///
/// A name is a hint, not an identity: the console shows the principal next
/// to it, and the role comes from the ACL. The text rules keep one name from
/// passing for another: printable ASCII only (no look-alike letters, no
/// zero-width or bidi characters), and no two principals whose names match
/// once case, spaces and punctuation are dropped.
///
/// Who may write a name is the role hierarchy in `Acl.canName`; this module
/// holds the text rules and the map. A stable field, from the
/// `AddPrincipalNames` migration.

import Char "mo:core/Char";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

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

	/// `raw` with its ends trimmed and each run of inner spaces cut to one
	/// space, or `null` if it holds a character outside printable ASCII
	/// (0x20 to 0x7E).
	public func normalize(raw : Text) : ?Text {
		var out = "";
		var pendingSpace = false;
		for (c in raw.chars()) {
			let code = Char.toNat32(c);
			if (code < 0x20 or code > 0x7E) return null;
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

	/// What two names are compared by: the lowercase letters and digits
	/// alone, so "Alice B." and "alice b" match.
	public func key(name : Text) : Text {
		var out = "";
		for (c in Text.toLower(name).chars()) {
			if ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9')) out #= Char.toText(c);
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
		let ?name = normalize(switch (raw) { case (?t) t; case null "" }) else return #badRequest("name must be printable ASCII");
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
