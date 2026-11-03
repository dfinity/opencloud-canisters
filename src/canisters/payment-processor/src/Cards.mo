/// Card handles: the opaque `card-<n>` the backend names a payer's saved
/// payment method by. One per (payer, Stripe payment method), minted the
/// first time the method is seen (listed on the payer's customer, saved by
/// a page, imported) and stable for its life. The Stripe id behind a handle
/// leaves the canister only in the auditors' records.

import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Types "./Types";

module {

	public type Store = Map.Map<Types.CardHandle, Types.CardRecord>;
	/// `<payer>/<payment method>` → its handle.
	public type ByMethod = Map.Map<Text, Types.CardHandle>;

	public let PREFIX : Text = "card-";

	public func methodKey(payer : Principal, paymentMethod : Text) : Text = Principal.toText(payer) # "/" # paymentMethod;

	public func handleOf(n : Nat) : Types.CardHandle = PREFIX # Nat.toText(n);

	/// Whether `handle` has the shape this canister mints: `card-` and digits.
	public func isHandle(handle : Text) : Bool {
		let ?digits = Text.stripStart(handle, #text PREFIX) else return false;
		if (digits.size() == 0 or digits.size() > 20) return false;
		for (c in digits.chars()) if (c < '0' or c > '9') return false;
		true;
	};

	/// A payment method id as Stripe writes one: `pm_…`, or a legacy
	/// `card_…`, of id characters only.
	public func isPaymentMethodId(id : Text) : Bool {
		if (not (Text.startsWith(id, #text "pm_") or Text.startsWith(id, #text "card_"))) return false;
		if (id.size() > 255) return false;
		for (c in id.chars()) {
			if (not ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_')) return false;
		};
		true;
	};

	public class Service(store : Store, byMethod : ByMethod, nextId : () -> Nat, bumpId : () -> ()) {

		public func get(handle : Types.CardHandle) : ?Types.CardRecord = Map.get(store, Text.compare, handle);

		/// The handle of the payer's method, minted on first sight. A method
		/// seen again under another customer of the payer (an import that
		/// replaced their customer) keeps its handle and moves to it.
		public func handleFor(payer : Principal, customer : Text, paymentMethod : Text, now : Types.Timestamp) : Types.CardHandle {
			let key = methodKey(payer, paymentMethod);
			switch (Map.get(byMethod, Text.compare, key)) {
				case (?handle) {
					switch (get(handle)) {
						case (?record) if (record.customer != customer) Map.add(store, Text.compare, handle, { record with customer });
						case null {};
					};
					handle;
				};
				case null {
					let handle = handleOf(nextId());
					bumpId();
					Map.add(store, Text.compare, handle, { payer; customer; payment_method = paymentMethod; minted_at = now });
					Map.add(byMethod, Text.compare, key, handle);
					handle;
				};
			};
		};

		public func size() : Nat = Map.size(store);
	};
};
