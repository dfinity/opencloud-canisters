/// Pins HMAC-SHA256 on RFC 4231's vectors (the webhook signature rests on
/// it), SHA-256 on its reference values (the transfer memo and the billing
/// subaccount rest on that), and the constant-time comparison. Driven by the
/// backend integration test `payment_processor_rules_tests` through `moc -r`.

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Debug "mo:core/Debug";
import Nat8 "mo:core/Nat8";
import Text "mo:core/Text";

import Hex "../src/Hex";
import Hmac "../src/Hmac";

func bytes(byte : Nat8, count : Nat) : Blob = Array.toBlob(Array.repeat<Nat8>(byte, count));

func hmacHex(key : Blob, message : Blob) : Text = Hex.encode(Hmac.hmacSha256(key, message));

// SHA-256 reference values.
assert Hex.encode(Hmac.sha256("")) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
assert Hex.encode(Hmac.sha256(Text.encodeUtf8("abc"))) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

// RFC 4231, test case 1.
assert hmacHex(bytes(0x0b, 20), Text.encodeUtf8("Hi There")) == "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7";
// Test case 2: a key shorter than the block.
assert hmacHex(Text.encodeUtf8("Jefe"), Text.encodeUtf8("what do ya want for nothing?")) == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843";
// Test case 3.
assert hmacHex(bytes(0xaa, 20), bytes(0xdd, 50)) == "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe";
// Test case 4: a 25-byte key.
do {
	let key = Array.toBlob(Array.tabulate<Nat8>(25, func i = Nat8.fromNat(i + 1)));
	assert hmacHex(key, bytes(0xcd, 50)) == "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b";
};
// Test case 6: a key longer than the block is hashed first.
assert hmacHex(bytes(0xaa, 131), Text.encodeUtf8("Test Using Larger Than Block-Size Key - Hash Key First")) == "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54";
// Test case 7: a long key and a long message.
assert hmacHex(
	bytes(0xaa, 131),
	Text.encodeUtf8("This is a test using a larger than block-size key and a larger than block-size data. The key needs to be hashed before being used by the HMAC algorithm.")
) == "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2";

// Hex round-trips, and refuses what is not hex.
do {
	let blob = Hmac.sha256("x");
	assert Hex.decode(Hex.encode(blob)) == ?blob;
	assert Hex.decode("0A0b") == ?Array.toBlob([10, 11]);
	assert Hex.decode("abc") == null;
	assert Hex.decode("zz") == null;
	assert Hex.decode("") == ?"";
};

// The comparison: equal, a different length, one bit off.
do {
	let a = Hmac.sha256("a");
	let b = Hmac.sha256("b");
	assert Hmac.constantTimeEqual(a, a);
	assert not Hmac.constantTimeEqual(a, b);
	assert not Hmac.constantTimeEqual(a, "");
	let flipped = Array.toBlob(Array.mapEntries<Nat8, Nat8>(Blob.toArray(a), func(byte, i) = if (i == 31) byte ^ 1 else byte));
	assert not Hmac.constantTimeEqual(a, flipped);
};

Debug.print("PAYMENT PROCESSOR HMAC OK");
