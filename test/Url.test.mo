/// Pins how a pay link is read: the path and query split, percent-decoding,
/// the origin a return URL is matched on, the digits a figure may be, and
/// what may go in a header. Driven by `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";

import Url "../src/Url";

// Path and query.
assert Url.split("/pay?subscription=7&cycles=1") == ("/pay", "subscription=7&cycles=1");
assert Url.split("/pay") == ("/pay", "");
assert Url.split("/pay?a=1#frag") == ("/pay", "a=1");
assert Url.segments("/manage/abc/topups") == ["manage", "abc", "topups"];
assert Url.segments("/pay/") == ["pay"];
assert Url.segments("//") == [];
assert Url.segments("") == [];

// Header safety: printable ASCII with no whitespace.
assert Url.headerSafe("https://opencloud.org/console?paid=1");
assert not Url.headerSafe("https://opencloud.org/\r\nSet-Cookie: x");
assert not Url.headerSafe("https://opencloud.org/a b");
assert not Url.headerSafe("https://opencloud.org/ä");
assert not Url.headerSafe("\u{7f}");

// The origin: scheme and host, lowercased, port kept, path and query
// dropped; credentials, other schemes and bare hosts are refused.
assert Url.origin("https://OpenCloud.org/console/engines?x=1") == ?"https://opencloud.org";
assert Url.origin("http://localhost:5173/console") == ?"http://localhost:5173";
assert Url.origin("https://opencloud.org") == ?"https://opencloud.org";
assert Url.origin("https://opencloud.org#f") == ?"https://opencloud.org";
assert Url.origin("https://user@evil.example/") == null;
assert Url.origin("https://opencloud.org\\@evil.example") == null;
assert Url.origin("javascript:alert(1)") == null;
assert Url.origin("opencloud.org/console") == null;
assert Url.origin("https://") == null;
assert Url.origin("https://opencloud.org/\n") == null;

let allowed = ["https://opencloud.org", "http://localhost:5173/"];
assert Url.originAllowed("https://opencloud.org/console/engines?paid=1", allowed);
assert Url.originAllowed("HTTPS://OPENCLOUD.ORG/x", allowed);
assert Url.originAllowed("http://localhost:5173/console", allowed);
assert not Url.originAllowed("https://opencloud.org.evil.example/console", allowed);
assert not Url.originAllowed("https://evil.example/https://opencloud.org", allowed);
assert not Url.originAllowed("http://opencloud.org/console", allowed); // the scheme counts
assert not Url.originAllowed("https://localhost:5173/", allowed);
assert not Url.originAllowed("https://opencloud.org:443/", allowed); // an explicit port is another origin
assert not Url.originAllowed("https://opencloud.org/", []);

// Encoding a component for a link the canister writes.
assert Url.encodeComponent("https://a.b/c?d=1&e=2") == "https%3A%2F%2Fa.b%2Fc%3Fd%3D1%26e%3D2";
assert Url.encodeComponent("abc-_.~09") == "abc-_.~09";
assert Url.encodeComponent("ä b") == "%C3%A4%20b";

// A parameter is added to a URL with or without a query, before a fragment,
// its value encoded.
assert Url.withParam("https://opencloud.org/engines", "checkout", "cancelled") == "https://opencloud.org/engines?checkout=cancelled";
assert Url.withParam("https://opencloud.org/engines?paid=1", "checkout", "cancelled") == "https://opencloud.org/engines?paid=1&checkout=cancelled";
assert Url.withParam("https://opencloud.org/engines?paid=1&", "checkout", "cancelled") == "https://opencloud.org/engines?paid=1&checkout=cancelled";
assert Url.withParam("https://opencloud.org/engines#top", "a b", "c&d") == "https://opencloud.org/engines?a%20b=c%26d#top";
assert Url.withParam("https://opencloud.org/engines?x=1#top", "checkout", "cancelled") == "https://opencloud.org/engines?x=1&checkout=cancelled#top";

Debug.print("PAYMENT PROCESSOR URL OK");
