/// Pins the pure rules of the Caffeine account methods (`Caffeine.mo`,
/// `Json.mo`): the request each one sends, how the `cic_` is read from an
/// answer, and when it stands refused. Driven by the backend integration test
/// `engine_operator_caffeine_account_tests` through `moc -r`; not part of the
/// canister build.

import Debug "mo:core/Debug";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Caffeine "../src/Caffeine";
import Json "../src/Json";

func repeat(c : Text, n : Nat) : Text {
	var t = "";
	var i = 0;
	while (i < n) { t #= c; i += 1 };
	t;
};

func text(blob : Blob) : ?Text = Text.decodeUtf8(blob);

func key(answer : Text) : ?Text = Caffeine.canisterKey(Text.encodeUtf8(answer));

// A JSON string: quotes, backslashes and control characters are escaped.
assert Json.quote("plain") == "\"plain\"";
assert Json.quote("a\"b\\c\nd\re\tf") == "\"a\\\"b\\\\c\\nd\\re\\tf\"";
assert Json.quote("\u{01}\u{1F}") == "\"\\u0001\\u001f\"";
assert Json.quote("caf\u{E9}") == "\"caf\u{E9}\"";

// A GET has no body and no content type, and the path is fixed by the caller.
let get = Caffeine.accountRequest("https://api.test", "cek_1", Caffeine.ACCOUNT_PATH, null);
assert get.url == "https://api.test/cloud-engines/v1/account";
assert get.method == #get;
assert get.body == null;
assert get.headers == [{ name = "Authorization"; value = "Bearer cek_1" }];
assert get.max_response_bytes == ?8192;
assert get.is_replicated == ?false;

// A POST is JSON.
let post = Caffeine.accountRequest("https://api.test", "cek_1", Caffeine.CANISTER_KEYS_PATH, ?Text.encodeUtf8("{}"));
assert post.url == "https://api.test/cloud-engines/v1/canister-keys";
assert post.method == #post;
assert post.headers == [
	{ name = "Authorization"; value = "Bearer cek_1" },
	{ name = "content-type"; value = "application/json" }
];

assert text(Caffeine.canisterKeysBody(Principal.fromText("aaaaa-aa"))) == ?"{\"canisterId\":\"aaaaa-aa\"}";

// The key of an answer, among other fields and whitespace.
assert key("{\"key\":\"cic_abc\"}") == ?"cic_abc";
assert key(" {\n  \"id\" : 1,\n  \"key\" : \"cic_abc\",\n  \"more\" : [1, {\"x\": null}]\n}\n") == ?"cic_abc";
assert key("{\"note\":\"key\",\"key\":\"cic_abc\"}") == ?"cic_abc";

// Only the top-level field counts, and text in another string is not one.
assert key("{\"nested\":{\"key\":\"cic_no\"}}") == null;
assert key("{\"nested\":{\"key\":\"cic_no\"},\"key\":\"cic_yes\"}") == ?"cic_yes";
assert key("[{\"key\":\"cic_no\"}]") == null;
assert key("{\"note\":\"\\\"key\\\":\\\"cic_no\\\"\"}") == null;
assert key("{\"note\":\"\\\\\",\"key\":\"cic_yes\"}") == ?"cic_yes";

// Anything else is no key: a wrong prefix, a value the operator cannot store,
// another type, an escape, or an answer that is not JSON.
for (
	bad in [
		"",
		"{}",
		"not json",
		"}",
		"{\"key\":",
		"{\"key\":\"cic_cut",
		"{\"key\":\"cic_cut\\",
		"{\"key\":null}",
		"{\"key\":7}",
		"{\"key\":\"\"}",
		"{\"key\":\"cek_abc\"}",
		"{\"key\":\"cic_has space\"}",
		"{\"key\":\"cic_a\\u0041\"}",
		"{\"key\":\"cic_a\\\"b\"}",
		"{\"key\":\"cic_caf\u{E9}\"}",
		"{\"key\":\"cic_" # repeat("k", 509) # "\"}"
	].vals()
) {
	assert key(bad) == null;
};
assert key("{\"key\":\"cic_" # repeat("k", 508) # "\"}") == ?("cic_" # repeat("k", 508));
assert Caffeine.canisterKey("\FF\FE") == null;

// A 401 refuses the key, a 2xx clears that, and other statuses leave it.
assert Caffeine.keyRefused(false, 401);
assert Caffeine.keyRefused(true, 401);
assert not Caffeine.keyRefused(false, 402);
assert not Caffeine.keyRefused(false, 403);
assert not Caffeine.keyRefused(true, 200);
assert not Caffeine.keyRefused(true, 204);
assert not Caffeine.keyRefused(true, 299);
assert Caffeine.keyRefused(true, 300);
assert Caffeine.keyRefused(true, 402);
assert Caffeine.keyRefused(true, 500);
assert not Caffeine.keyRefused(false, 500);

Debug.print("CAFFEINE ACCOUNT OK");

// The timer mints with a `cek_` and the API, for a missing key only.
assert Caffeine.keyNeeded(?"cek_1", ?"https://api.test", null);
assert not Caffeine.keyNeeded(?"cek_1", ?"https://api.test", ?"cic_1");
assert not Caffeine.keyNeeded(null, ?"https://api.test", null);
assert not Caffeine.keyNeeded(?"cek_1", null, null);
