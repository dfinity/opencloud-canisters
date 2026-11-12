/// Migration 15 — purchases in doubt.
///
/// Mints `buysInDoubt` empty: the authorized purchases whose `buyEngine` the
/// processor asked and got no answer for (a bounded-wait call that timed
/// out, a reply lost), by order, with when it was first asked. Until the
/// engine canister answers the same request again, the cycles may have left
/// and the engine may be built, so such an order is never refused for the
/// float nor released. Output-only, so existing state carries through.

import Map "mo:core/Map";

module {
	public func migration(_ : {}) : {
		var buysInDoubt : Map.Map<Text, Int64>;
	} {
		{ var buysInDoubt = Map.empty<Text, Int64>() };
	};
};
