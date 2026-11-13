/// Migration 16 — every page only authorizes its card.
///
/// `settings` loses `authorize_payments`, which dev and prod ran on from
/// v0.29.16: a paying page now always only authorizes the card, and the
/// processor takes the payment once it bought a purchase's engine and the
/// account can send the cycles. With the engine canister's unpaid
/// reservations holding no node, a processor that took the payment at once
/// would charge for nodes nothing holds, so the setting is not kept to turn
/// off. Every other field is carried; the shape written is
/// `RateFromEngineCanister`'s, which is what the actor declares again.

import RateFromEngineCanister "20261026_000000_RateFromEngineCanister";
import AuthorizePayments "20261109_000000_AuthorizePayments";

module {
	public func migration(old : { var settings : AuthorizePayments.V5Settings }) : {
		var settings : RateFromEngineCanister.V4Settings;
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
		};
	};
};
