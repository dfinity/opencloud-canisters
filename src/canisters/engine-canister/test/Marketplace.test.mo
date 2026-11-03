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

Debug.print("MARKETPLACE RULES OK");
