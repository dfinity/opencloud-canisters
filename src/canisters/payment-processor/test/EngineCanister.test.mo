/// Pins the billing account the processor derives for an engine canister's
/// subscription — where a purchase it answered bought landed, asked again
/// once its engine is gone — against the engine canister's own derivation.
/// Driven by `payment_processor_rules_engine_canister_accounts` through
/// `moc -r`.

import Debug "mo:core/Debug";
import Principal "mo:core/Principal";

import Subaccounts "../../engine-canister/src/Subaccounts";
import EngineCanister "../src/EngineCanister";

let engine = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");

for (id in [0, 1, 7, 42, 1_000_000].vals()) {
	let account = EngineCanister.billingAccount(engine, id);
	assert account.owner == engine;
	assert account.subaccount == Subaccounts.billing(id);
	assert account.subaccount.size() == 32;
};
assert EngineCanister.billingAccount(engine, 1).subaccount != EngineCanister.billingAccount(engine, 2).subaccount;

Debug.print("PAYMENT PROCESSOR ENGINE CANISTER OK");
