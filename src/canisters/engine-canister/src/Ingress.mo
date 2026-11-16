/// Which ingress messages the canister takes at all (`main.mo`'s `inspect`):
/// the ones that could succeed, at a size a caller of the method ever sends.
/// Not the access check — inspection runs on one replica, and never for a
/// call from another canister — so every method checks its caller again.

import Principal "mo:core/Principal";

module {

	/// The largest argument a method takes as ingress, but for the wasm
	/// uploads. A reservation of a few dozen nodes, an engine's backfill or a
	/// page of ids is a few KB.
	public let MAX_ARG_BYTES : Nat = 65_536;

	public type Rule = {
		/// A query, or an update anyone may make (`tickSubscription`): any
		/// caller, the anonymous principal included.
		#anyone;
		/// An update that refuses the anonymous principal unless it is a
		/// platform admin or a controller, as a local stack installs it.
		#signedIn;
		/// A wasm upload: a platform admin's or a controller's, as large as
		/// the protocol lets ingress be.
		#privileged;
	};

	/// Whether `caller` may send a `rule` method an argument of `argBytes`.
	/// `privileged`: the caller is a platform admin or a controller.
	public func accepts(rule : Rule, caller : Principal, privileged : Bool, argBytes : Nat) : Bool {
		switch (rule) {
			case (#privileged) privileged;
			case (#anyone) argBytes <= MAX_ARG_BYTES;
			case (#signedIn) argBytes <= MAX_ARG_BYTES and (privileged or not Principal.isAnonymous(caller));
		};
	};
};
