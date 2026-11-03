/// Migration 3 — add governance storage.
///
/// Adds the proposal + voting layer's persisted state (see `Governance.mo`).
/// Only the FROZEN stored form crosses the
/// upgrade boundary: three new stable fields, all made of never-changing
/// types (`Text` / `Nat` / `Int` / `Blob` / `Principal` / `?T` / arrays /
/// records — no variants, no `Map`s). The rich runtime store lives on the
/// heap (`transient`) and is (de)serialized at the upgrade boundary by
/// `Governance` (`toStored*` in `preupgrade`, `fromStored` in the actor
/// body).
///
/// Three new stable fields, all empty/zero on introduction:
///   * `storedProposals`       — the frozen proposal records (written in
///     `preupgrade`), `[]`.
///   * `storedPolicyOverrides`  — per-engine `kind -> StoredPolicy`
///     overrides, `[]`.
///   * `nextProposalId`         — the monotonic id counter, `0`.
///
/// Output-only, so existing state (members, caffeineSettings, domains)
/// carries through unchanged.
///
/// The stored types are spelled inline here (not imported from
/// `Governance`) so this migration keeps producing the exact stored shape
/// deployed canisters were installed with, regardless of later
/// `Governance` changes — migrations are immutable and replayed by lagging
/// canisters.

module {

	type ActionEnvelope = {
		kind : Text;
		payload : Blob;
	};

	/// The frozen stored form of a proposal's approval policy.
	///
	/// `rule` is the policy discriminator, one of:
	///   * `"none"`      — no approvals; executes immediately (`param` is
	///     `null`).
	///   * `"approvals"` — a fixed number of approvals; `param` is that count
	///     (e.g. `rule = "approvals"`, `param = ?1` means "1 approval",
	///     `param = ?3` means "3 approvals").
	///   * `"majority"`  — strictly more than a percentage of eligible
	///     voters; `param` is that percentage (e.g. `rule = "majority"`,
	///     `param = ?66` means "> 66% of eligible voters").
	///   * `"unanimous"` — every eligible voter approves (`param` is `null`).
	///
	/// So the policy is read off `rule`, and `param` supplies the count (for
	/// `"approvals"`) or the percentage (for `"majority"`). Stored as a
	/// frozen `Text` + `?Nat` (rather than a Motoko variant) so new policy
	/// rules can be added without a stable-memory incompatibility — the
	/// runtime `Types.Policy` variant is reconstructed from this in
	/// `Governance.policyFromStored`.
	type StoredPolicy = {
		rule : Text;
		param : ?Nat;
	};

	type StoredBallot = {
		voter : Principal;
		ballot : Text;
		cast_at_ns : Int;
	};

	type StoredProposal = {
		id : Nat;
		proposer : Principal;
		action : ActionEnvelope;
		policy : StoredPolicy;
		summary : Text;
		created_at_ns : Int;
		deadline_ns : Int;
		status : Text;
		ballots : [StoredBallot];
		decided_at_ns : ?Int;
		executed_at_ns : ?Int;
		failure_reason : ?Text;
	};

	public func migration(_ : {}) : {
		var storedProposals : [StoredProposal];
		var storedPolicyOverrides : [(Text, StoredPolicy)];
		var nextProposalId : Nat;
	} {
		{
			var storedProposals = [];
			var storedPolicyOverrides = [];
			var nextProposalId = 0;
		};
	};
};
