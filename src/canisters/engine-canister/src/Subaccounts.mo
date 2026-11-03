/// Pure derivation of a subscription's billing + freeze subaccounts.
/// Derived on demand, never stored; the off-chain adapter recomputes the
/// same address to route deposits. Scheme:
///
///   subaccount(subId, purpose) =
///     sha256( DOMAIN_SEP || [SCHEME_VERSION] || purpose_tag || subIdText )
///
///   subIdText      = decimal digits of the Nat id (UTF-8)
///   purpose_tag    ∈ { "billing", "freeze" }   (UTF-8)
///   SCHEME_VERSION = 1                          (version byte)
///   DOMAIN_SEP     = "engine-canister/subaccount"
///
/// The 32-byte output is an ICRC-1 subaccount on the cycles ledger; the
/// version byte lets the scheme change without rehoming funded addresses.

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Text "mo:core/Text";
import Sha256 "mo:sha2/Sha256";

import Types "./Types";

module {

	public let SCHEME_VERSION : Nat8 = 1;

	// A `func`, not a top-level `let`: `Text.encodeUtf8` is non-static
	// (moc M0014 forbids those at module level).
	func domainSep() : Blob = Text.encodeUtf8("engine-canister/subaccount");

	public type Purpose = { #billing; #freeze };

	/// ICRC-1 account: holder principal + 32-byte subaccount.
	public type Account = {
		owner : Principal;
		subaccount : Blob;
	};

	func purposeTag(p : Purpose) : Blob {
		switch (p) {
			case (#billing) Text.encodeUtf8("billing");
			case (#freeze) Text.encodeUtf8("freeze");
		};
	};

	func concat(parts : [Blob]) : Blob {
		let bytes = List.empty<Nat8>();
		for (part in parts.vals()) {
			for (b in Blob.toArray(part).vals()) { List.add(bytes, b) };
		};
		Array.toBlob(List.toArray(bytes));
	};

	/// The 32-byte subaccount for `(subId, purpose)`.
	public func derive(subId : Types.SubscriptionId, purpose : Purpose) : Blob {
		let preimage = concat([
			domainSep(),
			Array.toBlob([SCHEME_VERSION]),
			purposeTag(purpose),
			Text.encodeUtf8(Nat.toText(subId))
		]);
		Sha256.fromBlob(#sha256, preimage);
	};

	public func billing(subId : Types.SubscriptionId) : Blob = derive(subId, #billing);

	public func freeze(subId : Types.SubscriptionId) : Blob = derive(subId, #freeze);

	/// The full ICRC-1 account for `(subId, purpose)` held by `self`.
	public func account(self : Principal, subId : Types.SubscriptionId, purpose : Purpose) : Account = {
		owner = self;
		subaccount = derive(subId, purpose);
	};
};
