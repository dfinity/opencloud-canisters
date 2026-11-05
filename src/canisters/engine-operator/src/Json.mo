/// JSON text for the operator's HTTP surfaces: writing a string, and reading
/// one field from a small answer. `mo:core` has no JSON, and these two needs
/// do not justify a parser.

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

	/// The string value of the field `name` of the top-level object in `json`.
	/// `null` when there is no such field, when its value is not a string, or
	/// when the value holds an escape: this reads tokens that need none.
	/// Nested objects and text inside other strings never match. It does not
	/// validate `json`, so the caller must validate what it reads.
	public func plainStringField(json : Text, name : Text) : ?Text {
		let chars = Text.toArray(json);
		let size = chars.size();
		var i = 0;
		var depth : Int = 0;

		func skipSpace() {
			while (i < size and isSpace(chars[i])) i += 1;
		};

		/// `i` is at the opening quote. Moves past the closing quote and
		/// returns the raw text between, or `null` at an unterminated string.
		func readString() : ?Text {
			i += 1;
			var raw = "";
			while (i < size) {
				let c = chars[i];
				i += 1;
				if (c == '\"') return ?raw;
				raw #= Char.toText(c);
				if (c == '\\') {
					if (i == size) return null;
					raw #= Char.toText(chars[i]);
					i += 1;
				};
			};
			null;
		};

		while (i < size) {
			let c = chars[i];
			if (c == '\"') {
				let ?text = readString() else return null;
				skipSpace();
				if (depth == 1 and text == name and i < size and chars[i] == ':') {
					i += 1;
					skipSpace();
					if (i == size or chars[i] != '\"') return null;
					let ?value = readString() else return null;
					return if (value.contains(#char '\\')) null else ?value;
				};
			} else {
				if (c == '{' or c == '[') depth += 1;
				if (c == '}' or c == ']') depth -= 1;
				i += 1;
			};
		};
		null;
	};
};
