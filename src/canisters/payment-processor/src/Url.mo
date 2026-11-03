/// The URLs the canister reads and writes: the path of a gateway request,
/// the origin of a return URL for the allowlist, and a parameter added to a
/// return URL. Nothing here traps on hostile input, and nothing is passed on
/// to a Stripe form without being read here first.

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Char "mo:core/Char";
import List "mo:core/List";
import Nat32 "mo:core/Nat32";
import Nat8 "mo:core/Nat8";
import Text "mo:core/Text";

module {

	/// A URL longer than this is refused unread.
	public let MAX_URL_BYTES : Nat = 4_096;

	/// `(path, query)` of a request URL: `/pay?a=1` → `("/pay", "a=1")`. A
	/// fragment never reaches a server; one that does is dropped.
	public func split(url : Text) : (Text, Text) {
		let noFragment = switch (Text.split(url, #char '#').next()) { case (?u) u; case null url };
		let parts = Text.split(noFragment, #char '?');
		let path = switch (parts.next()) { case (?p) p; case null "" };
		let queryText = switch (parts.next()) { case (?q) q; case null "" };
		(path, queryText);
	};

	/// The path's segments, empty ones dropped: `/manage/abc/` →
	/// `["manage", "abc"]`.
	public func segments(path : Text) : [Text] {
		let out = List.empty<Text>();
		for (part in Text.split(path, #char '/')) if (part != "") List.add(out, part);
		List.toArray(out);
	};

	/// Whether the text may go in a header or a form as it is: no control
	/// characters, no whitespace, nothing outside printable ASCII. What a
	/// URL is made of once percent-encoded.
	public func headerSafe(text : Text) : Bool {
		for (c in text.chars()) {
			let n = Char.toNat32(c);
			if (n <= 32 or n >= 127) return false;
		};
		true;
	};

	/// `scheme://host[:port]` of an absolute http(s) URL, lowercased: what
	/// the return-origin allowlist is matched on. `null` for anything else,
	/// a URL with credentials included.
	public func origin(url : Text) : ?Text {
		if (not headerSafe(url) or url.size() > MAX_URL_BYTES) return null;
		let lower = Text.toLower(url);
		let (scheme, rest) = if (Text.startsWith(lower, #text "https://")) {
			("https://", Text.trimStart(lower, #text "https://"));
		} else if (Text.startsWith(lower, #text "http://")) {
			("http://", Text.trimStart(lower, #text "http://"));
		} else return null;
		var host = "";
		label scan for (c in rest.chars()) {
			if (c == '/' or c == '?' or c == '#') break scan;
			if (c == '@' or c == '\\') return null;
			host #= Char.toText(c);
		};
		if (host == "") return null;
		?(scheme # host);
	};

	/// Whether `url`'s origin is one of `allowed`, each compared as
	/// `origin` writes one; a trailing slash on an allowlist entry is
	/// tolerated.
	public func originAllowed(url : Text, allowed : [Text]) : Bool {
		let ?o = origin(url) else return false;
		for (entry in allowed.vals()) {
			let e = Text.toLower(Text.trimEnd(entry, #char '/'));
			if (e == o) return true;
		};
		false;
	};

	/// Percent-encode a query value for a link the canister writes itself.
	/// The URL with `key=value` added to its query, before any fragment.
	public func withParam(url : Text, key : Text, value : Text) : Text {
		let (base, fragment) = switch (Text.split(url, #char '#').next()) {
			case (?b) if (b.size() < url.size()) (b, "#" # Text.trimStart(Text.trimStart(url, #text b), #char '#')) else (url, "");
			case null (url, "");
		};
		let joiner = if (Text.contains(base, #char '?')) (if (Text.endsWith(base, #char '?') or Text.endsWith(base, #char '&')) "" else "&") else "?";
		base # joiner # encodeComponent(key) # "=" # encodeComponent(value) # fragment;
	};

	public func encodeComponent(text : Text) : Text {
		var out = "";
		for (byte in Text.encodeUtf8(text).vals()) {
			let keep = (byte >= 0x30 and byte <= 0x39) or (byte >= 0x41 and byte <= 0x5a) or (byte >= 0x61 and byte <= 0x7a) or byte == 0x2d or byte == 0x5f or byte == 0x2e or byte == 0x7e;
			if (keep) {
				out #= Char.toText(Nat32.toChar(Nat8.toNat32(byte)));
			} else {
				out #= "%" # hexByte(byte);
			};
		};
		out;
	};

	func hexByte(byte : Nat8) : Text {
		let digits = Text.toArray("0123456789ABCDEF");
		Char.toText(digits[Nat8.toNat(byte / 16)]) # Char.toText(digits[Nat8.toNat(byte % 16)]);
	};

	public func isAscii(text : Text) : Bool = Array.all<Nat8>(Blob.toArray(Text.encodeUtf8(text)), func b = b < 128);
};
