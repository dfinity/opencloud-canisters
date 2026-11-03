/// engine-operator subnet-membership tracking.
///
/// The set of node ids that make up the engine's OWN subnet, refreshed on
/// a timer from the NNS registry (see `Registry.mo` / `main.mo`). Purely
/// TRANSIENT: it is a cache of registry state, so it is NOT persisted —
/// after an upgrade the timer refetches it (the post-upgrade one-shot in
/// `main.mo`), and there is nothing to (de)serialize across the boundary.
///
/// Alongside the node ids we keep two bits of freshness metadata:
///   * `last_success_at` — the time of the last SUCCESSFUL refetch (`null`
///     until the first one completes).
///   * `last_error`      — the message of the most recent FAILED refetch
///     (`null` once a later refetch succeeds; a success clears it).
///
/// The nodes are only replaced on a fully-successful refetch: a failed
/// registry read leaves the last-known-good `nodes` untouched and only
/// records `last_error`.

import Array "mo:core/Array";
import Principal "mo:core/Principal";
import Time "mo:core/Time";

module {

	/// The tracked membership plus freshness metadata. `var` fields, held
	/// transiently by the actor (see `main.mo`).
	public type State = {
		var subnetId : ?Principal;
		var nodes : [Principal];
		var lastSuccessAt : ?Int;
		var lastError : ?Text;
	};

	public class Api() {

		/// A fresh, empty state — no subnet resolved, no nodes fetched yet.
		public func initState() : State = {
			var subnetId = null;
			var nodes = [];
			var lastSuccessAt = null;
			var lastError = null;
		};

		/// Record the resolved subnet id (from `ic0.subnet_self`).
		public func recordSubnetId(state : State, subnetId : Principal) {
			state.subnetId := ?subnetId;
		};

		/// Record a SUCCESSFUL refetch: replace the node ids, stamp the
		/// success time, and clear any stored error.
		public func recordSuccess(state : State, nodes : [Principal]) {
			state.nodes := nodes;
			state.lastSuccessAt := ?Time.now();
			state.lastError := null;
		};

		/// Record a FAILED refetch: keep the last-known-good nodes and the
		/// last success time untouched, only stamp the error message.
		public func recordError(state : State, message : Text) {
			state.lastError := ?message;
		};

		/// The tracked node ids, sorted for a stable, deterministic listing
		/// regardless of registry order.
		public func nodes(state : State) : [Principal] {
			state.nodes.sort(Principal.compare);
		};

		/// Whether `p` is one of the engine's own subnet nodes — the
		/// node-side counterpart of `Acl.isMember`, and the gate on the
		/// reads only a node may perform (the DNS API key, the ACME
		/// `key_pkcs8`).
		///
		/// Because the membership is a TRANSIENT cache (see the module
		/// docs), this answers `false` for EVERY caller between an install
		/// or upgrade and the first successful refetch. That is the
		/// deliberate cost of not persisting a set the registry already
		/// owns: a node's read fails during that window and succeeds on
		/// retry, once the post-upgrade one-shot timer in `main.mo` has run.
		public func isNode(state : State, p : Principal) : Bool {
			Array.find<Principal>(state.nodes, func(n) = n == p) != null;
		};
	};
};
