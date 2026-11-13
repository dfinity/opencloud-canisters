/// The per-subscription write claim: a single-writer lock that every
/// managed write, and the settlement pass, holds across its awaits.
///
/// Released in a `finally` so a trap mid-drive never wedges an engine. A
/// claim cannot be taken over: an expiry would let a second holder start
/// while a slow call's continuation is still live, and its balance read or
/// write would then interleave with that call — for a settlement transfer,
/// exactly the window the claim exists to close. The one way a claim
/// outlives its holder is a call that never returns, which also blocks the
/// canister from stopping and is an incident in its own right; the upgrade
/// that resolves it clears these, being transient.
///
/// Each holder writes its own `try … finally`: moc requires an `async*`
/// result to be a shared type, which a type parameter never is (M0033), so
/// no generic `withClaim(id, body)` can run every holder's body.

import Map "mo:core/Map";
import Nat "mo:core/Nat";

import Subscriptions "./Subscriptions";
import Types "./Types";

module {

	/// The refusal of a write that finds its subscription's claim held: the
	/// caller retries.
	public let BUSY_TEXT : Text = "another write is in flight for this engine";

	public let BUSY : Types.EngineError = #BadRequest(BUSY_TEXT);

	public class Service(subscriptions : Subscriptions.Service) {

		let claims = Map.empty<Types.SubscriptionId, ()>();

		/// Take the subscription's claim: `false` while another write holds it.
		public func claim(id : Types.SubscriptionId) : Bool {
			switch (Map.get(claims, Nat.compare, id)) {
				case (?_) false;
				case null {
					Map.add(claims, Nat.compare, id, ());
					true;
				};
			};
		};

		public func release(id : Types.SubscriptionId) = Map.remove(claims, Nat.compare, id);

		/// Whether a managed write holds the subscription's claim right now. A
		/// write that does not await checks it, and refuses rather than move a
		/// row a managed step is half-way through — a membership change or an
		/// adoption checks the row before its awaits and must find it unmoved
		/// after them; a write that awaits takes the claim like every managed
		/// write.
		public func inFlight(id : Types.SubscriptionId) : Bool = Map.containsKey(claims, Nat.compare, id);

		/// Whether any write holds a claim.
		public func anyInFlight() : Bool = not Map.isEmpty(claims);

		/// The legacy engine writes take the write claim of the engine's
		/// subscription, when it has one, so they never interleave with a
		/// managed step's await: a `create_engine` in flight would otherwise
		/// come back to an engine that is gone and leave its new subnet to no
		/// one. An engine without a subscription has nothing to contend with.
		public func claimEngine(engineId : Types.EngineId) : Types.Result<?Types.SubscriptionId> {
			switch (subscriptions.idForEngine(engineId)) {
				case null #ok(null);
				case (?subId) {
					if (claim(subId)) #ok(?subId) else #err(BUSY);
				};
			};
		};

		public func releaseEngine(claimed : ?Types.SubscriptionId) {
			switch (claimed) {
				case (?subId) release(subId);
				case null ();
			};
		};
	};
};
