/// engine-operator custom-domain storage.
///
/// Holds the engine's custom domains — the list previously kept in the
/// backend DB and uploaded to a separate custom-domain asset canister as
/// `/.well-known/ic-domains`. Storing it on the operator lets us drop
/// that asset canister: the operator now serves the file itself over
/// HTTP (see `Http.mo`).
///
/// Domains are a `Set<Text>` keyed by the FQDN, so adds are idempotent
/// and order-insensitive. Helpers mutate the passed set in place (as with
/// `Acl.mo`'s members map); the `Api` is stateless and instantiated once
/// in `main.mo`.

import Set "mo:core/Set";
import Text "mo:core/Text";

module {

	/// The set of custom-domain FQDNs the engine claims.
	public type Domains = Set.Set<Text>;

	public class Api() {

		public func empty() : Domains = Set.empty<Text>();

		/// Add `domain` to the set. Idempotent — returns whether the set
		/// changed (i.e. the domain was newly added).
		public func add(d : Domains, domain : Text) : Bool {
			if (Set.contains(d, Text.compare, domain)) {
				false;
			} else {
				Set.add(d, Text.compare, domain);
				true;
			};
		};

		/// Remove `domain` from the set. Returns whether the set changed
		/// (i.e. the domain was present).
		public func remove(d : Domains, domain : Text) : Bool {
			if (Set.contains(d, Text.compare, domain)) {
				Set.remove(d, Text.compare, domain);
				true;
			} else {
				false;
			};
		};

		/// Whether `domain` is claimed.
		public func contains(d : Domains, domain : Text) : Bool = Set.contains(d, Text.compare, domain);

		/// All claimed domains, sorted (the `Set` iterates in `Text`
		/// order, giving a stable, deterministic `/.well-known/ic-domains`
		/// body regardless of insertion order).
		public func list(d : Domains) : [Text] = Set.toArray(d);
	};
};
