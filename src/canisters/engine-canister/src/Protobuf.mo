/// Minimal protobuf wire-format codec — only what `Registry.mo` needs.
/// Not a general implementation: no groups, no packed repeated fields, no
/// zigzag, and the only writers are for a `bytes`, a varint and a `fixed32` field. The mops `protobuf`
/// package would cover all of it; the README says why this is hand-rolled
/// instead.
///
/// Skipping unrecognised fields rather than rejecting them is what keeps a
/// decode forward-compatible with fields the registry adds later.

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Nat32 "mo:core/Nat32";
import Nat64 "mo:core/Nat64";
import Text "mo:core/Text";

module {

	/// Wire types — the low 3 bits of a field tag. The group types (3, 4)
	/// are proto2-only and unrepresented on purpose.
	public let WIRE_VARINT : Nat64 = 0;
	public let WIRE_FIXED64 : Nat64 = 1;
	public let WIRE_LENGTH_DELIMITED : Nat64 = 2;
	public let WIRE_FIXED32 : Nat64 = 5;

	/// The most bytes a 64-bit varint can occupy (⌈64/7⌉).
	let MAX_VARINT_BYTES = 10;

	let MAX_U64 : Nat = 18_446_744_073_709_551_615;

	public type Tag = {
		field : Nat64;
		wire : Nat64;
	};

	/// Cursor over one encoded message. Every read returns `null` on
	/// malformed input and leaves the cursor where it got to; callers stop
	/// at the first `null` rather than resynchronising.
	public class Reader(data : [Nat8]) {
		var pos = 0;

		public func atEnd() : Bool = pos >= data.size();

		/// Rejects anything longer than a 64-bit value can be, so a hostile
		/// message can't run us out of bytes.
		public func varint() : ?Nat64 {
			var value : Nat = 0;
			var scale : Nat = 1;
			var read = 0;
			while (read < MAX_VARINT_BYTES) {
				if (pos >= data.size()) return null;
				let byte = data[pos];
				pos += 1;
				read += 1;
				value += Nat8.toNat(byte & 0x7F) * scale;
				if (byte < 0x80) {
					return if (value > MAX_U64) null else ?Nat.toNat64(value);
				};
				scale *= 128;
			};
			null;
		};

		public func tag() : ?Tag {
			switch (varint()) {
				case null null;
				case (?raw) ?{ field = raw >> 3; wire = raw & 7 };
			};
		};

		public func lengthDelimited() : ?[Nat8] {
			let size = switch (varint()) {
				case null return null;
				case (?len) Nat64.toNat(len);
			};
			if (pos + size > data.size()) return null;
			let start = pos;
			pos += size;
			?Array.tabulate<Nat8>(size, func(i) = data[start + i]);
		};

		public func blob() : ?Blob {
			switch (lengthDelimited()) {
				case null null;
				case (?bytes) ?Array.toBlob(bytes);
			};
		};

		/// A `string` field; `null` when the bytes aren't valid UTF-8.
		public func text() : ?Text {
			switch (blob()) {
				case null null;
				case (?bytes) Text.decodeUtf8(bytes);
			};
		};

		/// A `fixed32` field's four bytes, little-endian.
		public func fixed32() : ?Nat32 {
			if (pos + 4 > data.size()) return null;
			let byte = func(i : Nat) : Nat32 = Nat8.toNat32(data[pos + i]);
			let value = byte(0) | (byte(1) << 8) | (byte(2) << 16) | (byte(3) << 24);
			pos += 4;
			?value;
		};

		/// Step over a field we don't model. `false` on a wire type we
		/// can't measure (the group types), which is unparseable rather
		/// than merely unknown. A length-delimited field is stepped over, not
		/// copied: the registry's change log is mostly fields nobody reads.
		public func skip(wire : Nat64) : Bool {
			if (wire == WIRE_VARINT) {
				switch (varint()) { case null false; case (?_) true };
			} else if (wire == WIRE_LENGTH_DELIMITED) {
				switch (varint()) {
					case null false;
					case (?len) advance(Nat64.toNat(len));
				};
			} else if (wire == WIRE_FIXED64) {
				advance(8);
			} else if (wire == WIRE_FIXED32) {
				advance(4);
			} else {
				false;
			};
		};

		func advance(count : Nat) : Bool {
			if (pos + count > data.size()) { false } else { pos += count; true };
		};
	};

	public func varintBytes(value : Nat64) : [Nat8] {
		let out = List.empty<Nat8>();
		var rest = value;
		var done = false;
		while (not done) {
			let byte = Nat64.toNat8(rest & 0x7F);
			rest := rest >> 7;
			done := rest == 0;
			List.add(out, if (done) byte else byte | 0x80);
		};
		List.toArray(out);
	};

	/// One varint field: tag, value. Written even when 0, which proto3
	/// would leave out; a reader takes either the same.
	public func varintField(field : Nat64, value : Nat64) : [Nat8] {
		Array.concat(varintBytes((field << 3) | WIRE_VARINT), varintBytes(value));
	};

	/// One `fixed32` field: tag, then the four bytes little-endian.
	public func fixed32Field(field : Nat64, value : Nat32) : [Nat8] {
		Array.concat(
			varintBytes((field << 3) | WIRE_FIXED32),
			[Nat32.toNat8(value & 0xFF), Nat32.toNat8((value >> 8) & 0xFF), Nat32.toNat8((value >> 16) & 0xFF), Nat32.toNat8(value >> 24)]
		);
	};

	/// One length-delimited (`bytes`) field: tag, length, payload.
	public func bytesField(field : Nat64, value : Blob) : [Nat8] {
		let out = List.empty<Nat8>();
		let payload = Blob.toArray(value);
		for (byte in varintBytes((field << 3) | WIRE_LENGTH_DELIMITED).vals()) {
			List.add(out, byte);
		};
		for (byte in varintBytes(Nat.toNat64(payload.size())).vals()) {
			List.add(out, byte);
		};
		for (byte in payload.vals()) { List.add(out, byte) };
		List.toArray(out);
	};
};
