/// engine-operator DNS-provider API configuration.
///
/// The endpoints and API key an engine's own nodes use to drive their DNS
/// provider. Its purpose is the ACME **dns-01** challenge: to renew a
/// certificate the node has to write a `_acme-challenge` TXT record into the
/// zone, which needs a provider credential the node has no other way to get.
///
/// **One key, many URLs.** The key authenticates against the DNS *service*,
/// not against a single host, so an engine holds one credential and a list of
/// endpoints that accept it. That is why editing the endpoint list does not
/// touch the key (see `main.mo`'s `setDnsApi`): they are one config unit, but
/// the secret belongs to the service rather than to any one address in it.
///
/// They are READ apart — the URLs are ordinary configuration any ACL member
/// may see, while the key is a credential only the engine's own nodes may
/// read.
///
/// NOTE ON SECRECY: canister state is replicated, so `key` is readable by
/// every replica of the engine's subnet. Those replicas ARE the engine's
/// nodes — the intended readers — so that is not a leak here. The access
/// checks in `main.mo` guard callers OUTSIDE the subnet; this is not a vault.

import Blob "mo:core/Blob";
import Char "mo:core/Char";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Text "mo:core/Text";

module {

	/// The provider endpoints plus the single API key they all accept.
	/// `urls` is never empty — see `make`.
	public type Config = {
		urls : [Text];
		key : Text;
	};

	/// Length of a canister-generated API key, in characters.
	public let GENERATED_KEY_LENGTH : Nat = 20;

	/// Alphabet for generated keys — base64url's, and URL-safe so a key can
	/// go in a header or a query string untouched.
	///
	/// 64 symbols is the load-bearing detail: 256 is an exact multiple of 64,
	/// so mapping a uniform byte with `byte % 64` is itself uniform. A 62-char
	/// alphanumeric alphabet would skew the first 8 symbols slightly (256 mod
	/// 62 = 8) and would need rejection sampling to fix.
	///
	/// 20 symbols × 6 bits = 120 bits of entropy.
	///
	/// Held as `Text` rather than `[Char]` because a module-level `let` must
	/// be a static expression; it is converted once per generated key, which
	/// costs nothing at this size.
	let ALPHABET : Text = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

	public class Api() {

		/// Derive a [`GENERATED_KEY_LENGTH`]-character key from `entropy`
		/// (expected: `raw_rand`'s 32 bytes). Returns `#err` when `entropy`
		/// is too short, rather than trapping or silently producing a
		/// shorter — i.e. weaker — key.
		public func keyFromEntropy(entropy : Blob) : { #ok : Text; #err : Text } {
			let bytes = Blob.toArray(entropy);
			if (bytes.size() < GENERATED_KEY_LENGTH) {
				return #err(
					"expected at least " # Nat.toText(GENERATED_KEY_LENGTH)
					# " bytes of entropy, got " # Nat.toText(bytes.size())
				);
			};
			let alphabet = Text.toArray(ALPHABET);
			var key = "";
			var i = 0;
			while (i < GENERATED_KEY_LENGTH) {
				key #= Char.toText(alphabet[Nat8.toNat(bytes[i]) % alphabet.size()]);
				i += 1;
			};
			#ok(key);
		};

		/// Build a config, rejecting an empty URL list, an empty URL within
		/// it, or an empty key. Unsetting is not supported: a node holding a
		/// stale credential is safer than one holding none, so there is no
		/// way to blank this out.
		public func make(urls : [Text], key : Text) : { #ok : Config; #err : Text } {
			if (urls.size() == 0) return #err("at least one url is required");
			for (url in urls.vals()) {
				if (url == "") return #err("url must not be empty");
			};
			if (key == "") return #err("key must not be empty");
			#ok({ urls; key });
		};

		/// The configured endpoints, or `null` before `setDnsApi` has run.
		/// Distinct from `?[]`, which `make` cannot produce.
		public func urls(c : ?Config) : ?[Text] {
			switch (c) {
				case null null;
				case (?config) ?config.urls;
			};
		};

		/// The configured API key, or `null` before `setDnsApi` has run.
		public func key(c : ?Config) : ?Text {
			switch (c) {
				case null null;
				case (?config) ?config.key;
			};
		};
	};
};
