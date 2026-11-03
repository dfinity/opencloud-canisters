/// Migration 11 — every open billing cycle runs `CYCLE_DAYS` (30) from its
/// start.
///
/// `adoptEngine` used to end the cycle it opened where the caller said: the
/// subscription's period end, so the adopted engines' cycles ran anywhere
/// from 18 to 172 days. A cycle's length moves nothing out of the billing
/// account: each day-check charges the balance at the nodes' locked prices,
/// and the cycle's end only decides when its accrual settles (providers
/// paid, the fee burned) and the next cycle opens, at the same prices. What
/// it does move is the recipients' ledger fees: every close pays each
/// provider and burns the protocol's share net of one ledger fee per
/// transfer (`Payments.obligationsOf`), so a long cycle split into 30-day
/// ones pays that fee once per extra close. That is intended: on prod on
/// 2026-10-07 it is 40 more transfers to the old ends, 0.004 T in fees (a
/// fee is 0.0001 T), while the smallest 30-day accrual on a paying line is
/// 14 T, so no share falls to the fee and stops being paid. So every open
/// cycle now ends `CYCLE_DAYS` after it started, as every cycle opened since
/// does: a longer one settles sooner, a shorter one later. One whose clock is
/// already past that day ends at its next check instead, the soonest the
/// billing pass can close it. A cycle already 30 days long is left as it is.
///
/// The cycle's shape is frozen here as it stands on 2026-10-07 (`V1*`), for
/// a later step changing it to read.

import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Order "mo:core/Order";

module {
	public type V1NodeType = {
		#type4_1;
		#type4_2;
		#type4_3;
		#type4_4;
		#type4_5;
	};

	public type V1Price = { net_cycles : Nat; gross_cycles : Nat };

	public type V1QuotedNode = {
		node_id : Principal;
		provider : Principal;
		node_type : V1NodeType;
		dc : ?Text;
		price : V1Price;
	};

	public type V1BilledNode = {
		node : V1QuotedNode;
		days : Nat;
		net : Nat;
		gross : Nat;
		joined_at : Int64;
		left_at : ?Int64;
		guaranteed_until : Int64;
		guaranteed_days_left : Nat;
	};

	public type V1BillingCycle = {
		subscription_id : Nat;
		cycle_number : Nat;
		started_at : Int64;
		ends_at : Int64;
		next_check_at : Int64;
		closed_at : ?Int64;
		nodes : [V1BilledNode];
		total_gross : Nat;
		total_net : Nat;
		fee_share : Nat;
	};

	public type V1Key = (Nat, Nat);

	let DAY_NS : Int64 = 86_400_000_000_000;
	let CYCLE_DAYS : Int64 = 30;

	func compareKey(a : V1Key, b : V1Key) : Order.Order {
		switch (Nat.compare(a.0, b.0)) {
			case (#equal) Nat.compare(a.1, b.1);
			case other other;
		};
	};

	/// Where an open cycle ends: `CYCLE_DAYS` after it started, or at its next
	/// check when its clock is already past that day.
	public func endOf(cycle : V1BillingCycle) : Int64 {
		let full = cycle.started_at + CYCLE_DAYS * DAY_NS;
		if (full < cycle.next_check_at) cycle.next_check_at else full;
	};

	public func migration(
		old : {
			var billingCycles : Map.Map<V1Key, V1BillingCycle>;
			var openBillingCycles : Map.Map<Nat, Nat>;
		}
	) : {
		var billingCycles : Map.Map<V1Key, V1BillingCycle>;
		var openBillingCycles : Map.Map<Nat, Nat>;
	} {
		// The open cycles are listed apart, so the cycles map is written while
		// another map is walked.
		for ((id, number) in Map.entries(old.openBillingCycles)) {
			switch (Map.get(old.billingCycles, compareKey, (id, number))) {
				case (?cycle) {
					let endsAt = endOf(cycle);
					if (endsAt != cycle.ends_at) {
						Map.add(old.billingCycles, compareKey, (id, number), { cycle with ends_at = endsAt });
					};
				};
				case null ();
			};
		};
		{
			var billingCycles = old.billingCycles;
			var openBillingCycles = old.openBillingCycles;
		};
	};
};
