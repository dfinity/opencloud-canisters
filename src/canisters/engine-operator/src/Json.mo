/// JSON text for the operator's HTTP surfaces: writing a string, reading one
/// field from a small answer, and adding one field to a request. `mo:core` has
/// no JSON, and these needs do not justify a parser.

import Array "mo:core/Array";
import Char "mo:core/Char";
import Nat32 "mo:core/Nat32";
import Text "mo:core/Text";

module {

	/// Encode `t` as a quoted JSON string literal, for text that nothing has
	/// validated: quotes, backslashes and control characters are escaped.
	public func quote(t : Text) : Text {
		var out = "\"";
		for (c in t.chars()) {
			out #= switch (c) {
				case ('\"') "\\\"";
				case ('\\') "\\\\";
				case ('\n') "\\n";
				case ('\r') "\\r";
				case ('\t') "\\t";
				case _ {
					let n = Char.toNat32(c);
					if (n < 0x20) "\\u00" # hexDigit(n / 16) # hexDigit(n % 16) else Char.toText(c);
				};
			};
		};
		out # "\"";
	};

	/// Lowercase hex digit for `n` in `0..15` ('0' is 0x30, 'a' is 0x61).
	func hexDigit(n : Nat32) : Text {
		Char.toText(Nat32.toChar(if (n < 10) 0x30 + n else 0x57 + n));
	};

	func isSpace(c : Char) : Bool = c == ' ' or c == '\n' or c == '\r' or c == '\t';

	/// `chars[i]` is an opening quote. The raw text up to the closing quote,
	/// escapes as written, and the index past that quote; `null` at an
	/// unterminated string.
	func readString(chars : [Char], i : Nat) : ?(Text, Nat) {
		let size = chars.size();
		var j = i + 1;
		var raw = "";
		while (j < size) {
			let c = chars[j];
			j += 1;
			if (c == '\"') return ?(raw, j);
			raw #= Char.toText(c);
			if (c == '\\') {
				if (j == size) return null;
				raw #= Char.toText(chars[j]);
				j += 1;
			};
		};
		null;
	};

	/// The index past the `:` of the first top-level field of `chars` whose key,
	/// as written, satisfies `matches`, or `null` when none does. Nested objects
	/// and text inside other strings never match. It does not validate the
	/// JSON.
	func findField(chars : [Char], matches : Text -> Bool) : ?Nat {
		let size = chars.size();
		var i = 0;
		var depth : Int = 0;
		while (i < size) {
			let c = chars[i];
			if (c == '\"') {
				let ?(text, next) = readString(chars, i) else return null;
				i := next;
				while (i < size and isSpace(chars[i])) i += 1;
				if (depth == 1 and matches(text) and i < size and chars[i] == ':') return ?(i + 1);
			} else {
				if (c == '{' or c == '[') depth += 1;
				if (c == '}' or c == ']') depth -= 1;
				i += 1;
			};
		};
		null;
	};

	/// The string value of the field `name` of the top-level object in `json`.
	/// `null` when there is no such field, when its value is not a string, or
	/// when the value holds an escape: this reads tokens that need none.
	/// Nested objects and text inside other strings never match, and neither
	/// does a key written with an escape. It does not validate `json`, so the
	/// caller must validate what it reads.
	public func plainStringField(json : Text, name : Text) : ?Text {
		let chars = Text.toArray(json);
		let ?start = findField(chars, func(key) = key == name) else return null;
		var i = start;
		while (i < chars.size() and isSpace(chars[i])) i += 1;
		if (i == chars.size() or chars[i] != '\"') return null;
		let ?(value, _) = readString(chars, i) else return null;
		if (value.contains(#char '\\')) null else ?value;
	};

	/// The strings of the field `name` of the top-level object in `json`, when
	/// its value is an array of strings. `null` when there is no such field,
	/// when the value is anything else, or when a string holds an escape: this
	/// reads tokens that need none. It does not validate the rest of `json`.
	public func plainStringArrayField(json : Text, name : Text) : ?[Text] {
		let chars = Text.toArray(json);
		let size = chars.size();
		let ?start = findField(chars, func(key) = key == name) else return null;
		var i = start;
		func skipSpace() { while (i < size and isSpace(chars[i])) i += 1 };
		skipSpace();
		if (i == size or chars[i] != '[') return null;
		i += 1;
		var values : [Text] = [];
		skipSpace();
		if (i < size and chars[i] == ']') return ?values;
		loop {
			skipSpace();
			if (i == size or chars[i] != '\"') return null;
			let ?(value, next) = readString(chars, i) else return null;
			if (value.contains(#char '\\')) return null;
			values := Array.concat(values, [value]);
			i := next;
			skipSpace();
			if (i == size) return null;
			if (chars[i] == ']') return ?values;
			if (chars[i] != ',') return null;
			i += 1;
		};
	};

	/// `json` with `"name": value` as the first field of its top-level object.
	/// `value` is a JSON literal (`quote` for text). `null` when `json` is not
	/// an object, or may already have the field: a top-level key equal to
	/// `name`, or one written with an escape, which could decode to any name.
	/// It does not validate `json` otherwise.
	public func insertField(json : Text, name : Text, value : Text) : ?Text {
		let chars = Text.toArray(json);
		let size = chars.size();
		var open = 0;
		while (open < size and isSpace(chars[open])) open += 1;
		if (open == size or chars[open] != '{') return null;
		if (findField(chars, func(key) = key == name or key.contains(#char '\\')) != null) return null;
		var next = open + 1;
		while (next < size and isSpace(chars[next])) next += 1;
		let comma = if (next < size and chars[next] == '}') "" else ",";
		let head = Text.fromIter(Array.sliceToArray(chars, 0, open + 1).values());
		let tail = Text.fromIter(Array.sliceToArray(chars, open + 1, size).values());
		?(head # quote(name) # ":" # value # comma # tail);
	};
};
