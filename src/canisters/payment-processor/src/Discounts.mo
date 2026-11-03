/// What the processor keeps of each payer's coupon: the discount their Stripe
/// customer carries, as the customer read every charge makes last found it
/// (`Stripe.customerDiscountOf`), and what the payer's invoices used of it.
/// Stripe takes the coupon off a top-up's invoice; the processor only prices
/// the forecast after it (`Topups.discounted`), and charges nothing by what is
/// kept here.
///
/// Reads of a customer overlap, and come back in any order: one started while
/// the coupon was still on the customer can come back after a newer read found
/// the discount gone — an invoice took a `once` coupon (Stripe drops its
/// discount from the customer then), or a hand on Stripe removed a coupon of
/// any duration — or after an import moved the payer to another customer. So
/// each payer's reads of their customer are counted as they start
/// (`startRead`), and only their latest started writes what it found when it
/// comes back, a discount, none or a failure (`remember`, `forget`); the
/// discounts invoices took off are kept apart from the cache, by Stripe's id
/// of each, where the read that was out while an invoice took the coupon finds
/// them; and a read of a customer forgets that customer's discount only, never
/// another's.
///
/// An import can give several payers one customer (`importPayers`,
/// `importTopups`), whose coupon is theirs together: the invoice that takes a
/// `once` coupon uses it up on each of their entries (`usedUp`), not only the
/// invoiced payer's; and one payer's read of the customer is counted apart from
/// another's, so it never makes the other's reply late.

import Array "mo:core/Array";
import List "mo:core/List";
import Map "mo:core/Map";
import Order "mo:core/Order";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import Tuples "mo:core/Tuples";

import Types "./Types";

module {

	/// Each payer's discount as last read (`customerDiscounts`, stable).
	public type Cache = Map.Map<Principal, Types.CustomerDiscount>;

	/// The discounts invoices took off, by Stripe's id of each, with the order
	/// whose invoice took it first. Transient: a read in flight does not
	/// outlive an upgrade, and a read after one finds a used `once` discount
	/// gone from the customer. One entry a discount, however many invoices a
	/// `forever` coupon's discount is on.
	public type Used = Map.Map<Text, Types.OrderId>;

	/// How many reads each payer started of a customer (`customerReads`), by
	/// payer and customer: their latest is the one whose answer counts for
	/// their entry. Transient, as `Used` is: a read in flight does not outlive
	/// an upgrade, so each count starts over with the first read after one.
	public type Reads = Map.Map<(Principal, Text), Nat>;

	func compareKey(a : (Principal, Text), b : (Principal, Text)) : Order.Order = Tuples.Tuple2.compare(a, b, Principal.compare, Text.compare);

	/// A read of a customer for a payer, started: what `remember` or `forget`
	/// completes, to no effect once a newer read of the customer for the same
	/// payer started.
	public type Read = { payer : Principal; customer : Text; generation : Nat };

	/// A read of `customer` for `payer` starts, their latest of it until the
	/// next does.
	public func startRead(reads : Reads, payer : Principal, customer : Text) : Read {
		let key = (payer, customer);
		let generation = switch (Map.get(reads, compareKey, key)) {
			case (?n) n + 1;
			case null 1;
		};
		Map.add(reads, compareKey, key, generation);
		{ payer; customer; generation };
	};

	/// Whether `read` is still the payer's latest started of its customer.
	func latest(reads : Reads, read : Read) : Bool {
		Map.get(reads, compareKey, (read.payer, read.customer)) == ?read.generation;
	};

	/// The payer's discount as last read, while it is on `customer`, the one
	/// they have here now.
	public func known(cache : Cache, payer : Principal, customer : Text) : ?Types.CustomerDiscount {
		let ?d = Map.get(cache, Principal.compare, payer) else return null;
		if (d.customer == customer) ?d else null;
	};

	/// What `read` — of the customer its payer has here now — found when it
	/// came back: `found`, kept with what an invoice used of it (`used`, or
	/// the same discount as known before), or none, which forgets that
	/// customer's discount (`forget`). Nothing from a read a newer one of the
	/// payer's overtook: what the newer finds is what the customer carries.
	public func remember(cache : Cache, used : Used, reads : Reads, read : Read, found : ?Types.CustomerDiscount) {
		if (not latest(reads, read)) return;
		let ?d = found else return forget(cache, reads, read);
		let used_by : ?Types.OrderId = if (d.duration != #once) null else switch (Map.get(used, Text.compare, d.id)) {
			case (?order) ?order;
			case null switch (known(cache, read.payer, read.customer)) {
				case (?k) if (k.id == d.id) k.used_by else null;
				case null null;
			};
		};
		Map.add(cache, Principal.compare, read.payer, { d with used_by });
	};

	/// `read` found its customer unreadable, or without a discount: forget the
	/// discount kept of that customer for its payer, and only that — a read of
	/// the customer they had before an import moved them, failing late, leaves
	/// what a read of their customer now kept — unless a newer read of the
	/// customer for the payer started since, whose answer counts instead.
	public func forget(cache : Cache, reads : Reads, read : Read) {
		if (not latest(reads, read)) return;
		let ?d = Map.get(cache, Principal.compare, read.payer) else return;
		if (d.customer == read.customer) Map.remove(cache, Principal.compare, read.payer);
	};

	/// An invoice on `customer` — `orderId`'s, finalized or paid — took the
	/// discounts `ids` off. Each is kept as used, known here or not; a `once`
	/// coupon among them, as last read on that customer, is used up by that
	/// order on every payer's entry on the customer (several, after an import
	/// gave them one), and answered for the log. `null` when none is used up
	/// now: the discount known on the customer is not among them, not `once`,
	/// used up already (the paid event after the finalization), or not known
	/// on any payer.
	public func usedUp(cache : Cache, used : Used, customer : Text, orderId : Types.OrderId, ids : [Text]) : ?Text {
		for (id in ids.vals()) {
			if (Map.get(used, Text.compare, id) == null) Map.add(used, Text.compare, id, orderId);
		};
		// Gathered first: the cache is not written while it is walked.
		let spent = List.empty<(Principal, Types.CustomerDiscount)>();
		for ((payer, d) in Map.entries(cache)) {
			if (d.customer == customer and d.duration == #once and d.used_by == null and ids.contains(d.id)) List.add(spent, (payer, d));
		};
		var coupon : ?Text = null;
		for ((payer, d) in List.values(spent)) {
			Map.add(cache, Principal.compare, payer, { d with used_by = ?orderId });
			coupon := ?d.coupon;
		};
		coupon;
	};
};
