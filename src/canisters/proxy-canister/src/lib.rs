//! ProxyCanister — a fork of [`dfinity/proxy-canister`] that lets the canisters
//! of a cloud engine reach cycle-charging / canister-only endpoints living on
//! other subnets.
//!
//! ## Why this exists
//!
//! A canister on a `SubnetType::CloudEngine` subnet may send XNet messages to
//! other subnets, but the protocol rejects any cross-boundary message that
//! either carries attached cycles or is a guaranteed-response (unbounded-wait)
//! call. Endpoints like the exchange-rate canister, threshold-ECDSA or vetKeys
//! *require* cycles, so an engine canister cannot call them directly.
//!
//! This proxy is meant to be deployed on a normal (non-engine) subnet — e.g.
//! the fiduciary subnet — and funded with cycles. An engine canister makes a
//! cheap, cycle-less, bounded-wait call to [`proxy`], and the proxy re-issues
//! the call locally with the required cycles attached, then relays the raw
//! response back.
//!
//! ## What this fork changes vs. upstream
//!
//! Upstream restricts the proxy to the canister's *controllers*. That does not
//! work for engine canisters, which are not controllers of the proxy. This
//! fork additionally authorizes any caller whose principal falls inside one of
//! the canister-ID ranges configured at install/upgrade time (typically the
//! canister-ID range(s) of an engine), and any canister the NNS registry
//! places on the subnet configured with them (typically the engine's, see
//! [`caller_subnet`]). Controllers remain authorized.
//!
//! A proxy its engine funds ([`funding`]) relays for those range and subnet
//! callers only to the management canister's key, HTTPS-outcall and Bitcoin
//! methods and to the system canisters ([`allow_list`]): anything else would
//! let them carry the cycles the engine's billing account refills it with out
//! to a canister of their own. Its controllers, and every caller of a proxy
//! nobody funds, keep the blind relay.
//!
//! [`dfinity/proxy-canister`]: https://github.com/dfinity/proxy-canister

use caller_subnet::Verdict;
use candid::{CandidType, Principal};
use ic_cdk::api::{is_controller, msg_caller};
use ic_cdk::call::{Call, CallFailed};
use serde::{Deserialize, Serialize};
use std::cell::{Cell, RefCell};

pub mod allow_list;
pub mod caller_subnet;
pub mod funding;

pub use funding::{FundingConfig, FundingStatus, TopUpAttempt};

// nat in candid can be represented as u128 in Rust
pub type Cycles = u128;

// --- Authorization ---------------------------------------------------------

/// An inclusive range of canister IDs.
///
/// Canister IDs are ordered by their raw principal byte representation, which
/// is the same ordering the IC routing table uses to assign contiguous ID
/// ranges to subnets. So a single engine's canisters form one contiguous
/// `[start, end]` range under this ordering.
#[derive(CandidType, Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct CanisterIdRange {
    pub start: Principal,
    pub end: Principal,
}

impl CanisterIdRange {
    fn contains(&self, canister_id: &Principal) -> bool {
        self.start.as_slice() <= canister_id.as_slice()
            && canister_id.as_slice() <= self.end.as_slice()
    }
}

/// Install / upgrade argument.
///
/// Must be supplied on every install *and* every upgrade — the configuration
/// is not persisted across upgrades, the argument is the single source of
/// truth (the engine canister rebuilds it from its record of the proxy when
/// it upgrades one). Controllers are always authorized regardless of this
/// value, so an empty `allowed_ranges` and no `allowed_subnet` simply
/// reproduce the upstream controllers-only behaviour.
#[derive(CandidType, Serialize, Deserialize, Debug, Clone, Default)]
pub struct InitArgs {
    /// Canister-ID ranges whose canisters may use this proxy, in addition to
    /// the proxy's controllers. Typically the canister-ID range(s) of a cloud
    /// engine.
    pub allowed_ranges: Vec<CanisterIdRange>,
    /// A subnet whose canisters may use this proxy too: typically a cloud
    /// engine's, which is what an engine canister knows of its engine (a
    /// canister cannot read a subnet's canister-ID ranges). The proxy asks the
    /// NNS registry which subnet a caller is on ([`caller_subnet`]). An
    /// argument without it, as installers sent before it existed, means none.
    pub allowed_subnet: Option<Principal>,
    /// Which engine canister the proxy asks for a top-up when it runs low.
    /// `None` leaves it to be topped up from outside.
    pub funding: Option<FundingConfig>,
}

thread_local! {
    static ALLOWED_RANGES: RefCell<Vec<CanisterIdRange>> = const { RefCell::new(Vec::new()) };
    static ALLOWED_SUBNET: Cell<Option<Principal>> = const { Cell::new(None) };
}

fn set_allowed_ranges(ranges: Vec<CanisterIdRange>) {
    ALLOWED_RANGES.with(|r| *r.borrow_mut() = ranges);
}

fn set_allowed_subnet(subnet: Option<Principal>) {
    ALLOWED_SUBNET.with(|s| s.set(subnet));
}

/// Pure range membership check, split out from [`authorize`] so it can be
/// unit-tested without the (canister-only) `is_controller` system call.
fn ranges_contain(ranges: &[CanisterIdRange], caller: &Principal) -> bool {
    ranges.iter().any(|range| range.contains(caller))
}

/// Why a caller may use the proxy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Authorization {
    /// A controller, as upstream.
    Controller,
    /// Not a controller, but one of the engine's canisters: inside one of the
    /// configured canister-ID ranges, or on the configured subnet. The proxy
    /// treats the two alike.
    InRange,
}

/// Why `caller` may use the proxy, or the error it gets. A controller or a
/// caller inside the ranges needs no call; on a proxy given a subnet, anyone
/// else is looked up ([`caller_subnet`]).
async fn authorize(caller: &Principal) -> Result<Authorization, ProxyError> {
    if is_controller(caller) {
        return Ok(Authorization::Controller);
    }
    if ALLOWED_RANGES.with(|r| ranges_contain(&r.borrow(), caller)) {
        return Ok(Authorization::InRange);
    }
    let Some(subnet) = ALLOWED_SUBNET.with(Cell::get) else {
        return Err(ProxyError::UnauthorizedUser);
    };
    subnet_authorization(caller, caller_subnet::check(*caller, subnet).await)
}

/// What a subnet check makes of `caller`: a caller on the subnet is treated
/// like one in the ranges, one the registry places elsewhere is unauthorized,
/// and one it could not place gets a `CallFailed` to retry. Not a new error
/// case: callers decode `ProxyResult` with their own mirrors, which an
/// unknown variant breaks.
fn subnet_authorization(caller: &Principal, verdict: Verdict) -> Result<Authorization, ProxyError> {
    match verdict {
        Verdict::OnSubnet => Ok(Authorization::InRange),
        Verdict::NotOnSubnet => Err(ProxyError::UnauthorizedUser),
        Verdict::Unverified(reason) => Err(ProxyError::CallFailed {
            reason: format!(
                "could not verify which subnet the caller {caller} is on ({reason}); retry"
            ),
        }),
    }
}

/// Whether a caller authorized as `authorization` may have `method` on
/// `target` relayed: anything for a controller, or on a proxy nobody funds;
/// on one its engine funds, a range or subnet caller only what [`allow_list`]
/// lets it.
fn may_relay(authorization: Authorization, funded: bool, target: &Principal, method: &str) -> bool {
    authorization == Authorization::Controller
        || !funded
        || allow_list::range_caller_may_reach(target, method)
}

// --- Candid surface --------------------------------------------------------

#[derive(CandidType, Serialize, Deserialize, Debug, Clone)]
pub struct ProxyArgs {
    pub canister_id: Principal,
    pub method: String,
    #[serde(with = "serde_bytes")]
    pub args: Vec<u8>,
    pub cycles: Cycles,
}

pub type ProxyResult = Result<ProxySucceed, ProxyError>;

#[derive(CandidType, Serialize, Deserialize, Debug, Clone)]
pub struct ProxySucceed {
    #[serde(with = "serde_bytes")]
    pub result: Vec<u8>,
}

#[derive(CandidType, Serialize, Deserialize, Debug, Clone)]
pub enum ProxyError {
    InsufficientCycles { available: Cycles, required: Cycles },
    CallFailed { reason: String },
    UnauthorizedUser,
}

// --- Threshold key APIs: per-caller derivation isolation -------------------
//
// The management canister derives tECDSA / Schnorr / vetKD keys from the
// *calling* canister's principal plus the request's `derivation_path`
// (ecdsa/schnorr) or `context` (vetkd). A relayed call reaches the management
// canister with the caller set to THIS proxy, so without intervention every
// canister behind one proxy would share the proxy's key namespace, separated
// only by a `derivation_path`/`context` the caller chooses — letting one
// canister derive (and sign/decrypt with) another canister's key.
//
// We restore isolation by force-prefixing the original caller's principal —
// which the caller cannot forge (`msg_caller()`) — into the derivation input,
// identically on the sign and the public-key methods so a caller's public key
// always matches the key it can sign for. The effective derivation becomes
// `(proxy_principal, [caller_id, ...caller_input])`. The `*_public_key` methods
// additionally have `canister_id` forced to `None` (the proxy), so a caller can
// only ever obtain its own key material.

/// `true` for a management-canister key method whose derivation must be
/// caller-isolated before relaying.
fn is_key_derivation_method(target: &Principal, method: &str) -> bool {
    *target == Principal::management_canister()
        && matches!(
            method,
            "sign_with_ecdsa"
                | "ecdsa_public_key"
                | "sign_with_schnorr"
                | "schnorr_public_key"
                | "vetkd_derive_key"
                | "vetkd_public_key"
        )
}

/// Rewrite a key request so its derivation is isolated to `caller`. Returns the
/// re-encoded candid argument to forward. Only called for methods that
/// [`is_key_derivation_method`] accepts.
fn caller_isolated_key_request(
    method: &str,
    arg: &[u8],
    caller: &Principal,
) -> Result<Vec<u8>, String> {
    let caller_path = caller.as_slice().to_vec();
    match method {
        "sign_with_ecdsa" => {
            let mut a: SignWithEcdsaArgs =
                candid::decode_one(arg).map_err(|e| format!("decode sign_with_ecdsa: {e}"))?;
            a.derivation_path.insert(0, caller_path);
            candid::encode_one(&a).map_err(|e| format!("encode sign_with_ecdsa: {e}"))
        }
        "ecdsa_public_key" => {
            let mut a: EcdsaPublicKeyArgs =
                candid::decode_one(arg).map_err(|e| format!("decode ecdsa_public_key: {e}"))?;
            a.canister_id = None;
            a.derivation_path.insert(0, caller_path);
            candid::encode_one(&a).map_err(|e| format!("encode ecdsa_public_key: {e}"))
        }
        "sign_with_schnorr" => {
            let mut a: SignWithSchnorrArgs =
                candid::decode_one(arg).map_err(|e| format!("decode sign_with_schnorr: {e}"))?;
            a.derivation_path.insert(0, caller_path);
            candid::encode_one(&a).map_err(|e| format!("encode sign_with_schnorr: {e}"))
        }
        "schnorr_public_key" => {
            let mut a: SchnorrPublicKeyArgs =
                candid::decode_one(arg).map_err(|e| format!("decode schnorr_public_key: {e}"))?;
            a.canister_id = None;
            a.derivation_path.insert(0, caller_path);
            candid::encode_one(&a).map_err(|e| format!("encode schnorr_public_key: {e}"))
        }
        "vetkd_derive_key" => {
            let mut a: VetkdDeriveKeyArgs =
                candid::decode_one(arg).map_err(|e| format!("decode vetkd_derive_key: {e}"))?;
            a.context = prefix_context(caller, &a.context);
            candid::encode_one(&a).map_err(|e| format!("encode vetkd_derive_key: {e}"))
        }
        "vetkd_public_key" => {
            let mut a: VetkdPublicKeyArgs =
                candid::decode_one(arg).map_err(|e| format!("decode vetkd_public_key: {e}"))?;
            a.canister_id = None;
            a.context = prefix_context(caller, &a.context);
            candid::encode_one(&a).map_err(|e| format!("encode vetkd_public_key: {e}"))
        }
        other => Err(format!("unhandled key method: {other}")),
    }
}

/// Length-tag `caller` and prepend it to a vetKD `context` blob. The length tag
/// (a principal is <= 29 bytes) makes the caller/context boundary unambiguous,
/// so a caller can't craft a `context` that collides with another caller's
/// isolated derivation.
fn prefix_context(caller: &Principal, context: &[u8]) -> Vec<u8> {
    let caller_bytes = caller.as_slice();
    let mut out = Vec::with_capacity(1 + caller_bytes.len() + context.len());
    out.push(caller_bytes.len() as u8);
    out.extend_from_slice(caller_bytes);
    out.extend_from_slice(context);
    out
}

// Candid mirrors of the management canister's key-API arguments. Kept local
// (like `ProxyInitArgs` on the backend) to avoid pulling in the management
// types; the shapes must match the interface exactly so a decode → rewrite →
// re-encode round-trip forwards a faithful request. An unmodeled future field
// or key variant fails the decode (fail-closed), which the caller sees as a
// `CallFailed` rather than a mis-derived key.

#[derive(CandidType, Deserialize)]
enum EcdsaCurve {
    #[serde(rename = "secp256k1")]
    Secp256k1,
    #[serde(rename = "secp256r1")]
    Secp256r1,
}

#[derive(CandidType, Deserialize)]
struct EcdsaKeyId {
    curve: EcdsaCurve,
    name: String,
}

#[derive(CandidType, Deserialize)]
struct SignWithEcdsaArgs {
    message_hash: Vec<u8>,
    derivation_path: Vec<Vec<u8>>,
    key_id: EcdsaKeyId,
}

#[derive(CandidType, Deserialize)]
struct EcdsaPublicKeyArgs {
    canister_id: Option<Principal>,
    derivation_path: Vec<Vec<u8>>,
    key_id: EcdsaKeyId,
}

#[derive(CandidType, Deserialize)]
enum SchnorrAlgorithm {
    #[serde(rename = "bip340secp256k1")]
    Bip340Secp256k1,
    #[serde(rename = "ed25519")]
    Ed25519,
}

#[derive(CandidType, Deserialize)]
struct SchnorrKeyId {
    algorithm: SchnorrAlgorithm,
    name: String,
}

#[derive(CandidType, Deserialize)]
struct SchnorrAuxBip341 {
    merkle_root_hash: Vec<u8>,
}

#[derive(CandidType, Deserialize)]
enum SchnorrAux {
    #[serde(rename = "bip341")]
    Bip341(SchnorrAuxBip341),
}

#[derive(CandidType, Deserialize)]
struct SignWithSchnorrArgs {
    message: Vec<u8>,
    derivation_path: Vec<Vec<u8>>,
    key_id: SchnorrKeyId,
    aux: Option<SchnorrAux>,
}

#[derive(CandidType, Deserialize)]
struct SchnorrPublicKeyArgs {
    canister_id: Option<Principal>,
    derivation_path: Vec<Vec<u8>>,
    key_id: SchnorrKeyId,
}

#[derive(CandidType, Deserialize)]
enum VetkdCurve {
    #[serde(rename = "bls12_381_g2")]
    Bls12381G2,
}

#[derive(CandidType, Deserialize)]
struct VetkdKeyId {
    curve: VetkdCurve,
    name: String,
}

#[derive(CandidType, Deserialize)]
struct VetkdPublicKeyArgs {
    canister_id: Option<Principal>,
    context: Vec<u8>,
    key_id: VetkdKeyId,
}

#[derive(CandidType, Deserialize)]
struct VetkdDeriveKeyArgs {
    input: Vec<u8>,
    context: Vec<u8>,
    transport_public_key: Vec<u8>,
    key_id: VetkdKeyId,
}

// --- Lifecycle -------------------------------------------------------------

#[ic_cdk::init]
fn init(args: InitArgs) {
    set_allowed_ranges(args.allowed_ranges);
    set_allowed_subnet(args.allowed_subnet);
    funding::configure(args.funding);
}

#[ic_cdk::post_upgrade]
fn post_upgrade(args: InitArgs) {
    set_allowed_ranges(args.allowed_ranges);
    set_allowed_subnet(args.allowed_subnet);
    funding::configure(args.funding);
}

// --- Endpoints -------------------------------------------------------------

/// Ingress messages are only accepted from controllers. Engine canisters reach
/// the proxy via inter-canister calls, which are not subject to the
/// `inspect_message` hook, so their range- or subnet-based authorization is
/// enforced in [`proxy`] instead. This hook only spares us the cost of
/// executing unauthorized *ingress* messages.
#[ic_cdk::inspect_message]
fn inspect_message() {
    if is_controller(&msg_caller()) {
        ic_cdk::api::accept_message();
    }
}

#[ic_cdk::update]
async fn proxy(args: ProxyArgs) -> ProxyResult {
    // The `inspect_message` hook denies unauthorized *ingress* messages, but
    // inter-canister calls bypass it, so we must re-check the caller here.
    let caller = msg_caller();
    let authorization = authorize(&caller).await?;
    if funding::is_top_up_request(&args.canister_id, &args.method) {
        return Err(ProxyError::CallFailed {
            reason: "only the proxy's own funding check asks its engine canister for a top-up"
                .to_string(),
        });
    }
    // A `CallFailed` rather than a new error case: callers decode
    // `ProxyResult` with their own mirrors, which an unknown variant breaks.
    if !may_relay(
        authorization,
        funding::is_configured(),
        &args.canister_id,
        &args.method,
    ) {
        return Err(ProxyError::CallFailed {
            reason: format!(
                "a proxy funded by its engine relays only to the management canister's \
                 threshold-key, http_request and bitcoin methods and to the system canisters \
                 (XRC, EVM RPC, SOL RPC, Bitcoin, Dogecoin): not {} on {}",
                args.method, args.canister_id
            ),
        });
    }

    // Threshold-key methods must be caller-isolated (see
    // `caller_isolated_key_request`); everything else is a blind pass-through.
    let forwarded_args = if is_key_derivation_method(&args.canister_id, &args.method) {
        match caller_isolated_key_request(&args.method, &args.args, &caller) {
            Ok(bytes) => bytes,
            Err(reason) => return Err(ProxyError::CallFailed { reason }),
        }
    } else {
        args.args
    };

    let res = Call::bounded_wait(args.canister_id, &args.method)
        .with_raw_args(&forwarded_args)
        .with_cycles(args.cycles)
        .await;
    match res {
        Ok(response) => {
            let result = response.into_bytes();
            Ok(ProxySucceed { result })
        }
        Err(call_failed) => match call_failed {
            CallFailed::InsufficientLiquidCycleBalance(e) => Err(ProxyError::InsufficientCycles {
                available: e.available,
                required: e.required,
            }),
            CallFailed::CallPerformFailed(_) => Err(ProxyError::CallFailed {
                reason: "call_perform failed synchronously".to_string(),
            }),
            CallFailed::CallRejected(e) => {
                let reject_code = match e.reject_code() {
                    Ok(code_name) => code_name.to_string(),
                    Err(_) => "UnrecognizedRejectCode".to_string(),
                };
                let raw_reject_code = e.raw_reject_code();
                let reject_message = e.reject_message().to_owned();
                let reason = format!(
                    "Call Rejected, reject_code: {} ({}), reject_message: {}",
                    reject_code, raw_reject_code, reject_message
                );
                Err(ProxyError::CallFailed { reason })
            }
        },
    }
}

/// Read back the canister-ID ranges currently authorized to use this proxy.
/// Handy for the control panel to display the proxy's configuration.
#[ic_cdk::query]
fn get_allowed_ranges() -> Vec<CanisterIdRange> {
    ALLOWED_RANGES.with(|r| r.borrow().clone())
}

/// Read back the subnet whose canisters may use this proxy, if it has one.
#[ic_cdk::query]
fn get_allowed_subnet() -> Option<Principal> {
    ALLOWED_SUBNET.with(Cell::get)
}

/// The proxy's balance, who tops it up, and how its last request went. Open
/// to anyone: a balance is no secret, and it spares a reader controllership
/// of the proxy just to show it.
#[ic_cdk::query]
fn get_funding() -> FundingStatus {
    funding::status()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(bytes: &[u8]) -> Principal {
        Principal::from_slice(bytes)
    }

    fn range(start: &[u8], end: &[u8]) -> CanisterIdRange {
        CanisterIdRange {
            start: p(start),
            end: p(end),
        }
    }

    #[test]
    fn contains_includes_both_endpoints() {
        let r = range(&[0x0a, 0x00], &[0x0a, 0xff]);
        assert!(r.contains(&p(&[0x0a, 0x00])));
        assert!(r.contains(&p(&[0x0a, 0xff])));
        assert!(r.contains(&p(&[0x0a, 0x80])));
    }

    #[test]
    fn contains_excludes_outside() {
        let r = range(&[0x0a, 0x00], &[0x0a, 0xff]);
        assert!(!r.contains(&p(&[0x09, 0xff])));
        assert!(!r.contains(&p(&[0x0b, 0x00])));
    }

    #[test]
    fn ranges_contain_scans_all_ranges() {
        let ranges = vec![
            range(&[0x01, 0x00], &[0x01, 0x10]),
            range(&[0x0a, 0x00], &[0x0a, 0xff]),
        ];
        assert!(ranges_contain(&ranges, &p(&[0x01, 0x05])));
        assert!(ranges_contain(&ranges, &p(&[0x0a, 0x80])));
        assert!(!ranges_contain(&ranges, &p(&[0x05, 0x00])));
    }

    #[test]
    fn ranges_contain_is_false_for_empty_config() {
        assert!(!ranges_contain(&[], &p(&[0x0a, 0x80])));
    }

    #[test]
    fn a_funded_proxy_relays_only_allow_listed_calls_for_a_range_caller() {
        let mgmt = Principal::management_canister();
        let cycles_ledger = Principal::from_text("um5iw-rqaaa-aaaaq-qaaba-cai").unwrap();
        let own_canister = p(&[0x0a, 0x00, 0x01]);
        for (target, method) in [
            (cycles_ledger, "deposit"),
            (mgmt, "deposit_cycles"),
            (mgmt, "create_canister"),
            (mgmt, "provisional_top_up_canister"),
            (own_canister, "anything"),
        ] {
            assert!(
                !may_relay(Authorization::InRange, true, &target, method),
                "{method} on {target}"
            );
        }
        assert!(may_relay(
            Authorization::InRange,
            true,
            &mgmt,
            "sign_with_ecdsa"
        ));
        assert!(may_relay(
            Authorization::InRange,
            true,
            &allow_list::EXCHANGE_RATE_CANISTER,
            "get_exchange_rate"
        ));
    }

    #[test]
    fn controllers_and_an_unfunded_proxys_callers_keep_the_blind_relay() {
        let cycles_ledger = Principal::from_text("um5iw-rqaaa-aaaaq-qaaba-cai").unwrap();
        // The engine canister sends a deleted proxy's cycles home this way.
        assert!(may_relay(
            Authorization::Controller,
            true,
            &cycles_ledger,
            "deposit"
        ));
        // A card-paid proxy's cycles are its payer's.
        assert!(may_relay(
            Authorization::InRange,
            false,
            &cycles_ledger,
            "deposit"
        ));
    }

    #[test]
    fn a_subnet_verdict_maps_onto_the_existing_errors() {
        let caller = p(&[0x0a, 0x00, 0x01]);
        // On the subnet: relayed as a range caller, allow-list and all.
        assert!(matches!(
            subnet_authorization(&caller, Verdict::OnSubnet),
            Ok(Authorization::InRange)
        ));
        assert!(matches!(
            subnet_authorization(&caller, Verdict::NotOnSubnet),
            Err(ProxyError::UnauthorizedUser)
        ));
        match subnet_authorization(&caller, Verdict::Unverified("stopped".to_string())) {
            Err(ProxyError::CallFailed { reason }) => {
                assert!(
                    reason.contains("stopped") && reason.contains("retry"),
                    "{reason}"
                )
            }
            other => panic!("expected a CallFailed to retry, got {other:?}"),
        }
    }

    #[test]
    fn key_method_matcher_only_matches_mgmt_key_methods() {
        let mgmt = Principal::management_canister();
        assert!(is_key_derivation_method(&mgmt, "sign_with_ecdsa"));
        assert!(is_key_derivation_method(&mgmt, "ecdsa_public_key"));
        assert!(is_key_derivation_method(&mgmt, "sign_with_schnorr"));
        assert!(is_key_derivation_method(&mgmt, "vetkd_derive_key"));
        assert!(is_key_derivation_method(&mgmt, "vetkd_public_key"));
        // Non-key management methods are pass-through.
        assert!(!is_key_derivation_method(&mgmt, "raw_rand"));
        // Same method name on a non-management target is not rewritten.
        assert!(!is_key_derivation_method(
            &p(&[0x0a, 0x00]),
            "sign_with_ecdsa"
        ));
    }

    #[test]
    fn ecdsa_sign_prepends_caller_and_preserves_the_rest() {
        let caller = p(&[0x0a, 0x01, 0x02]);
        let original = SignWithEcdsaArgs {
            message_hash: vec![1, 2, 3, 4],
            derivation_path: vec![b"app-path".to_vec()],
            key_id: EcdsaKeyId {
                curve: EcdsaCurve::Secp256k1,
                name: "key_1".to_string(),
            },
        };
        let arg = candid::encode_one(&original).unwrap();

        let rewritten = caller_isolated_key_request("sign_with_ecdsa", &arg, &caller).unwrap();
        let decoded: SignWithEcdsaArgs = candid::decode_one(&rewritten).unwrap();

        // Caller is prepended; the original path and other fields are untouched.
        assert_eq!(
            decoded.derivation_path,
            vec![caller.as_slice().to_vec(), b"app-path".to_vec()]
        );
        assert_eq!(decoded.message_hash, vec![1, 2, 3, 4]);
        assert_eq!(decoded.key_id.name, "key_1");
    }

    #[test]
    fn ecdsa_public_key_forces_canister_id_none_and_prefixes() {
        let caller = p(&[0x0a, 0x09]);
        let original = EcdsaPublicKeyArgs {
            // A caller-supplied override must be dropped so a caller can only
            // ever read its own key material.
            canister_id: Some(p(&[0xde, 0xad, 0xbe, 0xef])),
            derivation_path: vec![],
            key_id: EcdsaKeyId {
                curve: EcdsaCurve::Secp256k1,
                name: "key_1".to_string(),
            },
        };
        let arg = candid::encode_one(&original).unwrap();

        let rewritten = caller_isolated_key_request("ecdsa_public_key", &arg, &caller).unwrap();
        let decoded: EcdsaPublicKeyArgs = candid::decode_one(&rewritten).unwrap();

        assert_eq!(decoded.canister_id, None);
        assert_eq!(decoded.derivation_path, vec![caller.as_slice().to_vec()]);
    }

    #[test]
    fn ecdsa_requests_on_secp256r1_keep_their_curve() {
        let caller = p(&[0x0a, 0x05]);
        let key_id = || EcdsaKeyId {
            curve: EcdsaCurve::Secp256r1,
            name: "key_1".to_string(),
        };

        let sign = candid::encode_one(SignWithEcdsaArgs {
            message_hash: vec![1; 32],
            derivation_path: vec![b"app-path".to_vec()],
            key_id: key_id(),
        })
        .unwrap();
        let rewritten = caller_isolated_key_request("sign_with_ecdsa", &sign, &caller).unwrap();
        let decoded: SignWithEcdsaArgs = candid::decode_one(&rewritten).unwrap();
        assert!(matches!(decoded.key_id.curve, EcdsaCurve::Secp256r1));
        assert_eq!(
            decoded.derivation_path,
            vec![caller.as_slice().to_vec(), b"app-path".to_vec()]
        );

        let public_key = candid::encode_one(EcdsaPublicKeyArgs {
            canister_id: None,
            derivation_path: vec![],
            key_id: key_id(),
        })
        .unwrap();
        let rewritten =
            caller_isolated_key_request("ecdsa_public_key", &public_key, &caller).unwrap();
        let decoded: EcdsaPublicKeyArgs = candid::decode_one(&rewritten).unwrap();
        assert!(matches!(decoded.key_id.curve, EcdsaCurve::Secp256r1));
        assert_eq!(decoded.derivation_path, vec![caller.as_slice().to_vec()]);
    }

    #[test]
    fn schnorr_sign_prepends_caller_and_preserves_aux() {
        let caller = p(&[0x0a, 0x03]);
        let original = SignWithSchnorrArgs {
            message: vec![9, 9, 9],
            derivation_path: vec![b"p".to_vec()],
            key_id: SchnorrKeyId {
                algorithm: SchnorrAlgorithm::Bip340Secp256k1,
                name: "key_1".to_string(),
            },
            aux: Some(SchnorrAux::Bip341(SchnorrAuxBip341 {
                merkle_root_hash: vec![7; 32],
            })),
        };
        let arg = candid::encode_one(&original).unwrap();

        let rewritten = caller_isolated_key_request("sign_with_schnorr", &arg, &caller).unwrap();
        let decoded: SignWithSchnorrArgs = candid::decode_one(&rewritten).unwrap();

        assert_eq!(
            decoded.derivation_path,
            vec![caller.as_slice().to_vec(), b"p".to_vec()]
        );
        assert_eq!(decoded.message, vec![9, 9, 9]);
        assert!(matches!(decoded.aux, Some(SchnorrAux::Bip341(_))));
    }

    #[test]
    fn vetkd_prefixes_caller_into_context_length_tagged() {
        let caller = p(&[0x0a, 0x07, 0x07, 0x07]);
        let original = VetkdDeriveKeyArgs {
            input: vec![1, 2],
            context: b"ctx".to_vec(),
            transport_public_key: vec![3, 4, 5],
            key_id: VetkdKeyId {
                curve: VetkdCurve::Bls12381G2,
                name: "key_1".to_string(),
            },
        };
        let arg = candid::encode_one(&original).unwrap();

        let rewritten = caller_isolated_key_request("vetkd_derive_key", &arg, &caller).unwrap();
        let decoded: VetkdDeriveKeyArgs = candid::decode_one(&rewritten).unwrap();

        let cb = caller.as_slice();
        let mut expected_ctx = vec![cb.len() as u8];
        expected_ctx.extend_from_slice(cb);
        expected_ctx.extend_from_slice(b"ctx");
        assert_eq!(decoded.context, expected_ctx);
        // The rest of the request is forwarded unchanged.
        assert_eq!(decoded.input, vec![1, 2]);
        assert_eq!(decoded.transport_public_key, vec![3, 4, 5]);
    }

    #[test]
    fn distinct_callers_get_distinct_derivations() {
        let a = p(&[0x0a, 0x01]);
        let b = p(&[0x0a, 0x02]);
        // Same user-supplied path for both callers.
        let mk = |c: &Principal| {
            let args = SignWithEcdsaArgs {
                message_hash: vec![0],
                derivation_path: vec![b"same".to_vec()],
                key_id: EcdsaKeyId {
                    curve: EcdsaCurve::Secp256k1,
                    name: "key_1".to_string(),
                },
            };
            let enc = candid::encode_one(&args).unwrap();
            let out = caller_isolated_key_request("sign_with_ecdsa", &enc, c).unwrap();
            candid::decode_one::<SignWithEcdsaArgs>(&out)
                .unwrap()
                .derivation_path
        };
        // Despite the identical user path, the enforced caller prefix keeps the
        // two derivations distinct.
        assert_ne!(mk(&a), mk(&b));
    }
}
