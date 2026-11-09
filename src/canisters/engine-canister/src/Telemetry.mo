/// The canister's own telemetry, which `http_request` serves to the IC
/// monitoring stack: the counters and last-run times `/metrics` reports
/// (`Metrics.mo` writes them out), and the lines `/logs` serves. Every line
/// the canister logs goes through [Service.log], which keeps today's
/// `Debug.print`, counts the line under its kind and keeps it for `/logs`.
///
/// Transient, like the write claims: an upgrade starts every counter at 0,
/// which `increase()` reads as a reset, and every last-run time at the
/// upgrade, so an upgrade never reads as a stall. The log keeps the last
/// [LOG_CAPACITY] lines; its `counter` restarts at 0 with the upgrade, and the
/// fetcher dedupes on `(timestamp, counter)`.

import Char "mo:core/Char";
import Debug "mo:core/Debug";
import Float "mo:core/Float";
import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat32 "mo:core/Nat32";
import Text "mo:core/Text";
import VarArray "mo:core/VarArray";

import Types "./Types";

module {

	/// What a line is about. Every logging site has one, and every kind one
	/// priority ([priorityOf]): `/logs` serves it as the entry's `file`
	/// (`engine-canister/<kind>`), and `log_lines_total` counts lines by it.
	/// The README lists each kind's sites.
	public type Kind = {
		#tick;
		#tick_pass;
		#drain_pass;
		#balance_read;
		#halt_line;
		#payment_intent;
		#registry_sync;
		#rate_read;
		#proxy_reclaim;
		#operator_install;
		#operator_upgrade;
		#operator_rollout;
	};

	public type Priority = { #error; #warning; #info };

	/// Every kind, in the order `/metrics` lists them.
	public let KINDS : [Kind] = [
		#tick,
		#tick_pass,
		#drain_pass,
		#balance_read,
		#halt_line,
		#payment_intent,
		#registry_sync,
		#rate_read,
		#proxy_reclaim,
		#operator_install,
		#operator_upgrade,
		#operator_rollout
	];

	public func kindText(kind : Kind) : Text {
		switch (kind) {
			case (#tick) "tick";
			case (#tick_pass) "tick_pass";
			case (#drain_pass) "drain_pass";
			case (#balance_read) "balance_read";
			case (#halt_line) "halt_line";
			case (#payment_intent) "payment_intent";
			case (#registry_sync) "registry_sync";
			case (#rate_read) "rate_read";
			case (#proxy_reclaim) "proxy_reclaim";
			case (#operator_install) "operator_install";
			case (#operator_upgrade) "operator_upgrade";
			case (#operator_rollout) "operator_rollout";
		};
	};

	/// Errors are what a person looks at: a tick, a balance read or a halt
	/// that did not happen, or an operator roll-out that stopped. Warnings are what a later pass retries or a
	/// gauge already shows, or a cost the code accepts.
	public func priorityOf(kind : Kind) : Priority {
		switch (kind) {
			case (#tick or #balance_read or #halt_line or #operator_rollout) #error;
			case (#payment_intent or #registry_sync or #rate_read or #proxy_reclaim or #operator_install or #operator_upgrade) #warning;
			case (#tick_pass or #drain_pass) #info;
		};
	};

	public func priorityText(priority : Priority) : Text {
		switch (priority) {
			case (#error) "error";
			case (#warning) "warning";
			case (#info) "info";
		};
	};

	/// The pass heartbeats are kept for `/logs` only: the on-chain log holds
	/// a few KiB, and its room is for failures.
	func printed(kind : Kind) : Bool {
		switch (kind) {
			case (#tick_pass or #drain_pass) false;
			case _ true;
		};
	};

	/// The lines kept for `/logs`.
	public let LOG_CAPACITY : Nat = 2_000;

	/// The most entries one `/logs` answer carries: the oldest that match.
	public let MAX_ENTRIES_PER_PAGE : Nat = 500;

	/// A line is kept cut to this many bytes of UTF-8.
	public let MAX_MESSAGE_BYTES : Nat = 1_000;

	public type Entry = {
		timestamp : Types.Timestamp;
		/// Monotonic since the install or upgrade: the entry's place in the log.
		counter : Nat;
		kind : Kind;
		message : Text;
	};

	public type TickResult = { #ok; #failed; #not_sent };

	public type Ticks = { ok : Nat; failed : Nat; not_sent : Nat };

	public type Calls = { ok : Nat; err : Nat };

	/// The last `capacity` entries, in the order they were appended, each
	/// stamped after the one before: one appended in the same instant as the
	/// last (the canister's clock stands still within a round) is stamped a
	/// nanosecond after it. So no two entries share a timestamp, and a
	/// reader asking from the last one it has (`time` is inclusive) always
	/// moves on, however many lines one instant logged.
	public class Ring(capacity : Nat) {

		let slots = VarArray.repeat<?Entry>(null, capacity);

		/// The counter the next entry takes: how many were ever appended.
		var next = 0;

		/// The last entry's stamp.
		var last : Types.Timestamp = 0;

		public func append(at : Types.Timestamp, kind : Kind, message : Text) {
			let timestamp = if (at > last) at else last + 1;
			last := timestamp;
			slots[next % capacity] := ?{
				timestamp;
				counter = next;
				kind;
				message = truncateUtf8(message, MAX_MESSAGE_BYTES);
			};
			next += 1;
		};

		public func size() : Nat = Nat.min(next, capacity);

		/// The oldest `limit` entries stamped at or after `from` (every entry
		/// when `null`), ascending.
		public func since(from : ?Nat, limit : Nat) : [Entry] {
			let out = List.empty<Entry>();
			var counter = (next - size() : Nat);
			while (counter < next and List.size(out) < limit) {
				switch (slots[counter % capacity]) {
					case (?entry) {
						let after = switch (from) {
							case (?t) Int64.toInt(entry.timestamp) >= t;
							case null true;
						};
						if (after) List.add(out, entry);
					};
					case null ();
				};
				counter += 1;
			};
			List.toArray(out);
		};
	};

	/// The counters, last-run times and log one canister keeps, stamped off
	/// `clock` (nanoseconds since the epoch).
	public class Service(clock : () -> Types.Timestamp) {

		let startedAt = clock();
		let buffer : Ring = Ring(LOG_CAPACITY);

		var ticksOk = 0;
		var ticksFailed = 0;
		var ticksNotSent = 0;
		var tickPassAt = startedAt;
		var tickPassNs : Int = 0;
		var drainPassAt = startedAt;
		var failedBalanceReads = 0;
		var failedRateReads = 0;
		var registrySyncAt = startedAt;
		var failedRegistrySyncs = 0;
		let calls = Map.empty<Text, Calls>();
		let lines = Map.empty<Text, Nat>();

		/// The install or upgrade this telemetry started with.
		public func upgradedAt() : Types.Timestamp = startedAt;

		/// One line: `Debug.print`ed as it always was, unless a heartbeat;
		/// counted under its kind; kept for `/logs`.
		public func log(kind : Kind, message : Text) {
			if (printed(kind)) Debug.print(message);
			Map.add(lines, Text.compare, kindText(kind), logLines(kind) + 1);
			buffer.append(clock(), kind, message);
		};

		public func logLines(kind : Kind) : Nat {
			switch (Map.get(lines, Text.compare, kindText(kind))) {
				case (?n) n;
				case null 0;
			};
		};

		public func logEntries() : Nat = buffer.size();

		/// `/logs`: the oldest [MAX_ENTRIES_PER_PAGE] entries stamped at or
		/// after `from`.
		public func logs(from : ?Nat) : [Entry] = buffer.since(from, MAX_ENTRIES_PER_PAGE);

		public func tick(result : TickResult) {
			switch (result) {
				case (#ok) ticksOk += 1;
				case (#failed) ticksFailed += 1;
				case (#not_sent) ticksNotSent += 1;
			};
		};

		public func ticks() : Ticks = {
			ok = ticksOk;
			failed = ticksFailed;
			not_sent = ticksNotSent;
		};

		/// A tick pass that ran through, begun at `begun`.
		public func tickPassCompleted(begun : Types.Timestamp) {
			tickPassAt := clock();
			tickPassNs := Int64.toInt(tickPassAt) - Int64.toInt(begun);
		};

		public func tickPassCompletedAt() : Types.Timestamp = tickPassAt;

		/// The last completed tick pass's duration, in nanoseconds.
		public func tickPassDuration() : Int = tickPassNs;

		public func drainPassCompleted() = drainPassAt := clock();

		public func drainPassCompletedAt() : Types.Timestamp = drainPassAt;

		public func balanceReadFailed() = failedBalanceReads += 1;

		public func balanceReadsFailed() : Nat = failedBalanceReads;

		public func rateReadFailed() = failedRateReads += 1;

		public func rateReadFailures() : Nat = failedRateReads;

		/// A registry sync that stopped on no error.
		public func registrySynced() = registrySyncAt := clock();

		public func registrySyncedAt() : Types.Timestamp = registrySyncAt;

		public func registrySyncFailed() = failedRegistrySyncs += 1;

		public func registrySyncFailures() : Nat = failedRegistrySyncs;

		/// One call to the engine controller, by method name, and whether it
		/// came back `Ok`.
		public func controllerCall(method : Text, ok : Bool) {
			let c = controllerCalls(method);
			Map.add(calls, Text.compare, method, if (ok) ({ c with ok = c.ok + 1 }) else ({ c with err = c.err + 1 }));
		};

		public func controllerCalls(method : Text) : Calls {
			switch (Map.get(calls, Text.compare, method)) {
				case (?c) c;
				case null ({ ok = 0; err = 0 });
			};
		};
	};

	/// The path of a request URL, without its query string.
	public func path(url : Text) : Text {
		switch (Text.split(url, #char '?').next()) {
			case (?p) p;
			case null url;
		};
	};

	/// The `time` a `/logs` request asks from, off the query string of its
	/// URL: `#ok null` when it names none, `#err` when it names one that is
	/// not a whole number of nanoseconds.
	public func requestedTime(url : Text) : { #ok : ?Nat; #err } {
		let parts = Text.split(url, #char '?');
		ignore parts.next();
		let ?params = parts.next() else return #ok(null);
		for (pair in Text.split(params, #char '&')) {
			let kv = Text.split(pair, #char '=');
			if (kv.next() == ?"time") {
				let ?value = kv.next() else return #err;
				return switch (Nat.fromText(value)) {
					case (?t) #ok(?t);
					case null #err;
				};
			};
		};
		#ok(null);
	};

	/// `/logs`' body, in the schema DRE's `canister-log-fetcher` reads:
	/// `{"entries":[{timestamp, counter, file, line, message, priority}]}`,
	/// `file` naming the kind so Kibana can filter on it.
	public func logsJson(entries : [Entry]) : Text {
		let out = List.empty<Text>();
		for (e in entries.vals()) {
			List.add(
				out,
				"{\"timestamp\":" # Int64.toText(e.timestamp)
				# ",\"counter\":" # Nat.toText(e.counter)
				# ",\"file\":\"engine-canister/" # kindText(e.kind) # "\""
				# ",\"line\":0"
				# ",\"message\":" # jsonString(e.message)
				# ",\"priority\":\"" # priorityText(priorityOf(e.kind)) # "\"}"
			);
		};
		"{\"entries\":[" # Text.join(List.values(out), ",") # "]}";
	};

	/// `ns` nanoseconds in seconds, to the millisecond: `3.217 s`.
	public func secondsText(ns : Int) : Text = Float.format(Int.toFloat(ns) / 1e9, #fix 3) # " s";

	/// `text` as a JSON string, quoted and escaped.
	public func jsonString(text : Text) : Text {
		var out = "\"";
		for (c in text.chars()) {
			out #= switch (c) {
				case ('\"') "\\\"";
				case ('\\') "\\\\";
				case ('\n') "\\n";
				case ('\r') "\\r";
				case ('\t') "\\t";
				case _ {
					let n = Char.toNat32(c);
					if (n < 0x20) "\\u00" # hexDigit(n / 16) # hexDigit(n % 16) else Char.toText(c);
				};
			};
		};
		out # "\"";
	};

	func hexDigit(n : Nat32) : Text = Char.toText(Nat32.toChar(if (n < 10) 0x30 + n else 0x57 + n));

	/// `text` cut to at most `max` bytes of UTF-8, at a character boundary.
	public func truncateUtf8(text : Text, max : Nat) : Text {
		if (Text.encodeUtf8(text).size() <= max) return text;
		var out = "";
		var bytes = 0;
		label cut for (c in text.chars()) {
			let n = utf8Size(c);
			if (bytes + n > max) break cut;
			out #= Char.toText(c);
			bytes += n;
		};
		out;
	};

	func utf8Size(c : Char) : Nat {
		let n = Nat32.toNat(Char.toNat32(c));
		if (n < 0x80) 1 else if (n < 0x800) 2 else if (n < 0x10000) 3 else 4;
	};
};
