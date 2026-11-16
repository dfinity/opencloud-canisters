//! Callers on the engine's subnet.
//!
//! A canister cannot read which canister-ID ranges a subnet holds, so an engine
//! canister that makes a proxy cannot hand it the engine's `allowed_ranges`, as
//! the backend does from its copy of the NNS registry. It can hand it the
//! engine's subnet (`allowed_subnet`), and the proxy asks the registry
//! (`get_subnet_for_canister`) which subnet a caller it does not know yet is
//! on. A caller the registry places on that subnet is authorized exactly like
//! one inside `allowed_ranges`.
//!
//! The proxy keeps every definite answer, a subnet or none, for as long as its
//! heap lives (an upgrade starts over). Refusals are kept too, so a canister
//! outside the engine stops costing the proxy lookups (some 5.3M cycles each)
//! once one is answered, and since the IC never reuses a canister id, a kept
//! refusal cannot shut out a canister created later on the engine's subnet. A
//! canister that moves to another subnet (a canister migration, a subnet
//! split) keeps the verdict kept for it until the proxy's next upgrade, which
//! every release brings, or until newer callers push it out.
//!
//! Anything else is no answer, and is kept nowhere: the caller is told to
//! retry, and is looked up again when it does. That is a reject, a timeout, a
//! reply that does not decode, and the registry's `Err` too: the caller of an
//! inter-canister call is a canister, inside some subnet's range, so for it an
//! `Err` can only mean trouble on the registry's side, which reports a failure
//! to read its own routing table as `NoSubnetAssigned` as well. Kept, such an
//! answer would shut one of the engine's canisters out until the next upgrade.

use std::cell::RefCell;
use std::collections::{BTreeMap, VecDeque};

use candid::{CandidType, Principal};
use ic_cdk::call::{Call, CallFailed, Response};
use serde::Deserialize;

/// The NNS registry, `rwlgt-iiaaa-aaaaa-aaaaa-cai`: the same id on mainnet, on
/// testnets and in PocketIC. Fixed in the code, like [`crate::allow_list`]'s
/// ids, so no install argument chooses who vouches for a caller.
pub const REGISTRY_CANISTER: Principal =
    Principal::from_slice(&[0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01]);

/// The callers whose answers the proxy keeps. Past it the oldest answer goes,
/// and that caller is looked up again should it call again.
const MAX_KNOWN_CALLERS: usize = 10_000;

/// Whether a caller is on the allowed subnet.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verdict {
    /// The registry places it there.
    OnSubnet,
    /// The registry places it elsewhere, or nowhere.
    NotOnSubnet,
    /// Not known: the registry gave no answer. Nothing about the caller was
    /// kept, so a retry asks again.
    Unverified(String),
}

/// Where the registry placed a caller: on a subnet, or (`None`) on none.
type Placement = Option<Principal>;

/// The registry's answers the proxy keeps: at most `capacity`, the oldest
/// dropped first. Decided without a system call, so that unit tests can drive
/// it.
struct Answers {
    placements: BTreeMap<Principal, Placement>,
    /// The callers answered, oldest first.
    order: VecDeque<Principal>,
    capacity: usize,
}

impl Answers {
    const fn new(capacity: usize) -> Self {
        Self {
            placements: BTreeMap::new(),
            order: VecDeque::new(),
            capacity,
        }
    }

    fn get(&self, caller: &Principal) -> Option<Placement> {
        self.placements.get(caller).copied()
    }

    fn keep(&mut self, caller: Principal, placement: Placement) {
        // Two lookups of one caller can be out at once: the second answer
        // replaces the first in place, so the caller stands in line once.
        if self.placements.insert(caller, placement).is_some() {
            return;
        }
        self.order.push_back(caller);
        if self.order.len() > self.capacity {
            if let Some(oldest) = self.order.pop_front() {
                self.placements.remove(&oldest);
            }
        }
    }

    /// The verdict a lookup's `outcome` brings. Only a definite answer is
    /// kept: a failed lookup says nothing about the caller.
    fn settle(
        &mut self,
        caller: Principal,
        allowed_subnet: &Principal,
        outcome: Result<Placement, String>,
    ) -> Verdict {
        match outcome {
            Ok(placement) => {
                self.keep(caller, placement);
                judge(placement, allowed_subnet)
            }
            Err(reason) => Verdict::Unverified(reason),
        }
    }
}

fn judge(placement: Placement, allowed_subnet: &Principal) -> Verdict {
    if placement == Some(*allowed_subnet) {
        Verdict::OnSubnet
    } else {
        Verdict::NotOnSubnet
    }
}

// Candid mirrors of the registry's `get_subnet_for_canister`:
// `(record { "principal" : opt principal }) ->
//  (variant { Ok : record { subnet_id : opt principal }; Err : text }) query`.

#[derive(CandidType)]
struct GetSubnetForCanisterRequest {
    principal: Option<Principal>,
}

#[derive(CandidType, Deserialize)]
struct SubnetForCanister {
    subnet_id: Option<Principal>,
}

/// Where a lookup's `reply` places the caller, or why it does not say.
fn placement_of(reply: Result<Vec<u8>, CallFailed>) -> Result<Placement, String> {
    let bytes = reply.map_err(|e| format!("the call to the NNS registry failed: {e}"))?;
    let answer: Result<SubnetForCanister, String> = candid::decode_one(&bytes)
        .map_err(|e| format!("the NNS registry's reply did not decode: {e}"))?;
    answer
        .map(|found| found.subnet_id)
        .map_err(|e| format!("the NNS registry could not place the caller: {e}"))
}

thread_local! {
    static ANSWERS: RefCell<Answers> = const { RefCell::new(Answers::new(MAX_KNOWN_CALLERS)) };
}

/// Whether `caller` is on `allowed_subnet`, as the NNS registry answers.
pub async fn check(caller: Principal, allowed_subnet: Principal) -> Verdict {
    if let Some(placement) = ANSWERS.with(|a| a.borrow().get(&caller)) {
        return judge(placement, &allowed_subnet);
    }
    let reply = Call::bounded_wait(REGISTRY_CANISTER, "get_subnet_for_canister")
        .with_arg(GetSubnetForCanisterRequest {
            principal: Some(caller),
        })
        .await
        .map(Response::into_bytes);
    ANSWERS.with(|a| {
        a.borrow_mut()
            .settle(caller, &allowed_subnet, placement_of(reply))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use ic_cdk::call::CallRejected;

    fn p(byte: u8) -> Principal {
        Principal::from_slice(&[0x0a, byte, 0x01, 0x01])
    }

    const ENGINE_SUBNET: Principal = Principal::from_slice(&[0xe0, 0x01]);
    const OTHER_SUBNET: Principal = Principal::from_slice(&[0xe0, 0x02]);

    #[test]
    fn the_registry_is_the_nns_registry() {
        assert_eq!(REGISTRY_CANISTER.to_text(), "rwlgt-iiaaa-aaaaa-aaaaa-cai");
    }

    #[test]
    fn the_oldest_answer_goes_first() {
        let mut answers = Answers::new(2);
        answers.keep(p(1), Some(ENGINE_SUBNET));
        answers.keep(p(2), None);
        answers.keep(p(3), Some(OTHER_SUBNET));
        assert_eq!(answers.get(&p(1)), None, "the oldest was dropped");
        assert_eq!(answers.get(&p(2)), Some(None));
        assert_eq!(answers.get(&p(3)), Some(Some(OTHER_SUBNET)));
    }

    #[test]
    fn a_caller_answered_twice_stands_in_line_once() {
        let mut answers = Answers::new(2);
        answers.keep(p(1), Some(ENGINE_SUBNET));
        answers.keep(p(2), Some(ENGINE_SUBNET));
        answers.keep(p(1), Some(ENGINE_SUBNET));
        assert_eq!(answers.order.len(), 2);
        answers.keep(p(3), Some(ENGINE_SUBNET));
        assert_eq!(answers.get(&p(1)), None, "first answered, first dropped");
        assert!(answers.get(&p(2)).is_some() && answers.get(&p(3)).is_some());
        assert_eq!(answers.placements.len(), answers.order.len());
    }

    #[test]
    fn definite_answers_are_kept_either_way() {
        let mut answers = Answers::new(MAX_KNOWN_CALLERS);
        for (caller, placement, verdict) in [
            (p(1), Some(ENGINE_SUBNET), Verdict::OnSubnet),
            (p(2), Some(OTHER_SUBNET), Verdict::NotOnSubnet),
            (p(3), None, Verdict::NotOnSubnet),
        ] {
            assert_eq!(
                answers.settle(caller, &ENGINE_SUBNET, Ok(placement)),
                verdict
            );
            assert_eq!(answers.get(&caller), Some(placement), "kept");
        }
    }

    #[test]
    fn a_failed_lookup_is_kept_nowhere_and_the_next_one_counts() {
        let mut answers = Answers::new(MAX_KNOWN_CALLERS);
        let caller = p(1);
        assert_eq!(
            answers.settle(caller, &ENGINE_SUBNET, Err("stopped".to_string())),
            Verdict::Unverified("stopped".to_string())
        );
        assert_eq!(answers.get(&caller), None, "looked up again next time");
        // The registry is back: the answer is kept.
        assert_eq!(
            answers.settle(caller, &ENGINE_SUBNET, Ok(Some(ENGINE_SUBNET))),
            Verdict::OnSubnet
        );
        assert_eq!(answers.get(&caller), Some(Some(ENGINE_SUBNET)));
    }

    fn reply(answer: Result<SubnetForCanister, String>) -> Result<Vec<u8>, CallFailed> {
        Ok(candid::encode_one(answer).unwrap())
    }

    #[test]
    fn a_subnet_or_none_is_definite() {
        assert_eq!(
            placement_of(reply(Ok(SubnetForCanister {
                subnet_id: Some(ENGINE_SUBNET)
            }))),
            Ok(Some(ENGINE_SUBNET))
        );
        assert_eq!(
            placement_of(reply(Ok(SubnetForCanister { subnet_id: None }))),
            Ok(None)
        );
    }

    #[test]
    fn anything_else_is_not_definite() {
        // A stopped registry (CANISTER_ERROR), a timeout (SYS_UNKNOWN) and a
        // reject on the way (SYS_TRANSIENT).
        for code in [5, 6, 2] {
            let rejected = Err(CallFailed::CallRejected(CallRejected::with_rejection(
                code,
                "no answer".to_string(),
            )));
            let reason = placement_of(rejected).expect_err("no placement");
            assert!(reason.contains("failed"), "{reason}");
        }
        // The registry's `Err`: for a canister calling, trouble on its side.
        let refused = placement_of(reply(Err("Invalid canister ID.".to_string())));
        assert!(refused
            .expect_err("no placement")
            .contains("Invalid canister ID."));
        let garbled = placement_of(Ok(candid::encode_one("not an answer").unwrap()));
        assert!(garbled
            .expect_err("no placement")
            .contains("did not decode"));
    }
}
