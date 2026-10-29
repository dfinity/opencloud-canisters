/// Pins the Prometheus text `/metrics` serves: each family's `# HELP` and
/// `# TYPE`, its samples with their labels escaped, a family with nothing to
/// say kept by its header, and the figures as numbers (seconds since the
/// epoch, seconds to the millisecond). Driven by `payment_processor_rules_metrics`
/// through `moc -r`.

import Debug "mo:core/Debug";

import Metrics "../src/Metrics";

assert Metrics.CONTENT_TYPE == "text/plain; version=0.0.4; charset=utf-8";

assert Metrics.gauge("opencloud_payment_processor_paused", "1 while paused.", Metrics.one(Metrics.flag(true))) == "# HELP opencloud_payment_processor_paused 1 while paused.\n# TYPE opencloud_payment_processor_paused gauge\nopencloud_payment_processor_paused 1\n";

assert Metrics.counter("x_total", "Things.", Metrics.by("result", [("applied", "3"), ("rejected", "0")])) == "# HELP x_total Things.\n# TYPE x_total counter\nx_total{result=\"applied\"} 3\nx_total{result=\"rejected\"} 0\n";

// Two labels, in the order given.
assert Metrics.counter("calls_total", "Calls.", [{ labels = [("method", "GET"), ("status_class", "2xx")]; value = "7" }]) == "# HELP calls_total Calls.\n# TYPE calls_total counter\ncalls_total{method=\"GET\",status_class=\"2xx\"} 7\n";

// Absent: the header stays, no sample.
assert Metrics.gauge("rate", "None yet.", []) == "# HELP rate None yet.\n# TYPE rate gauge\n";

// Escapes: `\` and a newline in help; `\`, `"` and a newline in a label value.
assert Metrics.gauge("g", "a\\b\nc \"d\"", Metrics.by("l", [("x\\y\"z\nw", "1")])) == "# HELP g a\\\\b\\nc \"d\"\n# TYPE g gauge\ng{l=\"x\\\\y\\\"z\\nw\"} 1\n";

assert Metrics.flag(false) == "0";
assert Metrics.epochSeconds(1_761_490_000_999_999_999) == "1761490000";
assert Metrics.epochSeconds(0) == "0";
assert Metrics.seconds(0) == "0.000";
assert Metrics.seconds(5_000_000) == "0.005";
assert Metrics.seconds(45_000_000) == "0.045";
assert Metrics.seconds(1_234_567_890) == "1.234";
assert Metrics.seconds(61_500_000_000) == "61.500";

do {
	let counts = Metrics.Counts();
	assert counts.get("GET 2xx") == 0;
	counts.add("GET 2xx", 1);
	counts.add("GET 2xx", 2);
	counts.add("POST 5xx", 1);
	assert counts.get("GET 2xx") == 3;
	assert counts.get("POST 5xx") == 1;
	assert counts.get("POST 2xx") == 0;
};

Debug.print("PAYMENT PROCESSOR METRICS OK");
