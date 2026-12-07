/// The processor's log as the IC's monitoring stack reads it. Every line the
/// canister prints goes through one helper (`log` in `main.mo`), which prints
/// it whole to the on-chain log (controllers only) and hands it here: counted
/// by its kind for `/metrics` (`log_lines_total`), and kept **redacted** in a
/// ring buffer that `GET /logs` serves to anyone, in the schema DRE's
/// canister-log-fetcher reads. Transient: an upgrade starts both afresh.

import Array "mo:core/Array";
import Char "mo:core/Char";
import Int "mo:core/Int";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Text "mo:core/Text";
import VarArray "mo:core/VarArray";

import Json "./Json";

module {

	public type Priority = { #error; #warning; #info };

	/// What a line is about. Each print site has one, and each kind one
	/// priority (`priority`): the README lists them.
	public type Kind = {
		#admin;
		#charge_failed;
		#decline;
		#discount_unread;
		#dispute;
		#engine_canister_failed;
		#float_short;
		#foreign;
		#funding_deferred;
		#job_failed;
		#job_given_up;
		#ledger_read_failed;
		#mismatch;
		#needs_review;
		#order;
		#rate_unusable;
		#record_invoice_failed;
		#refund;
		#stripe;
		#stripe_failed;
		#stripe_refused;
		#tick_refused;
		#topup;
		#transfer_held;
		#undeliverable;
		#webhook;
		#withdrawal;
	};

	/// Every kind, so `/metrics` lists each at 0 before its first line.
	public let KINDS : [Kind] = [#admin, #charge_failed, #decline, #discount_unread, #dispute, #engine_canister_failed, #float_short, #foreign, #funding_deferred, #job_failed, #job_given_up, #ledger_read_failed, #mismatch, #needs_review, #order, #rate_unusable, #record_invoice_failed, #refund, #stripe, #stripe_failed, #stripe_refused, #tick_refused, #topup, #transfer_held, #undeliverable, #webhook, #withdrawal];

	public func kindText(kind : Kind) : Text = switch (kind) {
		case (#admin) "admin";
		case (#charge_failed) "charge_failed";
		case (#decline) "decline";
		case (#discount_unread) "discount_unread";
		case (#dispute) "dispute";
		case (#engine_canister_failed) "engine_canister_failed";
		case (#float_short) "float_short";
		case (#foreign) "foreign";
		case (#funding_deferred) "funding_deferred";
		case (#job_failed) "job_failed";
		case (#job_given_up) "job_given_up";
		case (#ledger_read_failed) "ledger_read_failed";
		case (#mismatch) "mismatch";
		case (#needs_review) "needs_review";
		case (#order) "order";
		case (#rate_unusable) "rate_unusable";
		case (#record_invoice_failed) "record_invoice_failed";
		case (#refund) "refund";
		case (#stripe) "stripe";
		case (#stripe_failed) "stripe_failed";
		case (#stripe_refused) "stripe_refused";
		case (#tick_refused) "tick_refused";
		case (#topup) "topup";
		case (#transfer_held) "transfer_held";
		case (#undeliverable) "undeliverable";
		case (#webhook) "webhook";
		case (#withdrawal) "withdrawal";
	};

	/// `error`: something failed that a person may need to look at, and that
	/// the `OpenCloudCanisterErrorLogBurst` alert counts. `warning`: a
	/// failure the canister works around or retries. `info`: the flow.
	public func priority(kind : Kind) : Priority = switch (kind) {
		case (#charge_failed or #dispute or #engine_canister_failed or #job_failed or #job_given_up or #ledger_read_failed or #needs_review or #stripe_refused) #error;
		case (#decline or #discount_unread or #float_short or #funding_deferred or #mismatch or #rate_unusable or #record_invoice_failed or #stripe_failed or #tick_refused or #transfer_held or #undeliverable) #warning;
		case (#admin or #foreign or #order or #refund or #stripe or #topup or #webhook or #withdrawal) #info;
	};

	public func priorityText(p : Priority) : Text = switch (p) {
		case (#error) "error";
		case (#warning) "warning";
		case (#info) "info";
	};

	// --- redaction ---------------------------------------------------------------

	/// The Stripe ids a line can carry, cut to their prefix. `cs_` (a
	/// Checkout session, in the session paths and lines) is redacted beside
	/// the ones the monitoring plan names.
	public let STRIPE_PREFIXES : [Text] = ["cus_", "in_", "pi_", "ch_", "evt_", "dp_", "re_", "pm_", "promo_", "sub_", "ii_", "cs_"];

	/// The line as `/logs` may show it to anyone, with nothing left that ties
	/// it to one payer, engine or order: a URL to `<url>`, an email address
	/// to `<email>`, a principal to `<principal>`, a Stripe id to its prefix
	/// and `…`, an engine or order id (`engine-<uuid>`, `order-<uuid>`,
	/// wherever it sits) to its prefix and `…`, a value Stripe quotes to
	/// `'…'`, the coupon in `once coupon
	/// <coupon> of` to `…`, and every figure to `…` but a Stripe call's
	/// status and time. Each of these, even in part, joins the line to public
	/// records: an order id hashes to its transfer's memo on the cycles
	/// ledger, a block or an exact cycles figure names that transfer, the
	/// engine canister lists every engine with its subscription, and the last
	/// four characters of an id are enough to match it against that list or
	/// to link one payer's lines over time. Figures reach a line from
	/// `reason` texts and `debug_show` payloads too, so a figure goes by
	/// default rather than by the word beside it. Kinds, Stripe's own words
	/// (a decline code, an event type) and dates stay. `icp canister logs`
	/// keeps every line whole for controllers.
	public func redact(line : Text) : Text = redactIds(redactCoupon(redactQuoted(redactEmails(redactUrls(line)))));

	/// Stripe quotes the value its message is about (`No such coupon:
	/// 'PARTNER-ALICE'`), which can be any text of the payer's: what sits
	/// between the quotes goes. A quote after a letter or digit is an
	/// apostrophe (`the order's`) and opens nothing.
	func redactQuoted(line : Text) : Text {
		if (not Text.contains(line, #char '\'')) return line;
		let chars = Text.toArray(line);
		let n = chars.size();
		var out = "";
		var i = 0;
		label scan while (i < n) {
			if (chars[i] == '\'' and (i == 0 or not idChar(chars[i - 1])) and i + 1 < n and not Char.isWhitespace(chars[i + 1])) {
				var j = i + 1;
				while (j < n) {
					if (chars[j] == '\'' and (j + 1 == n or not idChar(chars[j + 1]))) {
						out #= "'…'";
						i := j + 1;
						continue scan;
					};
					j += 1;
				};
			};
			out #= Char.toText(chars[i]);
			i += 1;
		};
		out;
	};

	/// A page's URL carries tokens of the payer's own (a hosted invoice, a
	/// Checkout session) in shapes no id rule knows: it goes whole, up to the
	/// quote, bracket, separator or space that ends it.
	func redactUrls(line : Text) : Text {
		if (not Text.contains(line, #text "://")) return line;
		let chars = Text.toArray(line);
		let n = chars.size();
		var out = "";
		var i = 0;
		while (i < n) {
			if (startsUrlAt(chars, i)) {
				var j = i;
				while (j < n and addressChar(chars[j]) and chars[j] != '\'') j += 1;
				out #= "<url>";
				i := j;
			} else {
				out #= Char.toText(chars[i]);
				i += 1;
			};
		};
		out;
	};

	func startsUrlAt(chars : [Char], i : Nat) : Bool {
		if (i > 0 and idChar(chars[i - 1])) return false;
		for (scheme in ["https://", "http://"].vals()) {
			let s = Text.toArray(scheme);
			if (i + s.size() <= chars.size() and Array.tabulate<Bool>(s.size(), func k = chars[i + k] == s[k]).all(func same = same)) return true;
		};
		false;
	};

	let ONCE_COUPON : Text = "once coupon ";

	/// The coupon a payer used up is Stripe's text, any characters at all:
	/// all of it goes, up to the ` of ` that names the payer.
	func redactCoupon(line : Text) : Text {
		let parts = Text.split(line, #text ONCE_COUPON);
		let ?head = parts.next() else return line;
		let ?rest = parts.next() else return line;
		var tail = rest;
		for (more in parts) tail #= ONCE_COUPON # more;
		let pieces = Iter.toArray(Text.split(tail, #text " of "));
		let after = if (pieces.size() < 2) "" else " of " # pieces[pieces.size() - 1];
		head # ONCE_COUPON # "…" # after;
	};

	/// What can sit around an `@` in an address, Stripe's quoting included:
	/// anything but whitespace and the brackets and separators prose puts
	/// around one. An address with an apostrophe or a non-ASCII domain is
	/// one run, and goes whole.
	func addressChar(c : Char) : Bool = not Char.isWhitespace(c) and c != '\"' and c != '<' and c != '>' and c != '(' and c != ')' and c != '[' and c != ']' and c != ',' and c != ';';

	/// Every run with something on both sides of an `@` becomes `<email>`:
	/// an address Stripe calls invalid (no dot) is still someone's.
	func redactEmails(line : Text) : Text {
		if (not Text.contains(line, #char '@')) return line;
		let chars = Text.toArray(line);
		let n = chars.size();
		var out = "";
		var i = 0;
		while (i < n) {
			if (addressChar(chars[i])) {
				var j = i;
				var at = false;
				while (j < n and addressChar(chars[j])) {
					if (chars[j] == '@' and j > i and j + 1 < n and addressChar(chars[j + 1])) at := true;
					j += 1;
				};
				out #= (if (at) "<email>" else Text.fromArray(chars.sliceToArray(i, j)));
				i := j;
			} else {
				out #= Char.toText(chars[i]);
				i += 1;
			};
		};
		out;
	};

	func ascii(c : Char, from : Char, to : Char) : Bool = c >= from and c <= to;

	/// What an id or a principal is made of: ASCII letters and digits, `_`
	/// and `-`.
	func idChar(c : Char) : Bool = ascii(c, 'a', 'z') or ascii(c, 'A', 'Z') or ascii(c, '0', '9') or c == '_' or c == '-';

	/// Words are cut by what they are and, for a figure, by the word beside
	/// it: only a Stripe call's status and time are kept.
	func redactIds(line : Text) : Text {
		let chars = Text.toArray(line);
		let n = chars.size();
		// Runs of id characters (words) and of the others, in order.
		let runs = List.empty<(Text, Bool)>();
		var i = 0;
		while (i < n) {
			let word = idChar(chars[i]);
			var j = i;
			while (j < n and idChar(chars[j]) == word) j += 1;
			List.add(runs, (Text.fromArray(chars.sliceToArray(i, j)), word));
			i := j;
		};
		let all = List.toArray(runs);
		func wordAt(k : Int) : ?Text {
			if (k < 0 or k >= all.size()) return null;
			let (text, word) = all[Int.abs(k)];
			if (word) ?text else null;
		};
		func spaceAt(k : Int) : Bool = k >= 0 and k < all.size() and all[Int.abs(k)].0 == " ";
		var out = "";
		for ((k, (text, word)) in Array.enumerate(all)) {
			out #= (
				if (not word) text else {
					let before = if (spaceAt(k - 1)) wordAt(k - 2) else null;
					let after = if (spaceAt(k + 1)) wordAt(k + 2) else null;
					redactWord(Text.toArray(text), before, after);
				}
			);
		};
		out;
	};

	func redactWord(word : [Char], before : ?Text, after : ?Text) : Text {
		if (isPrincipalText(word)) return "<principal>";
		if (isFigure(word)) return if (isStripeCallFigure(word, before, after)) Text.fromArray(word) else "…";
		let text = Text.fromArray(word);
		for (prefix in STRIPE_PREFIXES.vals()) {
			if (Text.startsWith(text, #text prefix) and word.size() > prefix.size() + 4) return prefix # "…";
		};
		if (not Text.contains(text, #text ENGINE_PREFIX) and not Text.contains(text, #text ORDER_PREFIX)) return text;
		// Wherever it sits: a top-up's reference carries its engine's id.
		var out = "";
		var i = 0;
		label scan while (i < word.size()) {
			for (prefix in [ENGINE_PREFIX, ORDER_PREFIX].vals()) {
				if (isUuidIdAt(word, i, prefix)) {
					out #= prefix # "…";
					i += prefix.size() + UUID_SIZE;
					continue scan;
				};
			};
			out #= Char.toText(word[i]);
			i += 1;
		};
		out;
	};

	/// Digits, as `Nat.toText` writes them or `debug_show` does (`1_000`),
	/// a sign allowed.
	func isFigure(word : [Char]) : Bool {
		let digits = if (word.size() > 0 and word[0] == '-') word.sliceToArray(1, word.size()) else word;
		digits.size() > 0 and ascii(digits[0], '0', '9') and digits.all(func c = ascii(c, '0', '9') or c == '_');
	};

	/// `stripe GET <path> <status> in <ms> ms` (`Stripe.callLine`) and
	/// `stripe <status> <code>` (`Stripe.failureText`): an HTTP status and a
	/// time say how Stripe answered, not who paid.
	func isStripeCallFigure(word : [Char], before : ?Text, after : ?Text) : Bool {
		if (after == ?"ms") return true;
		word.size() == 3 and ascii(word[0], '1', '5') and (after == ?"in" or before == ?"stripe");
	};

	let ENGINE_PREFIX : Text = "engine-";
	let ORDER_PREFIX : Text = "order-";
	/// A hyphenated UUID.
	let UUID_SIZE : Nat = 36;

	/// Whether `prefix` and a lowercase hyphenated UUID start at `i`.
	func isUuidIdAt(word : [Char], i : Nat, prefix : Text) : Bool {
		if (i + prefix.size() + UUID_SIZE > word.size()) return false;
		for ((k, c) in Array.enumerate(Text.toArray(prefix))) if (word[i + k] != c) return false;
		for (k in Nat.range(0, UUID_SIZE)) {
			let c = word[i + prefix.size() + k];
			let ok = switch (k) {
				case (8 or 13 or 18 or 23) c == '-';
				case _ ascii(c, '0', '9') or ascii(c, 'a', 'f');
			};
			if (not ok) return false;
		};
		true;
	};

	/// A principal's textual form: groups of five base32 characters
	/// (`a`–`z`, `2`–`7`) joined by `-`, the last of one to five. A word of
	/// that shape that is not one (`never-again`) is cut too: harmless.
	public func isPrincipalText(piece : [Char]) : Bool {
		var group = 0;
		var groups = 1;
		for (c in piece.vals()) {
			if (c == '-') {
				if (group != 5) return false;
				group := 0;
				groups += 1;
			} else if (ascii(c, 'a', 'z') or ascii(c, '2', '7')) {
				group += 1;
				if (group > 5) return false;
			} else return false;
		};
		groups >= 2 and group >= 1;
	};

	/// The text cut to at most `maxBytes` of UTF-8, on a character boundary.
	public func cut(text : Text, maxBytes : Nat) : Text {
		if (Text.encodeUtf8(text).size() <= maxBytes) return text;
		var bytes = 0;
		var out = "";
		label take for (c in text.chars()) {
			let n = Char.toNat32(c);
			let size = if (n < 0x80) 1 else if (n < 0x800) 2 else if (n < 0x10000) 3 else 4;
			if (bytes + size > maxBytes) break take;
			bytes += size;
			out #= Char.toText(c);
		};
		out;
	};

	// --- the buffer ----------------------------------------------------------------

	/// Lines `/logs` keeps: the newest, the oldest dropped first.
	public let CAPACITY : Nat = 2_000;
	/// Entries one `/logs` answer carries at most: the oldest that match.
	public let MAX_ANSWER : Nat = 500;
	/// What a message is cut to.
	public let MAX_MESSAGE_BYTES : Nat = 1_000;

	public type Entry = {
		/// Nanoseconds since the epoch, one more than the entry before when
		/// they share a block time: every line of one message has the same,
		/// and the fetcher pages by `?time=`, which could not get past more
		/// than `MAX_ANSWER` of them otherwise.
		timestamp : Nat;
		/// Since the install or the last upgrade: with the timestamp, the
		/// fetcher's dedupe key.
		counter : Nat;
		kind : Kind;
		message : Text;
	};

	public class Book(capacity : Nat) {
		let ring = VarArray.repeat<?Entry>(null, capacity);
		var next = 0;
		var last = 0;
		let lines = Map.empty<Text, Nat>();

		/// Count the line by its kind and keep it, redacted and cut.
		public func add(kind : Kind, line : Text, at : Int) {
			Map.add(lines, Text.compare, kindText(kind), count(kind) + 1);
			last := if (next > 0 and Int.abs(at) <= last) last + 1 else Int.abs(at);
			ring[next % capacity] := ?{
				timestamp = last;
				counter = next;
				kind;
				message = cut(redact(line), MAX_MESSAGE_BYTES);
			};
			next += 1;
		};

		/// Lines of the kind since the install or the last upgrade, the ones
		/// the buffer dropped included.
		public func count(kind : Kind) : Nat = switch (Map.get(lines, Text.compare, kindText(kind))) {
			case (?n) n;
			case null 0;
		};

		/// Entries held now.
		public func size() : Nat = Nat.min(next, capacity);

		/// The oldest `limit` entries at or after `time` (every entry held
		/// without one), oldest first: lines are added in time order.
		public func since(time : ?Nat, limit : Nat) : [Entry] {
			let picked = List.empty<Entry>();
			var k = Nat.sub(next, size());
			while (k < next and List.size(picked) < limit) {
				switch (ring[k % capacity]) {
					case (?entry) switch (time) {
						case (?t) if (entry.timestamp >= t) List.add(picked, entry);
						case null List.add(picked, entry);
					};
					case null {};
				};
				k += 1;
			};
			List.toArray(picked);
		};
	};

	// --- `/logs` --------------------------------------------------------------------

	/// `time` in a `/logs` query: `#ok null` when it is absent, `#err` when it
	/// is not a count of nanoseconds.
	public func timeParam(queryText : Text) : { #ok : ?Nat; #err } {
		for (pair in Text.split(queryText, #char '&')) {
			let parts = Text.split(pair, #char '=');
			if (parts.next() == ?"time") {
				let ?value = parts.next() else return #err;
				return switch (Nat.fromText(value)) {
					case (?t) #ok(?t);
					case null #err;
				};
			};
		};
		#ok(null);
	};

	/// `{"entries":[…]}` as the fetcher reads it: `file` is
	/// `<canister>/<kind>`, so Kibana filters on the kind, and `line` is 0.
	public func json(entries : [Entry], canister : Text) : Text {
		Json.stringify(
			#obj([(
				"entries",
				#arr(
					entries.map<Entry, Json.Value>(
						func e = #obj([
							("timestamp", #num(Nat.toText(e.timestamp))),
							("counter", #num(Nat.toText(e.counter))),
							("file", #str(canister # "/" # kindText(e.kind))),
							("line", #num("0")),
							("message", #str(e.message)),
							("priority", #str(priorityText(priority(e.kind))))
						])
					)
				)
			)])
		);
	};
};
