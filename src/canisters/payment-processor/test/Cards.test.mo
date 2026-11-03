/// Pins the card handles: one per (payer, payment method), minted on first
/// sight as `card-<n>`, stable after, never shared between payers; what a
/// handle and a payment method id look like; and the decline ladder that
/// tells the payer what to do after a refused charge. Driven by
/// `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import Cards "../src/Cards";
import Declines "../src/Declines";
import Types "../src/Types";

var next = 1;
let service = Cards.Service(Map.empty<Types.CardHandle, Types.CardRecord>(), Map.empty<Text, Types.CardHandle>(), func() = next, func() { next += 1 });

let alice = Principal.fromText("aaaaa-aa");
let bob = Principal.fromText("2vxsx-fae");

do {
	let a1 = service.handleFor(alice, "cus_a", "pm_1", 0);
	assert a1 == "card-1";
	// Seen again: the same handle.
	assert service.handleFor(alice, "cus_a", "pm_1", 5) == "card-1";
	let a2 = service.handleFor(alice, "cus_a", "pm_2", 0);
	assert a2 == "card-2";
	// Another payer's method, even the same id, is a handle of its own.
	let b1 = service.handleFor(bob, "cus_b", "pm_1", 0);
	assert b1 == "card-3";
	assert service.size() == 3;
	let ?record = service.get("card-1") else Runtime.trap("card-1");
	assert record.payer == alice and record.customer == "cus_a" and record.payment_method == "pm_1";
	// An import that moved the payer to another customer moves the handle.
	assert service.handleFor(alice, "cus_a2", "pm_1", 9) == "card-1";
	let ?moved = service.get("card-1") else Runtime.trap("card-1");
	assert moved.customer == "cus_a2";
	assert service.get("card-9") == null;
};

assert Cards.isHandle("card-1") and Cards.isHandle("card-123456");
assert not Cards.isHandle("card-") and not Cards.isHandle("card-x") and not Cards.isHandle("pm_1") and not Cards.isHandle("card-1a");
assert Cards.isPaymentMethodId("pm_1Abc") and Cards.isPaymentMethodId("card_1Xyz");
assert not Cards.isPaymentMethodId("cus_1") and not Cards.isPaymentMethodId("pm_1 2") and not Cards.isPaymentMethodId("");

// The decline ladder, as the backend's: a hard decline or "do not try
// again" wants another card; authentication wants the payer on the page;
// anything else, another day.
assert Declines.nextStep("insufficient_funds", null) == #retryLater;
assert Declines.nextStep("insufficient_funds", ?"do_not_try_again") == #updateCard;
assert Declines.nextStep("stolen_card", null) == #updateCard;
assert Declines.nextStep("expired_card", null) == #updateCard;
assert Declines.nextStep("authentication_required", null) == #confirmPayment;
// What a `pay` answers when the saved card is not the customer's any more,
// is gone, or is of a kind an off-session charge does not take: another card,
// not another day. No read of the card precedes a charge, so these are how
// the payer hears of it.
assert Declines.nextStep("missing", null) == #updateCard;
assert Declines.nextStep("resource_missing", null) == #updateCard;
assert Declines.nextStep("payment_method_unsupported_type", null) == #updateCard;
assert Declines.needsAuthentication("requires_action") and not Declines.needsAuthentication("card_declined");
assert Declines.decline("generic_decline", null) == {
	code = "generic_decline";
	next_step = #retryLater;
};

Debug.print("PAYMENT PROCESSOR CARDS OK");
