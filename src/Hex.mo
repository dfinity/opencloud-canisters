/// Lowercase hex, as the backend writes a memo into Stripe metadata and as
/// Stripe writes a signature.

import Array "mo:core/Array";
import Char "mo:core/Char";
import List "mo:core/List";
import Nat8 "mo:core/Nat8";
import Text "mo:core/Text";

module {

	let DIGITS : [Char] = ['0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'];

	public func encode(blob : Blob) : Text {
		var out = "";
		for (byte in blob.vals()) {
			let n = Nat8.toNat(byte);
			out #= Char.toText(DIGITS[n / 16]) # Char.toText(DIGITS[n % 16]);
		};
		out;
	};

	func nibble(c : Char) : ?Nat8 {
		switch (c) {
			case ('0') ?0;
			case ('1') ?1;
			case ('2') ?2;
			case ('3') ?3;
			case ('4') ?4;
			case ('5') ?5;
			case ('6') ?6;
			case ('7') ?7;
			case ('8') ?8;
			case ('9') ?9;
			case ('a' or 'A') ?10;
			case ('b' or 'B') ?11;
			case ('c' or 'C') ?12;
			case ('d' or 'D') ?13;
			case ('e' or 'E') ?14;
			case ('f' or 'F') ?15;
			case _ null;
		};
	};

	/// `null` for an odd length or a character outside `[0-9a-fA-F]`.
	public func decode(text : Text) : ?Blob {
		let chars = Text.toArray(text);
		if (chars.size() % 2 != 0) return null;
		let bytes = List.empty<Nat8>();
		var i = 0;
		while (i < chars.size()) {
			let ?hi = nibble(chars[i]) else return null;
			let ?lo = nibble(chars[i + 1]) else return null;
			List.add(bytes, hi * 16 + lo);
			i += 2;
		};
		?Array.toBlob(List.toArray(bytes));
	};
};
