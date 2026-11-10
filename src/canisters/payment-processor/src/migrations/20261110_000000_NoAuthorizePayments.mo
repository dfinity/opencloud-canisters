/// Migration 13 — the processor takes every page's payment at once again.
///
/// `20261109_000000_AuthorizePayments` let a processor authorize a page's
/// card first; that flow is withdrawn, and the processor is back to what
/// every release up to v0.29.6 did. This step undoes what that one stored,
/// so a canister that ran it (dev) and one that never did (prod, which runs
/// both steps in one upgrade) end on the same shapes v0.29.6 declared:
///
/// - `settings` loses `authorize_payments`; every other field is carried.
/// - An order's state loses `#authorized`: such an order, a card authorized
///   and never taken, reads `#cancelled`. None is open when this ships (the
///   setting is off everywhere), and an authorization nobody captures lapses
///   on its own at Stripe.
/// - A job's kind loses `#capture` and `#releaseAuthorization`: such jobs
///   are dropped, every other job carried as it was.
///
/// Reads `AuthorizePayments`' frozen shapes and writes `Init`'s and
/// `RateFromEngineCanister`'s, which are what v0.29.6's actor declares.

import Map "mo:core/Map";
import Nat "mo:core/Nat";

import Init "20261014_000000_Init";
import RateFromEngineCanister "20261026_000000_RateFromEngineCanister";
import AuthorizePayments "20261109_000000_AuthorizePayments";

module {

	func state(s : AuthorizePayments.V2OrderState) : Init.V1OrderState {
		switch (s) {
			case (#open) #open;
			case (#requiresAction) #requiresAction;
			case (#authorized) #cancelled;
			case (#declined) #declined;
			case (#paid) #paid;
			case (#funded) #funded;
			case (#expired) #expired;
			case (#cancelled) #cancelled;
			case (#undeliverable) #undeliverable;
			case (#refunded) #refunded;
			case (#needsReview) #needsReview;
		};
	};

	func kind(k : AuthorizePayments.V2JobKind) : ?Init.V1JobKind {
		switch (k) {
			case (#confirmEvent e) ?#confirmEvent(e);
			case (#collectInvoice o) ?#collectInvoice(o);
			case (#voidInvoice o) ?#voidInvoice(o);
			case (#transfer t) ?#transfer(t);
			case (#fundOrder o) ?#fundOrder(o);
			case (#refund o) ?#refund(o);
			case (#setDefaultIfNone o) ?#setDefaultIfNone(o);
			case (#capture _ or #releaseAuthorization _) null;
		};
	};

	public func migration(
		old : {
			var settings : AuthorizePayments.V5Settings;
			var orders : AuthorizePayments.V2OrderStore;
			var jobs : AuthorizePayments.V2JobStore;
		}
	) : {
		var settings : RateFromEngineCanister.V4Settings;
		var orders : Init.V1OrderStore;
		var jobs : Init.V1JobStore;
	} {
		let s = old.settings;
		{
			var settings = {
				name = s.name;
				processor_id = s.processor_id;
				cycles_ledger = s.cycles_ledger;
				engine_canister = s.engine_canister;
				withdraw_account = s.withdraw_account;
				stripe_api_base = s.stripe_api_base;
				stripe_version = s.stripe_version;
				fee_bps = s.fee_bps;
				fee_fixed_cents = s.fee_fixed_cents;
				return_origins = s.return_origins;
				checkout_expiry_seconds = s.checkout_expiry_seconds;
				webhook_tolerance_seconds = s.webhook_tolerance_seconds;
				emails = s.emails;
			};
			var orders = Map.map<Text, AuthorizePayments.V2OrderRecord, Init.V1OrderRecord>(old.orders, func(_, order) = { order with state = state(order.state) });
			var jobs = Map.filterMap<Nat, AuthorizePayments.V2Job, Init.V1Job>(
				old.jobs,
				Nat.compare,
				func(_, job) = switch (kind(job.kind)) {
					case (?k) ?{ job with kind = k };
					case null null;
				}
			);
		};
	};
};
