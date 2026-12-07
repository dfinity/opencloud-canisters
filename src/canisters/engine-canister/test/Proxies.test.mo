/// Pins the rules a proxy's top-ups follow: what its top-ups within an hour
/// took counts against its `allowance` until the hour is over; only a serving
/// engine tops its proxies up; what every proxy is made with; and a name no
/// proxy can go by is refused. Driven by the backend integration test
/// `engine_canister_proxies_rules_tests` through `moc -r`; not part of the
/// canister build.

import Debug "mo:core/Debug";
import Principal "mo:core/Principal";

import Ledger "../src/Ledger";
import Payments "../src/Payments";
import Proxies "../src/Proxies";
import Types "../src/Types";

let fee = 10;
let hour : Int64 = 3_600_000_000_000;

func proxy(allowance : Nat) : Types.EngineProxy = {
	engine_id = "e";
	proxy_id = "p";
	subscription_id = 1;
	state = #Ready({ canister_id = Principal.fromText("aaaaa-aa") });
	initial_cycles = 0;
	allowance;
	low_threshold = 0;
	top_up_amount = 1;
	caller_subnet = null;
	subnet_id = null;
	hour_started_at = null;
	sent_this_hour = 0;
	drawn = 0;
	created_by = Principal.fromText("aaaaa-aa");
	created_at = 0;
};

// The first top-up opens an hour; those within it add up against the
// allowance; once it is over, nothing counts and the next one opens another.
do {
	let first = Proxies.countInHour(proxy(300), 1_000, 110);
	assert first.hour_started_at == ?1_000;
	assert first.sent_this_hour == 110;
	assert Proxies.sentWithinHour(first, 1_000 + hour - 1) == 110;

	let second = Proxies.countInHour(first, 2_000, 110);
	assert second.hour_started_at == ?1_000;
	assert second.sent_this_hour == 220;

	assert Proxies.sentWithinHour(second, 1_000 + hour) == 0;
	let next = Proxies.countInHour(second, 1_000 + hour, 110);
	assert next.hour_started_at == ?(1_000 + hour);
	assert next.sent_this_hour == 110;
};

// A top-up the ledger took and could not deliver cost its fee and the
// refund's, or all of it when nothing came back.
assert Proxies.bounceCost(100, ?7, fee) == 2 * fee;
assert Proxies.bounceCost(100, null, fee) == 100 + fee;

// What a withdrawal of 100 leaves on the record: sent, counted and drawn with
// its fee; bounced, what it cost; unknown, counted only; refused, nothing;
// and counted in the hour under way when the answer comes, not the one it
// was asked in.
do {
	let start : Types.EngineProxy = Proxies.countInHour(proxy(1_000), 0, 110);
	let sent = Proxies.afterWithdrawal(start, #sent({ block = 3; earlier = false }), 0, 5, 100, fee);
	assert sent.sent_this_hour == 220 and sent.drawn == 110;
	let bounced = Proxies.afterWithdrawal(start, #bounced({ refund = ?4 }), 0, 5, 100, fee);
	assert bounced.sent_this_hour == 110 + 2 * fee and bounced.drawn == 2 * fee;
	let lost = Proxies.afterWithdrawal(start, #bounced({ refund = null }), 0, 5, 100, fee);
	assert lost.sent_this_hour == 220 and lost.drawn == 110;
	let unknown = Proxies.afterWithdrawal(start, #unknown("no answer"), 0, 5, 100, fee);
	assert unknown.sent_this_hour == 220 and unknown.drawn == 0;
	let refused = Proxies.afterWithdrawal(start, #refused(#InsufficientFunds({ balance = 0 })), 0, 5, 100, fee);
	assert refused.sent_this_hour == 110 and refused.drawn == 0;
	let late = Proxies.afterWithdrawal(start, #sent({ block = 3; earlier = false }), 0, hour, 100, fee);
	assert late.hour_started_at == ?hour and late.sent_this_hour == 110 and late.drawn == 110;
};

// A waiting top-up the settlement pass sends itself after the hour it was
// asked in counts against the hour under way; one that landed earlier, or
// whose reservation is still the hour's, is not counted again.
do {
	let asked = Proxies.countInHour(proxy(1_000), 10, 110);
	let late = Proxies.afterSettlement(asked, 10, 10 + hour + 5, 110, true);
	assert late.hour_started_at == ?(10 + hour + 5) and late.sent_this_hour == 110 and late.drawn == 110;
	assert Proxies.sentWithinHour(late, 10 + hour + 6) == 110;
	let landedEarlier = Proxies.afterSettlement(asked, 10, 10 + hour + 5, 110, false);
	assert landedEarlier.hour_started_at == ?10 and landedEarlier.drawn == 110;
	assert Proxies.sentWithinHour(landedEarlier, 10 + hour + 6) == 0;
	let sameHour = Proxies.afterSettlement(asked, 10, 20, 110, true);
	assert sameHour.sent_this_hour == 110 and sameHour.drawn == 110;
};

// Only a refusal that holds for every send, or comes after the ledger found
// no duplicate, shows a lost withdrawal never landed.
assert Ledger.withdrawNeverLanded(#InsufficientFunds({ balance = 0 }));
assert Ledger.withdrawNeverLanded(#InvalidReceiver({ receiver = Principal.fromText("aaaaa-aa") }));
assert not Ledger.withdrawNeverLanded(#TemporarilyUnavailable);
assert not Ledger.withdrawNeverLanded(#GenericError({ error_code = 1; message = "busy" }));
assert not Ledger.withdrawNeverLanded(#CreatedInFuture({ ledger_time = 0 }));
assert not Ledger.withdrawNeverLanded(#TooOld);

// The first top-up of an hour whose answer is lost keeps the reservation it
// was asked under, so the settlement pass can take it back on learning that
// it moved nothing — even when the answer came in later.
do {
	let unknown = Proxies.afterWithdrawal(proxy(1_000), #unknown("no answer"), 10, 20, 100, fee);
	assert unknown.hour_started_at == ?10 and unknown.sent_this_hour == 110 and unknown.drawn == 0;
	let released = Proxies.uncountInHour(unknown, 10, 30, 110);
	assert released.sent_this_hour == 0;
};

// A top-up's payment names its proxy and no refund until the ledger gives
// one, and settles no billing cycle; nor does anything else a proxy moves.
do {
	let canister = Principal.fromText("aaaaa-aa");
	switch (Proxies.topUpKind(proxy(300), canister)) {
		case (#ProxyTopUp { engine_id; proxy_id; canister_id; bounced }) {
			assert engine_id == "e" and proxy_id == "p" and canister_id == canister and bounced == null;
		};
		case _ assert false;
	};
	assert Payments.cycleNumberOf(Proxies.topUpKind(proxy(300), canister)) == null;
	assert Payments.cycleNumberOf(#ProxyCreation({ engine_id = "e"; proxy_id = "p"; canister_id = null; refund_block = null })) == null;
	assert Payments.cycleNumberOf(#ProxyReclaim({ engine_id = "e"; proxy_id = "p"; canister_id = canister })) == null;
	assert Payments.cycleNumberOf(#Burn({ cycle_number = 2 })) == ?2;
};

// What a lost answer was counted at comes back from the hour once its outcome
// is learned to have cost less — while that hour is still the one under way,
// and only for a top-up asked in it.
do {
	let counted = Proxies.countInHour(proxy(1_000), 1_000, 110);
	assert Proxies.uncountInHour(counted, 1_000, 2_000, 100).sent_this_hour == 10;
	assert Proxies.uncountInHour(counted, 1_000, 2_000, 500).sent_this_hour == 0;
	assert Proxies.uncountInHour(counted, 1_000, 1_000 + hour, 100).sent_this_hour == 110;
	assert Proxies.uncountInHour(counted, 999, 2_000, 100).sent_this_hour == 110;
	assert Proxies.uncountInHour(proxy(1_000), 1_000, 2_000, 100).sent_this_hour == 0;
};

// Nothing counts before the first top-up.
assert Proxies.sentWithinHour(proxy(300), 5) == 0;

// Every proxy is made with the same amounts, its allowance three top-ups and
// the ledger's fee (0.1B) on each an hour.
assert Proxies.INITIAL_CYCLES == 3_000_000_000_000;
assert Proxies.LOW_THRESHOLD == 1_000_000_000_000;
assert Proxies.TOP_UP_AMOUNT == 2_000_000_000_000;
assert Proxies.ALLOWANCE == 3 * (Proxies.TOP_UP_AMOUNT + 100_000_000);

// A proxy goes by a name of 1 to 64 bytes.
do {
	switch (Proxies.validateProxyId("proxy-1")) {
		case (#ok _) ();
		case _ assert false;
	};
	switch (Proxies.validateProxyId("")) {
		case (#err(#BadRequest _)) ();
		case _ assert false;
	};
	let longest = "0123456789012345678901234567890123456789012345678901234567890123";
	switch (Proxies.validateProxyId(longest)) {
		case (#ok _) ();
		case _ assert false;
	};
	switch (Proxies.validateProxyId(longest # "4")) {
		case (#err(#BadRequest _)) ();
		case _ assert false;
	};
};

// Winding down still serves; frozen or on its way out does not.
assert Proxies.serving(#Active);
assert Proxies.serving(#Canceling);
assert not Proxies.serving(#Frozen);
assert not Proxies.serving(#Deleting({ cause = #Drained }));

// An engine's canisters can call its installed proxies on its current
// subscription; one being created, or left from an earlier one, is not listed.
do {
	let ready = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
	let created = Principal.fromText("r7inp-6aaaa-aaaaa-aaabq-cai");
	let earlier = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");
	let proxies : [Types.EngineProxy] = [
		{ proxy(0) with proxy_id = "ready"; state = #Ready({ canister_id = ready }) },
		{ proxy(0) with proxy_id = "creating"; state = #Creating },
		{ proxy(0) with proxy_id = "created"; state = #Created({ canister_id = created }) },
		{
			proxy(0) with proxy_id = "earlier";
			subscription_id = 2;
			state = #Ready({ canister_id = earlier });
		}
	];
	assert Proxies.callable(proxies, ?1) == [{ proxy_id = "ready"; canister_id = ready }];
	assert Proxies.callable(proxies, ?2) == [{ proxy_id = "earlier"; canister_id = earlier }];
	assert Proxies.callable(proxies, null) == [];
};

Debug.print("PROXIES RULES OK");
