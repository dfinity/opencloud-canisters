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
/// A provider may also price its nodes for one customer, the owner of the
/// engine they join, in a second store keyed `"customer,provider,type[,dc]"`:
/// apart from the first because its readers walk the chain above over
/// `listAll` as the price anyone pays. Both stores are public.
/// `quote` prices a node for its customer: the customer's price with the
/// public price's network fee on top, where it is below the public price —
/// so a provider can discount its own share, down to giving it away, but
/// never the protocol's, and never raise its price for one customer.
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
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Payments "./Payments";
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

	// --- row bounds ---
	//
	// Both stores are read whole by a public query (`listMarketplacePrices`,
	// `listCustomerPrices`), whose reply the IC caps at 2 MiB, so every row
	// has a bounded size and the stores a bounded count. As Candid, a public
	// row is at most ~200 bytes: a key of 63 (provider text) + 1 + 7 (type)
	// + 1 + 32 (dc) bytes, then the entry's dc again (34), its provider
	// (32), type (1), timestamp (8) and two nats of at most 2 * 10^15
	// (8 + 8). A customer row is at most ~115 bytes: two principals (31
	// each), dc (34), type (1), timestamp (8), a nat (8). So 4,096 public
	// rows answer in ~820 KB and 4,096 customer rows in ~470 KB, both well
	// inside the limit. On mainnet (11-17) the most rows any provider owns
	// is 8, the defaults 12, and each provider has one customer price.

	/// The longest datacenter id a price takes. The registry's run to nine
	/// characters (`br-sp-001`; `zh2`).
	public let MAX_DC_BYTES : Nat = 32;

	/// The largest daily net payout a price takes: 1,000 T cycles, some 40
	/// times the dearest node type's price on mainnet.
	public let MAX_NET_CYCLES : Nat = 1_000_000_000_000_000;

	/// Public price rows one provider may own; the global defaults count as
	/// one more owner. Every node type in 20 datacenters plus the
	/// provider-wide rows is 126.
	public let MAX_PROVIDER_PRICES : Nat = 128;

	/// Customer price rows one provider may own.
	public let MAX_PROVIDER_CUSTOMER_PRICES : Nat = 128;

	/// Public price rows in all: the reply bound above, whatever the number
	/// of vetted providers.
	public let MAX_PRICES : Nat = 4_096;

	/// Customer price rows in all, for the same reason.
	public let MAX_CUSTOMER_PRICES : Nat = 4_096;

	/// Why a price's `dc` is refused, or `null` when it is a plausible
	/// registry datacenter id: 1 to `MAX_DC_BYTES` letters, digits, `-` or
	/// `_`. No `,`, which separates the parts of a key.
	public func dcRefusal(dc : ?Types.DatacenterId) : ?Text {
		let ?d = dc else return null;
		let bytes = Text.encodeUtf8(d).size();
		if (bytes == 0 or bytes > MAX_DC_BYTES) {
			return ?("a datacenter id has 1 to " # Nat.toText(MAX_DC_BYTES) # " characters");
		};
		for (c in d.chars()) {
			let ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
			if (not ok) {
				return ?"a datacenter id holds only letters, digits, '-' and '_'";
			};
		};
		null;
	};

	/// Why a new row is refused, or `null`: its table already holds
	/// `tableCap` rows (`rows`), or its owner `ownerCap` (`owned`).
	public func capRefusal(rows : Nat, owned : Nat, tableCap : Nat, ownerCap : Nat, what : Text) : ?Text {
		if (rows >= tableCap) {
			?("the " # what # " table holds " # Nat.toText(tableCap) # " rows, its most");
		} else if (owned >= ownerCap) {
			?("a provider owns at most " # Nat.toText(ownerCap) # " " # what # " rows");
		} else null;
	};

	/// Why a daily net payout is refused, or `null`.
	func netRefusal(net : Types.CyclesAmount) : ?Text {
		if (net > MAX_NET_CYCLES) {
			?("a daily net price is at most " # Nat.toText(MAX_NET_CYCLES) # " cycles");
		} else null;
	};

	/// The whole marketplace: one flat map keyed by the flattened
	/// composite `"[provider,]type[,dc]"`.
	public type Prices = Map.Map<Text, Types.PriceEntry>;

	/// Every customer price, keyed `"customer,provider,type[,dc]"`.
	public type CustomerPrices = Map.Map<Text, Types.CustomerPriceEntry>;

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
		customerStore : CustomerPrices,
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

		// --- bounds ---

		func rowRefusal(dc : ?Types.DatacenterId, net : Types.CyclesAmount) : ?Text {
			switch (dcRefusal(dc)) {
				case (?why) ?why;
				case null netRefusal(net);
			};
		};

		/// The public rows `provider` owns; `null` counts the global defaults.
		func ownedPrices(provider : ?Principal) : Nat {
			var n = 0;
			for (entry in Map.values(store)) {
				if (entry.provider == provider) n += 1;
			};
			n;
		};

		func ownedCustomerPrices(provider : Principal) : Nat {
			var n = 0;
			for (entry in Map.values(customerStore)) {
				if (Principal.equal(entry.provider, provider)) n += 1;
			};
			n;
		};

		// --- writes ---

		/// Upsert a price row for `(provider?, nodeType, dc?)` from a
		/// **daily** net payout, computing gross with the fee current at
		/// call time. A `null` provider is a global default; a `null` dc
		/// applies to any datacenter. Rejects a zero net, a `dc` or net out
		/// of bounds, and a new row past its owner's or the table's cap.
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
			switch (rowRefusal(dc, net)) {
				case (?why) return #err(#BadRequest(why));
				case null ();
			};
			let k = key(nodeType, dc, provider);
			// An update of a row it has is never refused: the caps bound rows.
			if (not Map.containsKey(store, Text.compare, k)) {
				switch (capRefusal(Map.size(store), ownedPrices(provider), MAX_PRICES, MAX_PROVIDER_PRICES, "price")) {
					case (?why) return #err(#BadRequest(why));
					case null ();
				};
			};
			let entry : Types.PriceEntry = {
				node_type = nodeType;
				dc;
				provider;
				price = priceFromNet(net, currentFee());
				updated_at = now;
			};
			Map.add(store, Text.compare, k, entry);
			#ok(entry);
		};

		/// Remove every public and customer price row `provider` owns, so an
		/// admin needs none of their keys. Answers how many went.
		public func clearProvider(provider : Principal) : Nat {
			let priceKeys = List.empty<Text>();
			for ((k, entry) in Map.entries(store)) {
				if (entry.provider == ?provider) List.add(priceKeys, k);
			};
			let customerKeys = List.empty<Text>();
			for ((k, entry) in Map.entries(customerStore)) {
				if (Principal.equal(entry.provider, provider)) List.add(customerKeys, k);
			};
			for (k in List.values(priceKeys)) Map.remove(store, Text.compare, k);
			for (k in List.values(customerKeys)) Map.remove(customerStore, Text.compare, k);
			List.size(priceKeys) + List.size(customerKeys);
		};

		/// Remove the price row for `(provider?, nodeType, dc?)`. Idempotent.
		/// Takes any `dc`, so a row stored before the bounds can still go.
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

		// --- customer prices ---

		func customerKey(customer : Principal, provider : Principal, nodeType : Types.NodeType, dc : ?Types.DatacenterId) : Text {
			Principal.toText(customer) # "," # key(nodeType, dc, ?provider);
		};

		/// Upsert `provider`'s **daily** net payout for `customer`'s nodes of
		/// `nodeType` (in `dc`, or in any of its datacenters). Zero gives them
		/// away. Refused for a type that pays its provider nothing
		/// ([Payments.paysProvider]): its whole price is the burn, not the
		/// provider's to lower. Bounded as `setPrice` is.
		public func setCustomerPrice(
			customer : Principal,
			provider : Principal,
			nodeType : Types.NodeType,
			dc : ?Types.DatacenterId,
			net : Types.CyclesAmount,
			now : Types.Timestamp
		) : Types.Result<Types.CustomerPriceEntry> {
			if (not Payments.paysProvider(nodeType)) {
				return #err(#BadRequest(typeText(nodeType) # " nodes pay their provider nothing, so they take no customer price"));
			};
			switch (rowRefusal(dc, net)) {
				case (?why) return #err(#BadRequest(why));
				case null ();
			};
			let k = customerKey(customer, provider, nodeType, dc);
			if (not Map.containsKey(customerStore, Text.compare, k)) {
				switch (capRefusal(Map.size(customerStore), ownedCustomerPrices(provider), MAX_CUSTOMER_PRICES, MAX_PROVIDER_CUSTOMER_PRICES, "customer price")) {
					case (?why) return #err(#BadRequest(why));
					case null ();
				};
			};
			let entry : Types.CustomerPriceEntry = {
				customer;
				provider;
				node_type = nodeType;
				dc;
				net_cycles = net;
				updated_at = now;
			};
			Map.add(customerStore, Text.compare, k, entry);
			#ok(entry);
		};

		/// Remove a customer price. Idempotent.
		public func clearCustomerPrice(
			customer : Principal,
			provider : Principal,
			nodeType : Types.NodeType,
			dc : ?Types.DatacenterId
		) = Map.remove(customerStore, Text.compare, customerKey(customer, provider, nodeType, dc));

		/// `customer`'s price from `provider`, most specific first:
		/// `customer,provider,type,dc` → `customer,provider,type`.
		func resolveCustomer(
			customer : Principal,
			provider : Principal,
			nodeType : Types.NodeType,
			dc : ?Types.DatacenterId
		) : ?Types.CustomerPriceEntry {
			switch (Map.get(customerStore, Text.compare, customerKey(customer, provider, nodeType, dc))) {
				case (?entry) ?entry;
				case null Map.get(customerStore, Text.compare, customerKey(customer, provider, nodeType, null));
			};
		};

		/// What a node of `provider`'s costs `customer` a day: its public
		/// price ([resolve]), or the customer's own price below it with the
		/// public price's fee share on top. `null` with no public price.
		public func quote(
			nodeType : Types.NodeType,
			dc : ?Types.DatacenterId,
			provider : Principal,
			customer : Principal
		) : ?Types.Price {
			let ?listed = resolve(nodeType, dc, provider) else return null;
			switch (resolveCustomer(customer, provider, nodeType, dc)) {
				case (?deal) if (deal.net_cycles < listed.price.net_cycles) {
					let { net_cycles = net; gross_cycles = gross } = listed.price;
					let feeShare : Nat = if (gross > net) gross - net else 0;
					return ?{
						net_cycles = deal.net_cycles;
						gross_cycles = deal.net_cycles + feeShare;
					};
				};
				case null ();
			};
			?listed.price;
		};

		/// Every customer price, in key order.
		public func listCustomerPrices() : [Types.CustomerPriceEntry] = Iter.toArray(Map.values(customerStore));
	};
};
