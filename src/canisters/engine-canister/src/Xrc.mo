/// The exchange-rate canister (XRC), as far as the canister reads the
/// cycles/USD rate off it: how many XDR one dollar buys, asked exactly as the
/// cycles burner and the payment processor ask it (USDC in CXDR), and the
/// plausibility guard the backend holds every rate to before it prices
/// against one. Cycles are pegged at 10^12 an XDR, so a dollar buys
/// `10^12 × rate` cycles. Only the fields read are declared.

import Nat32 "mo:core/Nat32";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";

module {

	public type AssetClass = { #Cryptocurrency; #FiatCurrency };

	public type Asset = { class_ : AssetClass; symbol : Text };

	public type Request = {
		base_asset : Asset;
		quote_asset : Asset;
		timestamp : ?Nat64;
	};

	public type ExchangeRate = {
		rate : Nat64;
		metadata : { decimals : Nat32 };
	};

	/// Any refusal reads as one: the rate is unavailable, and the canister
	/// keeps the rate it has.
	public type Result = {
		#Ok : ExchangeRate;
		#Err : ?{ #Other : { code : Nat32; description : Text } };
	};

	public type Xrc = actor {
		get_exchange_rate : Request -> async Result;
	};

	public func at(id : Principal) : Xrc = actor (Principal.toText(id));

	/// The XRC id on mainnet, for the record: the canister reads the id it
	/// calls from `setExchangeRateCanister`, and dev and the local stack name
	/// the mock.
	public let MAINNET : Text = "uf6dk-hyaaa-aaaaq-qaaaq-cai";

	/// What a non-privileged caller attaches to `get_exchange_rate`.
	public let CALL_CYCLES : Nat = 1_000_000_000;

	/// How long a read may take before it is given up: a bounded-wait call, so
	/// a read that never comes back cannot hold the canister's stop for an
	/// upgrade, nor the hourly read. XRC answers in seconds, its outcalls
	/// included.
	public let CALL_TIMEOUT_SECONDS : Nat32 = 120;

	/// The protocol peg: cycles an XDR buys.
	public let CYCLES_PER_XDR : Nat = 1_000_000_000_000;

	/// USDC in CXDR: how many XDR one dollar buys, a value below 1. XRC quotes
	/// the base asset in the quote asset, so the pair the other way round
	/// would answer how many dollars an XDR is worth instead.
	public let REQUEST : Request = {
		base_asset = { class_ = #Cryptocurrency; symbol = "USDC" };
		quote_asset = { class_ = #FiatCurrency; symbol = "CXDR" };
		timestamp = null;
	};

	/// Whether a rate is worth pricing against, as the cycles burner and the
	/// backend (`canister_billing::is_plausible`, on what this canister
	/// answers) hold it: a dollar buys **less** than one XDR, so the rate is
	/// below 1 — an inverted or garbled rate fails outright — and above 0.4, a
	/// bound the pair has not been near in decades.
	public func plausible(rate : Nat64, decimals : Nat32) : Bool {
		let d = Nat32.toNat(decimals);
		if (d > 30) return false;
		let scale = 10 ** d;
		let value = Nat64.toNat(rate);
		value > 0 and value < scale and value * 10 > scale * 4;
	};

	/// The same bounds on cycles a dollar buys, for a rate set by hand: more
	/// than 0.4 T and less than 1 T.
	public func plausibleCyclesPerUsd(cycles : Nat) : Bool {
		cycles < CYCLES_PER_XDR and cycles * 10 > CYCLES_PER_XDR * 4;
	};

	/// Cycles a dollar buys at the rate, rounded down.
	public func cyclesPerUsd(rate : Nat64, decimals : Nat32) : Nat {
		Nat64.toNat(rate) * CYCLES_PER_XDR / (10 ** Nat32.toNat(decimals));
	};

	/// Cycles a dollar buys at a rate XRC answered, when it is plausible.
	public func reading(rate : ExchangeRate) : ?Nat {
		if (not plausible(rate.rate, rate.metadata.decimals)) return null;
		let cycles = cyclesPerUsd(rate.rate, rate.metadata.decimals);
		if (cycles == 0) null else ?cycles;
	};
};
