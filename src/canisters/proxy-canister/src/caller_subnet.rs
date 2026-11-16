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
//! heap lives (an upgrade starts over). Since the IC never reuses a canister
//! id, a kept refusal cannot shut out a canister created later on the engine's
//! subnet. A canister that moves to another subnet (a canister migration, a
//! subnet split) keeps the verdict kept for it until the proxy's next upgrade,
//! which every release brings, or until newer callers push it out.
//!
//! Admissions and refusals are kept apart, each with its own bound: any
//! canister on the IC can call the proxy, so refusals are what a crowd of
//! strangers fills, and they must not push out the engine's own canisters,
//! which then would have to be looked up again.
//!
//! A lookup costs the proxy cycles (some 5.3M each), and every caller it has
//! no answer for would cost one. So lookups draw on a budget
//! ([`LOOKUP_BURST`], then one every [`LOOKUP_INTERVAL_NANOS`]) shared by all
//! callers: a caller that finds it spent is told to retry, and what strangers
//! can make the proxy spend on lookups is bounded by the budget, however many
//! of them there are. Callers the proxy has an answer for never touch it.
//!
//! Anything else is no answer, and is kept nowhere: the caller is told to
//! retry, and is looked up again when it does. That is a reject, a timeout, a
//! reply that does not decode, and the registry's `Err` too: the caller of an
//! inter-canister call is a canister, inside some subnet's range, so for it an
//! `Err` can only mean trouble on the registry's side, which reports a failure
//! to read its own routing table as `NoSubnetAssigned` as well. Kept, such an
//! answer would shut one of the engine's canisters out until the next upgrade.

use std::cell::RefCell;
use std::collections::{BTreeSet, VecDeque};

use candid::{CandidType, Principal};
use ic_cdk::call::{Call, CallFailed, Response};
use serde::Deserialize;

/// The NNS registry, `rwlgt-iiaaa-aaaaa-aaaaa-cai`: the same id on mainnet, on
/// testnets and in PocketIC. Fixed in the code, like [`crate::allow_list`]'s
/// ids, so no install argument chooses who vouches for a caller.
pub const REGISTRY_CANISTER: Principal =
    Principal::from_slice(&[0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01]);

/// The callers on the allowed subnet the proxy keeps. Only the engine's own
/// canisters land here, so it is sized for an engine, not for the IC.
const MAX_ADMITTED_CALLERS: usize = 10_000;

/// The callers elsewhere the proxy keeps. Past it the oldest refusal goes,
/// and that caller is looked up again should it call again. Larger than
/// [`MAX_ADMITTED_CALLERS`] because anyone can add to it: a caller pushed out
/// costs a lookup from the shared budget, so the more refusals are kept, the
/// more canisters it takes to keep that budget spent. Each is a few dozen
/// bytes of heap.
const MAX_REFUSED_CALLERS: usize = 100_000;

/// Lookups the proxy may make at once, after a quiet spell: enough for an
/// engine's canisters to come back right after an upgrade, which forgets
/// every answer.
pub const LOOKUP_BURST: u64 = 50;

/// How often the proxy earns one more lookup, up to [`LOOKUP_BURST`]: ten a
/// minute, some 14,400 a day, or about 0.08T cycles a day at most however
/// many callers it does not know.
pub const LOOKUP_INTERVAL_NANOS: u64 = 6_000_000_000;

/// Whether a caller is on the allowed subnet.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verdict {
    /// The registry places it there.
    OnSubnet,
    /// The registry places it elsewhere, or nowhere.
    NotOnSubnet,
    /// Not known: the registry gave no answer, or the proxy did not ask.
    /// Nothing about the caller was kept, so a retry asks again.
    Unverified(String),
}

/// Where the registry placed a caller: on a subnet, or (`None`) on none.
type Placement = Option<Principal>;

/// At most `capacity` callers, the oldest dropped first.
struct Kept {
    callers: BTreeSet<Principal>,
    /// The same callers, oldest first.
    order: VecDeque<Principal>,
    capacity: usize,
}

impl Kept {
    const fn new(capacity: usize) -> Self {
        Self {
            callers: BTreeSet::new(),
            order: VecDeque::new(),
            capacity,
        }
    }

    fn contains(&self, caller: &Principal) -> bool {
        self.callers.contains(caller)
    }

    fn keep(&mut self, caller: Principal) {
        // Two lookups of one caller can be out at once: the caller stands in
        // line once.
        if !self.callers.insert(caller) {
            return;
        }
        self.order.push_back(caller);
        if self.order.len() > self.capacity {
            if let Some(oldest) = self.order.pop_front() {
                self.callers.remove(&oldest);
            }
        }
    }
}

/// The lookups the proxy may still make: a token bucket that holds at most
/// [`LOOKUP_BURST`] and earns one every [`LOOKUP_INTERVAL_NANOS`].
struct LookupBudget {
    left: u64,
    /// Up to when what was earned has been counted, in nanoseconds since the
    /// epoch.
    counted_until: u64,
}

impl LookupBudget {
    const fn new() -> Self {
        Self {
            left: LOOKUP_BURST,
            counted_until: 0,
        }
    }

    /// Whether a lookup may go out at `now`; if so, it is spent.
    fn spend(&mut self, now: u64) -> bool {
        let earned = now.saturating_sub(self.counted_until) / LOOKUP_INTERVAL_NANOS;
        if earned > 0 {
            self.left = self.left.saturating_add(earned).min(LOOKUP_BURST);
            // A full budget earns nothing while it waits, so a long quiet
            // spell does not bank more than a burst.
            self.counted_until = if self.left == LOOKUP_BURST {
                now
            } else {
                self.counted_until + earned * LOOKUP_INTERVAL_NANOS
            };
        }
        if self.left == 0 {
            return false;
        }
        self.left -= 1;
        true
    }
}

/// The registry's answers the proxy keeps, and the lookups it may still make.
/// Decided without a system call, so that unit tests can drive it.
struct Answers {
    admitted: Kept,
    refused: Kept,
    budget: LookupBudget,
}

impl Answers {
    const fn new(admitted: usize, refused: usize) -> Self {
        Self {
            admitted: Kept::new(admitted),
            refused: Kept::new(refused),
            budget: LookupBudget::new(),
        }
    }

    fn get(&self, caller: &Principal) -> Option<Verdict> {
        if self.admitted.contains(caller) {
            Some(Verdict::OnSubnet)
        } else if self.refused.contains(caller) {
            Some(Verdict::NotOnSubnet)
        } else {
            None
        }
    }

    /// The verdict on `caller` at `now` without a lookup: the one kept, or,
    /// when the budget is spent, one to retry. `None` when a lookup may go
    /// out, which this spends.
    fn without_lookup(&mut self, caller: &Principal, now: u64) -> Option<Verdict> {
        if let Some(verdict) = self.get(caller) {
            return Some(verdict);
        }
        if self.budget.spend(now) {
            None
        } else {
            Some(Verdict::Unverified(
                "the proxy is looking up too many callers it does not know".to_string(),
            ))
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
            Ok(placement) if placement == Some(*allowed_subnet) => {
                self.admitted.keep(caller);
                Verdict::OnSubnet
            }
            Ok(_) => {
                self.refused.keep(caller);
                Verdict::NotOnSubnet
            }
            Err(reason) => Verdict::Unverified(reason),
        }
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
    static ANSWERS: RefCell<Answers> = const {
        RefCell::new(Answers::new(MAX_ADMITTED_CALLERS, MAX_REFUSED_CALLERS))
    };
}

/// Whether `caller` is on `allowed_subnet`, as the NNS registry answers.
pub async fn check(caller: Principal, allowed_subnet: Principal) -> Verdict {
    let now = ic_cdk::api::time();
    if let Some(verdict) = ANSWERS.with(|a| a.borrow_mut().without_lookup(&caller, now)) {
        return verdict;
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

    /// The `n`th of many distinct callers.
    fn nth(n: u32) -> Principal {
        let [a, b, c, d] = n.to_be_bytes();
        Principal::from_slice(&[0x0b, a, b, c, d, 0x01, 0x01])
    }

    const ENGINE_SUBNET: Principal = Principal::from_slice(&[0xe0, 0x01]);
    const OTHER_SUBNET: Principal = Principal::from_slice(&[0xe0, 0x02]);

    /// Some time well after the epoch, as on the IC.
    const NOW: u64 = 1_763_000_000_000_000_000;

    fn answers() -> Answers {
        Answers::new(MAX_ADMITTED_CALLERS, MAX_REFUSED_CALLERS)
    }

    /// What `check` does, with the registry's answer given: the verdict, and
    /// whether a lookup went out.
    fn check_at(
        answers: &mut Answers,
        caller: Principal,
        now: u64,
        registry: Placement,
    ) -> (Verdict, bool) {
        match answers.without_lookup(&caller, now) {
            Some(verdict) => (verdict, false),
            None => (answers.settle(caller, &ENGINE_SUBNET, Ok(registry)), true),
        }
    }

    #[test]
    fn the_registry_is_the_nns_registry() {
        assert_eq!(REGISTRY_CANISTER.to_text(), "rwlgt-iiaaa-aaaaa-aaaaa-cai");
    }

    #[test]
    fn the_oldest_answer_goes_first() {
        let mut kept = Kept::new(2);
        kept.keep(p(1));
        kept.keep(p(2));
        kept.keep(p(3));
        assert!(!kept.contains(&p(1)), "the oldest was dropped");
        assert!(kept.contains(&p(2)) && kept.contains(&p(3)));
    }

    #[test]
    fn a_caller_answered_twice_stands_in_line_once() {
        let mut kept = Kept::new(2);
        kept.keep(p(1));
        kept.keep(p(2));
        kept.keep(p(1));
        assert_eq!(kept.order.len(), 2);
        kept.keep(p(3));
        assert!(!kept.contains(&p(1)), "first answered, first dropped");
        assert!(kept.contains(&p(2)) && kept.contains(&p(3)));
        assert_eq!(kept.callers.len(), kept.order.len());
    }

    #[test]
    fn definite_answers_are_kept_either_way() {
        let mut answers = answers();
        for (caller, placement, verdict) in [
            (p(1), Some(ENGINE_SUBNET), Verdict::OnSubnet),
            (p(2), Some(OTHER_SUBNET), Verdict::NotOnSubnet),
            (p(3), None, Verdict::NotOnSubnet),
        ] {
            assert_eq!(
                answers.settle(caller, &ENGINE_SUBNET, Ok(placement)),
                verdict
            );
            assert_eq!(answers.get(&caller), Some(verdict), "kept");
        }
    }

    #[test]
    fn a_failed_lookup_is_kept_nowhere_and_the_next_one_counts() {
        let mut answers = answers();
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
        assert_eq!(answers.get(&caller), Some(Verdict::OnSubnet));
    }

    #[test]
    fn refusals_never_push_out_an_admitted_caller() {
        let mut answers = Answers::new(4, 4);
        answers.settle(p(1), &ENGINE_SUBNET, Ok(Some(ENGINE_SUBNET)));
        for n in 0..100 {
            answers.settle(nth(n), &ENGINE_SUBNET, Ok(Some(OTHER_SUBNET)));
        }
        assert_eq!(answers.get(&p(1)), Some(Verdict::OnSubnet));
        assert_eq!(answers.get(&nth(0)), None, "an old refusal went");
        assert_eq!(answers.get(&nth(99)), Some(Verdict::NotOnSubnet));
    }

    #[test]
    fn many_strangers_at_once_get_a_burst_of_lookups() {
        let mut answers = answers();
        let mut lookups = 0;
        for n in 0..10_000 {
            let (verdict, looked_up) = check_at(&mut answers, nth(n), NOW, Some(OTHER_SUBNET));
            if looked_up {
                lookups += 1;
                assert_eq!(verdict, Verdict::NotOnSubnet);
            } else {
                assert!(
                    matches!(&verdict, Verdict::Unverified(why) if why.contains("too many")),
                    "{verdict:?}"
                );
            }
        }
        assert_eq!(lookups, LOOKUP_BURST);
    }

    #[test]
    fn a_day_of_strangers_gets_a_burst_and_ten_lookups_a_minute() {
        let mut answers = answers();
        let day = 24 * 60 * 60 * 1_000_000_000u64;
        // A fresh caller every 100 ms, all day: 864,000 of them.
        let step = 100_000_000;
        let mut lookups = 0u64;
        let mut n = 0u32;
        let mut now = NOW;
        while now < NOW + day {
            if check_at(&mut answers, nth(n), now, None).1 {
                lookups += 1;
            }
            n += 1;
            now += step;
        }
        assert_eq!(lookups, LOOKUP_BURST + day / LOOKUP_INTERVAL_NANOS - 1);
    }

    #[test]
    fn a_kept_answer_costs_no_lookup_when_the_budget_is_spent() {
        let mut answers = answers();
        let (verdict, looked_up) = check_at(&mut answers, p(1), NOW, Some(ENGINE_SUBNET));
        assert!(looked_up && verdict == Verdict::OnSubnet);
        let (verdict, looked_up) = check_at(&mut answers, p(2), NOW, None);
        assert!(looked_up && verdict == Verdict::NotOnSubnet);
        for n in 0..1_000 {
            check_at(&mut answers, nth(n), NOW, None);
        }
        assert_eq!(answers.budget.left, 0);
        assert_eq!(
            check_at(&mut answers, p(1), NOW, None),
            (Verdict::OnSubnet, false),
            "the engine's canister keeps working"
        );
        assert_eq!(
            check_at(&mut answers, p(2), NOW, None),
            (Verdict::NotOnSubnet, false)
        );
    }

    #[test]
    fn a_new_engine_canister_gets_in_once_a_lookup_is_earned() {
        let mut answers = answers();
        for n in 0..1_000 {
            check_at(&mut answers, nth(n), NOW, None);
        }
        let newcomer = p(9);
        let (verdict, looked_up) = check_at(&mut answers, newcomer, NOW, Some(ENGINE_SUBNET));
        assert!(!looked_up && matches!(verdict, Verdict::Unverified(_)));
        assert_eq!(answers.get(&newcomer), None, "nothing kept: it may retry");

        let later = NOW + LOOKUP_INTERVAL_NANOS;
        assert_eq!(
            check_at(&mut answers, newcomer, later, Some(ENGINE_SUBNET)),
            (Verdict::OnSubnet, true)
        );
    }

    #[test]
    fn a_quiet_spell_banks_no_more_than_a_burst() {
        let mut budget = LookupBudget::new();
        let later = NOW + 1_000 * LOOKUP_INTERVAL_NANOS;
        let spent = (0..1_000).take_while(|_| budget.spend(later)).count();
        assert_eq!(spent as u64, LOOKUP_BURST);
        // Earning resumes from when the budget was last full, not from before.
        assert!(!budget.spend(later + LOOKUP_INTERVAL_NANOS - 1));
        assert!(budget.spend(later + LOOKUP_INTERVAL_NANOS));
        assert!(!budget.spend(later + LOOKUP_INTERVAL_NANOS));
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
