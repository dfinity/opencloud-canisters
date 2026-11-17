/// Pins how a node is priced for its customer, the owner of the engine it
/// joins (`Marketplace.quote`): at the provider's public price, or at the
/// provider's price for that customer where it is lower, the public price's
/// network fee kept on top — so a node given away still pays the fee. A
/// customer price never raises a price, prices nothing the public table does
/// not, and is refused for the types that pay their provider nothing. Driven
/// by the backend integration test `engine_canister_marketplace_rules_tests`
/// through `moc -r`; not part of the canister build.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import Marketplace "../src/Marketplace";
import Types "../src/Types";

let provider = Principal.fromBlob("\02\01");
let other = Principal.fromBlob("\02\02");
let customer = Principal.fromBlob("\03\01");
let stranger = Principal.fromBlob("\03\02");

var fee : Types.NetworkFee = 0.25;
let market = Marketplace.Service(
	Map.empty<Text, Types.PriceEntry>(),
	Map.empty<Text, Types.CustomerPriceEntry>(),
	Map.empty<Principal, ()>(),
	func() : Types.NetworkFee = fee
);

func price(net : Nat, gross : Nat) : ?Types.Price = ?{
	net_cycles = net;
	gross_cycles = gross;
};

func set(r : Types.Result<Types.CustomerPriceEntry>) {
	switch (r) {
		case (#ok _) ();
		case (#err _) Runtime.trap("a customer price was refused");
	};
};

// The public table: a default, the provider's own price, and its price in
// one datacenter.
ignore market.setPrice(#type4_2, null, null, 100, 0);
ignore market.setPrice(#type4_2, null, ?provider, 200, 0);
ignore market.setPrice(#type4_2, ?"zh1", ?provider, 300, 0);

// No customer price: the public chain, as `resolve` walks it.
assert market.quote(#type4_2, ?"zh1", provider, customer) == price(300, 375);
assert market.quote(#type4_2, ?"ge1", provider, customer) == price(200, 250);
assert market.quote(#type4_2, null, other, customer) == price(100, 125);
assert market.quote(#type4_3, null, provider, customer) == null;

// A provider-wide price for the customer, in every datacenter: the
// customer's net, with the fee share of the public price it replaces.
set(market.setCustomerPrice(customer, provider, #type4_2, null, 50, 1));
assert market.quote(#type4_2, ?"ge1", provider, customer) == price(50, 100);
assert market.quote(#type4_2, ?"zh1", provider, customer) == price(50, 125);
// Only for that customer, and only for that provider's nodes.
assert market.quote(#type4_2, ?"zh1", provider, stranger) == price(300, 375);
assert market.quote(#type4_2, null, other, customer) == price(100, 125);

// A datacenter's price for the customer wins over the provider-wide one;
// zero gives the node away, and the fee is still paid.
set(market.setCustomerPrice(customer, provider, #type4_2, ?"zh1", 0, 2));
assert market.quote(#type4_2, ?"zh1", provider, customer) == price(0, 75);
assert market.quote(#type4_2, ?"ge1", provider, customer) == price(50, 100);

// A customer price is a discount or nothing: at or above the public price,
// the public price stands.
set(market.setCustomerPrice(customer, other, #type4_2, null, 100, 3));
assert market.quote(#type4_2, null, other, customer) == price(100, 125);
set(market.setCustomerPrice(customer, other, #type4_2, null, 150, 4));
assert market.quote(#type4_2, null, other, customer) == price(100, 125);
set(market.setCustomerPrice(customer, other, #type4_2, null, 0, 5));
assert market.quote(#type4_2, null, other, customer) == price(0, 25);

// The fee is the one the public price was stored with, not today's.
fee := 0.5;
assert market.quote(#type4_2, null, other, customer) == price(0, 25);
fee := 0.25;

// Nothing to discount where the public table prices nothing.
set(market.setCustomerPrice(customer, provider, #type4_3, null, 10, 6));
assert market.quote(#type4_3, null, provider, customer) == null;

// The types that pay their provider nothing take no customer price: their
// whole price is the burn.
switch (market.setCustomerPrice(customer, provider, #type4_5, null, 0, 7)) {
	case (#err(#BadRequest _)) ();
	case _ Runtime.trap("a dense node took a customer price");
};
switch (market.setCustomerPrice(customer, provider, #type4, null, 0, 7)) {
	case (#err(#BadRequest _)) ();
	case _ Runtime.trap("a plain type4 node took a customer price");
};

// Every row reads back; a cleared one falls back to the next.
assert market.listCustomerPrices().size() == 4;
market.clearCustomerPrice(customer, provider, #type4_2, ?"zh1");
assert market.quote(#type4_2, ?"zh1", provider, customer) == price(50, 125);
market.clearCustomerPrice(customer, provider, #type4_2, null);
assert market.quote(#type4_2, ?"zh1", provider, customer) == price(300, 375);
assert market.listCustomerPrices().size() == 2;
// The public table never shows a customer price.
assert market.listAll().size() == 3;

// --- row bounds ---

func refused<T>(r : Types.Result<T>, what : Text) {
	switch (r) {
		case (#err(#BadRequest _)) ();
		case _ Runtime.trap(what # " was taken");
	};
};

// A datacenter id is a registry one: 1 to 32 letters, digits, '-' or '_'.
assert Marketplace.dcRefusal(null) == null;
assert Marketplace.dcRefusal(?"zh2") == null;
assert Marketplace.dcRefusal(?"br-sp-001") == null;
assert Marketplace.dcRefusal(?"dc_main") == null;
assert Marketplace.dcRefusal(?"abcdefghijklmnopqrstuvwxyz012345") == null;
assert Marketplace.dcRefusal(?"abcdefghijklmnopqrstuvwxyz0123456") != null;
assert Marketplace.dcRefusal(?"") != null;
assert Marketplace.dcRefusal(?"zh2,x") != null;
assert Marketplace.dcRefusal(?"zh 2") != null;
assert Marketplace.dcRefusal(?"zh2.") != null;
assert Marketplace.dcRefusal(?"zé") != null;

// Every write path holds to it, and to the net bound, storing nothing.
let bounded = Marketplace.Service(
	Map.empty<Text, Types.PriceEntry>(),
	Map.empty<Text, Types.CustomerPriceEntry>(),
	Map.empty<Principal, ()>(),
	func() : Types.NetworkFee = 0.25
);
let longDc = "abcdefghijklmnopqrstuvwxyz0123456";
refused(bounded.setPrice(#type4_2, ?longDc, ?provider, 100, 0), "a 33-character dc");
refused(bounded.setPrice(#type4_2, ?"zh1,zh2", null, 100, 0), "a dc with a comma");
refused(bounded.setPrice(#type4_2, ?"zh1", ?provider, Marketplace.MAX_NET_CYCLES + 1, 0), "a net past the bound");
refused(bounded.setCustomerPrice(customer, provider, #type4_2, ?longDc, 0, 0), "a customer price's long dc");
refused(bounded.setCustomerPrice(customer, provider, #type4_2, null, Marketplace.MAX_NET_CYCLES + 1, 0), "a customer price's net past the bound");
assert bounded.listAll().size() == 0;
assert bounded.listCustomerPrices().size() == 0;
switch (bounded.setPrice(#type4_2, ?"zh1", ?provider, Marketplace.MAX_NET_CYCLES, 0)) {
	case (#ok _) ();
	case (#err _) Runtime.trap("a net at the bound was refused");
};

// A provider owns at most MAX_PROVIDER_PRICES public rows: one more is
// refused and changes nothing, an update of one it has still goes through,
// and other owners are not held to its count.
func dcOf(i : Nat) : Text = "dc-" # Nat.toText(i);
for (i in Nat.range(1, Marketplace.MAX_PROVIDER_PRICES)) {
	switch (bounded.setPrice(#type4_2, ?dcOf(i), ?provider, 100, 0)) {
		case (#ok _) ();
		case (#err _) Runtime.trap("a row under the provider cap was refused");
	};
};
assert bounded.listByProvider(provider).size() == Marketplace.MAX_PROVIDER_PRICES;
let before = bounded.listAll();
refused(bounded.setPrice(#type4_3, null, ?provider, 100, 0), "a row past the provider cap");
assert bounded.listAll() == before;
switch (bounded.setPrice(#type4_2, ?dcOf(1), ?provider, 200, 1)) {
	case (#ok e) assert e.price.net_cycles == 200;
	case (#err _) Runtime.trap("an update at the provider cap was refused");
};
switch (bounded.setPrice(#type4_2, null, ?other, 100, 0)) {
	case (#ok _) ();
	case (#err _) Runtime.trap("another provider was held to the first one's cap");
};

// The same for customer prices.
for (i in Nat.range(0, Marketplace.MAX_PROVIDER_CUSTOMER_PRICES)) {
	set(bounded.setCustomerPrice(Principal.fromBlob(Text.encodeUtf8("c" # Nat.toText(i))), provider, #type4_2, null, 0, 0));
};
refused(bounded.setCustomerPrice(stranger, provider, #type4_2, null, 0, 0), "a customer row past the provider cap");
assert bounded.listCustomerPrices().size() == Marketplace.MAX_PROVIDER_CUSTOMER_PRICES;
set(bounded.setCustomerPrice(Principal.fromBlob(Text.encodeUtf8("c0")), provider, #type4_2, null, 5, 1));
set(bounded.setCustomerPrice(stranger, other, #type4_2, null, 0, 0));

// Clearing a provider drops every row it owns, public and customer, and no
// one else's; it then has room again.
assert bounded.clearProvider(provider) == Marketplace.MAX_PROVIDER_PRICES + Marketplace.MAX_PROVIDER_CUSTOMER_PRICES;
assert bounded.listByProvider(provider).size() == 0;
assert bounded.listByProvider(other).size() == 1;
assert bounded.listCustomerPrices().size() == 1;
assert bounded.clearProvider(provider) == 0;
switch (bounded.setPrice(#type4_3, null, ?provider, 100, 0)) {
	case (#ok _) ();
	case (#err _) Runtime.trap("a cleared provider had no room");
};

// Each table as a whole stops at its cap, whoever owns the rows: the
// count the reply bound is worked out from.
assert Marketplace.capRefusal(Marketplace.MAX_PRICES - 1, 0, Marketplace.MAX_PRICES, Marketplace.MAX_PROVIDER_PRICES, "price") == null;
assert Marketplace.capRefusal(Marketplace.MAX_PRICES, 0, Marketplace.MAX_PRICES, Marketplace.MAX_PROVIDER_PRICES, "price") != null;
assert Marketplace.capRefusal(0, Marketplace.MAX_PROVIDER_PRICES - 1, Marketplace.MAX_PRICES, Marketplace.MAX_PROVIDER_PRICES, "price") == null;
assert Marketplace.capRefusal(0, Marketplace.MAX_PROVIDER_PRICES, Marketplace.MAX_PRICES, Marketplace.MAX_PROVIDER_PRICES, "price") != null;
// Through the write paths: tables one row short of their caps, spread over
// many owners, take one more row, then refuse the next from a provider
// with room of its own, storing nothing, while an existing row still
// updates. Filled straight into the maps: a row at a time through
// `setPrice` counts its owner's rows, which the interpreter is too slow
// for 4,096 times over.
let fullPrices = Map.empty<Text, Types.PriceEntry>();
let fullCustomers = Map.empty<Text, Types.CustomerPriceEntry>();
let atCap = Marketplace.Service(fullPrices, fullCustomers, Map.empty<Principal, ()>(), func() : Types.NetworkFee = 0.25);
for (n in Nat.range(1, Marketplace.MAX_PRICES)) {
	let owner = Principal.fromBlob(Text.encodeUtf8("p" # Nat.toText(n / 64)));
	let dc = ?dcOf(n % 64);
	Map.add(
		fullPrices,
		Text.compare,
		atCap.key(#type4_2, dc, ?owner),
		(
			{
				node_type = #type4_2;
				dc;
				provider = ?owner;
				price = { net_cycles = 100; gross_cycles = 125 };
				updated_at = 0;
			} : Types.PriceEntry
		)
	);
};
for (n in Nat.range(1, Marketplace.MAX_CUSTOMER_PRICES)) {
	let owner = Principal.fromBlob(Text.encodeUtf8("p" # Nat.toText(n / 64)));
	let buyer = Principal.fromBlob(Text.encodeUtf8("c" # Nat.toText(n % 64)));
	Map.add(
		fullCustomers,
		Text.compare,
		Principal.toText(buyer) # "," # atCap.key(#type4_2, null, ?owner),
		(
			{
				customer = buyer;
				provider = owner;
				node_type = #type4_2;
				dc = null;
				net_cycles = 0;
				updated_at = 0;
			} : Types.CustomerPriceEntry
		)
	);
};
assert atCap.listCustomerPrices().size() + 1 == Marketplace.MAX_CUSTOMER_PRICES;
switch (atCap.setPrice(#type4_2, null, ?provider, 100, 0)) {
	case (#ok _) ();
	case (#err _) Runtime.trap("the last row under the table cap was refused");
};
set(atCap.setCustomerPrice(customer, provider, #type4_2, null, 0, 0));
assert atCap.listAll().size() == Marketplace.MAX_PRICES;
assert atCap.listCustomerPrices().size() == Marketplace.MAX_CUSTOMER_PRICES;
let atCapBefore = atCap.listAll();
let atCapCustomersBefore = atCap.listCustomerPrices();
refused(atCap.setPrice(#type4_2, ?"zh1", ?other, 100, 0), "a row past the price table cap");
refused(atCap.setPrice(#type4_2, null, null, 100, 0), "a default past the price table cap");
refused(atCap.setCustomerPrice(stranger, other, #type4_2, null, 0, 0), "a row past the customer table cap");
assert atCap.listAll() == atCapBefore;
assert atCap.listCustomerPrices() == atCapCustomersBefore;
switch (atCap.setPrice(#type4_2, null, ?provider, 300, 1)) {
	case (#ok e) assert e.price.net_cycles == 300;
	case (#err _) Runtime.trap("an update at the table cap was refused");
};
set(atCap.setCustomerPrice(customer, provider, #type4_2, null, 7, 1));

// The owner caps leave room for many providers under the table caps.
assert Marketplace.MAX_PRICES >= 32 * Marketplace.MAX_PROVIDER_PRICES;
assert Marketplace.MAX_CUSTOMER_PRICES >= 32 * Marketplace.MAX_PROVIDER_CUSTOMER_PRICES;

Debug.print("MARKETPLACE RULES OK");
