/// Pins the telemetry `http_request` serves (`Telemetry.mo`): the log `/logs`
/// reads — the last lines kept, the oldest first, from a `time` on, at most a
/// page, each cut to its byte budget — in the JSON DRE's
/// `canister-log-fetcher` reads, and the counters and last-run times
/// `/metrics` reports. Driven by the backend integration test
/// `engine_canister_telemetry_rules_tests` through `moc -r`; not part of the
/// canister build.

import Debug "mo:core/Debug";
import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import Text "mo:core/Text";

import Telemetry "../src/Telemetry";

// --- the ring: the last lines, the oldest first ---

do {
	let ring = Telemetry.Ring(3);
	assert ring.size() == 0;
	assert ring.since(null, 10).size() == 0;
	ring.append(10, #tick, "a");
	ring.append(20, #tick_pass, "b");
	ring.append(20, #drain_pass, "c");
	assert ring.size() == 3;
	let all = ring.since(null, 10);
	assert all.size() == 3;
	assert all[0].counter == 0 and all[0].timestamp == 10 and all[0].message == "a";
	assert all[1].timestamp == 20;
	// Appended in the same instant as the one before: stamped a nanosecond
	// after it, so no two entries share a timestamp.
	assert all[2].counter == 2 and all[2].kind == #drain_pass and all[2].timestamp == 21;

	// `time` is inclusive, and the answer ascends from the oldest match.
	let from20 = ring.since(?20, 10);
	assert from20.size() == 2;
	assert from20[0].counter == 1 and from20[1].counter == 2;
	assert ring.since(?21, 10).size() == 1;
	assert ring.since(?22, 10).size() == 0;
	assert ring.since(?0, 10).size() == 3;

	// A page takes the oldest that match.
	let page = ring.since(?10, 2);
	assert page.size() == 2;
	assert page[0].counter == 0 and page[1].counter == 1;

	// Past its capacity the oldest line goes; the counter keeps counting.
	ring.append(30, #tick, "d");
	assert ring.size() == 3;
	let kept = ring.since(null, 10);
	assert kept.size() == 3;
	assert kept[0].counter == 1 and kept[2].counter == 3 and kept[2].message == "d";
	assert ring.since(?10, 10)[0].counter == 1;
};

// A line is kept cut to its byte budget, at a character boundary.
do {
	let ring = Telemetry.Ring(1);
	var long = "";
	var i = 0;
	while (i < 1_200) { long #= "x"; i += 1 };
	ring.append(1, #tick, long);
	assert Text.encodeUtf8(ring.since(null, 1)[0].message).size() == Telemetry.MAX_MESSAGE_BYTES;
};
assert Telemetry.truncateUtf8("abc", 3) == "abc";
assert Telemetry.truncateUtf8("abcd", 3) == "abc";
// "é" is two bytes: it does not fit in the last one.
assert Telemetry.truncateUtf8("abé", 3) == "ab";
assert Telemetry.truncateUtf8("abé", 4) == "abé";
assert Telemetry.truncateUtf8("€€", 5) == "€";

// --- /logs ---

assert Telemetry.path("/logs") == "/logs";
assert Telemetry.path("/logs?time=5") == "/logs";
assert Telemetry.requestedTime("/logs") == #ok(null);
assert Telemetry.requestedTime("/logs?") == #ok(null);
assert Telemetry.requestedTime("/logs?time=1761490000000000000") == #ok(?1761490000000000000);
assert Telemetry.requestedTime("/logs?foo=bar&time=7") == #ok(?7);
assert Telemetry.requestedTime("/logs?foo=bar") == #ok(null);
assert Telemetry.requestedTime("/logs?time=") == #err;
assert Telemetry.requestedTime("/logs?time") == #err;
assert Telemetry.requestedTime("/logs?time=-1") == #err;
assert Telemetry.requestedTime("/logs?time=1.5") == #err;

assert Telemetry.jsonString("plain") == "\"plain\"";
assert Telemetry.jsonString("say \"hi\"\\ok") == "\"say \\\"hi\\\"\\\\ok\"";
assert Telemetry.jsonString("a\nb\tc\rd") == "\"a\\nb\\tc\\rd\"";
assert Telemetry.jsonString("\u{01}\u{1f}é") == "\"\\u0001\\u001fé\"";

// The schema the fetcher reads: `file` names the kind, `line` is 0, and the
// priority is the kind's.
assert Telemetry.logsJson([]) == "{\"entries\":[]}";
assert Telemetry.logsJson([
	{
		timestamp = 1_761_490_000_000_000_000;
		counter = 4;
		kind = #tick;
		message = "engine-canister: tick failed for subscription 3: #BadRequest(\"busy\")";
	},
	{
		timestamp = 1_761_490_000_000_000_001;
		counter = 5;
		kind = #tick_pass;
		message = "engine-canister: tick pass: 1 ticked";
	}
]) == "{\"entries\":["
# "{\"timestamp\":1761490000000000000,\"counter\":4,\"file\":\"engine-canister/tick\",\"line\":0,\"message\":\"engine-canister: tick failed for subscription 3: #BadRequest(\\\"busy\\\")\",\"priority\":\"error\"},"
# "{\"timestamp\":1761490000000000001,\"counter\":5,\"file\":\"engine-canister/tick_pass\",\"line\":0,\"message\":\"engine-canister: tick pass: 1 ticked\",\"priority\":\"info\"}"
# "]}";

// Every kind has its name and one priority.
for (kind in Telemetry.KINDS.vals()) {
	assert Telemetry.kindText(kind) != "";
};
assert Telemetry.priorityOf(#balance_read) == #error;
assert Telemetry.priorityOf(#registry_sync) == #warning;
assert Telemetry.priorityOf(#drain_pass) == #info;

assert Telemetry.secondsText(3_217_000_000) == "3.217 s";
assert Telemetry.secondsText(0) == "0.000 s";

// --- the counters and last-run times ---

do {
	var now : Int64 = 1_000_000_000_000;
	let t = Telemetry.Service(func() : Int64 = now);

	// Every last-run time starts at the install or upgrade: no stall to see.
	assert t.upgradedAt() == 1_000_000_000_000;
	assert t.tickPassCompletedAt() == t.upgradedAt();
	assert t.drainPassCompletedAt() == t.upgradedAt();
	assert t.registrySyncedAt() == t.upgradedAt();
	assert t.tickPassDuration() == 0;

	t.tick(#ok);
	t.tick(#ok);
	t.tick(#failed);
	t.tick(#not_sent);
	assert t.ticks() == { ok = 2; failed = 1; not_sent = 1 };

	now += 3_000_000_000;
	t.tickPassCompleted(now - 2_500_000_000);
	assert t.tickPassCompletedAt() == now;
	assert t.tickPassDuration() == 2_500_000_000;

	now += 1;
	t.drainPassCompleted();
	assert t.drainPassCompletedAt() == now;

	t.registrySyncFailed();
	assert t.registrySyncFailures() == 1;
	assert t.registrySyncedAt() == t.upgradedAt();
	now += 1;
	t.registrySynced();
	assert t.registrySyncedAt() == now;

	t.balanceReadFailed();
	t.balanceReadFailed();
	assert t.balanceReadsFailed() == 2;
	t.rateReadFailed();
	assert t.rateReadFailures() == 1;

	assert t.controllerCalls("create_engine") == { ok = 0; err = 0 };
	t.controllerCall("create_engine", false);
	t.controllerCall("create_engine", false);
	t.controllerCall("update_subnet", true);
	assert t.controllerCalls("create_engine") == { ok = 0; err = 2 };
	assert t.controllerCalls("update_subnet") == { ok = 1; err = 0 };

	// Every line is counted under its kind and kept, stamped now; a heartbeat
	// too, though it is not printed.
	assert t.logLines(#tick) == 0;
	t.log(#tick, "engine-canister: tick not sent for subscription 1: queue full");
	t.log(#tick_pass, "engine-canister: tick pass: 0 ticked, 0 failed, 1 not sent in 0.001 s");
	now += 5;
	t.log(#tick, "engine-canister: tick failed for subscription 2: #NotFound");
	assert t.logLines(#tick) == 2;
	assert t.logLines(#tick_pass) == 1;
	assert t.logLines(#drain_pass) == 0;
	assert t.logEntries() == 3;
	let lines = t.logs(null);
	assert lines.size() == 3;
	assert lines[0].kind == #tick and lines[1].kind == #tick_pass;
	assert lines[2].timestamp == now and lines[2].counter == 2;
	assert t.logs(?Int.abs(Int64.toInt(now))).size() == 1;
};

// The log holds its last 2,000 lines, and a `/logs` answer the oldest 500
// that match. Lines logged in one instant are stamped apart, so a fetcher
// asking from the last stamp it has walks through all of them, a page at a
// time, however many there are.
do {
	let t = Telemetry.Service(func() : Int64 = 7);
	var i = 0;
	while (i < 2_100) {
		t.log(#tick_pass, "engine-canister: tick pass");
		i += 1;
	};
	assert t.logEntries() == Telemetry.LOG_CAPACITY;
	assert t.logLines(#tick_pass) == 2_100;
	let page = t.logs(null);
	assert page.size() == Telemetry.MAX_ENTRIES_PER_PAGE;
	assert page[0].counter == 100;
	assert page[499].counter == 599;
	var last = page[499];
	var pages = 1;
	label walk loop {
		let next = t.logs(?Int.abs(Int64.toInt(last.timestamp)));
		// `time` is inclusive: the page opens on the entry the last one closed on.
		assert next[0] == last;
		if (next.size() == 1) break walk;
		assert next[1].counter == last.counter + 1;
		last := next[next.size() - 1];
		pages += 1;
	};
	assert last.counter == 2_099;
	assert pages == 5;
	assert t.logs(?(Int.abs(Int64.toInt(last.timestamp)) + 1)).size() == 0;
};

Debug.print("TELEMETRY RULES OK");
