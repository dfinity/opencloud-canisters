/// `application/x-www-form-urlencoded` bodies, as Stripe's API takes them.
/// Nested parameters are bracketed keys, `line_items[0][price_data][currency]`;
/// everything but RFC 3986's unreserved characters is percent-encoded, which
/// Stripe decodes the same way it decodes the bare brackets.

import Array "mo:core/Array";
import Char "mo:core/Char";
import Nat32 "mo:core/Nat32";
import Nat8 "mo:core/Nat8";
import Text "mo:core/Text";

import Hex "./Hex";

module {

	public type Field = (Text, Text);

	func unreserved(byte : Nat8) : Bool {
		(byte >= 0x30 and byte <= 0x39) // 0-9
		or (byte >= 0x41 and byte <= 0x5a) // A-Z
		or (byte >= 0x61 and byte <= 0x7a) // a-z
		or byte == 0x2d or byte == 0x5f or byte == 0x2e or byte == 0x7e; // - _ . ~
	};

	public func encodeComponent(text : Text) : Text {
		var out = "";
		for (byte in Text.encodeUtf8(text).vals()) {
			if (unreserved(byte)) {
				out #= Char.toText(Nat32.toChar(Nat8.toNat32(byte)));
			} else {
				out #= "%" # Text.toUpper(Hex.encode(Array.toBlob([byte])));
			};
		};
		out;
	};

	/// `a[b][c]` from `["a", "b", "c"]`.
	public func key(parts : [Text]) : Text {
		var out = "";
		for ((i, part) in Array.enumerate(parts)) {
			out #= if (i == 0) part else "[" # part # "]";
		};
		out;
	};

	public func encode(fields : [Field]) : Text {
		var out = "";
		for ((i, (k, v)) in Array.enumerate(fields)) {
			if (i > 0) out #= "&";
			out #= encodeComponent(k) # "=" # encodeComponent(v);
		};
		out;
	};

	public func body(fields : [Field]) : Blob = Text.encodeUtf8(encode(fields));
};
