/// The Prometheus text format (0.0.4) `/metrics` answers in: families of
/// gauges and counters, each with its `# HELP` and `# TYPE` line and a line
/// per sample. Kept small and local to this canister; the payment processor
/// writes its own.

import Float "mo:core/Float";
import Int "mo:core/Int";
import List "mo:core/List";
import Text "mo:core/Text";

module {

	public let CONTENT_TYPE : Text = "text/plain; version=0.0.4; charset=utf-8";

	public type Type = { #gauge; #counter };

	public type Value = { #int : Int; #float : Float };

	public type Sample = { labels : [(Text, Text)]; value : Value };

	/// One exposition, every family named under `prefix`.
	public class Exposition(prefix : Text) {

		let lines = List.empty<Text>();

		/// A family and its samples. One with no samples is still announced:
		/// every family is on every scrape, and a series is left out only when
		/// there is no value to report.
		public func family(name : Text, kind : Type, help : Text, samples : [Sample]) {
			let full = prefix # name;
			List.add(lines, "# HELP " # full # " " # escapeHelp(help) # "\n");
			List.add(lines, "# TYPE " # full # " " # (switch (kind) { case (#gauge) "gauge"; case (#counter) "counter" }) # "\n");
			for (s in samples.vals()) {
				List.add(lines, full # labelSet(s.labels) # " " # valueText(s.value) # "\n");
			};
		};

		public func gauge(name : Text, help : Text, value : Value) = family(name, #gauge, help, [{ labels = []; value }]);

		public func counter(name : Text, help : Text, value : Value) = family(name, #counter, help, [{ labels = []; value }]);

		public func text() : Text = Text.join(List.values(lines), "");
	};

	func labelSet(labels : [(Text, Text)]) : Text {
		if (labels.size() == 0) return "";
		let pairs = List.empty<Text>();
		for ((k, v) in labels.vals()) List.add(pairs, k # "=\"" # escapeLabel(v) # "\"");
		"{" # Text.join(List.values(pairs), ",") # "}";
	};

	func valueText(value : Value) : Text {
		switch (value) {
			case (#int n) Int.toText(n);
			case (#float x) Float.format(x, #fix 3);
		};
	};

	/// A label value: backslash, double quote and newline escaped.
	public func escapeLabel(text : Text) : Text {
		Text.replace(Text.replace(Text.replace(text, #char '\\', "\\\\"), #char '\"', "\\\""), #char '\n', "\\n");
	};

	/// A help text: backslash and newline escaped.
	public func escapeHelp(text : Text) : Text {
		Text.replace(Text.replace(text, #char '\\', "\\\\"), #char '\n', "\\n");
	};
};
