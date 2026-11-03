/// Pins the Prometheus text `/metrics` answers in (`Metrics.mo`): every family
/// with its `# HELP` and `# TYPE`, a family with no samples still announced,
/// labels in order and escaped, whole numbers as they are and fractions to the
/// millisecond. Driven by the backend integration test
/// `engine_canister_telemetry_rules_tests` through `moc -r`; not part of the
/// canister build.

import Debug "mo:core/Debug";

import Metrics "../src/Metrics";

let m = Metrics.Exposition("opencloud_engine_canister_");
m.gauge("cycles_balance", "Cycles the canister holds.", #int(13_100_000_000_000));
m.counter("balance_reads_failed_total", "Balance reads that failed.", #int(0));
m.family(
	"ticks_total",
	#counter,
	"Ticks, by outcome.",
	[
		{ labels = [("result", "ok")]; value = #int(3) },
		{ labels = [("result", "not_sent")]; value = #int(0) }
	]
);
m.family("rate_cycles_per_usd", #gauge, "The rate in force; absent when there is none.", []);
m.gauge("tick_pass_duration_seconds", "How long the pass took.", #float(3.2176));
m.family(
	"controller_calls_total",
	#counter,
	"Calls, by method and outcome.",
	[{ labels = [("method", "create_engine"), ("result", "err")]; value = #int(2) }]
);
m.gauge("upgraded_at_timestamp_seconds", "A help with a \\ and a\nnewline.", #int(-1));

assert m.text() == "# HELP opencloud_engine_canister_cycles_balance Cycles the canister holds.\n"
# "# TYPE opencloud_engine_canister_cycles_balance gauge\n"
# "opencloud_engine_canister_cycles_balance 13100000000000\n"
# "# HELP opencloud_engine_canister_balance_reads_failed_total Balance reads that failed.\n"
# "# TYPE opencloud_engine_canister_balance_reads_failed_total counter\n"
# "opencloud_engine_canister_balance_reads_failed_total 0\n"
# "# HELP opencloud_engine_canister_ticks_total Ticks, by outcome.\n"
# "# TYPE opencloud_engine_canister_ticks_total counter\n"
# "opencloud_engine_canister_ticks_total{result=\"ok\"} 3\n"
# "opencloud_engine_canister_ticks_total{result=\"not_sent\"} 0\n"
# "# HELP opencloud_engine_canister_rate_cycles_per_usd The rate in force; absent when there is none.\n"
# "# TYPE opencloud_engine_canister_rate_cycles_per_usd gauge\n"
# "# HELP opencloud_engine_canister_tick_pass_duration_seconds How long the pass took.\n"
# "# TYPE opencloud_engine_canister_tick_pass_duration_seconds gauge\n"
# "opencloud_engine_canister_tick_pass_duration_seconds 3.218\n"
# "# HELP opencloud_engine_canister_controller_calls_total Calls, by method and outcome.\n"
# "# TYPE opencloud_engine_canister_controller_calls_total counter\n"
# "opencloud_engine_canister_controller_calls_total{method=\"create_engine\",result=\"err\"} 2\n"
# "# HELP opencloud_engine_canister_upgraded_at_timestamp_seconds A help with a \\\\ and a\\nnewline.\n"
# "# TYPE opencloud_engine_canister_upgraded_at_timestamp_seconds gauge\n"
# "opencloud_engine_canister_upgraded_at_timestamp_seconds -1\n";

// A label value is escaped: backslash, double quote, newline.
assert Metrics.escapeLabel("a\\b\"c\nd") == "a\\\\b\\\"c\\nd";
assert Metrics.escapeLabel("plain") == "plain";
assert Metrics.escapeHelp("a\\b\nc\"d") == "a\\\\b\\nc\"d";

// Nothing announced, nothing written.
assert Metrics.Exposition("p_").text() == "";

Debug.print("METRICS RULES OK");
