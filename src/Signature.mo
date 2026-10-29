/// Stripe's `Stripe-Signature` header: `t=<unix seconds>,v1=<hex>[,v1=<hex>…]`,
/// each `v1` an HMAC-SHA256 of `"<t>.<raw body>"` under one signing secret.
/// Several `v1` entries and several secrets are what a secret rotation
/// looks like from either side, so every pair is tried.

import Array "mo:core/Array";
import Int "mo:core/Int";
import Text "mo:core/Text";

import Hex "./Hex";
import Hmac "./Hmac";

module {

	public type Header = {
		timestamp : Int;
		signatures : [Blob];
	};

	public type Outcome = {
		#valid;
		#malformedHeader;
		#noSecret;
		#badSignature;
		#outsideTolerance : { skew_seconds : Int };
	};

	/// `null` unless the header carries one `t` and at least one 32-byte `v1`.
	public func parse(header : Text) : ?Header {
		var timestamp : ?Int = null;
		var signatures : [Blob] = [];
		for (part in Text.split(header, #char ',')) {
			let item = Text.trim(part, #char ' ');
			let pieces = Text.split(item, #char '=');
			let ?key = pieces.next() else return null;
			let ?value = pieces.next() else return null;
			if (pieces.next() != null) return null;
			switch (key) {
				case ("t") {
					if (timestamp != null) return null;
					let ?t = Int.fromText(value) else return null;
					timestamp := ?t;
				};
				case ("v1") {
					let ?sig = Hex.decode(value) else return null;
					if (sig.size() != 32) return null;
					signatures := Array.concat(signatures, [sig]);
				};
				// Other schemes (`v0`) are Stripe's own and ignored.
				case _ {};
			};
		};
		let ?t = timestamp else return null;
		if (signatures.size() == 0) return null;
		?{ timestamp = t; signatures };
	};

	/// Whether a delivery is Stripe's: signed under one of `secrets`, and
	/// made within `tolerance_seconds` of `now_seconds`. The signature is
	/// checked before the clock, so a forged delivery reads as forged
	/// whatever time it claims.
	public func verify(
		args : {
			header : Text;
			body : Blob;
			secrets : [Text];
			now_seconds : Int;
			tolerance_seconds : Nat;
		}
	) : Outcome {
		if (args.secrets.size() == 0) return #noSecret;
		let ?parsed = parse(args.header) else return #malformedHeader;
		let payload = Hmac.concat(Text.encodeUtf8(Int.toText(parsed.timestamp) # "."), args.body);
		var signed = false;
		for (secret in args.secrets.vals()) {
			let expected = Hmac.hmacSha256(Text.encodeUtf8(secret), payload);
			for (sig in parsed.signatures.vals()) {
				if (Hmac.constantTimeEqual(expected, sig)) signed := true;
			};
		};
		if (not signed) return #badSignature;
		let skew = Int.abs(args.now_seconds - parsed.timestamp);
		if (skew > args.tolerance_seconds) return #outsideTolerance({ skew_seconds = skew });
		#valid;
	};
};
