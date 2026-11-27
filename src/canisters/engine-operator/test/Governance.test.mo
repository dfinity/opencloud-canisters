/// Pins how `Governance.evaluate` settles an open proposal whose proposer no
/// longer holds a role that may propose: cancelled, never adopted, however
/// many approvals it carries — the case of a proposal left open by an
/// operator from before removals cancelled them. And that `prune` keeps an
/// adopted proposal, which is still running, until it settles. Driven by the backend
/// integration test `engine_operator_governance_tests` through `moc -r`; not
/// part of the canister build.
///
/// The proposal is built by hand under a kind no registry decodes: the
/// interpreter runs no Candid, and evaluation never reads the action.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Time "mo:core/Time";

import Governance "../src/Governance";
import Types "../src/Types";

let proposer = Principal.fromText("r7inp-6aaaa-aaaaa-aaabq-cai");
let voter = Principal.fromText("rkp4c-7iaaa-aaaaa-aaaca-cai");

let governance = Governance.Api();

func approved() : Governance.Proposal {
	let now = Time.now();
	let p : Governance.Proposal = {
		id = 0;
		proposer;
		var envelope = { kind = "not_a_kind"; payload = "" : Blob };
		var action = null;
		policy = #Approvals({ count = ?1 });
		summary = "";
		created_at_ns = now;
		deadline_ns = now + Governance.VOTING_PERIOD_NS;
		ballots = Map.empty<Principal, Types.Ballot>();
		var status = #open;
		var decided_at_ns = null;
		var executed_at_ns = null;
		var failure_reason = null;
	};
	governance.recordVote(p, voter, #approve);
	p;
};

// With its proposer still able to propose, the approval adopts it.
do {
	let p = approved();
	assert governance.evaluate(p, [proposer, voter], true) == #adopted;
	assert p.status == #adopted;
};

// Without, the same approval settles it as cancelled, and a later
// evaluation leaves it there.
do {
	let p = approved();
	assert governance.evaluate(p, [voter], false) == #settled(#cancelled);
	assert p.status == #cancelled and p.decided_at_ns != null;
	assert governance.evaluate(p, [voter], true) == #settled(#cancelled);
};

// Prune drops the oldest settled proposals above the history cap, but keeps
// an adopted one: it is still running, and a member invite finds its name by
// it. Once it settles, it goes like any other.
do {
	let state = governance.fromStored([], [], 0);
	let at = func(id : Nat, status : Types.ProposalStatus) : Governance.Proposal = {
		id;
		proposer;
		var envelope = { kind = "not_a_kind"; payload = "" : Blob };
		var action = null;
		policy = #Approvals({ count = ?1 });
		summary = "";
		created_at_ns = 0;
		deadline_ns = Governance.VOTING_PERIOD_NS;
		ballots = Map.empty<Principal, Types.Ballot>();
		var status;
		var decided_at_ns = ?1;
		var executed_at_ns = null;
		var failure_reason = null;
	};
	let has = func(id : Nat) : Bool {
		switch (Map.get(state.proposals, Nat.compare, id)) {
			case (?_) true;
			case null false;
		};
	};
	Map.add(state.proposals, Nat.compare, 0, at(0, #adopted));
	var id = 1;
	while (id <= Governance.MAX_PROPOSAL_HISTORY) {
		Map.add(state.proposals, Nat.compare, id, at(id, #rejected));
		id += 1;
	};
	governance.prune(state);
	assert Map.size(state.proposals) == Governance.MAX_PROPOSAL_HISTORY;
	assert has(0);
	assert not has(1);

	let ?running = Map.get(state.proposals, Nat.compare, 0) else Runtime.trap("the adopted proposal stays");
	governance.recordExecution(running, #ok(()));
	Map.add(state.proposals, Nat.compare, id, at(id, #rejected));
	governance.prune(state);
	assert not has(0);
	assert has(2);
};

Debug.print("GOVERNANCE OK");
