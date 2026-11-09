/// Canister-managed billing arithmetic: quotes, cycles, node lines, and the
/// three rules every money question is asked against.
///
///   * **A day is prepaid at its checkpoint.** The check at `next_check_at`
///     charges the day that starts there to every node that was in the
///     subnet by then, so a node that leaves later in the day was already
///     paid for it and an engine that cannot prepay a day is torn down
///     before serving it. A node entering between checks — at activation, at
///     an adoption or by a join — prepays its first day on entry (an adopted
///     one is charged it whatever the account holds) and is billed by the
///     checks after that, so a pass running late never bills a node for a
///     day it was not there for, nor twice for the day it entered on.
///   * **A guarantee is a count of day-checks.** `guaranteed_days_left`
///     starts at [GUARANTEE_DAYS] when a node joins, drops by one per charged
///     day, and is reserved in full while it runs. A node removed inside it
///     stays reserved for its engine ([isReserved]): out of the subnet, held
///     from every other engine, and charged by the daily checks until the
///     counter reaches zero — the days a lump sum would have paid, one check
///     at a time. A teardown pays what is left at once, since no check
///     follows it. Nothing is held past the last guaranteed check.
///   * **A node rejoins on its own line.** A node the engine removed earlier
///     in the open cycle comes back on the line it left: same locked price,
///     same counters, no second guarantee, and its first day charged on
///     entry only when nothing paid for that day yet.
///   * **A price is locked at join.** A node bills at the price it was quoted
///     for as long as it stays; a rollover carries it unchanged.
///   * **A reservation holds a node until it lapses.** A quote is a reservation:
///     the nodes on it are held from every other engine and their prices
///     stand until `expires_at`, [RESERVATION_VALIDITY_NS] after it was made.
///     An engine is reserved whole, before it is funded; an addition to a
///     running engine is reserved the same way, on a quote of its own, which
///     the join consumes. A lapsed quote holds nothing from the instant it
///     lapses ([heldNodeIdsExcept]), whether or not anything has dropped it.
///     With `reservationsHoldNodes` off, an engine's quote holds its nodes
///     only while a payment for it is being taken ([PAYMENT_HOLD_NS]) or
///     once its account covers it ([engineQuoteHolds]); an addition's holds
///     them as before.
///
/// Storage helpers mutate the captured maps in place and return the value
/// they wrote.

import Array "mo:core/Array";
import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Option "mo:core/Option";
import Order "mo:core/Order";
import Principal "mo:core/Principal";

import Payments "./Payments";
import Types "./Types";

module {

	public let DAY_NS : Types.Timestamp = 86_400_000_000_000;
	/// The payout period: how many day-checks a cycle runs before it closes
	/// and its accrual becomes payment intents.
	public let CYCLE_DAYS : Nat = 30;
	/// The protocol floor: the day-checks a joining node is paid for whatever
	/// the buyer does next, and therefore the free balance a join has to prove
	/// — at activation (`reserveEngine`'s `quote.required`) exactly as on a
	/// later join. How much runway a buyer deposits above it is the backend's
	/// business, not the protocol's.
	public let GUARANTEE_DAYS : Nat = 7;
	public let MIN_NODES : Nat = 4;
	/// How long a reservation stands — an engine's quote waiting on its
	/// funding, or an addition's waiting on its join. An hour: the backend's
	/// checkout page expires a quarter of an hour before it, so a payment made
	/// on the page lands on a reservation that still stands, and an abandoned
	/// page keeps its nodes off the market for an hour, not a day. A payment
	/// that lands later anyway — a delayed method's — finds the engine
	/// reserved again by the backend's fulfilment.
	public let RESERVATION_VALIDITY_NS : Types.Timestamp = 3_600_000_000_000;
	/// How long `holdNodesForPayment` holds an engine's reservation for a
	/// payment processor that has a card payment authorized for it: time to
	/// take the payment and send the cycles, after which the account covers
	/// the quote and holds it. A payment that never completes keeps the
	/// nodes for minutes, not the reservation's hour.
	public let PAYMENT_HOLD_NS : Types.Timestamp = 300_000_000_000;
	/// A century of day-checks: the cap on a projected drain date, so an
	/// absurdly over-funded engine reports a far-off day instead of overflowing
	/// the `Int64` clock.
	public let MAX_DRAIN_DAYS : Nat = 36_500;
	/// The most engines one page of `listBilledEngines` answers.
	public let MAX_PAGE : Nat = 100;
	/// The node lines, over all its engines' cycles, past which a page of
	/// `listBilledEngines` ends early: a line is some 130 bytes of candid, so a
	/// page stays well inside a query's reply limit. An engine is never split
	/// across pages, so one with more lines than this still goes, alone.
	public let MAX_PAGE_NODE_LINES : Nat = 2_000;

	public type Key = (Types.SubscriptionId, Nat);

	public type Cycles = Map.Map<Key, Types.BillingCycle>;
	public type OpenCycles = Map.Map<Types.SubscriptionId, Nat>;
	public type Quotes = Map.Map<Types.SubscriptionId, Types.Quote>;
	/// Until when each engine reservation a payment is being taken for is
	/// held ([PAYMENT_HOLD_NS]).
	public type PaymentHolds = Map.Map<Types.SubscriptionId, Types.Timestamp>;

	public func compareKey(a : Key, b : Key) : Order.Order {
		switch (Nat.compare(a.0, b.0)) {
			case (#equal) Nat.compare(a.1, b.1);
			case other other;
		};
	};

	public func addDays(at : Types.Timestamp, days : Nat) : Types.Timestamp = at + Int.toInt64(days) * DAY_NS;

	/// Whole days between two instants, rounding a partial day down.
	public func daysFloor(from : Types.Timestamp, to : Types.Timestamp) : Nat {
		if (to <= from) return 0;
		Int.abs(Int64.toInt(to - from) / Int64.toInt(DAY_NS));
	};

	/// The day-checks a cycle opened at `from` runs before it closes at `to`:
	/// the one prepaid on opening and one per day after it, a last partial
	/// day counting whole. Zero when `to` is not after `from`.
	public func checksUntil(from : Types.Timestamp, to : Types.Timestamp) : Nat {
		if (to <= from) return 0;
		let day = Int64.toInt(DAY_NS);
		Int.abs((Int64.toInt(to - from) + day - 1) / day);
	};

	/// A reservation that still stands: its deadline has not passed. The one
	/// place the rule is written, so the hold check, the reads and the
	/// activation agree on the instant a quote lapses.
	public func isLive(quote : Types.Quote, now : Types.Timestamp) : Bool = now <= quote.expires_at;

	/// Whether a `#Pending` engine's quote holds its nodes. With
	/// `holdsNodes` (`reservationsHoldNodes`) on, it does until a tick
	/// decides it. Off, an unpaid reservation holds nothing: only one a
	/// payment is being taken for (`heldUntil`, a payment hold not past) or
	/// whose account covers it (`balance`, its last reading) does — money
	/// landed, so the tick that sees it finds the nodes.
	public func engineQuoteHolds(
		quote : Types.Quote,
		holdsNodes : Bool,
		heldUntil : ?Types.Timestamp,
		balance : ?Types.CyclesAmount,
		now : Types.Timestamp
	) : Bool {
		if (holdsNodes) return true;
		switch (heldUntil) {
			case (?until) if (now <= until) return true;
			case null ();
		};
		switch (balance) {
			case (?b) b >= quote.required;
			case null false;
		};
	};

	/// In the engine's subnet. A node out of it — removed, or torn down with
	/// the engine — bills only while it is reserved ([isReserved]).
	public func isInSubnet(node : Types.BilledNode) : Bool = Option.isNull(node.left_at);

	/// Still inside its guarantee: at least one guaranteed day-check left.
	public func isGuaranteed(node : Types.BilledNode) : Bool = node.guaranteed_days_left > 0;

	/// Removed while its guarantee runs: out of the subnet, but still charged
	/// by the daily checks until its counter reaches zero, and held for its
	/// engine alone until then, so it can rejoin on the days it is paid for.
	public func isReserved(node : Types.BilledNode) : Bool = not isInSubnet(node) and isGuaranteed(node);

	/// A line the daily checks still charge: in the subnet, or reserved.
	public func isBilling(node : Types.BilledNode) : Bool = isInSubnet(node) or isReserved(node);

	/// Whether the check due at `cycle.next_check_at` bills `node`: a line
	/// still billing, and on it since before the checkpoint.
	public func billsAt(cycle : Types.BillingCycle, node : Types.BilledNode) : Bool = isBilling(node) and node.joined_at < cycle.next_check_at;

	/// The instant the day the latest check charged began: every line that
	/// was billing at any point since then has paid for the current day.
	public func currentDayStart(cycle : Types.BillingCycle) : Types.Timestamp = cycle.next_check_at - DAY_NS;

	/// Out of the subnet with its guarantee all charged, while its
	/// `guaranteed_until` is still ahead of the current day. Only a line
	/// removed before reserved lines existed looks like this: that rule
	/// charged what the guarantee still owed at once on the way out and left
	/// the join's marker in place, where a removal now restamps the marker to
	/// the line's last paid day ([Service.withRemovals]), which the current
	/// day never trails once the counter is zero. The lump paid the days up to
	/// the last guaranteed check, which the marker follows within a day, so a
	/// rejoin before the marker would charge them again: such a line may not
	/// rejoin until the current day has reached it. (A marker falling on a
	/// checkpoint lets that day's rejoin count the day as paid: one day
	/// unbilled at most, for such a line only.)
	public func isPaidAhead(cycle : Types.BillingCycle, node : Types.BilledNode) : Bool = not isInSubnet(node) and not isGuaranteed(node) and node.guaranteed_until > currentDayStart(cycle);

	/// The first check that bills `node`: the cycle's next one, unless the
	/// node entered at or after it, then the first check past its entry.
	public func nextCheckFor(cycle : Types.BillingCycle, node : Types.BilledNode) : Types.Timestamp {
		if (node.joined_at < cycle.next_check_at) return cycle.next_check_at;
		addDays(cycle.next_check_at, daysFloor(cycle.next_check_at, node.joined_at) + 1);
	};

	public class Service(cycles : Cycles, openCycles : OpenCycles, quotes : Quotes, paymentHolds : PaymentHolds) {

		// --- quotes ---

		public func quote(id : Types.SubscriptionId) : ?Types.Quote = Map.get(quotes, Nat.compare, id);

		public func putQuote(q : Types.Quote) = Map.add(quotes, Nat.compare, q.subscription_id, q);

		/// The quote goes, and the payment hold on it with it.
		public func dropQuote(id : Types.SubscriptionId) {
			Map.remove(quotes, Nat.compare, id);
			Map.remove(paymentHolds, Nat.compare, id);
		};

		/// Until when the reservation is held for a payment, past or not;
		/// `null` when none ever was.
		public func paymentHeldUntil(id : Types.SubscriptionId) : ?Types.Timestamp = Map.get(paymentHolds, Nat.compare, id);

		public func holdForPayment(id : Types.SubscriptionId, until : Types.Timestamp) = Map.add(paymentHolds, Nat.compare, id, until);

		// --- cycles ---

		public func openCycleNumber(id : Types.SubscriptionId) : ?Nat = Map.get(openCycles, Nat.compare, id);

		public func hasOpenCycle(id : Types.SubscriptionId) : Bool = Option.isSome(openCycleNumber(id));

		public func cycleAt(id : Types.SubscriptionId, number : Nat) : ?Types.BillingCycle = Map.get(cycles, compareKey, (id, number));

		public func openCycle(id : Types.SubscriptionId) : ?Types.BillingCycle {
			switch (openCycleNumber(id)) {
				case null null;
				case (?number) cycleAt(id, number);
			};
		};

		/// Every cycle `id` ran, the oldest first. Reads only `id`'s own keys,
		/// so a public read of one engine (`getEngineNodes`) costs that
		/// engine's cycles, never every engine's.
		public func listCycles(id : Types.SubscriptionId) : [Types.BillingCycle] {
			let out = List.empty<Types.BillingCycle>();
			label walk for (((subId, _), cycle) in Map.entriesFrom(cycles, compareKey, (id, 0))) {
				if (subId != id) break walk;
				List.add(out, cycle);
			};
			List.toArray(out);
		};

		/// Every billed engine from `start` on, by subscription id, with its
		/// cycles, the oldest first: an engine is billed once it has a cycle,
		/// so a reservation not funded yet is not one. At most `limit` of
		/// them, at least one and at most [MAX_PAGE]; the page ends before an
		/// engine whose node lines would take it past [MAX_PAGE_NODE_LINES],
		/// unless that engine is the first, since an engine is never split
		/// across pages. `next` is the first engine left out, `null` once the
		/// page reached the last.
		public func billedEngines(start : ?Types.SubscriptionId, limit : ?Nat) : {
			engines : [(Types.SubscriptionId, [Types.BillingCycle])];
			next : ?Types.SubscriptionId;
		} {
			let size = switch (limit) {
				case (?n) Nat.max(1, Nat.min(n, MAX_PAGE));
				case null MAX_PAGE;
			};
			let engines = List.empty<(Types.SubscriptionId, [Types.BillingCycle])>();
			var lines = 0;
			var next : ?Types.SubscriptionId = null;
			var from = Option.get(start, 0);
			label walk loop {
				let ?(id, ran) = billedFrom(from) else break walk;
				let more = nodeLines(ran);
				if (List.size(engines) == size or (List.size(engines) > 0 and lines + more > MAX_PAGE_NODE_LINES)) {
					next := ?id;
					break walk;
				};
				List.add(engines, (id, ran));
				lines += more;
				from := id + 1;
			};
			{ engines = List.toArray(engines); next };
		};

		/// The first engine from `from` on with a cycle: its subscription id,
		/// and every cycle it ran, the oldest first.
		func billedFrom(from : Types.SubscriptionId) : ?(Types.SubscriptionId, [Types.BillingCycle]) {
			let entries = Map.entriesFrom(cycles, compareKey, (from, 0));
			let ?((id, _), first) = entries.next() else return null;
			let ran = List.singleton<Types.BillingCycle>(first);
			label gather for (((subId, _), cycle) in entries) {
				if (subId != id) break gather;
				List.add(ran, cycle);
			};
			?(id, List.toArray(ran));
		};

		func nodeLines(ran : [Types.BillingCycle]) : Nat {
			var total = 0;
			for (cycle in ran.vals()) { total += cycle.nodes.size() };
			total;
		};

		public func openCycleIds() : [Types.SubscriptionId] {
			let out = List.empty<Types.SubscriptionId>();
			for (id in Map.keys(openCycles)) { List.add(out, id) };
			List.toArray(out);
		};

		/// Every subscription with a quote: a reservation waiting on its
		/// funding.
		public func quotedIds() : [Types.SubscriptionId] {
			let out = List.empty<Types.SubscriptionId>();
			for (id in Map.keys(quotes)) { List.add(out, id) };
			List.toArray(out);
		};

		/// Store a cycle with its totals brought up to date, and return what
		/// was stored — the value every write helper hands back.
		public func put(cycle : Types.BillingCycle) : Types.BillingCycle {
			let stored = withTotals(cycle);
			Map.add(cycles, compareKey, (stored.subscription_id, stored.cycle_number), stored);
			stored;
		};

		/// Open a cycle at `at`, ending at `endsAt`, with its first check due
		/// there and then. The lines arrive as the caller charged them: a
		/// rollover's uncharged, for the boundary check to prepay their first
		/// day; cycle 0's already charged for the day they entered on
		/// ([openFirstCycle], [adoptCycle]).
		public func startCycle(
			id : Types.SubscriptionId,
			number : Nat,
			nodes : [Types.BilledNode],
			at : Types.Timestamp,
			endsAt : Types.Timestamp
		) : Types.BillingCycle {
			let cycle : Types.BillingCycle = {
				subscription_id = id;
				cycle_number = number;
				started_at = at;
				ends_at = endsAt;
				next_check_at = at;
				closed_at = null;
				nodes;
				total_gross = 0;
				total_net = 0;
				fee_share = 0;
			};
			let stored = put(cycle);
			Map.add(openCycles, Nat.compare, id, number);
			stored;
		};

		/// Cycle 0: every quoted node enters at `at` and prepays its first day
		/// on entry, as a join does, and the first check falls a day out. A
		/// check at `at` would bill nothing — no node entered before it — and
		/// the day was proven funded by the quote.
		public func openFirstCycle(
			id : Types.SubscriptionId,
			nodes : [Types.QuotedNode],
			at : Types.Timestamp
		) : Types.BillingCycle = openFreshCycle(id, nodes, at, addDays(at, CYCLE_DAYS), GUARANTEE_DAYS);

		/// The cycle an adoption opens — for an engine coming over from
		/// backend-managed billing, or a parked one taken back after a drain:
		/// the same entry and the same [CYCLE_DAYS] as cycle 0, however long
		/// the balance lasts (a cycle's end only settles what it accrued), but
		/// the nodes start past any guarantee: their floor was the old
		/// model's, and nothing is owed on exit beyond the days served.
		/// Numbered after every cycle the subscription has had, so a
		/// re-adoption never writes over the closed cycles' history.
		public func adoptCycle(
			id : Types.SubscriptionId,
			nodes : [Types.QuotedNode],
			at : Types.Timestamp
		) : Types.BillingCycle = openFreshCycle(id, nodes, at, addDays(at, CYCLE_DAYS), 0);

		func openFreshCycle(
			id : Types.SubscriptionId,
			nodes : [Types.QuotedNode],
			at : Types.Timestamp,
			endsAt : Types.Timestamp,
			guarantee : Nat
		) : Types.BillingCycle {
			let lines = List.empty<Types.BilledNode>();
			for (q in nodes.vals()) { List.add(lines, charge(newLine(q, at, guarantee), 1)) };
			advanceOneDay(startCycle(id, nextCycleNumber(id), List.toArray(lines), at, endsAt));
		};

		/// One past the highest cycle the subscription has had: 0 for one
		/// that never billed.
		func nextCycleNumber(id : Types.SubscriptionId) : Nat {
			var next = 0;
			for (((subId, number), _) in Map.entries(cycles)) {
				if (subId == id and number >= next) { next := number + 1 };
			};
			next;
		};

		public func closeCycle(cycle : Types.BillingCycle, at : Types.Timestamp) : Types.BillingCycle {
			let closed = withTotals({ cycle with closed_at = ?at });
			Map.add(cycles, compareKey, (closed.subscription_id, closed.cycle_number), closed);
			Map.remove(openCycles, Nat.compare, closed.subscription_id);
			closed;
		};

		public func advanceOneDay(cycle : Types.BillingCycle) : Types.BillingCycle = put({
			cycle with next_check_at = cycle.next_check_at + DAY_NS
		});

		/// Day-checks charged so far in this cycle: the checkpoint moves one
		/// day per charge, from the instant the cycle opened.
		public func daysCharged(cycle : Types.BillingCycle) : Nat = daysFloor(cycle.started_at, cycle.next_check_at);

		// --- node views ---

		public func billedNode(cycle : Types.BillingCycle, nodeId : Principal) : ?Types.BilledNode {
			for (n in cycle.nodes.vals()) {
				if (Principal.equal(n.node.node_id, nodeId)) return ?n;
			};
			null;
		};

		/// Nodes still in the subnet, minus `excluding`.
		public func subnetSize(cycle : Types.BillingCycle, excluding : [Principal]) : Nat {
			var count = 0;
			for (n in cycle.nodes.vals()) {
				if (isInSubnet(n) and not contains(excluding, n.node.node_id)) { count += 1 };
			};
			count;
		};

		/// What one day-check charges: every node in the subnet, at its own
		/// locked price.
		public func dailyGross(cycle : Types.BillingCycle) : Types.CyclesAmount {
			var total : Types.CyclesAmount = 0;
			for (n in cycle.nodes.vals()) {
				if (isInSubnet(n)) { total += n.node.price.gross_cycles };
			};
			total;
		};

		/// The part of a day-check the guarantees do not already cover.
		public func unguaranteedDailyGross(cycle : Types.BillingCycle) : Types.CyclesAmount = unguaranteedAfter(cycle, 0);

		/// The nodes in the subnet by type, in the registry's order of types, a
		/// type with none left out.
		public func nodeTypes(cycle : Types.BillingCycle) : [Types.NodeTypeCount] {
			let types : [Types.NodeType] = [#type4, #type4_1, #type4_2, #type4_3, #type4_4, #type4_5];
			let counted = Array.map<Types.NodeType, Types.NodeTypeCount>(
				types,
				func(t) {
					var count = 0;
					for (n in cycle.nodes.vals()) {
						if (isInSubnet(n) and n.node.node_type == t) { count += 1 };
					};
					{ node_type = t; count };
				}
			);
			Array.filter<Types.NodeTypeCount>(counted, func(c) = c.count > 0);
		};

		/// Every guaranteed day-check still to come, across the subnet: the
		/// money a check reserves before it charges anything unguaranteed,
		/// and what a teardown pays out at once.
		public func guaranteeLiability(cycle : Types.BillingCycle) : Types.CyclesAmount = liabilityAfter(cycle, 0);

		public func accruedGross(cycle : Types.BillingCycle) : Types.CyclesAmount {
			var total : Types.CyclesAmount = 0;
			for (n in cycle.nodes.vals()) { total += n.gross };
			total;
		};

		/// Whether an uncommitted balance — the account less this cycle's
		/// accrual and the payments already waiting — can prepay the next
		/// day-check. The one place the teardown rule is written: the daily
		/// tick tests it against the money on the account, and [drainDays]
		/// walks it forward to project a drain date, so the two cannot disagree.
		///
		/// A check whose nodes are all guaranteed always passes: those days
		/// were funded when the nodes joined, and the balance covers them by
		/// construction — a join proves its guarantee, and a covered day takes
		/// the same money off the balance and off the reserve.
		public func coversCheck(cycle : Types.BillingCycle, uncommitted : Types.CyclesAmount) : Bool = coversAfter(cycle, uncommitted, 0);

		/// How many day-checks off the next one an uncommitted balance still
		/// passes [coversCheck] — the projection behind `FundingPosition.drains_at`;
		/// the check it names is the one the engine is torn down at. `null`
		/// when nothing bills.
		///
		/// Not `uncommitted / dailyGross`: a check reserves every remaining
		/// guaranteed day, not just the day it charges, so inside a guarantee
		/// window the engine is short earlier than the division says. The
		/// reserve shrinks by one check per day, so the walk goes a check at a
		/// time — each projected with the rule the real check applies, a node
		/// billed only from the first check after its entry — while any
		/// guarantee runs or a node has yet to be billed at all, at most
		/// [GUARANTEE_DAYS] steps past that, and divides once every further
		/// check costs the same. Prices are locked and a rollover changes
		/// nothing, so no boundary needs projecting. Everything the canister
		/// cannot know yet — a deposit, a join or removal — is held still; a
		/// consumer reads this again rather than counting down from it.
		public func drainDays(cycle : Types.BillingCycle, uncommitted : Types.CyclesAmount) : ?Nat {
			let daily = dailyGross(cycle);
			if (daily == 0) return null;
			var left = uncommitted;
			var day = 0;
			label walk while (day < MAX_DRAIN_DAYS) {
				if (not coversAfter(cycle, left, day)) return ?day;
				if (liabilityAfter(cycle, day) == 0 and day >= firstFullCheck(cycle)) break walk;
				let due = grossAt(cycle, day);
				left := if (left <= due) 0 else left - due;
				day += 1;
			};
			let ahead = left / daily;
			?(if (day + ahead > MAX_DRAIN_DAYS) MAX_DRAIN_DAYS else day + ahead);
		};

		/// The instant of the last guaranteed day-check across the subnet:
		/// counters count checks off the first one that bills the node.
		public func guaranteesEndAt(cycle : Types.BillingCycle) : ?Types.Timestamp {
			var latest : ?Types.Timestamp = null;
			for (n in cycle.nodes.vals()) {
				if (isBilling(n) and isGuaranteed(n)) {
					let ends = addDays(nextCheckFor(cycle, n), n.guaranteed_days_left - 1);
					latest := switch (latest) {
						case null ?ends;
						case (?t) ?(if (ends > t) ends else t);
					};
				};
			};
			latest;
		};

		/// Nodes no other engine may quote as of `now`: on an addition's quote
		/// that still stands ([isLive]), on an engine's quote that
		/// `engineHolds` says holds them ([engineQuoteHolds]), in a subnet, or
		/// reserved for the engine that removed it. A node that left is free
		/// once its last guaranteed check has been charged. An engine's quote
		/// (one with no open cycle) that holds keeps its nodes past
		/// `expires_at` until a tick starts the engine or lapses it, so cycles
		/// that landed within the hour always find them; an addition's quote
		/// on a running engine frees its nodes the instant it lapses, whether
		/// or not a pass has dropped it yet.
		///
		/// Less, for `rejoining`, what its own engine holds for itself: the
		/// nodes reserved on the lines it removed, which it may bring back
		/// into its subnet, and the nodes on its own quote, which its join is
		/// about to take. `null` holds every engine's nodes.
		public func heldNodeIdsExcept(
			rejoining : ?Types.SubscriptionId,
			now : Types.Timestamp,
			engineHolds : Types.Quote -> Bool
		) : [Principal] {
			let out = List.empty<Principal>();
			for (q in Map.values(quotes)) {
				let holds = if (hasOpenCycle(q.subscription_id)) isLive(q, now) else engineHolds(q);
				if (holds and rejoining != ?q.subscription_id) {
					for (n in q.nodes.vals()) { List.add(out, n.node_id) };
				};
			};
			for (id in Map.keys(openCycles)) {
				switch (openCycle(id)) {
					case null ();
					case (?cycle) {
						let own = rejoining == ?id;
						for (n in cycle.nodes.vals()) {
							if (isInSubnet(n) or (isReserved(n) and not own)) { List.add(out, n.node.node_id) };
						};
					};
				};
			};
			List.toArray(out);
		};

		// --- day application ---

		/// The check at `next_check_at`: one prepaid day for every node that
		/// was in the subnet by then; a guaranteed day counts down the
		/// guarantee. A node that entered at or after the checkpoint — a join
		/// made while the pass ran late — prepaid its first day on entry and
		/// is billed from the next check; charging it here would bill it twice
		/// for that day, and for days before it joined when the pass is more
		/// than a day late.
		public func chargeDay(cycle : Types.BillingCycle) : Types.BillingCycle = put(
			mapNodes(
				cycle,
				func(n) {
					if (billsAt(cycle, n)) charge(n, 1) else n;
				}
			)
		);

		/// Teardown: every line still billing — in the subnet or reserved — is
		/// paid what its guarantee still owes, at once, since no check follows;
		/// the ones in the subnet leave at `at`.
		public func releaseAll(cycle : Types.BillingCycle, at : Types.Timestamp) : Types.BillingCycle = put(
			mapNodes(
				cycle,
				func(n) {
					if (isBilling(n)) payOff(n, at) else n;
				}
			)
		);

		/// A join, stored: see [withJoins].
		public func addNodes(
			cycle : Types.BillingCycle,
			joining : [Types.QuotedNode],
			at : Types.Timestamp
		) : Types.BillingCycle = put(withJoins(cycle, joining, at));

		/// A removal, stored: see [withRemovals].
		public func removeNodes(
			cycle : Types.BillingCycle,
			leaving : [Principal],
			at : Types.Timestamp
		) : Types.BillingCycle = put(withRemovals(cycle, leaving, at));

		/// A membership change applied to a copy of `cycle` and nothing stored:
		/// the removals, then the joins, as [removeNodes] and [addNodes] apply
		/// them. What a preview projects its funding position from.
		public func withMembership(
			cycle : Types.BillingCycle,
			leaving : [Principal],
			joining : [Types.QuotedNode],
			at : Types.Timestamp
		) : Types.BillingCycle = withTotals(withJoins(withRemovals(cycle, leaving, at), joining, at));

		/// A join. A node new to the cycle gets a fresh line: its guarantee
		/// starts at [GUARANTEE_DAYS], it prepays the day it joins on, on
		/// entry, and the checks bill it from the first one after its join. A
		/// node with a line in this cycle that it left rejoins on that line
		/// ([rejoin]): locked price, counters and guarantee carried as they
		/// are. `joining` holds the fresh quote of every node; a rejoin keeps
		/// its line's price.
		public func withJoins(
			cycle : Types.BillingCycle,
			joining : [Types.QuotedNode],
			at : Types.Timestamp
		) : Types.BillingCycle {
			let out = List.empty<Types.BilledNode>();
			for (n in cycle.nodes.vals()) {
				if (not isInSubnet(n) and quotedContains(joining, n.node.node_id)) {
					List.add(out, rejoin(cycle, n, at));
				} else {
					List.add(out, n);
				};
			};
			for (q in joining.vals()) {
				if (Option.isNull(billedNode(cycle, q.node_id))) {
					List.add(out, charge(newLine(q, at, GUARANTEE_DAYS), 1));
				};
			};
			{ cycle with nodes = List.toArray(out) };
		};

		/// A removal takes the node out of the subnet. Inside its guarantee it
		/// is reserved for the engine ([reserve]) and the checks keep charging
		/// it until the counter reaches zero; past it, it owes nothing and is
		/// free at once.
		public func withRemovals(
			cycle : Types.BillingCycle,
			leaving : [Principal],
			at : Types.Timestamp
		) : Types.BillingCycle = mapNodes(
			cycle,
			func(n) {
				if (isInSubnet(n) and contains(leaving, n.node.node_id)) reserve(cycle, n, at) else n;
			}
		);

		/// The additions of a change, split for pricing: a node back on a line
		/// it left in this cycle rejoins at that line's locked price
		/// ([withJoins]), so the line's own quote stands for it and nothing
		/// prices it again (its registry record or marketplace price may have
		/// changed since); every other node needs a fresh quote.
		public func splitAdditions(cycle : Types.BillingCycle, nodeIds : [Principal]) : {
			rejoining : [Types.BilledNode];
			fresh : [Principal];
		} {
			let rejoining = List.empty<Types.BilledNode>();
			let fresh = List.empty<Principal>();
			for (id in nodeIds.vals()) {
				switch (billedNode(cycle, id)) {
					case (?n) { if (isInSubnet(n)) List.add(fresh, id) else List.add(rejoining, n) };
					case null List.add(fresh, id);
				};
			};
			{ rejoining = List.toArray(rejoining); fresh = List.toArray(fresh) };
		};

		/// The free balance a join has to prove: [GUARANTEE_DAYS] of gross for
		/// every node new to the cycle, at its quoted price; for a rejoin, the
		/// day it rejoins on, at its line's price, unless something already
		/// paid for that day. A reserved line's remaining guarantee is already
		/// reserved, so it adds nothing.
		public func joinCost(cycle : Types.BillingCycle, joining : [Types.QuotedNode]) : Types.CyclesAmount {
			var total : Types.CyclesAmount = 0;
			for (q in joining.vals()) {
				switch (billedNode(cycle, q.node_id)) {
					case null { total += GUARANTEE_DAYS * q.price.gross_cycles };
					case (?n) {
						if (not isInSubnet(n) and not paidForCurrentDay(cycle, n)) {
							total += n.node.price.gross_cycles;
						};
					};
				};
			};
			total;
		};

		/// Carry every line still billing — in the subnet, or reserved — into
		/// the next cycle: same price, same guarantee counter, accrual reset,
		/// with its first check due at the boundary, which prepays the carried
		/// lines' first day of it. A reserved line stays reserved there until
		/// its counter reaches zero. `null` when nothing is left to carry.
		public func rollover(cycle : Types.BillingCycle) : ?Types.BillingCycle {
			let carried = List.empty<Types.BilledNode>();
			for (n in cycle.nodes.vals()) {
				if (isBilling(n)) {
					List.add(carried, { n with days = 0; net = 0; gross = 0 });
				};
			};
			if (List.size(carried) == 0) return null;
			?startCycle(cycle.subscription_id, cycle.cycle_number + 1, List.toArray(carried), cycle.ends_at, addDays(cycle.ends_at, CYCLE_DAYS));
		};

		/// What each line has earned its provider and not yet been paid. A
		/// dense node is left out: it raises no payout ([Payments.obligationsOf]),
		/// so listing its net would promise a provider money the close burns.
		public func accruals(cycle : Types.BillingCycle, settlesAt : Types.Timestamp) : [Types.ProviderAccrual] {
			let out = List.empty<Types.ProviderAccrual>();
			for (n in cycle.nodes.vals()) {
				if (n.days > 0 and Payments.rewardsProvider(n.node)) {
					List.add(
						out,
						{
							subscription_id = cycle.subscription_id;
							node_id = n.node.node_id;
							provider = n.node.provider;
							days = n.days;
							net = n.net;
							cycle_number = cycle.cycle_number;
							settles_at = settlesAt;
						}
					);
				};
			};
			List.toArray(out);
		};

		// --- projections `days` checks ahead ---
		//
		// Check `days` is the one at `next_check_at + days` days. A node is
		// billed by it only if it entered before it ([billsAt] at `days` = 0),
		// so a node that joined while the pass ran late is billed, and counts
		// its guarantee down, from its first check on — the same rule the real
		// tick applies, so the projection cannot run ahead of it.

		/// The index, from the next check, of the first check that bills `n`:
		/// zero unless the node entered at or after the next check.
		func firstCheckIndex(cycle : Types.BillingCycle, n : Types.BilledNode) : Nat = daysFloor(cycle.next_check_at, nextCheckFor(cycle, n));

		/// The first check that bills every node in the subnet.
		func firstFullCheck(cycle : Types.BillingCycle) : Nat {
			var latest = 0;
			for (n in cycle.nodes.vals()) {
				if (isInSubnet(n)) {
					let first = firstCheckIndex(cycle, n);
					if (first > latest) { latest := first };
				};
			};
			latest;
		};

		/// Whether check `days` bills `n`: a line in the subnet from its first
		/// check on; a reserved line from its first check on while its
		/// guarantee lasts.
		func billedAt(cycle : Types.BillingCycle, n : Types.BilledNode, days : Nat) : Bool {
			if (days < firstCheckIndex(cycle, n)) return false;
			if (isInSubnet(n)) return true;
			isReserved(n) and leftAfter(cycle, n, days) > 0;
		};

		/// `n`'s guaranteed checks left once `days` more checks have run.
		func leftAfter(cycle : Types.BillingCycle, n : Types.BilledNode, days : Nat) : Nat {
			let skipped : Nat = firstCheckIndex(cycle, n);
			let billed : Nat = if (days > skipped) days - skipped else 0;
			if (n.guaranteed_days_left > billed) n.guaranteed_days_left - billed else 0;
		};

		/// What check `days` charges.
		func grossAt(cycle : Types.BillingCycle, days : Nat) : Types.CyclesAmount {
			var total : Types.CyclesAmount = 0;
			for (n in cycle.nodes.vals()) {
				if (billedAt(cycle, n, days)) { total += n.node.price.gross_cycles };
			};
			total;
		};

		func unguaranteedAfter(cycle : Types.BillingCycle, days : Nat) : Types.CyclesAmount {
			var total : Types.CyclesAmount = 0;
			for (n in cycle.nodes.vals()) {
				if (billedAt(cycle, n, days) and leftAfter(cycle, n, days) == 0) {
					total += n.node.price.gross_cycles;
				};
			};
			total;
		};

		func liabilityAfter(cycle : Types.BillingCycle, days : Nat) : Types.CyclesAmount {
			var total : Types.CyclesAmount = 0;
			for (n in cycle.nodes.vals()) {
				if (isBilling(n)) { total += leftAfter(cycle, n, days) * n.node.price.gross_cycles };
			};
			total;
		};

		func coversAfter(cycle : Types.BillingCycle, uncommitted : Types.CyclesAmount, days : Nat) : Bool {
			let unguaranteed = unguaranteedAfter(cycle, days);
			if (unguaranteed == 0) return true;
			uncommitted >= liabilityAfter(cycle, days) + unguaranteed;
		};

		// --- lines ---

		func newLine(q : Types.QuotedNode, at : Types.Timestamp, guarantee : Nat) : Types.BilledNode = {
			node = q;
			days = 0;
			net = 0;
			gross = 0;
			joined_at = at;
			left_at = null;
			guaranteed_until = addDays(at, guarantee);
			guaranteed_days_left = guarantee;
		};

		/// A charged day is a guaranteed day while the counter lasts: it counts
		/// down with the charge and saturates at zero. Zero means no guaranteed
		/// check remains.
		func charge(n : Types.BilledNode, days : Nat) : Types.BilledNode = {
			n with
			days = n.days + days;
			net = n.net + days * n.node.price.net_cycles;
			gross = n.gross + days * n.node.price.gross_cycles;
			guaranteed_days_left = if (n.guaranteed_days_left > days) n.guaranteed_days_left - days else 0;
		};

		/// Out of the subnet at `at`, nothing charged: a node inside its
		/// guarantee is reserved, and the checks charge the rest of it one day
		/// at a time. `guaranteed_until` becomes the start of the last day the
		/// line pays for — the last guaranteed check, or the current day for a
		/// node past its guarantee — which is what tells a rejoin whether its
		/// first day is already paid ([paidForCurrentDay]).
		func reserve(cycle : Types.BillingCycle, n : Types.BilledNode, at : Types.Timestamp) : Types.BilledNode {
			let lastPaidDay = if (isGuaranteed(n)) addDays(nextCheckFor(cycle, n), n.guaranteed_days_left - 1) else currentDayStart(cycle);
			{ n with left_at = ?at; guaranteed_until = lastPaidDay };
		};

		/// The rest of the guarantee paid at once — zero for a line past it —
		/// and the line out of the subnet: at `at`, unless it had left already.
		func payOff(n : Types.BilledNode, at : Types.Timestamp) : Types.BilledNode {
			let leftAt = switch (n.left_at) {
				case (?t) t;
				case null at;
			};
			{ charge(n, n.guaranteed_days_left) with left_at = ?leftAt };
		};

		/// Back into the subnet at `at` on the line it left, with its locked
		/// price, counters and guarantee as they are: the checks bill it from
		/// the next one, and it prepays the day it rejoins on only when nothing
		/// paid for that day yet. A line paid ahead ([isPaidAhead]) is refused
		/// before it gets here: its paid days would be charged again.
		func rejoin(cycle : Types.BillingCycle, n : Types.BilledNode, at : Types.Timestamp) : Types.BilledNode {
			let back = { n with left_at = null; joined_at = at };
			if (paidForCurrentDay(cycle, n)) back else charge(back, 1);
		};

		/// Whether a line that left already paid for the day the latest check
		/// charged: it was billing at some point of that day, in the subnet or
		/// reserved, so the start of its last paid day ([reserve]) is not
		/// before it.
		func paidForCurrentDay(cycle : Types.BillingCycle, n : Types.BilledNode) : Bool = n.guaranteed_until >= currentDayStart(cycle);

		func quotedContains(xs : [Types.QuotedNode], p : Principal) : Bool {
			for (x in xs.vals()) { if (Principal.equal(x.node_id, p)) return true };
			false;
		};

		func mapNodes(cycle : Types.BillingCycle, f : Types.BilledNode -> Types.BilledNode) : Types.BillingCycle {
			let out = List.empty<Types.BilledNode>();
			for (n in cycle.nodes.vals()) { List.add(out, f(n)) };
			{ cycle with nodes = List.toArray(out) };
		};

		func withTotals(cycle : Types.BillingCycle) : Types.BillingCycle {
			var net : Types.CyclesAmount = 0;
			var gross : Types.CyclesAmount = 0;
			for (n in cycle.nodes.vals()) {
				net += n.net;
				gross += n.gross;
			};
			{ cycle with total_net = net; total_gross = gross; fee_share = gross - net };
		};

		func contains(xs : [Principal], p : Principal) : Bool {
			for (x in xs.vals()) { if (Principal.equal(x, p)) return true };
			false;
		};
	};
};
