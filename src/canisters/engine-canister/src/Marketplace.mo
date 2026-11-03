/// Node marketplace: a single flat price table + a vetting registry.
///
/// One store holds every price row, keyed by a flattened composite of
/// increasing specificity:
///
///   "provider,type,dc"   most specific: a provider's price for a type
///                         in one datacenter
///   "provider,type"      a provider's price for a type, any datacenter
///   "type"               the global default for a type (no provider)
///
/// Resolution walks that chain most-specific-first and returns the first
/// hit (`resolve`). Defaults are just the bare-`type` rows, so there is
/// no separate defaults store.
///
/// The network fee (a `Float` fraction, e.g. `0.25` = +25%) is NOT held
/// here — it lives in the actor's stable state so a platform admin can
/// change it. The service takes it as the `currentFee` **accessor** rather
/// than a value: `setNetworkFee` reassigns the actor's `var`, and a value
/// captured at construction would freeze the fee at whatever it was when
/// the actor body last ran. Every stored `Price` keeps both the provider
/// net payout and the customer-facing gross (`net` + the fee); the protocol
/// burns the fee portion of gross. Prices are cycles **per day**: a consumer
/// multiplies by whatever period it is billing, so nothing here picks a
/// month length.
///
/// `mo:core/Map` is mutable — the write helpers mutate the captured maps in
/// place, matching `Acl`/`Auth`/`Engines`.

import Float "mo:core/Float";
import Int "mo:core/Int";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Types "./Types";

module {

	/// Default network fee (0.25 = +25%). The actual fee lives in the
	/// actor's stable state and can be changed by a platform admin; this
	/// is only the initial value seeded by the migration.
	public let DEFAULT_NETWORK_FEE : Types.NetworkFee = 0.25;

	/// The largest network fee a platform admin may set: +100%.
	public let MAX_NETWORK_FEE : Types.NetworkFee = 1.0;

	/// Whether `fee` is a valid network fee: finite and within
	/// `[0.0, MAX_NETWORK_FEE]`.
	public func validFee(fee : Types.NetworkFee) : Bool {
		Float.isNaN(fee) == false and fee >= 0.0 and fee <= MAX_NETWORK_FEE;
	};

	/// The whole marketplace: one flat map keyed by the flattened
	/// composite `"[provider,]type[,dc]"`.
	public type Prices = Map.Map<Text, Types.PriceEntry>;

	/// The set of provider principals allowed to set prices.
	public type VettedProviders = Map.Map<Principal, ()>;

	/// Stable, canonical text for a node type — used both in the composite
	/// key and to render `NodeType` in read rows. Matches the registry
	/// string form (`type4.1`).
	public func typeText(t : Types.NodeType) : Text {
		switch (t) {
			case (#type4) "type4";
			case (#type4_1) "type4.1";
			case (#type4_2) "type4.2";
			case (#type4_3) "type4.3";
			case (#type4_4) "type4.4";
			case (#type4_5) "type4.5";
		};
	};

	public class Service(
		store : Prices,
		vetted : VettedProviders,
		currentFee : () -> Types.NetworkFee
	) {

		/// Whether the price table holds no rows. The actor's install-time
		/// seeding gates on this so an upgrade — which re-runs the actor
		/// body with the same init args — can never overwrite a price a
		/// vetted provider set at runtime via `setPrice`.
		public func isEmpty() : Bool = Map.isEmpty(store);

		// --- fee math ---

		/// Customer-facing gross from a provider net: `net * (1 + fee)`,
		/// rounded to whole cycles. `fee` is a fraction (0.25 = +25%);
		/// computed in `Float` then floored back to a `Nat`. Callers pass
		/// a `fee` already validated by [`validFee`].
		public func grossFromNet(net : Types.CyclesAmount, fee : Types.NetworkFee) : Types.CyclesAmount {
			let gross = Int.toFloat(net) * (1.0 + fee);
			// `net >= 0` and `fee >= 0`, so `gross >= 0` — the truncation
			// is a non-negative Int that converts cleanly to Nat.
			Int.abs(Float.toInt(gross));
		};

		/// Build a `Price` from a provider net payout and the current fee.
		public func priceFromNet(net : Types.CyclesAmount, fee : Types.NetworkFee) : Types.Price = {
			net_cycles = net;
			gross_cycles = grossFromNet(net, fee);
		};

		// --- vetting registry ---

		public func vet(p : Principal) = Map.add(vetted, Principal.compare, p, ());

		public func unvet(p : Principal) = Map.remove(vetted, Principal.compare, p);

		public func isVetted(p : Principal) : Bool = switch (Map.get(vetted, Principal.compare, p)) {
			case (?_) true;
			case null false;
		};

		public func vettedProviders() : [Principal] = Iter.toArray(Map.keys(vetted));

		// --- keys ---

		/// Flattened price key `"[provider,]type[,dc]"`. The provider
		/// prefix and dc suffix are present only when supplied, so the
		/// bare-`type` default and the provider-wide / provider+dc rows
		/// all share one keyspace.
		public func key(nodeType : Types.NodeType, dc : ?Types.DatacenterId, provider : ?Principal) : Text {
			let base = switch (provider) {
				case (?p) Principal.toText(p) # "," # typeText(nodeType);
				case null typeText(nodeType);
			};
			switch (dc) {
				case (?d) base # "," # d;
				case null base;
			};
		};

		// --- writes ---

		/// Upsert a price row for `(provider?, nodeType, dc?)` from a
		/// **daily** net payout, computing gross with the fee current at
		/// call time. A `null` provider is a global default; a `null` dc
		/// applies to any datacenter. Rejects a zero net.
		public func setPrice(
			nodeType : Types.NodeType,
			dc : ?Types.DatacenterId,
			provider : ?Principal,
			net : Types.CyclesAmount,
			now : Types.Timestamp
		) : Types.Result<Types.PriceEntry> {
			if (net == 0) {
				return #err(#BadRequest("net price must be greater than zero"));
			};
			let entry : Types.PriceEntry = {
				node_type = nodeType;
				dc;
				provider;
				price = priceFromNet(net, currentFee());
				updated_at = now;
			};
			Map.add(store, Text.compare, key(nodeType, dc, provider), entry);
			#ok(entry);
		};

		/// Remove the price row for `(provider?, nodeType, dc?)`. Idempotent.
		public func clearPrice(
			nodeType : Types.NodeType,
			dc : ?Types.DatacenterId,
			provider : ?Principal
		) = Map.remove(store, Text.compare, key(nodeType, dc, provider));

		public func getPrice(
			nodeType : Types.NodeType,
			dc : ?Types.DatacenterId,
			provider : ?Principal
		) : ?Types.PriceEntry = Map.get(store, Text.compare, key(nodeType, dc, provider));

		/// Walk the price table from most to least specific:
		/// `provider,type,dc` → `provider,type` → `type`.
		public func resolve(
			nodeType : Types.NodeType,
			dc : ?Types.DatacenterId,
			provider : Principal
		) : ?Types.PriceEntry {
			switch (getPrice(nodeType, dc, ?provider)) {
				case (?entry) return ?entry;
				case null ();
			};
			switch (getPrice(nodeType, null, ?provider)) {
				case (?entry) return ?entry;
				case null ();
			};
			getPrice(nodeType, null, null);
		};

		// --- reads ---

		/// The rows owned by `provider` (its provider-wide + per-dc rows;
		/// excludes the global defaults).
		public func listByProvider(provider : Principal) : [Types.PriceEntry] {
			let out = List.empty<Types.PriceEntry>();
			for (entry in Map.values(store)) {
				switch (entry.provider) {
					case (?p) if (Principal.equal(p, provider)) { List.add(out, entry) };
					case null ();
				};
			};
			List.toArray(out);
		};

		/// The whole marketplace as public read rows (`key` + `entry`),
		/// in key order.
		public func listAll() : [Types.MarketplaceEntry] {
			let out = List.empty<Types.MarketplaceEntry>();
			for ((k, entry) in Map.entries(store)) {
				List.add(out, { key = k; entry });
			};
			List.toArray(out);
		};
	};
};
