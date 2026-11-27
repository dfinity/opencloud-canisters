/// engine-operator governance — the proposal store and voting logic.
///
/// Adds a proposal + voting layer over the operator's privileged
/// mutations. Sensitive actions submitted by engine admins do not execute
/// immediately: they enter a proposal queue, collect votes from the
/// engine's admin body, and execute only once the action's frozen
/// approval policy is satisfied. Owners / the platform admin bypass
/// governance entirely (see `main.mo`).
///
/// This module owns:
///   * the runtime (heap) proposal store — rich Motoko types, `transient`;
///   * the frozen stored form that crosses the upgrade boundary;
///   * submit / vote / evaluate / decide / cancel / nudge / expire / prune;
///   * the heap ⇄ stored conversions.
///
/// It does NOT execute actions. `evaluate` (and its callers) mark a
/// proposal `#adopted` and hand it back to `main.mo`, which runs the
/// executor (ACL mutation or management-canister calls) and reports the
/// outcome via `recordExecution`. Keeping the effectful part out of this
/// module keeps the whole voting core synchronous, re-entrancy-safe (the
/// `#open → #adopted` flip happens before any `await`), and testable.
///
/// UPGRADE SAFETY: the runtime types below use
/// variants freely (they live only on the heap and the wire). Only the
/// frozen `Stored*` records — made exclusively of `Text` / `Nat` / `Int` /
/// `Blob` / `Principal` / `?T` / arrays / records — are ever persisted.
/// The action / policy / status sets can therefore grow without an M0170
/// stable-memory incompatibility. Deserialization is defensive: an unknown
/// stored `status` / `rule` / `ballot` text (possible only on an
/// unsupported downgrade) maps to a safe fallback rather than trapping.
///
/// EVOLUTION RULES:
///   1. The frozen stored types (`ActionEnvelope`, `StoredPolicy`,
///      `StoredBallot`, `StoredProposal`) never change shape. New stored
///      data goes into new stable fields (an enhanced-migration step) or
///      the already-`?`-typed fields.
///   2. The runtime/wire variants may add tags freely; removed tags degrade
///      gracefully at the `Text`/envelope layer.
///   3. New status / policy rules: add the variant tag AND its `Text`
///      mapping in the (de)serializers below.
///   4. New action kinds: registry + wire tag + args record (`Actions.mo`).
///   5. Retired action kinds: stored proposals become
///      `#failed("unsupported action")` on execution.

import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import Time "mo:core/Time";

import Actions "./Actions";
import Types "./Types";

module {

	// --- constants (code, not stored) --------------------------------------
	//
	// Tunable by shipping a wasm upgrade, deliberately NOT stored/overridable
	// knobs.

	/// Voting deadline: 4 days (4 * 24 * 60 * 60 * 1e9 ns).
	public let VOTING_PERIOD_NS : Int = 345_600_000_000_000;
	/// Global cap on `#open` proposals.
	public let MAX_OPEN_PROPOSALS : Nat = 50;
	/// Per-proposer cap on `#open` proposals.
	public let MAX_OPEN_PER_PROPOSER : Nat = 10;
	/// Global cap on `#open` `upgrade_canister` proposals — a tighter bound
	/// than `MAX_OPEN_PROPOSALS` because each holds a wasm blob (up to the
	/// ~2 MiB ingress limit) until it settles, unlike the tiny other actions.
	/// 10 bounds the worst-case in-flight upgrade-wasm storage at ~20 MiB,
	/// far below the operator's memory caps.
	public let MAX_OPEN_UPGRADE_PROPOSALS : Nat = 10;
	/// Total retained proposals (open + settled).
	public let MAX_PROPOSAL_HISTORY : Nat = 200;
	/// Re-evaluation sweep period: 1 h (60 * 60 * 1e9 ns).
	public let TIMER_PERIOD_NS : Int = 3_600_000_000_000;
	/// Default / max page size for `listProposals`.
	public let DEFAULT_LIST_LIMIT : Nat = 100;
	/// Maximum size (in UTF-8 bytes) of a proposer-supplied summary. 4 KiB —
	/// enough for a rich human-readable description while bounding the stable
	/// memory a proposal can consume.
	public let MAX_SUMMARY_BYTES : Nat = 4096;

	// --- runtime (heap) types ----------------------------------------------

	public type ProposalId = Nat;

	/// A runtime proposal. `ballots` never contains the proposer. The mutable
	/// status / bookkeeping fields are the only things that change after
	/// placement. `envelope` / `action` are `var` only so their large blobs
	/// (the `upgrade_canister` wasm / arg) can be redacted once the proposal
	/// settles (see `redact`).
	public type Proposal = {
		id : ProposalId;
		proposer : Principal;
		var envelope : Actions.ActionEnvelope;
		var action : ?Types.ProposalAction;
		policy : Types.Policy;
		summary : Text;
		created_at_ns : Int;
		deadline_ns : Int;
		ballots : Map.Map<Principal, Types.Ballot>;
		var status : Types.ProposalStatus;
		var decided_at_ns : ?Int;
		var executed_at_ns : ?Int;
		var failure_reason : ?Text;
	};

	/// The heap store, rebuilt from the stored form post-upgrade.
	public type State = {
		var proposals : Map.Map<ProposalId, Proposal>;
		var policyOverrides : Map.Map<Text, Types.Policy>;
		var nextProposalId : Nat;
	};

	// --- frozen stored types (NEVER change shape) --------------------------

	public type StoredPolicy = {
		rule : Text; // "none" | "approvals" | "majority" | "unanimous"
		param : ?Nat; // count for "approvals", percent for "majority"
	};

	public type StoredBallot = {
		voter : Principal;
		ballot : Text; // "approve" | "reject"
		cast_at_ns : Int;
	};

	public type StoredProposal = {
		id : Nat;
		proposer : Principal;
		action : Actions.ActionEnvelope; // { kind : Text; payload : Blob }
		policy : StoredPolicy;
		summary : Text;
		created_at_ns : Int;
		deadline_ns : Int;
		status : Text; // "open" | "adopted" | "executed" | ...
		ballots : [StoredBallot];
		decided_at_ns : ?Int;
		executed_at_ns : ?Int;
		failure_reason : ?Text;
	};

	// --- (de)serialization of variants <-> frozen text ---------------------

	public func statusToText(s : Types.ProposalStatus) : Text {
		switch (s) {
			case (#open) "open";
			case (#adopted) "adopted";
			case (#executed) "executed";
			case (#failed) "failed";
			case (#rejected) "rejected";
			case (#expired) "expired";
			case (#cancelled) "cancelled";
		};
	};

	// Defensive: an unknown status text (only possible on an unsupported
	// downgrade) is treated as settled + inert (`#cancelled`) rather than
	// re-opened, so it can never be re-executed. `#open` stays `#open`.
	func statusFromText(t : Text) : Types.ProposalStatus {
		if (t == "open") #open else if (t == "adopted")
		// An adopted-but-unexecuted proposal survived a pre-await trap or an
		// upgrade; leave it inert (settled) — v1 has no deferred executor
		//. Treat as failed so it is visible + cancellable.
		#failed else if (t == "executed") #executed else if (t == "failed") #failed else if (t == "rejected") #rejected else if (t == "expired") #expired else if (t == "cancelled") #cancelled else #cancelled;
	};

	public func ballotToText(b : Types.Ballot) : Text {
		switch (b) {
			case (#approve) "approve";
			case (#reject) "reject";
		};
	};

	// Unknown ballot text falls back to `#reject` (the conservative choice:
	// it can only make adoption harder, never self-execute something).
	func ballotFromText(t : Text) : Types.Ballot {
		if (t == "approve") #approve else #reject;
	};

	func policyToStored(p : Types.Policy) : StoredPolicy {
		switch (p) {
			case (#None) { { rule = "none"; param = null } };
			case (#Approvals({ count })) { { rule = "approvals"; param = count } };
			case (#Majority({ percent })) { { rule = "majority"; param = percent } };
			case (#Unanimous) { { rule = "unanimous"; param = null } };
		};
	};

	// Unknown rule falls back to `#Unanimous` — the strictest policy, so a
	// corrupt/downgraded record can never loosen approval requirements.
	func policyFromStored(s : StoredPolicy) : Types.Policy {
		if (s.rule == "none") #None else if (s.rule == "approvals") #Approvals({ count = s.param }) else if (s.rule == "majority") #Majority({
			percent = s.param;
		}) else if (s.rule == "unanimous") #Unanimous else #Unanimous;
	};

	// --- outcomes ----------------------------------------------------------

	/// The result of an evaluation: whether the proposal is now `#adopted`
	/// and awaiting execution by `main.mo`, plus the resulting status.
	public type Decision = {
		// The proposal was just flipped to `#adopted`; `main.mo` must run the
		// executor and report the outcome via `recordExecution`.
		#adopted;
		// The proposal settled without needing execution (expired, rejected,
		// or still open) — nothing for `main.mo` to do.
		#settled : Types.ProposalStatus;
	};

	/// Who the caller is, from `main.mo`'s point of view — governance itself
	/// never inspects the ACL, it is told.
	public type Authority = {
		// Current eligible voters = current `#EngineAdmin`s (main.mo supplies
		// the set), minus the proposer (governance subtracts).
		eligibleAdmins : [Principal];
	};

	public class Api() {

		// --- store lifecycle -----------------------------------------------

		public func emptyState() : State {
			{
				var proposals = Map.empty<ProposalId, Proposal>();
				var policyOverrides = Map.empty<Text, Types.Policy>();
				var nextProposalId = 0;
			};
		};

		/// Rebuild the heap store from the frozen stored form (post-upgrade).
		public func fromStored(
			storedProposals : [StoredProposal],
			storedPolicyOverrides : [(Text, StoredPolicy)],
			nextProposalId : Nat
		) : State {
			let proposals = Map.empty<ProposalId, Proposal>();
			for (sp in storedProposals.vals()) {
				let ballots = Map.empty<Principal, Types.Ballot>();
				for (sb in sp.ballots.vals()) {
					Map.add(ballots, Principal.compare, sb.voter, ballotFromText(sb.ballot));
				};
				let p : Proposal = {
					id = sp.id;
					proposer = sp.proposer;
					var envelope = sp.action;
					var action = Actions.decode(sp.action);
					policy = policyFromStored(sp.policy);
					summary = sp.summary;
					created_at_ns = sp.created_at_ns;
					deadline_ns = sp.deadline_ns;
					ballots;
					var status = statusFromText(sp.status);
					var decided_at_ns = sp.decided_at_ns;
					var executed_at_ns = sp.executed_at_ns;
					var failure_reason = sp.failure_reason;
				};
				Map.add(proposals, Nat.compare, sp.id, p);
			};
			let policyOverrides = Map.empty<Text, Types.Policy>();
			for ((kind, sp) in storedPolicyOverrides.vals()) {
				Map.add(policyOverrides, Text.compare, kind, policyFromStored(sp));
			};
			{
				var proposals;
				var policyOverrides;
				var nextProposalId;
			};
		};

		/// Serialize the heap store into the frozen stored form (preupgrade).
		/// Total and trap-free — plain data restructuring, no `await`s.
		public func toStoredProposals(state : State) : [StoredProposal] {
			Iter.toArray(
				Iter.map<(ProposalId, Proposal), StoredProposal>(
					Map.entries(state.proposals),
					func((_, p)) = toStoredProposal(p)
				)
			);
		};

		public func toStoredPolicyOverrides(state : State) : [(Text, StoredPolicy)] {
			Iter.toArray(
				Iter.map<(Text, Types.Policy), (Text, StoredPolicy)>(
					Map.entries(state.policyOverrides),
					func((kind, p)) = (kind, policyToStored(p))
				)
			);
		};

		func toStoredProposal(p : Proposal) : StoredProposal {
			let ballots = Iter.toArray(
				Iter.map<(Principal, Types.Ballot), StoredBallot>(
					Map.entries(p.ballots),
					// The runtime ballot store is a `principal -> ballot` map and
					// never records WHEN a ballot was cast, so there is no
					// timestamp to serialize: `cast_at_ns` is always `0`. The
					// stored field exists for a future in which the heap ballot
					// carries a timestamp; no ballot-time data is lost here
					// because none is tracked at runtime, and no logic reads it.
					func((voter, b)) = {
						voter;
						ballot = ballotToText(b);
						cast_at_ns = 0;
					}
				)
			);
			{
				id = p.id;
				proposer = p.proposer;
				action = p.envelope;
				policy = policyToStored(p.policy);
				summary = p.summary;
				created_at_ns = p.created_at_ns;
				deadline_ns = p.deadline_ns;
				status = statusToText(p.status);
				ballots;
				decided_at_ns = p.decided_at_ns;
				executed_at_ns = p.executed_at_ns;
				failure_reason = p.failure_reason;
			};
		};

		// --- policy resolution ---------------------------------------------

		/// The effective policy for `kind`: the stored override if present,
		/// else the code default.
		public func effectivePolicy(state : State, kind : Text) : Types.Policy {
			switch (Map.get(state.policyOverrides, Text.compare, kind)) {
				case (?p) p;
				case null Actions.defaultPolicy(kind);
			};
		};

		/// Read the override for `kind`, if any.
		public func policyOverride(state : State, kind : Text) : ?Types.Policy {
			Map.get(state.policyOverrides, Text.compare, kind);
		};

		/// Set (or, with `null`, clear) the per-engine override for `kind`.
		/// Unknown kinds are rejected. Authorization is `main.mo`'s job.
		public func setActionPolicy(state : State, kind : Text, policy : ?Types.Policy) : Types.Result<()> {
			if (not Actions.isRegistered(kind)) return #err(#BadRequest("unknown action kind"));
			switch (policy) {
				case (?p) Map.add(state.policyOverrides, Text.compare, kind, p);
				case null Map.remove(state.policyOverrides, Text.compare, kind);
			};
			#ok(());
		};

		// --- counts / limits -----------------------------------------------

		func isOpen(p : Proposal) : Bool = p.status == #open;

		public func countOpen(state : State) : Nat {
			var n = 0;
			for ((_, p) in Map.entries(state.proposals)) {
				if (isOpen(p)) n += 1;
			};
			n;
		};

		public func countOpenBy(state : State, proposer : Principal) : Nat {
			var n = 0;
			for ((_, p) in Map.entries(state.proposals)) {
				if (isOpen(p) and Principal.equal(p.proposer, proposer)) n += 1;
			};
			n;
		};

		/// How many `#open` proposals carry the given action `kind`.
		public func countOpenOfKind(state : State, kind : Text) : Nat {
			var n = 0;
			for ((_, p) in Map.entries(state.proposals)) {
				if (isOpen(p) and p.envelope.kind == kind) n += 1;
			};
			n;
		};

		// --- submission ----------------------------------------------------

		/// Create a proposal for `action` proposed by `proposer`. The
		/// caller (`main.mo`) has already authorized the proposer and
		/// structurally validated the action. Freezes the effective policy
		/// into the proposal; the proposer gets NO ballot.
		///
		/// Returns the new proposal. Rate limits are checked here.
		public func submit(
			state : State,
			proposer : Principal,
			action : Types.ProposalAction,
			summary : Text
		) : Types.Result<Proposal> {
			if (countOpen(state) >= MAX_OPEN_PROPOSALS) {
				return #err(#BadRequest("too many open proposals"));
			};
			if (countOpenBy(state, proposer) >= MAX_OPEN_PER_PROPOSER) {
				return #err(#BadRequest("too many open proposals for this proposer"));
			};

			let kind = Actions.kindOf(action);
			// Upgrade proposals each hold a wasm until they settle, so cap the
			// open ones tighter than the global limit.
			if (kind == Actions.KIND_UPGRADE_CANISTER and countOpenOfKind(state, kind) >= MAX_OPEN_UPGRADE_PROPOSALS) {
				return #err(#BadRequest("too many open upgrade proposals"));
			};
			let policy = effectivePolicy(state, kind);
			let now = Time.now();
			let id = state.nextProposalId;
			state.nextProposalId += 1;

			let p : Proposal = {
				id;
				proposer;
				var envelope = Actions.encode(action);
				var action = ?action;
				policy;
				summary;
				created_at_ns = now;
				deadline_ns = now + VOTING_PERIOD_NS;
				ballots = Map.empty<Principal, Types.Ballot>();
				var status = #open;
				var decided_at_ns = null;
				var executed_at_ns = null;
				var failure_reason = null;
			};
			Map.add(state.proposals, Nat.compare, id, p);
			#ok(p);
		};

		/// Mark a proposal `#adopted` unconditionally (super-user auto-adopt
		/// or `#None` policy). Sets `decided_at_ns` BEFORE any
		/// execution (the re-entrancy guard). Returns `#adopted` so
		/// `main.mo` runs the executor.
		public func forceAdopt(p : Proposal) : Decision {
			p.status := #adopted;
			p.decided_at_ns := ?Time.now();
			#adopted;
		};

		// --- lookup --------------------------------------------------------

		public func get(state : State, id : ProposalId) : ?Proposal {
			Map.get(state.proposals, Nat.compare, id);
		};

		// --- voting --------------------------------------------------------

		/// Record `voter`'s `ballot` on proposal `id`, then evaluate. The
		/// caller has authorized `voter` as a current eligible admin who is
		/// not the proposer and has not already voted. Returns the decision.
		public func recordVote(
			p : Proposal,
			voter : Principal,
			ballot : Types.Ballot
		) {
			Map.add(p.ballots, Principal.compare, voter, ballot);
		};

		public func hasVoted(p : Proposal, voter : Principal) : Bool {
			Map.get(p.ballots, Principal.compare, voter) != null;
		};

		public func ballotOf(p : Proposal, voter : Principal) : ?Types.Ballot {
			Map.get(p.ballots, Principal.compare, voter);
		};

		// --- settlement / redaction ----------------------------------------

		/// Drop a settled proposal's large payload blobs (the
		/// `upgrade_canister` wasm / arg) from both the heap action and the
		/// frozen envelope, keeping the hashes. Called at every terminal
		/// transition; a no-op for kinds without such blobs.
		func redact(p : Proposal) {
			p.envelope := Actions.redactEnvelope(p.envelope);
			p.action := switch (p.action) {
				case (?a) ?Actions.redactWire(a);
				case null null;
			};
		};

		// --- evaluation (tally & decision) ---------------------------------

		/// The eligible-voter set for a proposal: the current admins minus
		/// the proposer.
		public func eligibleVoters(p : Proposal, currentAdmins : [Principal]) : [Principal] {
			Iter.toArray(
				Iter.filter<Principal>(
					currentAdmins.vals(),
					func(a) = not Principal.equal(a, p.proposer)
				)
			);
		};

		/// Count the `#approve` ballots of `eligible` voters — the current
		/// admins other than the proposer. A ballot cast by someone who has
		/// since stopped being an admin no longer counts: removing an admin
		/// lowers the threshold, and their vote must not carry the proposal
		/// with it.
		public func approvals(p : Proposal, eligible : [Principal]) : Nat {
			countBallots(p, eligible, #approve);
		};

		/// [approvals] for `#reject`.
		public func rejects(p : Proposal, eligible : [Principal]) : Nat {
			countBallots(p, eligible, #reject);
		};

		func countBallots(p : Proposal, eligible : [Principal], ballot : Types.Ballot) : Nat {
			var n = 0;
			for (voter in eligible.vals()) {
				if (ballotOf(p, voter) == ?ballot) n += 1;
			};
			n;
		};

		/// The concrete approval threshold `T` for a proposal, computed
		/// against the current eligible-voter count `|E|`. A voting policy
		/// asks for at least one approval, whatever it says: "every admin"
		/// with no other admin, or "0 approvals", would otherwise adopt with
		/// no vote at all. `#None` asks for none: it adopts at submission.
		public func threshold(policy : Types.Policy, eligibleCount : Nat) : Nat {
			let t = switch (policy) {
				case (#None) return 0;
				case (#Approvals({ count })) {
					switch (count) { case (?n) n; case null 1 };
				};
				case (#Majority({ percent })) {
					let p = switch (percent) { case (?x) x; case null 66 };
					// smallest k with k * 100 > |E| * p
					smallestStrictlyAbove(eligibleCount, p);
				};
				case (#Unanimous) eligibleCount;
			};
			Nat.max(1, t);
		};

		// smallest k with k * 100 > n * p
		func smallestStrictlyAbove(n : Nat, p : Nat) : Nat {
			// k = floor(n*p/100) + 1
			(n * p) / 100 + 1;
		};

		/// The number of eligible voters who have not yet voted (`U`).
		func undecidedCount(p : Proposal, eligible : [Principal]) : Nat {
			var u = 0;
			for (voter in eligible.vals()) {
				if (not hasVoted(p, voter)) u += 1;
			};
			u;
		};

		/// Evaluate an open proposal against the current admin set and now,
		/// applying at most one status transition. If it adopts, the status
		/// is flipped to `#adopted` (with `decided_at_ns`) and `#adopted` is
		/// returned so `main.mo` executes it; otherwise the settled/unchanged
		/// status is returned. A non-`#open` proposal is a no-op `#settled`.
		/// `proposerMayPropose` is whether the proposer still holds a role
		/// that may submit proposals (`main.mo` reads it from the ACL).
		public func evaluate(p : Proposal, currentAdmins : [Principal], proposerMayPropose : Bool) : Decision {
			if (p.status != #open) return #settled(p.status);

			let now = Time.now();
			// 1. Expire.
			if (now > p.deadline_ns) {
				p.status := #expired;
				p.decided_at_ns := ?now;
				// Settled — drop large blobs, keep hashes.
				redact(p);
				return #settled(#expired);
			};

			// 2. Cancel. An adopted proposal runs with the owner's authority,
			// so it must not outlive the role that let its proposer submit it.
			if (not proposerMayPropose) {
				p.status := #cancelled;
				p.decided_at_ns := ?now;
				// Settled — drop large blobs, keep hashes.
				redact(p);
				return #settled(#cancelled);
			};

			let eligible = eligibleVoters(p, currentAdmins);
			let e = eligible.size();
			let t = threshold(p.policy, e);
			let a = approvals(p, eligible);
			let u = undecidedCount(p, eligible);

			// 3. Adopt if A >= T.
			if (a >= t) {
				p.status := #adopted;
				p.decided_at_ns := ?now;
				return #adopted;
			};

			// 4. Reject if adoption is impossible with the remaining voters.
			if (a + u < t) {
				p.status := #rejected;
				p.decided_at_ns := ?now;
				// Settled — drop large blobs, keep hashes.
				redact(p);
				return #settled(#rejected);
			};

			// 5. Otherwise stay open.
			#settled(#open);
		};

		/// Report the outcome of executing an adopted proposal (called by
		/// `main.mo` after running the executor). `#ok` → `#executed`;
		/// `#err(reason)` → `#failed` with the reason recorded.
		public func recordExecution(p : Proposal, result : Types.Result<()>) {
			switch (result) {
				case (#ok(())) {
					p.status := #executed;
					p.executed_at_ns := ?Time.now();
				};
				case (#err(e)) {
					p.status := #failed;
					p.failure_reason := ?Types.errorText(e);
				};
			};
			// Settled — drop large blobs, keep hashes.
			redact(p);
		};

		/// Mark an adopted proposal `#failed` with a reason (e.g. an unknown
		/// stored action kind that can't be decoded).
		public func recordFailure(p : Proposal, reason : Text) {
			p.status := #failed;
			p.failure_reason := ?reason;
			// Settled — drop large blobs, keep hashes.
			redact(p);
		};

		// --- cancellation --------------------------------------------------

		/// Cancel a proposal. Allowed for the proposer and super users
		/// (`main.mo` checks authorization). Cancellable states: `#open`
		/// (withdraw) and `#failed` (dismiss). Returns whether it happened.
		public func cancel(p : Proposal) : Types.Result<()> {
			switch (p.status) {
				case (#open or #failed) {
					p.status := #cancelled;
					p.decided_at_ns := ?Time.now();
					// Settled — drop large blobs, keep hashes.
					redact(p);
					#ok(());
				};
				case _ #err(#BadRequest("proposal is not in a cancellable state"));
			};
		};

		// --- retention / GC ------------------------------------------------

		/// Prune settled proposals down to `MAX_PROPOSAL_HISTORY`, dropping
		/// the oldest settled ones first. Open proposals are never dropped.
		public func prune(state : State) {
			let total = Map.size(state.proposals);
			if (total <= MAX_PROPOSAL_HISTORY) return;
			var toDrop : Int = total - MAX_PROPOSAL_HISTORY;

			// Settled proposals sorted by id ascending (id is monotonic, so
			// ascending id == oldest first). An adopted one is still running:
			// its execution records the outcome on it, and a member invite
			// finds its name by it.
			let settled = Iter.toArray(
				Iter.filter<(ProposalId, Proposal)>(
					Map.entries(state.proposals),
					func((_, p)) = not isOpen(p) and p.status != #adopted
				)
			);
			// Map.entries yields ascending keys, so `settled` is already
			// oldest-first. Drop from the front.
			label dropping for ((id, _) in settled.vals()) {
				if (toDrop <= 0) break dropping;
				Map.remove(state.proposals, Nat.compare, id);
				toDrop -= 1;
			};
		};

		// --- views ---------------------------------------------------------

		/// Build the public view of a proposal. `caller` supplies
		/// `my_ballot`; `currentAdmins` the admins whose ballots count, as
		/// `evaluate` counts them; a stale-open proposal past its deadline is
		/// reported as `#expired` without persisting the flip.
		public func view(
			p : Proposal,
			caller : Principal,
			currentAdmins : [Principal]
		) : Types.ProposalView {
			// Report a stale-open proposal as #expired without mutating.
			let reportedStatus : Types.ProposalStatus = if (p.status == #open and Time.now() > p.deadline_ns) {
				#expired;
			} else {
				p.status;
			};
			// Elide large blobs from every read (even an open proposal) so the
			// wasm is never shipped; the hashes remain for audit.
			let viewAction = switch (p.action) {
				case (?a) ?Actions.redactWire(a);
				case null null;
			};
			{
				id = ?p.id;
				proposer = ?p.proposer;
				kind = ?p.envelope.kind;
				summary = ?p.summary;
				action = viewAction;
				policy = ?p.policy;
				status = ?reportedStatus;
				created_at_ns = ?p.created_at_ns;
				deadline_ns = ?p.deadline_ns;
				decided_at_ns = p.decided_at_ns;
				approvals = ?approvals(p, eligibleVoters(p, currentAdmins));
				rejects = ?rejects(p, eligibleVoters(p, currentAdmins));
				ballots = ?ballotViews(p);
				my_ballot = ballotOf(p, caller);
				failure_reason = p.failure_reason;
			};
		};

		/// The per-voter ballot breakdown for a proposal (who voted what).
		func ballotViews(p : Proposal) : [Types.BallotView] {
			Iter.toArray(
				Iter.map<(Principal, Types.Ballot), Types.BallotView>(
					Map.entries(p.ballots),
					func((voter, ballot)) = { voter; ballot }
				)
			);
		};

		/// Open proposals, ascending by id.
		public func listOpen(state : State) : [Proposal] {
			Iter.toArray(
				Iter.filter<Proposal>(
					Iter.map<(ProposalId, Proposal), Proposal>(
						Map.entries(state.proposals),
						func((_, p)) = p
					),
					func(p) = isOpen(p)
				)
			);
		};

		/// All proposals, ascending by id.
		public func listAll(state : State) : [Proposal] {
			Iter.toArray(
				Iter.map<(ProposalId, Proposal), Proposal>(
					Map.entries(state.proposals),
					func((_, p)) = p
				)
			);
		};
	};
};
