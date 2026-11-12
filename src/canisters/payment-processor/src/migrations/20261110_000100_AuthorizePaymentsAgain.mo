/// Migration 14 — the processor may authorize a page's card first, again.
///
/// The same change as `20261109_000000_AuthorizePayments`, which
/// `20261110_000000_NoAuthorizePayments` undid when the flow was withdrawn:
/// `settings` gains `authorize_payments = false`, and every order and job is
/// re-emitted at the states and kinds that also have `#authorized`,
/// `#capture` and `#releaseAuthorization`. Off, as before, until a controller
/// turns it on. It also mints `codeReplacements` empty: the promotion codes
/// the processor issued in place of a code an order used up and then could
/// not deliver on.
///
/// Reads and writes the shapes those two steps froze, so it delegates the
/// stores to `AuthorizePayments`.

import Map "mo:core/Map";

import Init "20261014_000000_Init";
import RateFromEngineCanister "20261026_000000_RateFromEngineCanister";
import AuthorizePayments "20261109_000000_AuthorizePayments";

module {

	/// Where the replacement for a code an order used up stands.
	public type V1CodeReplacementStage = {
		/// Still to read the code and, used up, issue its replacement.
		#due;
		/// The code can still be redeemed (it was never single-use): nothing
		/// to replace.
		#notNeeded;
		/// Issued: the new code (`promo_…`) and its text.
		#issued : { promotion_code_id : Text; promotion_code : Text };
		/// Left after its tries, with Stripe's last answer.
		#failed : Text;
	};

	/// A promotion code an order used up and then did not deliver on (refused
	/// before its payment was taken, or refunded after): the processor issues
	/// the payer a code of their own for the same coupon, which the code they
	/// typed then stands for.
	public type V1CodeReplacement = {
		order_id : Text;
		payer : Principal;
		/// The payer's Stripe customer, the only one the new code is for.
		customer : Text;
		/// The code as the buyer typed it the first time, upper-cased: what
		/// they type again.
		code : Text;
		/// The code the order used up (`promo_…`).
		replaced : Text;
		stage : V1CodeReplacementStage;
		attempts : Nat;
		created_at : Int64;
		updated_at : Int64;
	};

	/// By the order that used the code up.
	public type V1CodeReplacementStore = Map.Map<Text, V1CodeReplacement>;

	public func migration(
		old : {
			var settings : RateFromEngineCanister.V4Settings;
			var orders : Init.V1OrderStore;
			var jobs : Init.V1JobStore;
		}
	) : {
		var settings : AuthorizePayments.V5Settings;
		var orders : AuthorizePayments.V2OrderStore;
		var jobs : AuthorizePayments.V2JobStore;
		var codeReplacements : V1CodeReplacementStore;
	} {
		let widened = AuthorizePayments.migration(old);
		{
			var settings = widened.settings;
			var orders = widened.orders;
			var jobs = widened.jobs;
			var codeReplacements = Map.empty<Text, V1CodeReplacement>();
		};
	};
};
