//! What a caller authorized only by its canister-ID range, or by its subnet
//! (see [`crate::caller_subnet`]), may reach through a proxy its engine funds.
//!
//! An engine-funded proxy asks its engine canister for a top-up whenever it
//! runs low, out of the engine's billing account (see [`crate::funding`]).
//! Relaying anything for its range callers would let them move that balance
//! out: a call carrying the proxy's cycles to the cycles ledger's `deposit`,
//! the management canister's `deposit_cycles` or `create_canister`, or any
//! canister of their own turns the engine's billing cycles — coupon and
//! treasury deposits included, which are never refunded — into cycles they
//! hold, and the proxy refills. So such a proxy relays for them only what a
//! proxy exists for: the management canister's threshold-key, HTTPS-outcall
//! and Bitcoin methods, and the system canisters in [`SYSTEM_CANISTERS`]. Each
//! of those charges for a service and keeps or burns what it charges; what it
//! does not use comes back to the proxy, never to the caller.
//!
//! An allow-list rather than a deny-list of methods: a deny-list is beaten by
//! any canister that forwards the cycles it is sent. And no cap on the cycles
//! a call carries: an EVM RPC or HTTPS-outcall request can legitimately need
//! more than a cap that would make a drain slow.
//!
//! The proxy's controllers keep a blind relay — the engine canister sends a
//! deleted proxy's cycles home through it — and so does a proxy nobody funds
//! (card-paid, topped up from outside), whose cycles are its payer's.
//!
//! The ids are mainnet's, fixed in the code so that no install argument — and
//! no one who can shape one — widens them. PocketIC creates a canister at any
//! of them (`create_canister_with_id`), and the VM testnet installs its XRC
//! mock at the mainnet id, so tests reach a stand-in where the real one lives.

use candid::Principal;

/// The exchange-rate canister, `uf6dk-hyaaa-aaaaq-qaaaq-cai`.
pub const EXCHANGE_RATE_CANISTER: Principal =
    Principal::from_slice(&[0x00, 0x00, 0x00, 0x00, 0x02, 0x10, 0x00, 0x01, 0x01, 0x01]);
/// The EVM RPC canister, `7hfb6-caaaa-aaaar-qadga-cai`.
pub const EVM_RPC_CANISTER: Principal =
    Principal::from_slice(&[0x00, 0x00, 0x00, 0x00, 0x02, 0x30, 0x00, 0xcc, 0x01, 0x01]);
/// The SOL RPC canister, `tghme-zyaaa-aaaar-qarca-cai`.
pub const SOL_RPC_CANISTER: Principal =
    Principal::from_slice(&[0x00, 0x00, 0x00, 0x00, 0x02, 0x30, 0x04, 0x44, 0x01, 0x01]);
/// The Bitcoin mainnet canister, `ghsi2-tqaaa-aaaan-aaaca-cai`.
pub const BITCOIN_MAINNET_CANISTER: Principal =
    Principal::from_slice(&[0x00, 0x00, 0x00, 0x00, 0x01, 0xa0, 0x00, 0x04, 0x01, 0x01]);
/// The Bitcoin testnet canister, `g4xu7-jiaaa-aaaan-aaaaq-cai`.
pub const BITCOIN_TESTNET_CANISTER: Principal =
    Principal::from_slice(&[0x00, 0x00, 0x00, 0x00, 0x01, 0xa0, 0x00, 0x01, 0x01, 0x01]);
/// The Dogecoin mainnet canister, `gordg-fyaaa-aaaan-aaadq-cai`.
pub const DOGECOIN_MAINNET_CANISTER: Principal =
    Principal::from_slice(&[0x00, 0x00, 0x00, 0x00, 0x01, 0xa0, 0x00, 0x07, 0x01, 0x01]);

/// The NNS-controlled canisters an engine-funded proxy relays any method to
/// for its range callers. None of them pays cycles out to a destination its
/// caller names.
pub const SYSTEM_CANISTERS: [Principal; 6] = [
    EXCHANGE_RATE_CANISTER,
    EVM_RPC_CANISTER,
    SOL_RPC_CANISTER,
    BITCOIN_MAINNET_CANISTER,
    BITCOIN_TESTNET_CANISTER,
    DOGECOIN_MAINNET_CANISTER,
];

/// The management-canister methods an engine-funded proxy relays for its
/// range callers: threshold signing and vetKD (caller-isolated, see
/// `caller_isolated_key_request`), HTTPS outcalls and the Bitcoin API. Not
/// `deposit_cycles`, `create_canister`, the `provisional_*` methods or any
/// other, which would hand the proxy's cycles to a canister of the caller's
/// choosing.
pub const MANAGEMENT_METHODS: [&str; 12] = [
    "sign_with_ecdsa",
    "ecdsa_public_key",
    "sign_with_schnorr",
    "schnorr_public_key",
    "vetkd_derive_key",
    "vetkd_public_key",
    "http_request",
    "bitcoin_get_balance",
    "bitcoin_get_utxos",
    "bitcoin_send_transaction",
    "bitcoin_get_current_fee_percentiles",
    "bitcoin_get_block_headers",
];

/// Whether a caller authorized only by range or subnet may have `method` on
/// `target` relayed by an engine-funded proxy.
pub fn range_caller_may_reach(target: &Principal, method: &str) -> bool {
    if *target == Principal::management_canister() {
        return MANAGEMENT_METHODS.contains(&method);
    }
    SYSTEM_CANISTERS.contains(target)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_system_canister_ids_are_mainnets() {
        let expected = [
            (EXCHANGE_RATE_CANISTER, "uf6dk-hyaaa-aaaaq-qaaaq-cai"),
            (EVM_RPC_CANISTER, "7hfb6-caaaa-aaaar-qadga-cai"),
            (SOL_RPC_CANISTER, "tghme-zyaaa-aaaar-qarca-cai"),
            (BITCOIN_MAINNET_CANISTER, "ghsi2-tqaaa-aaaan-aaaca-cai"),
            (BITCOIN_TESTNET_CANISTER, "g4xu7-jiaaa-aaaan-aaaaq-cai"),
            (DOGECOIN_MAINNET_CANISTER, "gordg-fyaaa-aaaan-aaadq-cai"),
        ];
        for (id, text) in expected {
            assert_eq!(id.to_text(), text);
        }
    }

    #[test]
    fn any_method_of_a_system_canister_is_reachable() {
        assert!(range_caller_may_reach(
            &EXCHANGE_RATE_CANISTER,
            "get_exchange_rate"
        ));
        assert!(range_caller_may_reach(&EVM_RPC_CANISTER, "eth_getLogs"));
        assert!(range_caller_may_reach(
            &BITCOIN_MAINNET_CANISTER,
            "bitcoin_get_utxos"
        ));
    }

    #[test]
    fn only_the_listed_management_methods_are_reachable() {
        let mgmt = Principal::management_canister();
        for method in MANAGEMENT_METHODS {
            assert!(range_caller_may_reach(&mgmt, method), "{method}");
        }
        for method in [
            "deposit_cycles",
            "create_canister",
            "provisional_create_canister_with_cycles",
            "provisional_top_up_canister",
            "install_code",
            "raw_rand",
        ] {
            assert!(!range_caller_may_reach(&mgmt, method), "{method}");
        }
    }

    #[test]
    fn no_other_canister_is_reachable() {
        let cycles_ledger = Principal::from_text("um5iw-rqaaa-aaaaq-qaaba-cai").unwrap();
        assert!(!range_caller_may_reach(&cycles_ledger, "deposit"));
        assert!(!range_caller_may_reach(&cycles_ledger, "icrc1_transfer"));
        // A method name the management canister allows means nothing on any
        // other canister.
        let elsewhere = Principal::from_slice(&[0x0a, 0x00, 0x01]);
        assert!(!range_caller_may_reach(&elsewhere, "sign_with_ecdsa"));
        assert!(!range_caller_may_reach(&elsewhere, "http_request"));
    }
}
