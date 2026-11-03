/// A small JSON reader and writer for Stripe's bodies: RFC 8259, every
/// escape, surrogate pairs, a depth bound instead of a stack overflow, and
/// nothing that traps on hostile input. Numbers keep their text: the
/// amounts read here are integers, and a figure the caller wants as a
/// number is converted by the typed readers below.

import Array "mo:core/Array";
import Char "mo:core/Char";
import Hex "./Hex";
import Nat8 "mo:core/Nat8";
import Int "mo:core/Int";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Nat32 "mo:core/Nat32";
import Option "mo:core/Option";
import Order "mo:core/Order";
import Text "mo:core/Text";

module {

	public type Value = {
		#obj : [(Text, Value)];
		#arr : [Value];
		#str : Text;
		#num : Text;
		#bool : Bool;
		#null_;
	};

	/// Nesting past this is refused rather than recursed into.
	public let MAX_DEPTH : Nat = 64;

	// --- reading --------------------------------------------------------------

	class Reader(chars : [Char]) {
		var pos : Nat = 0;

		/// After the value: anything but whitespace means a second one.
		public func onlyWhitespaceLeft() : Bool {
			skipWhitespace();
			pos >= chars.size();
		};

		func peek() : ?Char = if (pos < chars.size()) ?chars[pos] else null;

		func skipWhitespace() {
			label skip loop {
				switch (peek()) {
					case (?' ' or ?'\t' or ?'\n' or ?'\r') pos += 1;
					case _ break skip;
				};
			};
		};

		func expect(c : Char) : Bool {
			if (peek() == ?c) { pos += 1; true } else false;
		};

		func literal(word : Text) : Bool {
			for (c in word.chars()) {
				if (not expect(c)) return false;
			};
			true;
		};

		public func value(depth : Nat) : ?Value {
			if (depth > MAX_DEPTH) return null;
			skipWhitespace();
			switch (peek()) {
				case (?'{') { pos += 1; parseObject(depth) };
				case (?'[') { pos += 1; parseArray(depth) };
				case (?'\"') { pos += 1; Option.map<Text, Value>(parseString(), func s = #str s) };
				case (?'t') { if (literal("true")) ?(#bool(true)) else null };
				case (?'f') { if (literal("false")) ?(#bool(false)) else null };
				case (?'n') { if (literal("null")) ?(#null_) else null };
				case (?c) { if (c == '-' or Char.isDigit(c)) parseNumber() else null };
				case null null;
			};
		};

		func parseObject(depth : Nat) : ?Value {
			let fields = List.empty<(Text, Value)>();
			skipWhitespace();
			if (expect('}')) return ?(#obj([]));
			loop {
				skipWhitespace();
				if (not expect('\"')) return null;
				let ?key = parseString() else return null;
				skipWhitespace();
				if (not expect(':')) return null;
				let ?v = value(depth + 1) else return null;
				List.add(fields, (key, v));
				skipWhitespace();
				if (expect('}')) return ?(#obj(List.toArray(fields)));
				if (not expect(',')) return null;
			};
		};

		func parseArray(depth : Nat) : ?Value {
			let items = List.empty<Value>();
			skipWhitespace();
			if (expect(']')) return ?(#arr([]));
			loop {
				let ?v = value(depth + 1) else return null;
				List.add(items, v);
				skipWhitespace();
				if (expect(']')) return ?(#arr(List.toArray(items)));
				if (not expect(',')) return null;
			};
		};

		func hex4() : ?Nat32 {
			var code : Nat32 = 0;
			var i = 0;
			while (i < 4) {
				let ?c = peek() else return null;
				pos += 1;
				let digit : Nat32 = if (c >= '0' and c <= '9') Char.toNat32(c) - 48 else if (c >= 'a' and c <= 'f') Char.toNat32(c) - 87 else if (c >= 'A' and c <= 'F') Char.toNat32(c) - 55 else return null;
				code := code * 16 + digit;
				i += 1;
			};
			?code;
		};

		/// After the opening quote; consumes the closing one.
		func parseString() : ?Text {
			var out = "";
			loop {
				let ?c = peek() else return null;
				pos += 1;
				switch (c) {
					case ('\"') return ?out;
					case ('\\') {
						let ?e = peek() else return null;
						pos += 1;
						switch (e) {
							case ('\"') out #= "\"";
							case ('\\') out #= "\\";
							case ('/') out #= "/";
							case ('b') out #= Char.toText(Nat32.toChar(8));
							case ('f') out #= Char.toText(Nat32.toChar(12));
							case ('n') out #= "\n";
							case ('r') out #= "\r";
							case ('t') out #= "\t";
							case ('u') {
								let ?code = hex4() else return null;
								if (code >= 0xd800 and code <= 0xdbff) {
									// A high surrogate needs its low half right after it.
									if (not (expect('\\') and expect('u'))) return null;
									let ?low = hex4() else return null;
									if (low < 0xdc00 or low > 0xdfff) return null;
									let scalar = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
									out #= Char.toText(Nat32.toChar(scalar));
								} else if (code >= 0xdc00 and code <= 0xdfff) {
									return null;
								} else {
									out #= Char.toText(Nat32.toChar(code));
								};
							};
							case _ return null;
						};
					};
					case _ {
						// Control characters are not allowed raw inside a string.
						if (Char.toNat32(c) < 0x20) return null;
						out #= Char.toText(c);
					};
				};
			};
		};

		func digits() : Nat {
			var n = 0;
			label run loop {
				switch (peek()) {
					case (?c) { if (Char.isDigit(c)) { pos += 1; n += 1 } else break run };
					case null break run;
				};
			};
			n;
		};

		func parseNumber() : ?Value {
			let start = pos;
			ignore expect('-');
			// A leading zero stands alone: `01` is not a number.
			let leadingZero = peek() == ?'0';
			if (digits() == 0) return null;
			if (leadingZero and pos > start + (if (chars[start] == '-') 2 else 1)) return null;
			if (expect('.')) { if (digits() == 0) return null };
			switch (peek()) {
				case (?'e' or ?'E') {
					pos += 1;
					if (not expect('+')) ignore expect('-');
					if (digits() == 0) return null;
				};
				case _ {};
			};
			?(#num(Text.fromIter(Array.sliceToArray(chars, start, pos).vals())));
		};
	};

	/// `null` for anything that is not one complete JSON value.
	public func parse(text : Text) : ?Value {
		let reader = Reader(Text.toArray(text));
		let ?v = reader.value(0) else return null;
		if (reader.onlyWhitespaceLeft()) ?v else null;
	};

	// --- writing --------------------------------------------------------------

	func escape(text : Text) : Text {
		var out = "\"";
		for (c in text.chars()) {
			switch (c) {
				case ('\"') out #= "\\\"";
				case ('\\') out #= "\\\\";
				case ('\n') out #= "\\n";
				case ('\r') out #= "\\r";
				case ('\t') out #= "\\t";
				case _ {
					let code = Char.toNat32(c);
					if (code < 0x20) {
						// Four hex digits, as the grammar wants them.
						out #= "\\u00" # Hex.encode(Array.toBlob([Nat8.fromNat(Nat32.toNat(code))]));
					} else {
						out #= Char.toText(c);
					};
				};
			};
		};
		out # "\"";
	};

	/// Compact, with object keys sorted, so two readers of one document
	/// write the same bytes.
	public func stringify(v : Value) : Text {
		switch (v) {
			case (#null_) "null";
			case (#bool b) if (b) "true" else "false";
			case (#num n) n;
			case (#str s) escape(s);
			case (#arr items) {
				var out = "[";
				for ((i, item) in Array.enumerate(items)) {
					if (i > 0) out #= ",";
					out #= stringify(item);
				};
				out # "]";
			};
			case (#obj fields) {
				let sorted = Array.sort<(Text, Value)>(fields, func(a, b) = Text.compare(a.0, b.0));
				var out = "{";
				for ((i, (k, item)) in Array.enumerate(sorted)) {
					if (i > 0) out #= ",";
					out #= escape(k) # ":" # stringify(item);
				};
				out # "}";
			};
		};
	};

	// --- typed readers --------------------------------------------------------

	public func field(v : Value, key : Text) : ?Value {
		switch (v) {
			case (#obj fields) {
				for ((k, item) in fields.vals()) {
					if (k == key) return ?item;
				};
				null;
			};
			case _ null;
		};
	};

	/// The value under a path of object keys and array indexes (as decimal
	/// text); `null` when any step is missing or `null`.
	public func get(v : Value, path : [Text]) : ?Value {
		var current = v;
		for (step in path.vals()) {
			switch (current) {
				case (#obj _) {
					let ?next = field(current, step) else return null;
					current := next;
				};
				case (#arr items) {
					let ?index = Nat.fromText(step) else return null;
					if (index >= items.size()) return null;
					current := items[index];
				};
				case _ return null;
			};
		};
		switch (current) {
			case (#null_) null;
			case _ ?current;
		};
	};

	public func text(v : Value, path : [Text]) : ?Text {
		switch (get(v, path)) {
			case (?#str s) ?s;
			case _ null;
		};
	};

	/// A whole non-negative number; a fraction, an exponent or a sign is not one.
	public func nat(v : Value, path : [Text]) : ?Nat {
		switch (get(v, path)) {
			case (?#num n) Nat.fromText(n);
			case _ null;
		};
	};

	public func int(v : Value, path : [Text]) : ?Int {
		switch (get(v, path)) {
			case (?#num n) Int.fromText(n);
			case _ null;
		};
	};

	/// A non-negative decimal with at most two places, in hundredths: how
	/// Stripe writes a coupon's `percent_off` (`20`, `12.5`, `33.33`). More
	/// places, a sign or an exponent is not one.
	public func hundredths(v : Value, path : [Text]) : ?Nat {
		let ?#num n = get(v, path) else return null;
		let parts = Iter.toArray(Text.split(n, #char '.'));
		if (parts.size() == 0 or parts.size() > 2) return null;
		let ?whole = Nat.fromText(parts[0]) else return null;
		if (parts.size() == 1) return ?(whole * 100);
		let fraction = parts[1];
		if (fraction.size() == 0 or fraction.size() > 2) return null;
		let ?f = Nat.fromText(fraction) else return null;
		?(whole * 100 + (if (fraction.size() == 1) f * 10 else f));
	};

	public func bool(v : Value, path : [Text]) : ?Bool {
		switch (get(v, path)) {
			case (?#bool b) ?b;
			case _ null;
		};
	};

	public func array(v : Value, path : [Text]) : ?[Value] {
		switch (get(v, path)) {
			case (?#arr items) ?items;
			case _ null;
		};
	};

	/// The value's own id, `null` when it is an id string already: Stripe
	/// writes a related object either expanded or as its id.
	public func idOrObjectId(v : Value, path : [Text]) : ?Text {
		switch (get(v, path)) {
			case (?#str id) ?id;
			case (?#obj _) text(v, Array.concat(path, ["id"]));
			case _ null;
		};
	};

	public func compareValues(a : Value, b : Value) : Order.Order = Text.compare(stringify(a), stringify(b));
};
