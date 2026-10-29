/// Pins the webhook signature check: a delivery signed under a configured
/// secret within the tolerance is Stripe's, and nothing else is — not a
/// wrong secret, not a stale timestamp, not a malformed header. Several v1
/// entries and several secrets are how a rotation looks, and both sides of
/// it must pass. Driven by `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Int "mo:core/Int";
import Text "mo:core/Text";

import Hex "../src/Hex";
import Hmac "../src/Hmac";
import Signature "../src/Signature";

let body : Blob = Text.encodeUtf8("{\"id\":\"evt_1\",\"type\":\"checkout.session.completed\"}");
let secret = "whsec_test_secret";
let other = "whsec_other_secret";
let t : Int = 1_700_000_000;

func sign(withSecret : Text, at : Int, payload : Blob) : Text {
	Hex.encode(Hmac.hmacSha256(Text.encodeUtf8(withSecret), Hmac.concat(Text.encodeUtf8(Int.toText(at) # "."), payload)));
};

func header(at : Int, sigs : [Text]) : Text {
	var out = "t=" # Int.toText(at);
	for (s in sigs.vals()) out #= ",v1=" # s;
	out;
};

func verify(h : Text, secrets : [Text], nowSeconds : Int) : Signature.Outcome {
	Signature.verify({ header = h; body; secrets; now_seconds = nowSeconds; tolerance_seconds = 300 });
};

// A fixed vector, so the signed payload is `<t>.<body>` exactly.
assert sign(secret, t, Text.encodeUtf8("{\"id\":\"evt_1\"}")) == "248a374f50f943a28b0f6ab50faf9a7e7e29b710fa26df9fb1618b9bf8ea9c9a";

// Valid, within the tolerance either way.
assert verify(header(t, [sign(secret, t, body)]), [secret], t) == #valid;
assert verify(header(t, [sign(secret, t, body)]), [secret], t + 300) == #valid;
assert verify(header(t, [sign(secret, t, body)]), [secret], t - 300) == #valid;

// Outside the tolerance by a second, either way.
assert verify(header(t, [sign(secret, t, body)]), [secret], t + 301) == #outsideTolerance({
	skew_seconds = 301;
});
assert verify(header(t, [sign(secret, t, body)]), [secret], t - 301) == #outsideTolerance({
	skew_seconds = 301;
});

// A wrong secret, no secret, a body that changed, a timestamp that changed.
assert verify(header(t, [sign(other, t, body)]), [secret], t) == #badSignature;
assert verify(header(t, [sign(secret, t, body)]), [], t) == #noSecret;
assert verify(header(t, [sign(secret, t, Text.encodeUtf8("{}"))]), [secret], t) == #badSignature;
assert verify(header(t + 1, [sign(secret, t, body)]), [secret], t) == #badSignature;

// Rotation, from Stripe's side: two v1 entries, one of them ours.
assert verify(header(t, [sign(other, t, body), sign(secret, t, body)]), [secret], t) == #valid;
// Rotation, from our side: two secrets configured, the delivery under either.
assert verify(header(t, [sign(secret, t, body)]), [other, secret], t) == #valid;
assert verify(header(t, [sign(other, t, body)]), [other, secret], t) == #valid;
// Neither side matching is still forged.
assert verify(header(t, [sign("whsec_third", t, body)]), [other, secret], t) == #badSignature;

// Stripe's own extra schemes are ignored; spaces around the parts are fine.
assert verify("t=" # Int.toText(t) # ", v1=" # sign(secret, t, body) # ",v0=00", [secret], t) == #valid;

// Malformed headers.
assert verify("", [secret], t) == #malformedHeader;
assert verify("v1=" # sign(secret, t, body), [secret], t) == #malformedHeader;
assert verify("t=" # Int.toText(t), [secret], t) == #malformedHeader;
assert verify("t=abc,v1=" # sign(secret, t, body), [secret], t) == #malformedHeader;
assert verify("t=" # Int.toText(t) # ",v1=nothex", [secret], t) == #malformedHeader;
assert verify("t=" # Int.toText(t) # ",v1=abcd", [secret], t) == #malformedHeader;
assert verify("t=1,t=2,v1=" # sign(secret, t, body), [secret], t) == #malformedHeader;
assert verify("t=" # Int.toText(t) # ",v1=" # sign(secret, t, body) # "=x", [secret], t) == #malformedHeader;

Debug.print("PAYMENT PROCESSOR SIGNATURE OK");
