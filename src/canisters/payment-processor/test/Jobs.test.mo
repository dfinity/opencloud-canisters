/// Pins the job queue: which jobs are kept until they succeed, which order a
/// job works on (what a job given up leaves for a person), how a retry backs
/// off and when a job is given up. Driven by `payment_processor_rules_tests`
/// through `moc -r`.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Runtime "mo:core/Runtime";

import Jobs "../src/Jobs";
import Journal "../src/Journal";

var nextId = 1;
let queue = Jobs.Service(Map.empty<Nat, Jobs.Job>(), func() = nextId, func() { nextId += 1 });

let confirm : Jobs.Kind = #confirmEvent({
	event_id = "evt_1";
	event_type = "invoice.paid";
	object_id = "in_1";
	handled = #invoicePaid;
});
let transfer : Jobs.Kind = #transfer({ intent_id = 1 });
let collect : Jobs.Kind = #collectInvoice({ order_id = "order-1" });

// A delivery's confirmation is kept until it succeeds; nothing else is.
assert Jobs.isDurable(confirm) and not Jobs.isDurable(transfer) and not Jobs.isDurable(collect);

// The order each job works on.
assert Jobs.orderOf(collect) == ?"order-1";
assert Jobs.orderOf(#voidInvoice({ order_id = "order-2" })) == ?"order-2";
assert Jobs.orderOf(#fundOrder({ order_id = "order-3" })) == ?"order-3";
assert Jobs.orderOf(#refund({ order_id = "order-4" })) == ?"order-4";
assert Jobs.orderOf(#setDefaultIfNone({ order_id = "order-5" })) == ?"order-5";
assert Jobs.orderOf(#capture({ order_id = "order-6" })) == ?"order-6";
assert Jobs.orderOf(#releaseAuthorization({ order_id = "order-7" })) == ?"order-7";
assert Jobs.orderOf(confirm) == null and Jobs.orderOf(transfer) == null;
assert Jobs.describe(collect) == "charge for order-1";
assert Jobs.describe(#capture({ order_id = "order-6" })) == "capture order-6";
// A capture is given up as any job is: its last retry releases the card
// rather than leave it for a person (`giveUp`). The release is never given
// up: it is all that ends that order.
assert not Jobs.isDurable(#capture({ order_id = "order-6" })) and Jobs.isDurable(#releaseAuthorization({ order_id = "order-7" }));

// Backoff grows and then holds. A delivery's confirmation starts seconds
// apart — a buyer waits at the spinner on it, and a round of Stripe reads
// the nodes did not agree on usually agrees on the next one: five attempts
// inside four minutes.
assert Jobs.backoffSeconds(confirm, 0) == 5 and Jobs.backoffSeconds(confirm, 1) == 10 and Jobs.backoffSeconds(confirm, 2) == 20;
assert Jobs.backoffSeconds(confirm, 9) == 3_600 and Jobs.backoffSeconds(confirm, 100) == 3_600;
var window = 0;
for (attempt in [0, 1, 2, 3, 4].vals()) window += Jobs.backoffSeconds(confirm, attempt);
assert window <= 240;

// A job that can be given up keeps the long schedule, since it decides how
// long an outage the job rides out. A transfer waits after each of its first
// `Journal.MAX_ATTEMPTS - 1` refusals before the journal leaves it for a
// person: those waits cover more than two and a half hours, so a ledger
// outage of that long never sends a paid order to review.
assert Jobs.backoffSeconds(transfer, 0) == 5 and Jobs.backoffSeconds(collect, 100) == 3_600;
var transferWindow = 0;
var attempt = 1;
while (attempt < Journal.MAX_ATTEMPTS) {
	transferWindow += Jobs.backoffSeconds(transfer, attempt);
	attempt += 1;
};
assert transferWindow >= 9_000;
// Any other job is given up after `Jobs.MAX_ATTEMPTS`, past four hours.
var span = 0;
attempt := 0;
while (attempt < Jobs.MAX_ATTEMPTS) {
	span += Jobs.backoffSeconds(collect, attempt);
	attempt += 1;
};
assert span >= 4 * 3_600;

// A job is given up after the attempts; a durable one never is.
do {
	let t = queue.add(transfer, 0, 0);
	let c = queue.add(confirm, 0, 0);
	assert queue.due(0, 10).size() == 2;
	// Not due before its time.
	let later = queue.add(collect, 0, 60);
	assert queue.due(0, 10).size() == 2;
	assert queue.due(60_000_000_000, 10).size() == 3;
	assert queue.queuedFor("order-1", func k = switch (k) { case (#collectInvoice _) true; case _ false });
	assert not queue.queuedFor("order-1", func k = switch (k) { case (#refund _) true; case _ false });
	assert not queue.queuedFor("order-9", func _ = true);
	queue.done(later.id);
	var job = t;
	var kept = true;
	var i = 0;
	while (kept) {
		kept := queue.retry(job, 0, "no");
		i += 1;
		switch (queue.get(t.id)) { case (?j) job := j; case null {} };
	};
	assert i == Jobs.MAX_ATTEMPTS;
	assert queue.get(t.id) == null;
	var durable = c;
	i := 0;
	while (i < 3 * Jobs.MAX_ATTEMPTS) {
		assert queue.retry(durable, 0, "no");
		let ?j = queue.get(c.id) else Runtime.trap("the durable job is gone");
		durable := j;
		i += 1;
	};
	assert durable.attempts == 3 * Jobs.MAX_ATTEMPTS;
	assert durable.next_at == 3_600_000_000_000;
	queue.done(c.id);
	assert queue.size() == 0;
};

Debug.print("PAYMENT PROCESSOR JOBS OK");
