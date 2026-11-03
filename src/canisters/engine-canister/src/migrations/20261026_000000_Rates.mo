/// Migration 16 — the cycles/USD rate.
///
/// Two new stable fields:
///   * `rates` — every rate the canister recorded, the oldest first: its
///     readings of the exchange-rate canister and the rates a platform admin
///     set (`Rates.mo`). Empty, so `rate` answers `null` until the first.
///   * `exchangeRateCanister` — the XRC the canister reads, `null` until a
///     platform admin names one (`setExchangeRateCanister`): mainnet's on
///     prod, the mock on dev and on the local stack.
///
/// Output-only, so existing state carries through unchanged. The rate shape
/// is frozen here (`V1Rate`), so a later step changing it has the shape this
/// one wrote to read.

import List "mo:core/List";

module {
	public type V1RateSource = { #xrc; #set };

	public type V1Rate = {
		cycles_per_usd : Nat;
		read_at : Int64;
		source : V1RateSource;
	};

	public func migration(_ : {}) : {
		var rates : List.List<V1Rate>;
		var exchangeRateCanister : ?Principal;
	} {
		{
			var rates = List.empty<V1Rate>();
			var exchangeRateCanister = null;
		};
	};
};
