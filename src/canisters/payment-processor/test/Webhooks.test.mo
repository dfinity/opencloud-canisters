/// Pins what a delivery is and whether it is this processor's at all. Processors
/// may share one Stripe account with each other and with the backend, whose
/// every endpoint receives every event: a session or an invoice is this
/// processor's only when stamped with its id and naming an order it holds; a
/// refund or a dispute only when its payment intent is one it learnt (or is
/// stamped as its own). Also the double top-up guard's reading rule: a
/// reading shows a delivery only when taken after it. Driven by
/// `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Runtime "mo:core/Runtime";

import EngineCanister "../src/EngineCanister";
import Json "../src/Json";
import Webhooks "../src/Webhooks";

func parse(text : Text) : Json.Value {
	switch (Json.parse(text)) {
		case (?v) v;
		case null Runtime.trap("could not parse: " # text);
	};
};

func held(id : Text) : Bool = id == "order-ours";
func known(pi : Text) : Bool = pi == "pi_ours";

func event(eventType : Text, obj : Text) : Json.Value = parse("{\"id\":\"evt_1\",\"object\":\"event\",\"type\":\"" # eventType # "\",\"data\":{\"object\":" # obj # "}}");

let ourSession = "{\"id\":\"cs_1\",\"object\":\"checkout.session\",\"metadata\":{\"processor\":\"dfinity\",\"order_id\":\"order-ours\"}}";
let otherProcessor = "{\"id\":\"cs_2\",\"object\":\"checkout.session\",\"metadata\":{\"processor\":\"acme\",\"order_id\":\"order-ours\"}}";
let backendOwn = "{\"id\":\"cs_3\",\"object\":\"checkout.session\",\"metadata\":{\"order_id\":\"order-ours\",\"kind\":\"purchase\"}}";
let unknownOrder = "{\"id\":\"cs_4\",\"object\":\"checkout.session\",\"metadata\":{\"processor\":\"dfinity\",\"order_id\":\"order-other\"}}";

// Sessions and invoices: stamped as ours and naming an order we hold.
assert Webhooks.mentionsOurs(event("checkout.session.completed", ourSession), #sessionCompleted, "dfinity", held, known);
assert not Webhooks.mentionsOurs(event("checkout.session.completed", otherProcessor), #sessionCompleted, "dfinity", held, known);
assert not Webhooks.mentionsOurs(event("checkout.session.completed", backendOwn), #sessionCompleted, "dfinity", held, known);
assert not Webhooks.mentionsOurs(event("checkout.session.completed", unknownOrder), #sessionCompleted, "dfinity", held, known);
// The same object is the other processor's to act on, not ours.
assert Webhooks.mentionsOurs(event("checkout.session.completed", otherProcessor), #sessionCompleted, "acme", held, known);
assert Webhooks.mentionsOurs(event("invoice.paid", "{\"id\":\"in_1\",\"metadata\":{\"processor\":\"dfinity\",\"order_id\":\"order-ours\"}}"), #invoicePaid, "dfinity", held, known);
assert not Webhooks.mentionsOurs(event("invoice.paid", "{\"id\":\"in_2\",\"metadata\":{}}"), #invoicePaid, "dfinity", held, known);

// Refunds and disputes: by the payment intent we learnt, or our stamp.
assert Webhooks.mentionsOurs(event("charge.refunded", "{\"id\":\"ch_1\",\"payment_intent\":\"pi_ours\",\"metadata\":{}}"), #chargeRefunded, "dfinity", held, known);
assert Webhooks.mentionsOurs(event("charge.refunded", "{\"id\":\"ch_2\",\"payment_intent\":\"pi_new\",\"metadata\":{\"processor\":\"dfinity\",\"order_id\":\"order-ours\"}}"), #chargeRefunded, "dfinity", held, known);
assert not Webhooks.mentionsOurs(event("charge.refunded", "{\"id\":\"ch_3\",\"payment_intent\":\"pi_other\",\"metadata\":{\"processor\":\"acme\",\"order_id\":\"order-ours\"}}"), #chargeRefunded, "dfinity", held, known);
assert Webhooks.mentionsOurs(event("charge.dispute.created", "{\"id\":\"dp_1\",\"payment_intent\":\"pi_ours\"}"), #disputeCreated, "dfinity", held, known);
assert Webhooks.mentionsOurs(event("charge.dispute.created", "{\"id\":\"dp_2\",\"payment_intent\":{\"id\":\"pi_x\",\"metadata\":{\"processor\":\"dfinity\",\"order_id\":\"order-ours\"}}}"), #disputeCreated, "dfinity", held, known);
assert not Webhooks.mentionsOurs(event("charge.dispute.created", "{\"id\":\"dp_3\",\"payment_intent\":\"pi_other\"}"), #disputeCreated, "dfinity", held, known);
assert not Webhooks.mentionsOurs(parse("{\"id\":\"evt_2\",\"type\":\"charge.refunded\"}"), #chargeRefunded, "dfinity", held, known);

// The events read, and the envelope.
assert Webhooks.classify("checkout.session.completed") == ?#sessionCompleted;
assert Webhooks.classify("invoice.payment_failed") == ?#invoicePaymentFailed;
assert Webhooks.classify("customer.updated") == null;
switch (Webhooks.envelope(event("invoice.paid", "{\"id\":\"in_1\",\"object\":\"invoice\"}"))) {
	case (?e) assert e.id == "evt_1" and e.event_type == "invoice.paid" and e.object_id == "in_1" and e.object_type == ?"invoice";
	case null assert false;
};
assert Webhooks.envelope(parse("{\"id\":\"x_1\",\"type\":\"invoice.paid\",\"data\":{\"object\":{\"id\":\"in_1\"}}}")) == null;

// The double top-up guard: nothing delivered, any reading does; delivered,
// only a reading taken after it, and never one with no time on it.
assert EngineCanister.readingShows(null, null);
assert EngineCanister.readingShows(?5, null);
assert EngineCanister.readingShows(?11, ?10);
assert not EngineCanister.readingShows(?10, ?10);
assert not EngineCanister.readingShows(?9, ?10);
assert not EngineCanister.readingShows(null, ?10);

Debug.print("PAYMENT PROCESSOR WEBHOOKS OK");
