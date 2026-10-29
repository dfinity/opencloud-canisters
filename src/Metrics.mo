/// `GET /metrics` in the Prometheus text format (0.0.4), as the IC's scrapers
/// read it off the raw gateway: each family with its `# HELP` and `# TYPE`,
/// every family on every scrape. Local to this canister on purpose: the
/// engine canister has its own, and the two may share one later.

import Array "mo:core/Array";
import Char "mo:core/Char";
import Int "mo:core/Int";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Text "mo:core/Text";

module {

	public let CONTENT_TYPE : Text = "text/plain; version=0.0.4; charset=utf-8";

	public type Sample = { labels : [(Text, Text)]; value : Text };

	public func gauge(name : Text, help : Text, samples : [Sample]) : Text = family(name, "gauge", help, samples);

	public func counter(name : Text, help : Text, samples : [Sample]) : Text = family(name, "counter", help, samples);

	/// The family's header, then a line a sample. A family with no sample
	/// (a gauge with nothing to say, such as a rate never read) keeps its
	/// header, so the scrape still names it.
	func family(name : Text, kind : Text, help : Text, samples : [Sample]) : Text {
		var out = "# HELP " # name # " " # escape(help, false) # "\n# TYPE " # name # " " # kind # "\n";
		for (s in samples.vals()) out #= name # labelsText(s.labels) # " " # s.value # "\n";
		out;
	};

	func labelsText(labels : [(Text, Text)]) : Text {
		if (labels.size() == 0) return "";
		var out = "{";
		for ((i, (k, v)) in labels.enumerate()) {
			if (i > 0) out #= ",";
			out #= k # "=\"" # escape(v, true) # "\"";
		};
		out # "}";
	};

	/// `\`, a newline and, in a label value, `"` escaped as the format wants.
	func escape(text : Text, quote : Bool) : Text {
		var out = "";
		for (c in text.chars()) {
			if (c == '\\') out #= "\\\\" else if (c == '\n') out #= "\\n" else if (quote and c == '\"') out #= "\\\"" else out #= Char.toText(c);
		};
		out;
	};

	/// One sample with no labels.
	public func one(value : Text) : [Sample] = [{ labels = []; value }];

	/// One sample a value of a single label.
	public func by(name : Text, rows : [(Text, Text)]) : [Sample] = rows.map<(Text, Text), Sample>(func((v, value)) = { labels = [(name, v)]; value });

	public func flag(b : Bool) : Text = if (b) "1" else "0";

	/// Whole seconds since the epoch, off nanoseconds.
	public func epochSeconds(nanos : Int) : Text = Int.toText(nanos / 1_000_000_000);

	/// Seconds to the millisecond, off nanoseconds: `1234567890` is `1.234`.
	public func seconds(nanos : Nat) : Text {
		let millis = nanos / 1_000_000;
		let ms = millis % 1_000;
		Nat.toText(millis / 1_000) # (if (ms < 10) ".00" else if (ms < 100) ".0" else ".") # Nat.toText(ms);
	};

	/// Counts by a key (a label value, or several joined): transient, so an
	/// upgrade starts them at 0, which `increase()` reads as a reset.
	public class Counts() {
		let counts = Map.empty<Text, Nat>();

		public func add(key : Text, n : Nat) = Map.add(counts, Text.compare, key, get(key) + n);

		public func get(key : Text) : Nat = switch (Map.get(counts, Text.compare, key)) {
			case (?n) n;
			case null 0;
		};
	};
};
