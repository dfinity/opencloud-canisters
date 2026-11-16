import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Option "mo:core/Option";
import Order "mo:core/Order";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Types "./Types";

module {

	public type Intents = Map.Map<Nat, Types.PaymentIntent>;
	public type Records = Map.Map<Nat, Types.PaymentRecord>;

	/// Block → the record naming it: a block is looked up, not searched for.
	public type RecordBlocks = Map.Map<Nat, Nat>;

	public let ALERT_THRESHOLD : Nat = 3;

	/// The most records one page of `listPayments` answers.
	public let MAX_PAGE : Nat = 500;

	public func memoFor(id : Nat) : Blob = Text.encodeUtf8("engine-billing:" # Nat.toText(id));

	/// The billing cycle a payment settles; `null` for one no cycle owes:
	/// what the engine's proxies move, and an ended engine's return.
	public func cycleNumberOf(kind : Types.PaymentKind) : ?Nat {
		switch (kind) {
			case (#Payout { cycle_number }) ?cycle_number;
			case (#Burn { cycle_number }) ?cycle_number;
			case (#ProxyCreation _ or #ProxyTopUp _ or #ProxyReclaim _ or #Return _) null;
		};
	};

	/// The provider a payout is for. Nothing else names one.
	public func providerOf(kind : Types.PaymentKind) : ?Principal {
		switch (kind) {
			case (#Payout { provider }) ?provider;
			case _ null;
		};
	};

	/// Whether a node earns its provider anything at all. A dense
	/// (`#type4_5`) node does not: mainnet rewards it already, so it raises no
	/// payout, its whole gross burns, and it accrues nothing its provider
	/// could later be paid ([Billing.accruals] asks this too, so the two
	/// cannot drift). Nor does a plain `#type4` node: the engines adopted on
	/// it pay their whole price to the burn.
	public func rewardsProvider(node : Types.QuotedNode) : Bool = paysProvider(node.node_type);

	/// [rewardsProvider] for a node type, before any node of it is quoted.
	public func paysProvider(nodeType : Types.NodeType) : Bool = switch (nodeType) {
		case (#type4 or #type4_5) false;
		case _ true;
	};

	/// One settlement to open: its destination and the amount it sends.
	public type Obligation = { kind : Types.PaymentKind; amount : Types.CyclesAmount };

	/// What a closed cycle owes: a `#Payout` per node line and one `#Burn` for
	/// the protocol share, each net of the ledger fee its settlement costs
	/// (`fee`) — so a cycle debits the account exactly its `total_gross`. A
	/// line or share the fee would swallow raises nothing: the money stays on
	/// the account rather than being spent on its own delivery.
	///
	/// A dense (`#type4_5`) or plain `#type4` node is the exception
	/// ([rewardsProvider]): its provider is paid nothing and its whole gross
	/// joins the burn.
	public func obligationsOf(
		cycle : Types.BillingCycle,
		fee : Types.CyclesAmount
	) : [Obligation] {
		let out = List.empty<Obligation>();
		var burn : Types.CyclesAmount = 0;
		for (n in cycle.nodes.vals()) {
			if (rewardsProvider(n.node)) {
				owe(out, payout(cycle, n), n.net, fee);
				burn += feeShareOf(n);
			} else {
				burn += n.gross;
			};
		};
		owe(out, #Burn({ cycle_number = cycle.cycle_number }), burn, fee);
		List.toArray(out);
	};

	func payout(cycle : Types.BillingCycle, n : Types.BilledNode) : Types.PaymentKind = #Payout({
		cycle_number = cycle.cycle_number;
		node_id = n.node.node_id;
		provider = n.node.provider;
	});

	func owe(out : List.List<Obligation>, kind : Types.PaymentKind, amount : Types.CyclesAmount, fee : Types.CyclesAmount) {
		if (amount > fee) {
			let sent : Nat = amount - fee;
			List.add(out, { kind; amount = sent });
		};
	};

	/// The fee portion of a line: a price's gross is its net plus the fee
	/// share, so a line's gross never falls short of its net.
	func feeShareOf(n : Types.BilledNode) : Types.CyclesAmount {
		if (n.gross > n.net) n.gross - n.net else 0;
	};

	/// How long the ledger can still answer a call by its `created_at_time`:
	/// its day, and a margin for clock drift.
	public let DEDUPLICATION_WINDOW_NS : Int64 = 90_000_000_000_000; // 25 hours

	/// The payments, with the block index kept beside them as records land.
	public class Service(intents : Intents, records : Records, recordBlocks : RecordBlocks, allocateId : () -> Nat) {

		func put(intent : Types.PaymentIntent) = Map.add(intents, Nat.compare, intent.id, intent);

		func remove(id : Nat) = Map.remove(intents, Nat.compare, id);

		public func open(
			subscriptionId : Types.SubscriptionId,
			kind : Types.PaymentKind,
			amount : Types.CyclesAmount,
			fee : Types.CyclesAmount,
			at : Types.Timestamp
		) : Types.PaymentIntent {
			let id = allocateId();
			let intent : Types.PaymentIntent = {
				id;
				subscription_id = subscriptionId;
				kind;
				amount;
				fee;
				memo = memoFor(id);
				created_at_time = at;
				at;
				attempts = 0;
				last_error = null;
				last_attempt_at = null;
			};
			put(intent);
			intent;
		};

		public func get(id : Nat) : ?Types.PaymentIntent = Map.get(intents, Nat.compare, id);

		/// Whether any payment still waits on the ledger.
		public func anyWaiting() : Bool = not Map.isEmpty(intents);

		/// Whether any payment is recorded: its block is one of the ledger's.
		public func anyRecorded() : Bool = not Map.isEmpty(records);

		/// Whether a proxy's top-up out of `subscriptionId`'s account waits on
		/// an answer the ledger can still give: sent, its outcome lost, within
		/// the ledger's deduplication window. The account's balance may show it
		/// already while its debit still waits.
		public func topUpUnresolvedFor(subscriptionId : Types.SubscriptionId, now : Types.Timestamp) : Bool {
			for (intent in Map.values(intents)) {
				if (intent.subscription_id == subscriptionId and now - intent.created_at_time < DEDUPLICATION_WINDOW_NS) {
					switch (intent.kind) {
						case (#ProxyTopUp { bounced = null }) return true;
						case _ ();
					};
				};
			};
			false;
		};

		/// Whether a proxy's top-up still waits on the ledger: its withdraw
		/// names no fee, so a repeat is charged the one in force, and its
		/// record takes the one it opened with.
		public func anyTopUpWaiting() : Bool {
			for (intent in Map.values(intents)) {
				switch (intent.kind) {
					case (#ProxyTopUp _) return true;
					case _ ();
				};
			};
			false;
		};

		/// How many proxies have a top-up whose outcome is not known: waiting
		/// on the ledger and not known to have bounced, within the ledger's
		/// deduplication window or past it.
		public func proxiesWithTopUpUnresolved() : Nat {
			let proxies = Map.empty<(Types.EngineId, Text), ()>();
			for (intent in Map.values(intents)) {
				switch (intent.kind) {
					case (#ProxyTopUp { engine_id; proxy_id; bounced = null }) Map.add(proxies, compareProxy, (engine_id, proxy_id), ());
					case _ ();
				};
			};
			Map.size(proxies);
		};

		func compareProxy(a : (Types.EngineId, Text), b : (Types.EngineId, Text)) : Order.Order {
			switch (Text.compare(a.0, b.0)) {
				case (#equal) Text.compare(a.1, b.1);
				case other other;
			};
		};

		public func all() : [Types.PaymentIntent] {
			let out = List.empty<Types.PaymentIntent>();
			for (intent in Map.values(intents)) { List.add(out, intent) };
			List.toArray(out);
		};

		/// The intents still waiting on the settlement pass for one
		/// subscription. What they will take off the account is the caller's
		/// to work out: an intent carries its transfer amount, and the ledger
		/// fee comes on top (see `Lifecycle.pendingDebit`).
		public func pendingFor(subscriptionId : Types.SubscriptionId) : [Types.PaymentIntent] {
			let out = List.empty<Types.PaymentIntent>();
			for (intent in Map.values(intents)) {
				if (intent.subscription_id == subscriptionId) { List.add(out, intent) };
			};
			List.toArray(out);
		};

		/// Record a settled intent. `fee` is what the account paid on top of
		/// the amount: the intent's own for a transfer, the ledger's fee at the
		/// time for a burn — a `withdraw` takes whatever the ledger charges then.
		public func settle(
			intent : Types.PaymentIntent,
			block : Nat,
			fee : Types.CyclesAmount,
			at : Types.Timestamp
		) : Types.PaymentRecord {
			let record : Types.PaymentRecord = {
				id = intent.id;
				subscription_id = intent.subscription_id;
				kind = intent.kind;
				amount = intent.amount;
				fee;
				block;
				at;
			};
			remove(intent.id);
			Map.add(records, Nat.compare, intent.id, record);
			Map.add(recordBlocks, Nat.compare, block, intent.id);
			record;
		};

		/// A payment id of its own, for an operation [record] records once
		/// the ledger has answered it: taken before, a reclaim's memo names it.
		public func allocate() : Nat = allocateId();

		/// Record, under `id` ([allocate]), a ledger operation that never
		/// waited as an intent: a proxy's creation, which its proxy record
		/// already keys, or a reclaim the proxy sent.
		public func record(
			id : Nat,
			subscriptionId : Types.SubscriptionId,
			kind : Types.PaymentKind,
			amount : Types.CyclesAmount,
			fee : Types.CyclesAmount,
			block : Nat,
			at : Types.Timestamp
		) : Types.PaymentRecord {
			let record : Types.PaymentRecord = {
				id;
				subscription_id = subscriptionId;
				kind;
				amount;
				fee;
				block;
				at;
			};
			Map.add(records, Nat.compare, id, record);
			Map.add(recordBlocks, Nat.compare, block, id);
			record;
		};

		/// The id of the record naming `block`, if one does.
		public func recordOf(block : Nat) : ?Nat = Map.get(recordBlocks, Nat.compare, block);

		/// Drop an intent the ledger refused outright: nothing moved, and
		/// nothing is owed — a proxy's top-up is asked for again, not retried.
		public func drop(intent : Types.PaymentIntent) = remove(intent.id);

		public func renew(intent : Types.PaymentIntent, at : Types.Timestamp) {
			put({ intent with created_at_time = at });
		};

		/// The ledger rejected the transfer outright for its fee and named the
		/// one it wants: nothing moved, so the next attempt may carry it. What
		/// the account is debited — amount plus fee — stays what the cycle
		/// fixed, so the amount moves by the fee's difference; a fee that
		/// would eat the whole of it drops the intent, as an amount that
		/// cannot survive its transfer is never opened either: the money stays
		/// on the account. Memo and timestamp stay what they were. Returns the
		/// intent as it now stands, `null` when dropped.
		public func refee(intent : Types.PaymentIntent, fee : Types.CyclesAmount) : ?Types.PaymentIntent {
			let debit = intent.amount + intent.fee;
			if (debit <= fee) {
				remove(intent.id);
				return null;
			};
			let amount : Nat = debit - fee;
			let rebased = { intent with amount; fee };
			put(rebased);
			?rebased;
		};

		public func fail(intent : Types.PaymentIntent, error : Text, at : Types.Timestamp) {
			put({
				intent with
				attempts = intent.attempts + 1;
				last_error = ?error;
				last_attempt_at = ?at;
			});
		};

		/// Every engine's records by id from `start` on — up to `limit`, at
		/// least one and at most [MAX_PAGE] — and the oldest payments still
		/// waiting, at most [MAX_PAGE] of them too, so a page stays bounded
		/// however many pile up while the ledger is down.
		public func page(start : ?Nat, limit : ?Nat) : Types.PaymentsPage {
			let size = switch (limit) {
				case (?n) Nat.max(1, Nat.min(n, MAX_PAGE));
				case null MAX_PAGE;
			};
			let out = List.empty<Types.PaymentRecord>();
			var next : ?Nat = null;
			label walk for ((id, record) in Map.entriesFrom(records, Nat.compare, Option.get(start, 0))) {
				if (List.size(out) == size) {
					next := ?id;
					break walk;
				};
				List.add(out, record);
			};
			let pending = List.empty<Types.PaymentIntent>();
			label waiting for (intent in Map.values(intents)) {
				if (List.size(pending) == MAX_PAGE) break waiting;
				List.add(pending, intent);
			};
			{ records = List.toArray(out); next; pending = List.toArray(pending) };
		};

		/// The records from payment id `start` on, in id order, read lazily.
		public func recordsFrom(start : Nat) : Iter.Iter<(Nat, Types.PaymentRecord)> = Map.entriesFrom(records, Nat.compare, start);

		public func recordsFor(subscriptionId : Types.SubscriptionId) : [Types.PaymentRecord] {
			let out = List.empty<Types.PaymentRecord>();
			for (record in Map.values(records)) {
				if (record.subscription_id == subscriptionId) { List.add(out, record) };
			};
			List.toArray(out);
		};

		public func recordsForProvider(provider : Principal) : [Types.PaymentRecord] {
			let out = List.empty<Types.PaymentRecord>();
			for (record in Map.values(records)) {
				switch (providerOf(record.kind)) {
					case (?p) if (Principal.equal(p, provider)) { List.add(out, record) };
					case null ();
				};
			};
			List.toArray(out);
		};

		public func intentsForProvider(provider : Principal) : [Types.PaymentIntent] {
			let out = List.empty<Types.PaymentIntent>();
			for (intent in Map.values(intents)) {
				switch (providerOf(intent.kind)) {
					case (?p) if (Principal.equal(p, provider)) { List.add(out, intent) };
					case null ();
				};
			};
			List.toArray(out);
		};

		public func unobserved() : [Types.PaymentIntent] {
			let out = List.empty<Types.PaymentIntent>();
			for (intent in Map.values(intents)) {
				if (intent.attempts > 0) { List.add(out, intent) };
			};
			List.toArray(out);
		};

		public func alerts() : [Types.SettlementAlert] {
			let out = List.empty<Types.SettlementAlert>();
			for (intent in Map.values(intents)) {
				if (intent.attempts >= ALERT_THRESHOLD) {
					List.add(
						out,
						{
							subscription_id = intent.subscription_id;
							cycle_number = cycleNumberOf(intent.kind);
							payment_id = ?intent.id;
							failures = intent.attempts;
							last_error = switch (intent.last_error) {
								case (?e) e;
								case null "";
							};
							last_attempt_at = switch (intent.last_attempt_at) {
								case (?t) t;
								case null intent.at;
							};
							due_at = intent.at;
						}
					);
				};
			};
			List.toArray(out);
		};
	};
};
