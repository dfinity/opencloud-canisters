/// HMAC-SHA256 (RFC 2104) over the `sha2` package, and a comparison that
/// takes the same time whatever differs.

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Nat8 "mo:core/Nat8";
import Sha256 "mo:sha2/Sha256";

module {

	let BLOCK_SIZE : Nat = 64;

	public func sha256(data : Blob) : Blob = Sha256.fromBlob(#sha256, data);

	public func concat(a : Blob, b : Blob) : Blob = Array.toBlob(Array.concat(Blob.toArray(a), Blob.toArray(b)));

	public func hmacSha256(key : Blob, message : Blob) : Blob {
		let shortKey = Blob.toArray(if (key.size() > BLOCK_SIZE) sha256(key) else key);
		let padded = func(pad : Nat8) : Blob = Array.toBlob(
			Array.tabulate<Nat8>(BLOCK_SIZE, func i = (if (i < shortKey.size()) shortKey[i] else 0) ^ pad)
		);
		let inner = sha256(concat(padded(0x36), message));
		sha256(concat(padded(0x5c), inner));
	};

	/// Equal, in time independent of where the first difference is.
	public func constantTimeEqual(a : Blob, b : Blob) : Bool {
		if (a.size() != b.size()) return false;
		let x = Blob.toArray(a);
		let y = Blob.toArray(b);
		var acc : Nat8 = 0;
		for (i in x.keys()) acc |= x[i] ^ y[i];
		acc == 0;
	};
};
