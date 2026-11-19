/// The operator's OQL surface (Object Query Layer, from the `caffeineai-oql`
/// package): `schema` describes the engine's data as entities, fields and
/// edges, and `execute` answers one JSON query over them, with filters,
/// joins, aggregates and paging. An agent on ICP MCP asks one query instead of
/// calling a read per question and filtering the answers itself.
///
/// Each entity projects a read the operator already has, behind that read's
/// gate. `custom_domain`, `node` and `inference_provider` are public, like
/// `listDomains`, `getNodes` and `listInferenceProviders`. The others are for
/// engine members, like `listMembers`, `getCanisterRegistry`,
/// `listProtectedCanisters`, `listBaseDomains` and the proposal reads. No
/// secret is an entity: no key, no ACME account, no DNS API.
///
/// The package's `Expose` mixin knows only controllers and per-row owners, not
/// engine members, so the operator declares `schema` and `execute` itself, with
/// `access` below in place of the mixin's.

import Array "mo:core/Array";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Option "mo:core/Option";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Set "mo:core/Set";

import Auth "mo:caffeineai-oql/Auth";
import Entity "mo:caffeineai-oql/Entity";
import Executor "mo:caffeineai-oql/Executor";
import OqlJson "mo:caffeineai-oql/Json";
import OqlRegistry "mo:caffeineai-oql/Registry";
import OqlTypes "mo:caffeineai-oql/Types";
import Schema "mo:caffeineai-oql/Schema";
// The `_toRow` instances that derive each row type's columns. The compiler
// looks for them only among this file's top-level imports.
import BoolValue "mo:caffeineai-oql/BoolValue";
import IntValue "mo:caffeineai-oql/IntValue";
import NatValue "mo:caffeineai-oql/NatValue";
import PrincipalValue "mo:caffeineai-oql/PrincipalValue";
import RecordValue "mo:caffeineai-oql/RecordValue";
import TextValue "mo:caffeineai-oql/TextValue";

import Actions "./Actions";
import Governance "./Governance";
import Types "./Types";

module {

	public type Registry = OqlRegistry.Registry;
	public type Access = Entity.Decl -> Auth.Access;
	public type Result = Executor.Result;

	// --- the rows ------------------------------------------------------------
	//
	// Column names are the operator's candid field names, so an agent that has
	// read `getApiDoc` meets the same words. Principals are text in a row.

	public type Member = { principal_id : Principal; role : Text };

	/// The canisters the registry holds (`getCanisterRegistry`) and the
	/// protected ones. A protected canister the registry does not hold has no
	/// domain files: those columns are null.
	public type Canister = {
		canister_id : Principal;
		protected : Bool;
		domain_files : ?Text;
		/// Why the last write failed, when `domain_files` is `failed`.
		domain_files_error : ?Text;
		domain_files_written_at : ?Int;
		domain_files_checked_at : ?Int;
		/// The canister the app's `ii-derivation-origin` names, whose list its domains go into.
		login_canister : ?Principal;
		login_state : ?Text;
	};

	/// A domain the registry serves a canister from. A domain belongs to one
	/// canister at most.
	public type CanisterDomain = {
		domain : Text;
		canister_id : Principal;
		source : Text;
	};

	public type Domain = { domain : Text };

	public type Node = { node_id : Principal; subnet_id : ?Principal };

	/// A proposal as `getProposal` reports it: a stale open one is `expired`, and
	/// `approvals` / `rejects` count the current admins' ballots.
	public type Proposal = {
		id : Nat;
		proposer : Principal;
		kind : Text;
		summary : Text;
		status : Text;
		created_at_ns : Int;
		deadline_ns : Int;
		decided_at_ns : ?Int;
		approvals : Nat;
		rejects : Nat;
		failure_reason : ?Text;
	};

	/// One voter's ballot on one proposal. `ballot_id` is
	/// `<proposal id>:<voter>`.
	public type Ballot = {
		ballot_id : Text;
		proposal_id : Nat;
		voter : Principal;
		ballot : Text;
	};

	public type InferenceProvider = {
		id : Text;
		name : Text;
		base_url : Text;
		enabled : Bool;
		ready : Bool;
	};

	/// The operator's reads the entities project, called on every query.
	public type Sources = {
		members : () -> [Types.Member];
		canisters : () -> [Types.CanisterRecord];
		protectedCanisters : () -> [Principal];
		customDomains : () -> [Text];
		baseDomains : () -> [Text];
		nodes : () -> Types.GetNodesResult;
		proposals : () -> [Types.ProposalView];
		inferenceProviders : () -> [Types.InferenceProviderView];
	};

	// --- the entities ----------------------------------------------------------

	/// The registry `schema` and `execute` read. Build it once per install or
	/// upgrade: it holds closures over the actor's state, so it cannot persist.
	/// Every entity has a `.sample`, so building reads no source.
	public func registry(s : Sources) : Registry {
		// Only the sample rows' shape matters.
		let anyone = Principal.anonymous();
		OqlRegistry.build([
			Entity.new<Member>("member", func() = members(s).values(), "Member", "principal_id").sample({
				principal_id = anyone;
				role = "";
			}).domain("role", texts(ROLES)).build(),
			Entity.new<Canister>("canister", func() = canisters(s).values(), "Canister", "canister_id").sample({
				canister_id = anyone;
				protected = false;
				domain_files = ?"";
				domain_files_error = ?"";
				domain_files_written_at = ?0;
				domain_files_checked_at = ?0;
				login_canister = ?anyone;
				login_state = ?"";
			}).domain("domain_files", texts(DOMAIN_FILES)).domain("login_state", texts(LOGIN_STATES)).build(),
			Entity.new<CanisterDomain>("canister_domain", func() = canisterDomains(s).values(), "CanisterDomain", "domain").sample({
				domain = "";
				canister_id = anyone;
				source = "";
			}).edge("canister_id", "canister").domain("source", texts(["platform", "owner"])).build(),
			Entity.new<Domain>("custom_domain", func() = domainRows(s.customDomains()).values(), "Domain", "domain").sample({
				domain = "";
			}).public_().build(),
			Entity.new<Domain>("base_domain", func() = domainRows(s.baseDomains()).values(), "Domain", "domain").sample({
				domain = "";
			}).build(),
			Entity.new<Node>("node", func() = nodes(s).values(), "Node", "node_id").sample({
				node_id = anyone;
				subnet_id = ?anyone;
			}).public_().build(),
			Entity.new<Proposal>("proposal", func() = proposals(s).values(), "Proposal", "id").sample({
				id = 0;
				proposer = anyone;
				kind = "";
				summary = "";
				status = "";
				created_at_ns = 0;
				deadline_ns = 0;
				decided_at_ns = ?0;
				approvals = 0;
				rejects = 0;
				failure_reason = ?"";
			}).edge("proposer", "member").domain("kind", texts(Actions.KINDS)).domain("status", texts(STATUSES)).build(),
			Entity.new<Ballot>("ballot", func() = ballots(s).values(), "Ballot", "ballot_id").sample({
				ballot_id = "";
				proposal_id = 0;
				voter = anyone;
				ballot = "";
			}).edge("proposal_id", "proposal").edge("voter", "member").domain("ballot", texts(["approve", "reject"])).build(),
			Entity.new<InferenceProvider>("inference_provider", func() = inferenceProviders(s).values(), "InferenceProvider", "id").sample({
				id = "";
				name = "";
				base_url = "";
				enabled = false;
				ready = false;
			}).public_().build()
		]);
	};

	/// Who reads what. The member entities keep the package's default level,
	/// `#controllerOnly`, but here membership alone opens them, as it opens
	/// `listMembers` and `getCanisterRegistry`. The package's `Auth.resolve`
	/// is not used: it would let in a controller that is not a member (the
	/// engine canister), which those reads reject. Anyone reads the `#public_`
	/// ones.
	public func access(isMember : Bool) : Access {
		func(d) = switch (d.auth) {
			case (#public_) #unrestricted;
			case (#controllerOnly) if isMember #unrestricted else #deny;
			// No entity here is scoped per row.
			case (#scopedPerUser or #controllerOrScoped) #deny;
		};
	};

	/// The catalogue of the entities `access` lets the caller read, as JSON.
	public func schema(r : Registry, a : Access) : Text = Schema.toJson(OqlRegistry.schema(r, a));

	/// Run one JSON query. Traps on a query that does not parse or names an
	/// unknown field, and on an entity `access` denies, as the package's own
	/// `execute` does: the reject message says why.
	public func execute(r : Registry, json : Text, a : Access) : Result {
		switch (OqlJson.parseQuery(json)) {
			case (#err(e)) Runtime.trap("OQL: invalid query — " # e);
			case (#ok(q)) Executor.runWith(r, q, a);
		};
	};

	// --- the rows, from the sources ---------------------------------------------

	let ROLES : [Text] = ["PlatformAdmin", "EngineOwner", "EngineAdmin", "EngineDeveloper"];
	let DOMAIN_FILES : [Text] = ["pending", "synced", "unsupported", "busy", "governed", "failed"];
	let LOGIN_STATES : [Text] = ["pending", "confirmed", "not_listed", "governed", "refused", "unreadable"];
	let STATUSES : [Text] = ["open", "adopted", "executed", "failed", "rejected", "expired", "cancelled"];

	func texts(values : [Text]) : [OqlTypes.Value] = Array.map<Text, OqlTypes.Value>(values, func(v) = #text(v));

	func roleText(r : Types.Role) : Text {
		switch (r) {
			case (#PlatformAdmin) "PlatformAdmin";
			case (#EngineOwner) "EngineOwner";
			case (#EngineAdmin) "EngineAdmin";
			case (#EngineDeveloper) "EngineDeveloper";
		};
	};

	func loginStateText(s : Types.LoginState) : Text {
		switch (s) {
			case (#pending) "pending";
			case (#confirmed) "confirmed";
			case (#notListed) "not_listed";
			case (#governed) "governed";
			case (#refused(_)) "refused";
			case (#unreadable(_)) "unreadable";
		};
	};

	func domainFilesText(s : Types.DomainFilesStatus) : Text {
		switch (s) {
			case (#pending) "pending";
			case (#synced) "synced";
			case (#unsupported) "unsupported";
			case (#busy) "busy";
			case (#governed) "governed";
			case (#failed(_)) "failed";
		};
	};

	func members(s : Sources) : [Member] {
		Array.map<Types.Member, Member>(s.members(), func(m) = { principal_id = m.principal_id; role = roleText(m.role) });
	};

	func canisters(s : Sources) : [Canister] {
		let protectedIds = Set.fromIter(s.protectedCanisters().values(), Principal.compare);
		let out = List.empty<Canister>();
		let held = Set.empty<Principal>();
		for (record in s.canisters().values()) {
			switch (record.canister_id) {
				case (?id) {
					Set.add(held, Principal.compare, id);
					let files = record.domain_files;
					let status = Option.chain<Types.DomainFiles, Types.DomainFilesStatus>(files, func(f) = f.status);
					List.add(
						out,
						{
							canister_id = id;
							protected = Set.contains(protectedIds, Principal.compare, id);
							domain_files = Option.map<Types.DomainFilesStatus, Text>(status, domainFilesText);
							domain_files_error = switch (status) {
								case (?#failed(why)) ?why;
								case _ null;
							};
							domain_files_written_at = Option.chain<Types.DomainFiles, Int>(files, func(f) = f.written_at);
							domain_files_checked_at = Option.chain<Types.DomainFiles, Int>(files, func(f) = f.checked_at);
							login_canister = Option.chain<Types.LoginCanister, Principal>(record.login, func(l) = l.canister_id);
							login_state = Option.map<Types.LoginState, Text>(Option.chain<Types.LoginCanister, Types.LoginState>(record.login, func(l) = l.state), loginStateText);
						}
					);
				};
				case null ();
			};
		};
		for (id in Set.values(protectedIds)) {
			if (not Set.contains(held, Principal.compare, id)) {
				List.add(
					out,
					{
						canister_id = id;
						protected = true;
						domain_files = null;
						domain_files_error = null;
						domain_files_written_at = null;
						domain_files_checked_at = null;
						login_canister = null;
						login_state = null;
					}
				);
			};
		};
		List.toArray(out);
	};

	func canisterDomains(s : Sources) : [CanisterDomain] {
		let out = List.empty<CanisterDomain>();
		for (record in s.canisters().values()) {
			switch (record.canister_id) {
				case (?id) for (d in Option.get(record.domains, []).values()) {
					switch (d.domain, d.source) {
						case (?domain, ?source) List.add(
							out,
							{
								domain;
								canister_id = id;
								source = switch (source) {
									case (#platform) "platform";
									case (#owner) "owner";
								};
							}
						);
						case _ ();
					};
				};
				case null ();
			};
		};
		List.toArray(out);
	};

	func domainRows(domains : [Text]) : [Domain] = Array.map<Text, Domain>(domains, func(domain) = { domain });

	func nodes(s : Sources) : [Node] {
		let view = s.nodes();
		Array.map<Principal, Node>(Option.get(view.node_ids, []), func(id) = { node_id = id; subnet_id = view.subnet_id });
	};

	func proposals(s : Sources) : [Proposal] {
		let out = List.empty<Proposal>();
		for (p in s.proposals().values()) {
			switch (p.id, p.proposer, p.status) {
				case (?id, ?proposer, ?status) List.add(
					out,
					{
						id;
						proposer;
						kind = Option.get(p.kind, "");
						summary = Option.get(p.summary, "");
						status = Governance.statusToText(status);
						created_at_ns = Option.get(p.created_at_ns, 0);
						deadline_ns = Option.get(p.deadline_ns, 0);
						decided_at_ns = p.decided_at_ns;
						approvals = Option.get(p.approvals, 0);
						rejects = Option.get(p.rejects, 0);
						failure_reason = p.failure_reason;
					}
				);
				case _ ();
			};
		};
		List.toArray(out);
	};

	func ballots(s : Sources) : [Ballot] {
		let out = List.empty<Ballot>();
		for (p in s.proposals().values()) {
			switch (p.id) {
				case (?id) for (b in Option.get(p.ballots, []).values()) {
					List.add(
						out,
						{
							ballot_id = Nat.toText(id) # ":" # Principal.toText(b.voter);
							proposal_id = id;
							voter = b.voter;
							ballot = Governance.ballotToText(b.ballot);
						}
					);
				};
				case null ();
			};
		};
		List.toArray(out);
	};

	func inferenceProviders(s : Sources) : [InferenceProvider] {
		let out = List.empty<InferenceProvider>();
		for (p in s.inferenceProviders().values()) {
			switch (p.id) {
				case (?id) List.add(
					out,
					{
						id;
						name = Option.get(p.name, "");
						base_url = Option.get(p.base_url, "");
						enabled = Option.get(p.enabled, false);
						ready = Option.get(p.ready, false);
					}
				);
				case null ();
			};
		};
		List.toArray(out);
	};
};
