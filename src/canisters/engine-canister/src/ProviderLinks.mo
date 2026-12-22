/// Console principals a node provider has linked to itself.
///
/// A node provider's principal is usually a hardware key, which can sign a
/// command but not sign in to a web console. So the provider signs in to the
/// console with Internet Identity, which gives it a second principal, and
/// links that principal to itself with one call made with its provider key
/// (`linkProviderPrincipal`). From then on the linked principal acts for the
/// provider: it sets the provider's prices and reads its nodes and earnings.
///
/// Keyed by the linked principal, so each one acts for one provider at most.
/// A provider may link several (`MAX_LINKS_PER_PROVIDER`), one per person
/// who runs its console. A link acts only while its provider is vetted; one
/// left behind by an unvetted provider stays, inert, until it is removed.

import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";

import Types "./Types";

module {

	/// Linked principals one provider may hold. Bounds `listProviderLinks`;
	/// the store as a whole is bounded by the vetted providers, whom only a
	/// platform admin adds.
	public let MAX_LINKS_PER_PROVIDER : Nat = 16;

	public type Store = Map.Map<Principal, Types.ProviderLink>;

	public class Service(store : Store) {

		public func get(linked : Principal) : ?Types.ProviderLink = Map.get(store, Principal.compare, linked);

		public func forProvider(provider : Principal) : [Types.ProviderLink] {
			Iter.toArray(Iter.filter(Map.values(store), func(l : Types.ProviderLink) : Bool = Principal.equal(l.provider, provider)));
		};

		/// Link `linked` to `provider`. Linking one already linked to the same
		/// provider answers the link it has. The caller has checked that
		/// `provider` is vetted and `linked` is not.
		public func link(provider : Principal, linked : Principal, now : Types.Timestamp) : Types.Result<Types.ProviderLink> {
			if (Principal.isAnonymous(linked)) {
				return #err(#BadRequest("the anonymous principal can't be linked"));
			};
			if (Principal.equal(linked, provider)) {
				return #err(#BadRequest("a provider acts for itself already"));
			};
			switch (get(linked)) {
				case (?existing) {
					if (Principal.equal(existing.provider, provider)) return #ok(existing);
					return #err(#AlreadyExists);
				};
				case null ();
			};
			if (forProvider(provider).size() >= MAX_LINKS_PER_PROVIDER) {
				return #err(#BadRequest("a provider links at most " # Nat.toText(MAX_LINKS_PER_PROVIDER) # " principals"));
			};
			let entry : Types.ProviderLink = { principal = linked; provider; linked_at = now };
			Map.add(store, Principal.compare, linked, entry);
			#ok(entry);
		};

		public func unlink(linked : Principal) = Map.remove(store, Principal.compare, linked);
	};
};
