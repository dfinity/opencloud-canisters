//! Self-funding: when its balance runs low, the proxy asks the engine canister
//! that made it for a top-up, instead of waiting for someone to top it up.
//!
//! The engine canister decides every top-up — whether to send one, and how
//! much — and sends it out of the engine's billing account itself. The proxy
//! holds no right to draw on that account: all it can do is ask, while its
//! balance is below `low_threshold`.

use std::cell::{Cell, RefCell};
use std::time::Duration;

use candid::{CandidType, Nat, Principal};
use ic_cdk::call::Call;
use serde::{Deserialize, Serialize};

use crate::Cycles;

/// How often the proxy compares its balance with `low_threshold`. A proxy
/// burning faster than one top-up per interval runs dry between checks, so the
/// engine canister sizes its top-ups against this.
pub const CHECK_INTERVAL: Duration = Duration::from_secs(5 * 60);

/// Who tops the proxy up, and when it asks.
#[derive(CandidType, Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct FundingConfig {
    /// The engine canister that made this proxy, which it asks.
    pub engine_canister: Principal,
    /// The proxy as that canister knows it.
    pub engine_id: String,
    pub proxy_id: String,
    /// Ask while the balance is below this.
    pub low_threshold: Cycles,
}

/// The last top-up the proxy asked for.
#[derive(CandidType, Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct TopUpAttempt {
    /// When it asked, in nanoseconds since the epoch.
    pub at: u64,
    /// The cycles the engine canister sent, or why it sent none.
    pub outcome: Result<Nat, String>,
}

#[derive(CandidType, Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct FundingStatus {
    pub funding: Option<FundingConfig>,
    pub balance: Cycles,
    pub last_top_up: Option<TopUpAttempt>,
}

thread_local! {
    static FUNDING: RefCell<Option<FundingConfig>> = const { RefCell::new(None) };
    static LAST_TOP_UP: RefCell<Option<TopUpAttempt>> = const { RefCell::new(None) };
    /// Set while a request waits on the engine canister. The check at start
    /// and the interval's are separate timers: whichever finds a request still
    /// out leaves it alone rather than asking twice on the same low balance.
    static ASKING: Cell<bool> = const { Cell::new(false) };
}

/// The one request allowed out at a time ([`ASKING`]), released when it is
/// dropped — however the request ends, a trap in its callback included, since
/// the CDK drops a trapped future during cleanup.
struct AskGuard;

impl AskGuard {
    fn take() -> Option<Self> {
        // Built only when taken: a guard made and dropped on a refusal would
        // clear the flag of the request still out (so no `then_some`).
        ASKING.with(|a| {
            if a.replace(true) {
                None
            } else {
                Some(AskGuard)
            }
        })
    }
}

impl Drop for AskGuard {
    fn drop(&mut self) {
        ASKING.with(|a| a.set(false));
    }
}

/// Adopt `funding` and, when there is one, start checking: once right away,
/// so a proxy installed or upgraded below its threshold does not wait out a
/// whole interval, then every [`CHECK_INTERVAL`]. Called from `init` and
/// `post_upgrade`, which start with no timers.
pub fn configure(funding: Option<FundingConfig>) {
    let enabled = funding.is_some();
    FUNDING.with(|f| *f.borrow_mut() = funding);
    if enabled {
        ic_cdk_timers::set_timer(Duration::ZERO, top_up_if_low());
        ic_cdk_timers::set_timer_interval_serial(CHECK_INTERVAL, async || top_up_if_low().await);
    }
}

/// Whether an engine canister funds this proxy: then its range and subnet
/// callers reach only [`crate::allow_list`].
pub fn is_configured() -> bool {
    FUNDING.with(|f| f.borrow().is_some())
}

pub fn status() -> FundingStatus {
    FundingStatus {
        funding: FUNDING.with(|f| f.borrow().clone()),
        balance: ic_cdk::api::canister_cycle_balance(),
        last_top_up: LAST_TOP_UP.with(|l| l.borrow().clone()),
    }
}

/// Whether relaying `method` on `canister` would ask the engine canister for a
/// top-up in the proxy's name, which only the proxy's own check may do: the
/// engine canister knows the proxy by its caller.
pub fn is_top_up_request(canister: &Principal, method: &str) -> bool {
    method == "requestProxyTopUp"
        && FUNDING.with(|f| {
            f.borrow()
                .as_ref()
                .is_some_and(|config| config.engine_canister == *canister)
        })
}

/// Whether a proxy holding `balance` asks under `config`.
fn should_ask(config: &FundingConfig, balance: Cycles) -> bool {
    balance < config.low_threshold
}

async fn top_up_if_low() {
    let Some(config) = FUNDING.with(|f| f.borrow().clone()) else {
        return;
    };
    if !should_ask(&config, ic_cdk::api::canister_cycle_balance()) {
        return;
    }
    let Some(_asking) = AskGuard::take() else {
        return;
    };
    let outcome = request_top_up(&config).await;
    if let Err(reason) = &outcome {
        ic_cdk::println!("proxy top-up refused: {reason}");
    }
    LAST_TOP_UP.with(|l| {
        *l.borrow_mut() = Some(TopUpAttempt {
            at: ic_cdk::api::time(),
            outcome,
        })
    });
}

#[derive(CandidType)]
struct ProxyTopUpArgs {
    engine_id: String,
    proxy_id: String,
}

/// The engine canister's answer: what it sent, or why it sent nothing.
#[derive(CandidType, Deserialize)]
enum TopUpReply {
    #[serde(rename = "ok")]
    Ok(Nat),
    #[serde(rename = "err")]
    Err(String),
}

/// Ask the engine canister for a top-up, answering what it sent. A bounded
/// wait, so a request that never comes back cannot hold [`ASKING`] — and keep
/// the proxy from stopping — for good: should it have been sent after all,
/// the next ask finds the proxy no longer low, which the engine canister reads
/// for itself.
async fn request_top_up(config: &FundingConfig) -> Result<Nat, String> {
    let args = ProxyTopUpArgs {
        engine_id: config.engine_id.clone(),
        proxy_id: config.proxy_id.clone(),
    };
    let reply: TopUpReply = Call::bounded_wait(config.engine_canister, "requestProxyTopUp")
        .with_arg(args)
        .await
        .map_err(|e| format!("requestProxyTopUp call failed: {e}"))?
        .candid()
        .map_err(|e| format!("requestProxyTopUp reply did not decode: {e}"))?;
    match reply {
        TopUpReply::Ok(sent) => Ok(sent),
        TopUpReply::Err(reason) => Err(reason),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(low_threshold: Cycles) -> FundingConfig {
        FundingConfig {
            engine_canister: Principal::management_canister(),
            engine_id: "engine".to_string(),
            proxy_id: "proxy".to_string(),
            low_threshold,
        }
    }

    #[test]
    fn asks_only_below_the_threshold() {
        let c = config(1_000);
        assert!(should_ask(&c, 999));
        assert!(!should_ask(&c, 1_000));
        assert!(!should_ask(&c, 5_000));
    }

    #[test]
    fn a_zero_threshold_never_asks() {
        assert!(!should_ask(&config(0), 0));
    }

    #[test]
    fn a_top_up_request_is_never_relayed_for_another_caller() {
        FUNDING.with(|f| *f.borrow_mut() = Some(config(1_000)));
        let engine_canister = Principal::management_canister();
        assert!(is_top_up_request(&engine_canister, "requestProxyTopUp"));
        assert!(!is_top_up_request(&engine_canister, "listProxies"));
        assert!(!is_top_up_request(
            &Principal::anonymous(),
            "requestProxyTopUp"
        ));
        FUNDING.with(|f| *f.borrow_mut() = None);
        assert!(!is_top_up_request(&engine_canister, "requestProxyTopUp"));
    }

    #[test]
    fn one_request_at_a_time() {
        let first = AskGuard::take().expect("nothing is out");
        assert!(AskGuard::take().is_none(), "a second request waits");
        assert!(
            AskGuard::take().is_none(),
            "and so does a third: a refusal leaves the first one out"
        );
        drop(first);
        assert!(AskGuard::take().is_some(), "free again once it ended");
    }
}
