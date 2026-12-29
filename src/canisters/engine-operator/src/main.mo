/// engine-operator — per-engine operator canister.
///
/// Lives on every engine alongside the engine's other canisters. Holds
/// the engine's access-control state (a `principal -> role` members map
/// + a role→permission mapping) and greets its caller.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Error "mo:core/Error";
import Int "mo:core/Int";
import Iter "mo:core/Iter";
import InternetComputer "mo:core/InternetComputer";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Option "mo:core/Option";
import Principal "mo:core/Principal";
import Queue "mo:core/Queue";
import Runtime "mo:core/Runtime";
import Set "mo:core/Set";
import Text "mo:core/Text";
import Time "mo:core/Time";
import Timer "mo:core/Timer";

import CertTree "mo:ic-certification/CertTree";
import HttpTypes "mo:http-types";
import Sha256 "mo:sha2/Sha256";

import Prim "mo:⛔";

import Acl "./Acl";
import Acme "./Acme";
import AppRecords "./AppRecords";
import Bundles "./Bundles";
import ApiDoc "./ApiDoc";
import Actions "./Actions";
import ActivityLog "./ActivityLog";
import AuditLog "./AuditLog";
import Caffeine "./Caffeine";
import CanisterRegistry "./CanisterRegistry";
import DnsApi "./DnsApi";
import DomainFiles "./DomainFiles";
import Domains "./Domains";
import EngineCallers "./EngineCallers";
import EngineCanister "./EngineCanister";
import Governance "./Governance";
import Http "./Http";
import Iig "./Iig";
import Inference "./Inference";
import Management "./Management";
import MemberInvites "./MemberInvites";
import MemberReports "./MemberReports";
import Names "./Names";
import Nodes "./Nodes";
import Oql "./Oql";
import Protected "./Protected";
import Proxy "./Proxy";
import Registry "./Registry";
import Ring "./Ring";
import Types "./Types";

// State is initialized by the enhanced-migration chain in
// `src/migrations/` (see `icp.yaml`). Init args are sent on both
// install and upgrade (mirroring engine-canister); the engine owner and
// platform admin are seeded ONLY on the initial install — `seedMember`
// no-ops once a principal has a role, so an upgrade can never override
// them.
//
// Mutations to the ACL are intentionally NOT exposed yet (the
// invariants — exactly one platform admin + engine owner — need a
// design first); only seeding and reads exist for now.
shared actor class EngineOperator(
	_initArgs : ?Types.InitArgs
) = self {

	transient let acl = Acl.Api();
	transient let acmeApi = Acme.Api();
	transient let dnsApiApi = DnsApi.Api();
	transient let domainsApi = Domains.Api();
	transient let http = Http.Api();
	transient let governance = Governance.Api();
	transient let protectedApi = Protected.Api();
	transient let nodesApi = Nodes.Api();

	// Subnet-membership cache — the node ids of the engine's OWN subnet,
	// refreshed on a timer from the NNS registry (see `refreshNodes` and
	// the node timer at the end of the actor body). Purely transient: a
	// cache of registry state, refetched after every upgrade, so there is
	// nothing to persist. Carries freshness metadata (`lastSuccessAt` /
	// `lastError`) so a stale / failing refetch is distinguishable from a
	// healthy one.
	transient let subnetNodes : Nodes.State = nodesApi.initState();

	// Stable state — initial values from the migration chain. Permissions
	// are intentionally NOT persisted: they are derived from the static
	// `Acl.permissionsFor` table, so `OpsPermission` can grow without a
	// stable-memory incompatibility. The `Drop permissions` migration
	// removes the legacy stored map.
	let members : Acl.Members;
	var caffeineSettings : Caffeine.Settings;

	// Custom domains — the FQDNs the engine claims, added by the
	// `AddCustomDomains` migration. Served at `/.well-known/ic-domains`
	// via `http_request` (see `Http.mo`).
	let domains : Domains.Domains;

	// Per canister, its domains; from the `AddCanisterRegistry` migration.
	let canisterRegistry : CanisterRegistry.Registry;

	// From the `AddDomainFileRecords` migration (see `DomainFiles.mo`): per canister, what the operator last read and wrote at each
	// of its files, so it keeps the app's own entries; and per app, the canister its `ii-derivation-origin` names.
	let domainFileRecords : DomainFiles.Records;
	let loginClaims : Map.Map<Principal, DomainFiles.Claim>;
	// Canisters an owner marked as the one the apps their own list names sign in through: their list is read for those apps even
	// when they serve no domain.
	let signInCanisters : Set.Set<Principal>;
	// Per app, the canisters it no longer signs in through whose lists the operator has not rewritten since: a domain release
	// waits on them through the app's `current`, even after a request that gave up.
	let loginReleases : Map.Map<Principal, [Principal]>;

	// Protected canisters — the set of canister ids whose sole controller
	// is this operator (see `Protected.mo`). Minted empty by the
	// `AddProtectedCanisters` migration; a plain `Set<Principal>` carried
	// across upgrades by enhanced orthogonal persistence (nothing to
	// (de)serialize, unlike governance).
	let protectedCanisters : Protected.Protected;

	// Who asked for each canister the operator created, from the
	// `AddCanisterCreators` migration: the caller of its `create_canister`
	// or `proxy` call. Unlike the canister's controllers and environment
	// variables, which whoever controls it can set to anything, only the
	// operator writes this, so the console can tell whose canister claims to
	// belong to an app (see `canisterStatus`).
	let canisterCreators : Map.Map<Principal, Principal>;

	// A name for each principal, member or not, from the `AddPrincipalNames`
	// migration (see `Names.mo`). Kept when the principal leaves the team.
	let principalNames : Names.Names;

	// The invites that let a person join with their own principal, from the
	// `AddMemberInvites` migration (see `MemberInvites.mo`).
	let memberInvites : MemberInvites.State;

	// The changes made without a proposal, from the `AddAuditLog` migration
	// (see `AuditLog.mo`).
	let auditLog : AuditLog.Log;

	// Which canisters form an app and how the console shows it, from the
	// `AddAppRecords` migration (see `AppRecords.mo`). Only the operator
	// writes it, after checking the caller, where the `__META_*` variables
	// it replaces are whatever a canister's controllers set.
	let appRecords : AppRecords.State;

	// The canisters that trust each other, by bundle, from the `AddBundles`
	// migration (see `Bundles.mo`). The operator installs nothing for a
	// bundle: it answers who is in it.
	let bundles : Bundles.State;

	// The pictures apps' writers gave as icons, by the hex of their SHA-256,
	// from the `AddAppIcons` migration: served at `/icons/<hash>` while an app
	// or a suite shows one (see `settleIcons`).
	let appIcons : Map.Map<Text, Types.AppIcon>;

	// All-in-one node config — what a node needs to run its `ic-gateway` and
	// terminate TLS for the engine. Added by the `AddNodeConfig` migration.
	//
	// `baseDomains` are the zones the engine SERVES, distinct from `domains`
	// above (FQDNs a tenant points AT the engine, served certified at
	// `/.well-known/ic-domains`) — nothing here is part of that asset.
	let baseDomains : Domains.Domains;
	var dnsApi : ?DnsApi.Config;
	var acmeAccount : ?Acme.Account;

	// The engine-canister (engine management canister), from the
	// `AddEngineCanister` migration. NOT an ACL member: trusted only where
	// `isEngineCanister` is checked. Seeded from `InitArgs` on install;
	// `setEngineCanister` backfills operators installed before this field
	// existed.
	var engineCanister : ?Principal;

	// The engine this operator serves, as the engine canister names it, from
	// the `AddEngineId` migration: `reportMembers` takes it. Seeded from
	// `InitArgs.engine_id`; an operator whose install did not say asks the
	// engine canister by its subnet (`resolveEngineId`) and keeps the answer.
	var engineId : ?Text;

	// How the member reports to the engine canister go (see
	// `MemberReports.mo`).
	transient let memberReports = MemberReports.initState();

	// IIG registration and inference, from the `AddInference` migration (see
	// `Iig.mo`, `Inference.mo`). `iigRegistration` is stable, so an upgrade
	// never registers again; the attempt bookkeeping and the timer start over.
	var iigCanister : ?Principal;
	var iigRegistration : ?Iig.Registration;
	// Minted before the first registration attempt, so every retry sends the
	// same key. Only `getIigApiKey` returns it in full. Like the DNS API key,
	// the engine's own replicas can read it (see `DnsApi.mo`).
	var iigApiKey : ?Text;
	let inferenceProviders : Inference.Providers;
	// The keys of every provider but IIG, from the `AddInferenceProviderKeys`
	// migration. Only the platform admin sets and reads them; the engine's own
	// replicas can read them too, as with the IIG key.
	let inferenceProviderKeys : Inference.ProviderKeys;
	// Where the account methods call Caffeine, from the `AddCaffeineAccountApi`
	// migration. The backend sets it before it stores an account key.
	var caffeineAccountApi : ?Text;
	// Whether Caffeine refused the `cic_`. An upgrade forgets it, and the next
	// inference call tells again.
	transient var caffeineInferenceKeyRefused : Bool = false;
	// A renewal revokes the key before it, so two at once could leave a revoked
	// key stored.
	transient var caffeineKeyRenewing : Bool = false;
	transient var caffeineKeyTimer : ?Timer.TimerId = null;
	transient var caffeineKeyFailures : Nat = 0;
	transient var caffeineKeyNextAttemptAt : Int = 0;
	// Canisters verified to be on this engine (see `EngineCallers.mo`).
	transient let engineCallers : EngineCallers.Cache = EngineCallers.emptyCache();
	// Domain-file writes: per canister how it went, the queue, the one pass draining it and the canister it writes (see `DomainFiles.mo`).
	transient let domainFileSyncs = Map.empty<Principal, DomainFiles.Sync>();
	// Canisters deleted while another canister's list still names one of their domains, with those domains: kept in the
	// registry, so a release waits on them, until no list holds the names (see `forgetCanister`).
	let goneButPinned : Map.Map<Principal, [Text]>;
	// Whether each canister's list was read for the apps it names at its last pass: a change relinks them as a changed list does.
	transient let listEligible = Map.empty<Principal, Bool>();
	// Why an app's `ii-derivation-origin` names no canister, while it claims none: the next pass reads it again.
	transient let derivationProblems = Map.empty<Principal, Text>();
	// Each canister's domains as this upgrade found them, which the files an earlier operator wrote follow: a domain removed
	// before the canister's first pass must not turn those files into the app's own.
	transient let domainsAtUpgrade : Map.Map<Principal, [Text]> = Map.fromIter<Principal, [Text]>(
		Iter.map<Principal, (Principal, [Text])>(
			CanisterRegistry.ids(canisterRegistry).values(),
			func(id) = (id, CanisterRegistry.domainNamesOf(canisterRegistry, id))
		),
		Principal.compare
	);
	transient let domainFileQueue = Queue.empty<Principal>();
	transient let domainFileQueued = Set.empty<Principal>();
	transient var domainFileDraining : Bool = false;
	transient var domainFileWriting : ?Principal = null;
	/// Counts the changes to who is in which bundle. A file pass decides
	/// across its awaits which apps a sign-in canister answers for; one that
	/// ends on another count than it started on reads again.
	transient var bundleChanges : Nat = 0;
	// The bundles whose config goes out next, and per canister how it took the
	// last one. `bundleConfigSent` is the argument every canister of a bundle
	// last took, so a sweep sends again only what changed or failed; the
	// forced ones go out all the same. Transient: after an upgrade every
	// bundle's config goes out once more. See `pushSuiteConfig`.
	transient let bundleConfigQueue = Queue.empty<Text>();
	transient let bundleConfigQueued = Set.empty<Text>();
	transient let bundleConfigForced = Set.empty<Text>();
	transient var bundleConfigDraining : Bool = false;
	// How each canister took the last config sent to it: a bundle's, or its
	// app's (`on_config_update` outside a bundle).
	transient let configStates = Map.empty<Principal, Types.ConfigState>();
	// Transient like the queues above: an upgrade starts it empty, and the
	// configs the operator sends again afterwards are the first entries.
	transient let activityLog = ActivityLog.empty();
	// --- app config: `on_config_update` for a canister outside a bundle ---
	transient let appConfigQueue = Queue.empty<Principal>();
	transient let appConfigQueued = Set.empty<Principal>();
	transient let appConfigForced = Set.empty<Principal>();
	transient var appConfigDraining : Bool = false;
	// The config each canister last took, to skip sending it the same again.
	transient let appConfigSent = Map.empty<Principal, Blob>();
	// Canisters without `on_config_update` (certified assets before
	// 1.1.0-beta.1), with when they said so: the operator writes their files
	// itself, and asks again after an hour or a refresh.
	transient let appConfigUnsupportedAt = Map.empty<Principal, Int>();
	// Per canister of an app with no sign-in of its own, the canister of the
	// app its own `ii-derivation-origin` names, as last read (`null`: none).
	// An app deployed from a bundle may have set its sign-in up itself, and
	// the operator has no record of it: what the canisters say is kept, not
	// replaced by each one's own address. Read again after a deploy and after
	// a change to the app records.
	transient let appSignInRead = Map.empty<Principal, ?Principal>();
	// Counts every time a read is thrown away, so a read still out when that
	// happened is not kept: it asked about canisters the app may not have any
	// more.
	transient var appSignInEpoch : Nat = 0;
	// The canisters whose config waits on a read now. A canister released
	// meanwhile leaves the set, and is sent nothing when the read answers.
	transient let appSignInReading = Set.empty<Principal>();
	transient let bundleConfigSent = Map.empty<Text, Blob>();
	// Canisters that left a bundle and still get one last config naming only
	// themselves. Transient: lost on an upgrade, as a queued send is.
	transient let bundleConfigLeavers = Set.empty<Principal>();
	// Leavers whose last config was refused or lost (a deploy under way, a
	// call that timed out): the sweep sends it to them again.
	transient let bundleConfigLeaversOwed = Set.empty<Principal>();
	// The leaver whose last config is out now: still leaving until it answers.
	transient let bundleConfigLeaverInFlight = Set.empty<Principal>();
	// Per canister, when the last pass a refresh forced started; the canisters whose queued pass a refresh forced; and the ones waiting
	// for the next. See `refreshDomainFiles`.
	transient let domainFileForcedAt = Map.empty<Principal, Int>();
	transient let domainFileForced = Set.empty<Principal>();
	transient let domainFileRefreshWaiting = Set.empty<Principal>();
	// Passes ended so far, and per canister the count when its last one ended: `doProtect` tells from them whether one ended during its checks.
	transient var domainFilePassesEnded : Nat = 0;
	transient let domainFilePassEnded = Map.empty<Principal, Nat>();
	transient let iigProgress : Iig.State = Iig.initState();
	transient var iigTimer : ?Timer.TimerId = null;
	transient var iigClaim : ?Iig.ClaimCopy = null;
	// Claim calls are numbered as sent, the order IIG gets them in.
	transient var iigClaimCalls : Nat = 0;
	// The last `createIigClaim`'s call: its link replaces the earlier ones.
	transient var iigLinkCall : Nat = 0;

	// HTTP asset-certification tree. Transient — a pure derivation of
	// `domains` (and `selfId`, `baseDomains`), so persisting it would waste stable
	// memory. Rebuilt from `domains` on every install/upgrade (see the
	// actor body).
	transient let certStore : CertTree.Store = CertTree.newStore();
	transient let ct = CertTree.Ops(certStore);

	// This operator's own canister id — the one canister the
	// `/.well-known/ic-architecture` manifest declares (see `Http.mo`).
	transient let selfId : Principal = Principal.fromActor(self);

	// --- governance state ------------------------------------------------
	//
	// Frozen stored form of the proposal store (see the `AddGovernance`
	// migration and `Governance.mo`); rebuilt into the heap `govState`
	// below and re-serialized in `preupgrade`.
	var storedProposals : [Governance.StoredProposal];
	var storedPolicyOverrides : [(Text, Governance.StoredPolicy)];
	var nextProposalId : Nat;

	// Runtime (heap) governance store — rebuilt from the stored form on
	// every install/upgrade.
	transient let govState : Governance.State = governance.fromStored(
		storedProposals,
		storedPolicyOverrides,
		nextProposalId
	);

	// Install-only seeding. `seedMember` sets a principal's role only
	// when it has none, so this is a no-op on every upgrade.
	switch (_initArgs) {
		case (?args) {
			// Seed singleton roles only if they are not already present.
			if (acl.principalWithRole(members, #EngineOwner) == null) {
				switch (args.engine_owner) {
					case (?p) ignore acl.seedMember(members, p, #EngineOwner);
					case null ();
				};
			};
			if (acl.principalWithRole(members, #PlatformAdmin) == null) {
				switch (args.platform_admin) {
					case (?p) ignore acl.seedMember(members, p, #PlatformAdmin);
					case null ();
				};
			};
			// Unlike the singleton roles this IS re-applied on upgrade, so a
			// redeploy can correct a wrong or missing value. A `null` leaves
			// whatever is stored, so an upgrade that omits it is a no-op
			// rather than a wipe.
			switch (args.engine_canister) {
				case (?p) engineCanister := ?p;
				case null ();
			};
			switch (args.engine_id) {
				case (?id) if (id != "") engineId := ?id;
				case null ();
			};
			// Re-applied the same way; the registration timer is armed at the
			// end of the actor body.
			switch (args.iig_canister) {
				case (?p) iigCanister := ?p;
				case null ();
			};
			// A malformed entry fails the install rather than leave a provider
			// at the wrong place.
			switch (args.inference_providers) {
				case (?configs) switch (Inference.configure(inferenceProviders, configs)) {
					case (#ok) ();
					case (#err(message)) Runtime.trap(message);
				};
				case null ();
			};
		};
		case null ();
	};

	/// Whether the engine runs all-in-one nodes, which serve
	/// `<canister-id>.<domain>` themselves. The backend writes base domains
	/// for those engines only.
	func allInOne() : Bool = domainsApi.list(baseDomains).size() > 0;

	/// Re-certify what `http_request` serves (see `Http.mo`). Call after any
	/// change to its inputs: the domains, base domains or engine id. Icons are
	/// certified as they come and go (`setApp`, `settleIcons`); this puts them
	/// all back after an upgrade.
	func certifyHttp() {
		for ((hash, icon) in Map.entries(appIcons)) http.certifyIcon(ct, hash, icon);
		http.setCertifiedDomainData(ct, domainsApi.list(domains), selfId, allInOne(), engineId);
	};

	// On every install AND upgrade: certified data does not survive an
	// upgrade, so the first `http_request` after one would be unverifiable.
	certifyHttp();

	/// Serialize the heap governance store into the frozen stored fields
	/// before an upgrade. Total and trap-free (plain data restructuring, no
	/// `await`s) — a trapping `preupgrade` would brick upgrades. The runtime
	/// store is rebuilt from these fields post-upgrade (see `govState`).
	system func preupgrade() {
		storedProposals := governance.toStoredProposals(govState);
		storedPolicyOverrides := governance.toStoredPolicyOverrides(govState);
		nextProposalId := govState.nextProposalId;
	};

	// The public methods below carry their non-empty argument and their
	// non-empty success payload in dedicated `opt`-field records, so the
	// candid interface stays non-breaking as the API evolves (see the
	// wrapper convention in `Types.mo`). Three intentional exceptions:
	// `setCaffeineEnabled` returns the extensible `Result` variant
	// (`UnitResult`), `create_canister` keeps the fixed
	// cycles-ledger-compatible shape, and `proxy` the proxy canister's.

	// Map an `Acl.ManageResult` onto the public `Result<()>`.
	func manageToResult(r : Acl.ManageResult) : Types.Result<()> {
		switch (r) {
			case (#Ok) #ok(());
			case (#Unauthorized) #err(#Unauthorized);
			// The owner / platform-admin singletons are immutable through this
			// API. Surface it as a distinct #BadRequest (not #Unauthorized) so a
			// privileged caller can tell "you may not do this" apart from "you
			// tried to add/remove a singleton role".
			case (#ImmutableRole) #err(#BadRequest("owner and platform admin roles cannot be added or removed"));
			case (#CapExceeded) #err(#BadRequest("role member limit reached"));
			case (#AlreadyMember) #err(#BadRequest("principal already has a role"));
			case (#NoSuchMember) #err(#NotFound);
		};
	};

	// --- agent discovery ---

	/// The agent-facing API guide (service-discoverability layer 3):
	/// the semantics the candid types cannot express, as markdown.
	/// Public on purpose — an agent reads it before it can prove a role.
	public query func getApiDoc() : async Text {
		ApiDoc.text(allInOne());
	};

	// --- greet ---

	/// Greet the caller by their principal.
	public shared query ({ caller }) func greet() : async Types.GreetResult {
		{ greeting = ?("Hello, " # Principal.toText(caller) # "!") };
	};

	// --- role reads ---

	/// The role held by the given principal, if any. A `null`
	/// `principal_id` yields `{ role = null }`.
	public query func getRole(args : Types.GetRoleArgs) : async Types.RoleResult {
		switch (args.principal_id) {
			case (?p) { { role = acl.roleOf(members, p) } };
			case null { { role = null } };
		};
	};

	/// The caller's role, if any.
	public shared query ({ caller }) func myRole() : async Types.RoleResult {
		{ role = acl.roleOf(members, caller) };
	};

	// --- user management ---
	//
	// Grant / revoke a member's role, gated by the role hierarchy (see
	// `Acl.canManage`) with per-role caps. The owner / platform-admin
	// singletons cannot be added or removed here.

	/// The `principal -> role` map of every member. Restricted to engine
	/// members (any role, including the platform admin / engine owner); a
	/// non-member gets `#err(#Unauthorized)`.
	public shared query ({ caller }) func listMembers() : async Types.Result<Types.ListMembersResult> {
		if (not acl.isMember(members, caller)) {
			return #err(#Unauthorized);
		};
		#ok({ members = ?acl.members(members) });
	};

	/// Grant `role` to `principal_id`. A `null` `principal_id`/`role` is a
	/// `#BadRequest`, as is a `name` that `checkAddName` refuses.
	///
	/// GOVERNANCE: `add_member` is a governed action, so an
	/// `#EngineAdmin` caller must go through `submitProposal` — the direct
	/// path rejects them. Super users (`#EngineOwner` / `#PlatformAdmin`)
	/// keep the direct bypass.
	public shared ({ caller }) func addMember(args : Types.AddMemberArgs) : async Types.Result<()> {
		switch (requireDirectAccess(caller, Actions.KIND_ADD_MEMBER)) {
			case (?#err(e)) return #err(refused(caller, "addMember", [], e));
			case _ ();
		};
		switch (args.principal_id, args.role) {
			case (?target, ?role) {
				// Only a super user adds directly; the name check reads names a
				// non-member may not see.
				if (args.name != null and not isSuperUser(caller)) return #err(refused(caller, "addMember", [], #Unauthorized));
				// The add's own refusal comes before any refusal of its name.
				if (args.name != null and acl.isMember(members, target)) return #err(#BadRequest("principal already has a role"));
				let name = switch (checkAddName(caller, target, args.name)) {
					case (#err(e)) return #err(e);
					case (#ok(n)) n;
				};
				let result = afterRosterChange<system>(manageToResult(acl.addMember(members, caller, target, role)));
				switch (result) {
					case (#ok(())) {
						nameAddedMember(target, name, caller);
						logMemberAdded(caller, target, role, null);
					};
					case (#err(#Unauthorized)) ignore refused(caller, "addMember", [], #Unauthorized);
					case (#err(_)) ();
				};
				result;
			};
			case (null, _) #err(#BadRequest("principal_id is required"));
			case (_, null) #err(#BadRequest("role is required"));
		};
	};

	/// The name an add carries, checked as `setPrincipalName` checks one, or
	/// `null` for no name. The right to add `target` is the right to name it,
	/// so `Acl.canName` does not apply; the platform admin still names nobody.
	func checkAddName(by : Principal, target : Principal, raw : ?Text) : Types.Result<?Text> {
		if (raw == null) return #ok(null);
		if (acl.roleOf(members, by) == ?#PlatformAdmin) return #err(#BadRequest("the platform admin names nobody"));
		if (not nameable(target)) return #err(#BadRequest("this principal cannot have a name"));
		let now = Time.now();
		settleInvites(now);
		switch (Names.check(principalNames, ?target, raw, MemberInvites.countHolding(memberInvites, now))) {
			case (#badRequest(reason)) #err(#BadRequest(reason));
			case (#clear) #ok(null);
			case (#name(name)) {
				if (MemberInvites.nameHeld(memberInvites, name, now)) return #err(#BadRequest("name is held by an invite"));
				#ok(?name);
			};
		};
	};

	func nameAddedMember(target : Principal, name : ?Text, by : Principal) {
		switch (name) {
			case (?n) ignore Names.set(principalNames, target, ?n, by, Nat64.fromIntWrap(Time.now()));
			case null ();
		};
	};

	/// Revoke `principal_id`'s role. A `null` `principal_id` is a
	/// `#BadRequest`.
	///
	/// GOVERNANCE: `remove_member` is governed — an
	/// `#EngineAdmin` caller must use `submitProposal`. Super users keep the
	/// direct bypass.
	public shared ({ caller }) func removeMember(args : Types.RemoveMemberArgs) : async Types.Result<()> {
		switch (requireDirectAccess(caller, Actions.KIND_REMOVE_MEMBER)) {
			case (?#err(e)) return #err(refused(caller, "removeMember", [], e));
			case _ ();
		};
		switch (args.principal_id) {
			case (?target) {
				let role = acl.roleOf(members, target);
				let result = revokeMember<system>(caller, target);
				if (result == #ok(())) {
					logAudit({
						kind = AuditLog.MEMBER_REMOVED;
						actor_id = ?caller;
						subject = ?target;
						canister_ids = [];
						role;
						detail = null;
					});
				};
				if (result == #err(#Unauthorized)) ignore refused(caller, "removeMember", [], #Unauthorized);
				result;
			};
			case null #err(#BadRequest("principal_id is required"));
		};
	};

	func logAudit(event : AuditLog.Event) = AuditLog.record(auditLog, Time.now(), event);

	func logCanisters(kind : Text, by : Principal, canister_ids : [Principal], detail : ?Text) {
		if (canister_ids.size() == 0) return;
		logAudit({
			kind;
			actor_id = ?by;
			subject = null;
			canister_ids;
			role = null;
			detail;
		});
	};

	func idList(id : ?Principal) : [Principal] = switch (id) {
		case (?id) [id];
		case null [];
	};

	/// Record that `caller` was refused `call`, and hand `e` back. Members
	/// only: anybody can call the operator, and a stranger could otherwise
	/// write to the log.
	func refused(caller : Principal, call : Text, canisterIds : [Principal], e : Types.Error) : Types.Error {
		if (acl.isMember(members, caller)) {
			AuditLog.recordRefusal(auditLog, Time.now(), caller, call, canisterIds, Types.errorText(e));
		};
		e;
	};

	/// `via` is how the member came in when it was not an `addMember` call.
	func logMemberAdded(by : Principal, target : Principal, role : Types.Role, via : ?Text) {
		logAudit({
			kind = AuditLog.MEMBER_ADDED;
			actor_id = ?by;
			subject = ?target;
			canister_ids = [];
			role = ?role;
			detail = via;
		});
	};

	func logInvite(kind : Text, by : Principal, role : Types.Role, id : Nat) {
		logAudit({
			kind;
			actor_id = ?by;
			subject = null;
			canister_ids = [];
			role = ?role;
			detail = ?Nat.toText(id);
		});
	};

	/// Revoke `target`'s role, authorized by `authority`, and cancel their
	/// open proposals: once adopted they would run with the owner's
	/// authority, so they go with the role that let `target` submit them
	/// (`Governance.evaluate` refuses them anyway; this keeps them out of the
	/// voting queue at once).
	func revokeMember<system>(authority : Principal, target : Principal) : Types.Result<()> {
		let result = afterRosterChange<system>(manageToResult(acl.removeMember(members, authority, target)));
		switch (result) {
			case (#ok(())) {
				for (p in governance.listOpen(govState).vals()) {
					if (Principal.equal(p.proposer, target)) ignore governance.cancel(p);
				};
				MemberInvites.removeOpenBy(memberInvites, target, Time.now());
			};
			case (#err(_)) ();
		};
		result;
	};

	/// Enroll `principal_id` as an `#EngineDeveloper` on the engine owner's
	/// authority, relayed by the engine-canister's `enrollEngineDeveloper` (see
	/// there for why). The relay is bounded: only the recorded engine-canister
	/// may call, it grants nothing above `#EngineDeveloper`, and the relayed
	/// `owner` must be this engine's owner. Idempotent: any existing role
	/// already carries `CreateCanister`.
	public shared ({ caller }) func enrollDeveloperFromRegistry(args : Types.EnrollMemberArgs) : async Types.Result<()> {
		if (not isEngineCanister(caller)) return #err(#Unauthorized);
		let ?target = args.principal_id else return #err(#BadRequest("principal_id is required"));
		// Also refused by the registry: it would give every unsigned caller `CreateCanister`.
		if (Principal.isAnonymous(target)) return #err(#BadRequest("principal_id must not be anonymous"));
		let ?owner = args.owner else return #err(#BadRequest("owner is required"));
		// Refuses a relay mis-routed to an engine with another owner. One routed to
		// another engine of the same owner grants what that owner could grant anyway.
		if (acl.roleOf(members, owner) != ?#EngineOwner) return #err(#BadRequest("owner mismatch"));
		if (Option.isSome(acl.roleOf(members, target))) return #ok(());
		let result = afterRosterChange<system>(manageToResult(acl.addMember(members, owner, target, #EngineDeveloper)));
		if (result == #ok(())) logMemberAdded(owner, target, #EngineDeveloper, ?AuditLog.VIA_ENGINE_CANISTER);
		result;
	};

	public query func getEngineOwner() : async Types.GetEngineOwnerResult {
		{ engine_owner = acl.principalWithRole(members, #EngineOwner) };
	};

	public query func getPlatformAdmin() : async Types.GetPlatformAdminResult {
		{ platform_admin = acl.principalWithRole(members, #PlatformAdmin) };
	};

	// --- principal names ---
	//
	// A name for each principal, so the console can show one instead of the
	// raw principal. A direct write, not a governed action: a name grants no
	// access. Who may write is `Acl.canName`; the text rules are in `Names.mo`.

	/// Every principal name on the engine, with who wrote it last and when.
	/// Restricted to engine members; a non-member gets `#err(#Unauthorized)`.
	public shared query ({ caller }) func listPrincipalNames() : async Types.Result<Types.ListPrincipalNamesResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let names = Array.map<(Principal, Names.Entry), Types.PrincipalName>(
			Names.entries(principalNames),
			func((p, e)) = {
				principal_id = ?p;
				name = ?e.name;
				updated_by = ?e.updated_by;
				updated_at = ?e.updated_at;
			}
		);
		#ok({ names = ?names });
	};

	/// Set `principal_id`'s name, or clear it with a `null` or blank `name`.
	/// `#Unauthorized` unless `Acl.canName` lets the caller name the target.
	/// `#BadRequest` for a `null` `principal_id`, a principal that has its own
	/// badge in the console (the anonymous principal, this operator, the
	/// management canister, the engine canister), or a name `Names.set`
	/// refuses; a name another principal holds names that principal.
	public shared ({ caller }) func setPrincipalName(args : Types.SetPrincipalNameArgs) : async Types.Result<()> {
		let ?target = args.principal_id else return #err(#BadRequest("principal_id is required"));
		if (not acl.canName(acl.roleOf(members, caller), acl.roleOf(members, target))) {
			return #err(#Unauthorized);
		};
		if (not nameable(target)) return #err(#BadRequest("this principal cannot have a name"));
		let now = Time.now();
		settleInvites(now);
		switch (Names.check(principalNames, ?target, args.name, MemberInvites.countHolding(memberInvites, now))) {
			case (#badRequest(reason)) return #err(#BadRequest(reason));
			case (#name(name)) if (MemberInvites.nameHeld(memberInvites, name, now)) return #err(#BadRequest("name is held by an invite"));
			case (#clear) ();
		};
		switch (Names.set(principalNames, target, args.name, caller, Nat64.fromIntWrap(now))) {
			case (#ok) #ok(());
			case (#badRequest(reason)) #err(#BadRequest(reason));
		};
	};

	/// Whether `p` may have a name: not a principal the console gives its own
	/// badge, which a name could copy.
	func nameable(p : Principal) : Bool {
		not Principal.isAnonymous(p) and p != selfId and p != Principal.fromActor(Management.management) and ?p != engineCanister;
	};

	// --- member invites ---
	//
	// A link that lets a person join with their own principal (see
	// `MemberInvites.mo`). Creating one grants nothing yet, so it is a direct
	// call. An admin's invite still goes through governance: its redeem
	// submits an `#AddMember` proposal with the admin as the proposer, so the
	// voters approve the principal that redeemed it, as they do for an add
	// by principal. Its name is written only when that proposal executes: a
	// name written before the vote is one the proposer chose for a principal
	// nobody has checked yet.

	/// Whether a member with `creatorRole` may invite to `role`. The owner
	/// invites admins and developers, an admin developers only. The platform
	/// admin names nobody (`Acl.canName`), so it does not invite.
	func canInvite(creatorRole : ?Types.Role, role : Types.Role) : Bool {
		switch (creatorRole, role) {
			case (?#EngineOwner, #EngineAdmin or #EngineDeveloper) true;
			case (?#EngineAdmin, #EngineDeveloper) true;
			case _ false;
		};
	};

	/// `raw` as an invite's name at `now`: required, under the `Names.mo`
	/// rules, and not held by a principal or by another invite.
	func inviteName(raw : ?Text, now : Int) : Types.Result<Text> {
		switch (Names.check(principalNames, null, raw, MemberInvites.countHolding(memberInvites, now))) {
			case (#badRequest(reason)) #err(#BadRequest(reason));
			case (#clear) #err(#BadRequest("name is required"));
			case (#name(name)) {
				if (MemberInvites.nameHeld(memberInvites, name, now)) return #err(#BadRequest("name is held by an invite"));
				#ok(name);
			};
		};
	};

	/// Create an invite for `name` as `role`, valid for 7 days. The token is
	/// in this result only. `#Unauthorized` unless `canInvite`; `#BadRequest`
	/// for a missing role, a refused name, 20 open invites, or a role whose
	/// members and the invites that hold one of its slots reach its cap.
	public shared ({ caller }) func createMemberInvite(args : Types.CreateMemberInviteArgs) : async Types.Result<Types.CreateMemberInviteResult> {
		let ?role = args.role else return #err(#BadRequest("role is required"));
		if (not canInvite(acl.roleOf(members, caller), role)) return #err(refused(caller, "createMemberInvite", [], #Unauthorized));
		let engineName = switch (MemberInvites.engineNameOf(args.engine_name)) {
			case (#ok(n)) n;
			case (#badRequest(reason)) return #err(#BadRequest(reason));
		};
		let entropy = switch (await Management.rawRand()) {
			case (#ok(bytes)) bytes;
			case (#err(e)) return #err(e);
		};
		let ?token = MemberInvites.tokenFromEntropy(entropy) else return #err(#Internal("raw_rand returned too few bytes"));
		// Other calls ran during the await: check everything on the state as it is now.
		if (not canInvite(acl.roleOf(members, caller), role)) return #err(refused(caller, "createMemberInvite", [], #Unauthorized));
		let now = Time.now();
		settleInvites(now);
		let name = switch (inviteName(args.name, now)) {
			case (#ok(n)) n;
			case (#err(e)) return #err(e);
		};
		if (MemberInvites.countOpen(memberInvites, now) >= MemberInvites.MAX_OPEN_INVITES) {
			return #err(#BadRequest("the engine has 20 open invites already"));
		};
		if (acl.countRole(members, role) + MemberInvites.countHoldingOfRole(memberInvites, role, now) >= acl.capFor(role)) {
			return #err(#BadRequest("role member limit reached"));
		};
		// Last: it removes settled invites, which a refused create must keep.
		if (not MemberInvites.makeRoom(memberInvites)) {
			return #err(#BadRequest("the engine has too many invites waiting for a vote"));
		};
		let id = MemberInvites.add(memberInvites, token, name, role, engineName, caller, now);
		logInvite(AuditLog.INVITE_CREATED, caller, role, id);
		#ok({
			invite_id = ?id;
			token = ?token;
			expires_at = ?(now + MemberInvites.INVITE_TTL_NS);
		});
	};

	/// The open invites. The owner and admins only, else `#Unauthorized`.
	public shared query ({ caller }) func listMemberInvites() : async Types.Result<Types.ListMemberInvitesResult> {
		switch (acl.roleOf(members, caller)) {
			case (?#EngineOwner or ?#EngineAdmin) ();
			case _ return #err(#Unauthorized);
		};
		let invites = Array.map<(Nat, MemberInvites.Invite), Types.MemberInvite>(
			MemberInvites.open(memberInvites, Time.now()),
			func((id, i)) = {
				invite_id = ?id;
				name = ?i.name;
				role = ?i.role;
				created_by = ?i.createdBy;
				created_at = ?i.createdAt;
				expires_at = ?i.expiresAt;
			}
		);
		#ok({ invites = ?invites });
	};

	/// Revoke an open invite: its token stops working at once. The owner
	/// revokes any, an admin developer invites only. `#NotFound` for an
	/// invite that is not open.
	public shared ({ caller }) func revokeMemberInvite(args : Types.RevokeMemberInviteArgs) : async Types.Result<()> {
		let ?id = args.invite_id else return #err(#BadRequest("invite_id is required"));
		let callerRole = acl.roleOf(members, caller);
		switch (callerRole) {
			case (?#EngineOwner or ?#EngineAdmin) ();
			case _ return #err(refused(caller, "revokeMemberInvite", [], #Unauthorized));
		};
		let now = Time.now();
		let ?invite = MemberInvites.get(memberInvites, id) else return #err(#NotFound);
		if (not MemberInvites.isOpen(invite, now)) return #err(#NotFound);
		if (not canInvite(callerRole, invite.role)) return #err(refused(caller, "revokeMemberInvite", [], #Unauthorized));
		MemberInvites.remove(memberInvites, id);
		logInvite(AuditLog.INVITE_REVOKED, caller, invite.role, id);
		#ok(());
	};

	/// Where `invite` stands for `caller`: `null` when another principal
	/// redeemed it, so the token tells that caller nothing.
	func inviteStateFor(invite : MemberInvites.Invite, caller : Principal) : ?Types.MemberInviteState {
		let ?r = invite.redeemed else return ?#open;
		if (not Principal.equal(r.by, caller)) return null;
		if (acl.isMember(members, caller)) return ?#joined;
		let ?proposalId = r.proposalId else return ?#declined;
		if (inviteProposalPending(proposalId, Time.now())) ?#awaiting_approval({
			proposal_id = ?proposalId;
		}) else ?#declined;
	};

	/// Whether proposal `id` may still add an invite's redeemer at `now`: open
	/// until its deadline, which governance still adopts at (the hourly sweep
	/// may not have expired it yet), or adopted and running.
	func inviteProposalPending(id : Nat, now : Int) : Bool {
		switch (governance.get(govState, id)) {
			case (?p) {
				switch (p.status) {
					case (#open) now <= p.deadline_ns;
					case (#adopted) true;
					case _ false;
				};
			};
			case null false;
		};
	};

	/// Release the names and role slots of the redeemed invites whose proposal
	/// settled without adding the redeemer, then remove the expired invites
	/// that no pending proposal needs.
	func settleInvites(now : Int) {
		MemberInvites.releaseSettled(memberInvites, func(id) = inviteProposalPending(id, now), now + MemberInvites.INVITE_TTL_NS);
		MemberInvites.purge(memberInvites, now);
	};

	/// What the link shows before and after its redeem. Any caller, the
	/// anonymous principal too: the token is the access. `#NotFound` for an
	/// unknown, expired or revoked token, and for a token another principal
	/// redeemed.
	public shared query ({ caller }) func getMemberInvite(args : Types.MemberInviteTokenArgs) : async Types.Result<Types.MemberInvitePreview> {
		let ?token = args.token else return #err(#BadRequest("token is required"));
		let ?(_, invite) = MemberInvites.findByToken(memberInvites, token, Time.now()) else return #err(#NotFound);
		let ?state = inviteStateFor(invite, caller) else return #err(#NotFound);
		#ok({
			engine_id = engineId;
			engine_name = invite.engineName;
			name = ?invite.name;
			role = ?invite.role;
			invited_by = ?invite.createdBy;
			invited_by_name = switch (Map.get(principalNames, Principal.compare, invite.createdBy)) {
				case (?e) ?e.name;
				case null null;
			};
			expires_at = ?invite.expiresAt;
			state = ?state;
			caller_role = acl.roleOf(members, caller);
		});
	};

	/// Redeem an invite as the caller. An owner's invite adds the caller at
	/// once and writes the invite's name for them. An admin's submits an
	/// `#AddMember` proposal with the admin as the proposer, which runs at once
	/// under a `#None` policy; the name is written when it executes
	/// (`nameInvitedMember`). Either name is authored by the invite's creator.
	/// A second call by the same caller returns where it stands.
	///
	/// `#Unauthorized` for the anonymous caller; `#NotFound` for an unknown,
	/// expired or revoked token, a token another principal redeemed, and an
	/// invite whose creator may no longer make it; `#BadRequest` for a caller
	/// that is already a member, or a full proposal queue (the invite stays
	/// open).
	public shared ({ caller }) func acceptMemberInvite(args : Types.MemberInviteTokenArgs) : async Types.Result<Types.AcceptMemberInviteResult> {
		let ?token = args.token else return #err(#BadRequest("token is required"));
		if (Principal.isAnonymous(caller)) return #err(#Unauthorized);
		if (not nameable(caller)) return #err(#BadRequest("this principal cannot join by invite"));
		let now = Time.now();
		settleInvites(now);
		let ?(id, invite) = MemberInvites.findByToken(memberInvites, token, now) else return #err(#NotFound);
		if (invite.redeemed != null) {
			let ?state = inviteStateFor(invite, caller) else return #err(#NotFound);
			return #ok({ state = ?state });
		};
		if (acl.isMember(members, caller)) return #err(#BadRequest("principal already has a role"));
		let creatorRole = acl.roleOf(members, invite.createdBy);
		if (not canInvite(creatorRole, invite.role)) {
			MemberInvites.remove(memberInvites, id);
			return #err(#NotFound);
		};

		if (creatorRole == ?#EngineOwner) {
			// The invite held its name, so only the cap can refuse it now; the
			// invite itself stops holding it here.
			let held : Nat = MemberInvites.countHolding(memberInvites, now) - 1;
			switch (Names.check(principalNames, ?caller, ?invite.name, held)) {
				case (#badRequest(reason)) return #err(#BadRequest(reason));
				case (#name(_) or #clear) ();
			};
			switch (manageToResult(acl.addMember(members, invite.createdBy, caller, invite.role))) {
				case (#err(e)) return #err(e);
				case (#ok(())) ();
			};
			ignore Names.set(principalNames, caller, ?invite.name, invite.createdBy, Nat64.fromIntWrap(now));
			logMemberAdded(invite.createdBy, caller, invite.role, ?AuditLog.VIA_INVITE);
			MemberInvites.setRedeemed(memberInvites, id, ?{ by = caller; at = now; proposalId = null }, now);
			armMembersReport<system>();
			return #ok({ state = ?#joined });
		};

		// A full role fails the add when the vote runs: refuse now, and the
		// invite stays open.
		if (acl.countRole(members, invite.role) >= acl.capFor(invite.role)) {
			return #err(#BadRequest("role member limit reached"));
		};
		let action : Types.ProposalAction = #AddMember({
			principal_id = ?caller;
			role = ?invite.role;
			name = null;
		});
		switch (Actions.validate(action, selfId)) {
			case (#err(e)) return #err(e);
			case (#ok(())) ();
		};
		let summary = "Redeemed the invite link for " # invite.name # ". The name is written once this proposal executes.";
		let p = switch (governance.submit(govState, invite.createdBy, action, summary)) {
			case (#ok(p)) p;
			case (#err(e)) return #err(e);
		};
		MemberInvites.setRedeemed(memberInvites, id, ?{ by = caller; at = now; proposalId = ?p.id }, p.deadline_ns);
		if (p.policy == #None) {
			ignore governance.forceAdopt(p);
			await executeAdopted(p);
		};
		governance.prune(govState);
		let state = switch (MemberInvites.get(memberInvites, id)) {
			case (?redeemed) inviteStateFor(redeemed, caller);
			case null if (acl.isMember(members, caller)) ?#joined else ?#declined;
		};
		#ok({ state });
	};

	// --- bundles ---
	//
	// A bundle is a list of canisters already on the engine that trust each
	// other (see `Bundles.mo`). Whoever deploys them writes the list once, and
	// each canister asks the operator who its peers are, instead of being
	// told canister by canister.

	/// The canisters of `ids` that `caller` does not control, the reads out
	/// together.
	func notControlledBy(caller : Principal, ids : [Principal]) : async* {
		#ok : [Principal];
		#err : Text;
	} {
		let reads = List.empty<(Principal, async Types.Result<[Principal]>)>();
		for (id in ids.vals()) List.add(reads, (id, Management.controllersOf(id)));
		let missing = List.empty<Principal>();
		var failure : ?Text = null;
		for ((id, read) in List.values(reads)) {
			switch (await read) {
				case (#ok(controllers)) if (not Array.any<Principal>(controllers, func(p) = p == caller)) List.add(missing, id);
				case (#err(e)) failure := ?("could not read the controllers of " # Principal.toText(id) # ": " # Types.errorText(e));
			};
		};
		switch (failure) {
			case (?m) #err(m);
			case null #ok(List.toArray(missing));
		};
	};

	/// The canisters whose files a change to the bundle `name` touches: its
	/// canisters and the one they sign in through.
	func bundleFileCanisters(name : Text) : [Principal] {
		switch (Bundles.get(bundles, name)) {
			case (?b) Array.map<Bundles.Canister, Principal>(b.canisters, func(c) = c.canister_id);
			case null [];
		};
	};

	/// After a change to the bundle `name`: its canisters get its config,
	/// and the ones of `ids` that left it go back to the files the operator
	/// writes itself.
	///
	/// A canister of the bundle signs in through the bundle's sign-in
	/// canister only, so it drops a claim on a list outside the bundle that
	/// its own `ii-derivation-origin` made before it joined: that list stops
	/// carrying its domains, and the page and Internet Identity agree on one
	/// derivation origin. A canister that left gets one last config naming
	/// only itself, so one that was the sign-in canister stops listing the
	/// others even where the operator writes no file (a protected canister).
	func relinkBundle<system>(name : Text, ids : [Principal]) {
		// The files the operator writes itself are for canisters in its
		// registry only; the config goes to every canister, a domainless
		// backend included.
		let known = Array.filter<Principal>(ids, func(id) = CanisterRegistry.contains(canisterRegistry, id));
		let left = Array.filter<Principal>(ids, func(id) = Bundles.of(bundles, id) == null);
		for (id in left.vals()) {
			Map.remove(configStates, Principal.compare, id);
			Set.add(bundleConfigLeavers, Principal.compare, id);
		};
		// Before the claims go: the lists they point at are written again. A
		// leaver's own files wait for its last config (`handBackToFiles`).
		let touched = Array.filter<Principal>(withLogins(known), func(id) = not leaving(id));
		for (id in known.vals()) {
			if (Bundles.of(bundles, id) != null) dropClaim<system>(id);
		};
		queueDomainFiles<system>(touched);
		Map.remove(bundleConfigSent, Text.compare, name);
		markBundlePending(name);
		queueBundleConfig<system>([name]);
	};

	/// Why a domain change would make one of `ids`, or the canister it signs
	/// in through, list more origins than Internet Identity reads, with
	/// `domainsOf` the domains each canister would hold after it; `null` if
	/// none would. A canister signs in through its bundle's sign-in canister,
	/// else its app's main canister (`appSignInOf`), else itself.
	func originsRefusal(domainsOf : Principal -> [Text], ids : [Principal]) : ?Text {
		let listed = func(id : Principal) : Nat = Bundles.listedOf(id, domainsOf(id)).size();
		let seen = Set.empty<Text>();
		for (id in ids.vals()) {
			switch (Bundles.of(bundles, id), AppRecords.appOf(appRecords, id)) {
				case (?b, _) if (Set.insert(seen, Text.compare, "bundle " # b.name)) {
					let counts = Array.map<Bundles.Canister, Nat>(b.canisters, func(c) = listed(c.canister_id));
					switch (Bundles.originsRefusal(b.sign_in != null, counts)) {
						case (?m) return ?("the bundle " # b.name # ": " # m);
						case null ();
					};
				};
				case (null, ?key) if (Set.insert(seen, Text.compare, "app " # key)) {
					let counts = Array.map<Principal, Nat>(AppRecords.membersOf(appRecords, key), listed);
					switch (Bundles.originsRefusal(appSignsInTogether(key), counts)) {
						case (?m) return ?("the app " # key # ": " # m);
						case null ();
					};
				};
				case (null, null) switch (Bundles.originsRefusal(false, [listed(id)])) {
					case (?m) return ?(Principal.toText(id) # ": " # m);
					case null ();
				};
			};
		};
		null;
	};

	// --- app config ------------------------------------------------------------
	//
	// A canister outside a bundle is sent its app's config the same way: one
	// entry per canister of its app (or its own alone). The canisters of an
	// app sign in through its main canister, which lists them all; an app
	// without one, or a canister alone, keeps its own address, so certified
	// assets writes what the operator would (its own domains, its own sign-in
	// list). A backend can read its siblings' domains. A canister without the
	// method keeps the operator's own file writing.

	/// Whether `id`'s files are its app's config to set rather than the
	/// operator's to write: outside a bundle and not leaving one, not
	/// protected (its files change by proposal), and in no sign-in link of the
	/// operator's own (`loginClaims`, `signInCanisters`: those lists name other
	/// apps, which a bundle now does).
	func appConfigApplies(id : Principal) : Bool {
		// A canister that no longer exists takes nothing: the file pass releases its entry once no list holds its names.
		Bundles.of(bundles, id) == null and not leaving(id) and not keepsOwnFiles(id) and not Map.containsKey(goneButPinned, Principal.compare, id);
	};

	/// Whether the operator writes `id`'s files itself whatever app or
	/// bundle it is in: a protected canister, or one in a sign-in link of the
	/// operator's own.
	func keepsOwnFiles(id : Principal) : Bool {
		if (protectedApi.contains(protectedCanisters, id)) return true;
		if (Set.contains(signInCanisters, Principal.compare, id)) return true;
		Map.containsKey(loginClaims, Principal.compare, id) or claimantsOf(id).size() > 0;
	};

	/// Whether `id` is sent its app's config: the config is its to take
	/// (`appConfigApplies`), and it is not known to lack the method in the
	/// last hour.
	func appConfigEligible(id : Principal) : Bool {
		if (not appConfigApplies(id)) return false;
		switch (Map.get(appConfigUnsupportedAt, Principal.compare, id)) {
			case (?at) Time.now() - at >= APP_CONFIG_RETRY_NS;
			case null true;
		};
	};

	/// The canister every canister of the app `key` signs in through: its
	/// main canister, as long as that one takes the app's config, since only
	/// then does it list the others for Internet Identity. `null` leaves each
	/// canister its own address. A main canister known to lack the method
	/// stays out until it takes a config, not only for the hour before the
	/// next try: the others would be refused at sign-in each time it is asked.
	func appSignInOf(key : Text) : ?Principal {
		let ?app = Map.get(appRecords.apps, Text.compare, key) else return null;
		let ?main = app.main_canister else return null;
		if (takesAppSignIn(main)) ?main else null;
	};

	/// Whether an app with `main` as its main canister signs in through it.
	func takesAppSignIn(main : Principal) : Bool {
		appConfigApplies(main) and not Map.containsKey(appConfigUnsupportedAt, Principal.compare, main);
	};

	/// `id` took a config or turned out to lack the method: when its app signs
	/// in through it, the app's other canisters are sent whom they sign in
	/// through now. One whose config did not change is skipped when its turn
	/// comes.
	func queueAppSignInChange<system>(id : Principal) {
		let ?key = AppRecords.appOf(appRecords, id) else return;
		switch (Map.get(appRecords.apps, Text.compare, key)) {
			case (?{ main_canister = ?main }) if (main != id) return;
			case _ return;
		};
		queueAppConfig<system>(Array.filter<Principal>(appSiblingsOf(id), func(m) = m != id));
	};

	/// A canister without the method is asked again after this long.
	transient let APP_CONFIG_RETRY_NS : Int = 60 * 60 * 1_000_000_000;

	/// Before `id` is sent its app's config: when the app has no sign-in of
	/// its own, ask each of its canisters not asked yet which canister of the
	/// app its `ii-derivation-origin` names. Only a canister of the same app
	/// counts, so no app can be pointed at another's identity this way.
	///
	/// `#stale` when the reads were thrown away meanwhile (the app records
	/// changed, a canister was deployed), `#failed` when a canister could not
	/// be asked. A canister without code or without the method has no such
	/// file: that is an answer, not a failure.
	func readAppSignIns(id : Principal) : async* { #ok; #stale; #failed : Text; #gone : Principal } {
		let ?key = AppRecords.appOf(appRecords, id) else return #ok;
		if (appSignInOf(key) != null) return #ok;
		let members = AppRecords.membersOf(appRecords, key);
		let epoch = appSignInEpoch;
		for (m in members.vals()) {
			if (not Map.containsKey(appSignInRead, Principal.compare, m)) {
				let answer = await* DomainFiles.derivationAmong(m, members, DomainFiles.GATEWAY_DOMAINS);
				if (appSignInEpoch != epoch) return #stale;
				switch (answer) {
					case (#ok(named)) Map.add(appSignInRead, Principal.compare, m, named);
					case (#err(r)) {
						if (mayBeGone(r.message) and (await* Management.presence(m)) == #gone) return #gone(m);
						if (appSignInEpoch != epoch) return #stale;
						if (Bundles.refusalStatus(r.message) != #unsupported) return #failed(Principal.toText(m) # ": " # r.message);
						Map.add(appSignInRead, Principal.compare, m, null);
					};
				};
			};
		};
		#ok;
	};

	/// Whether the canisters of the app `key` list their origins on one of
	/// them: the app signs in through its main canister, or a canister's own
	/// file names another one of the app.
	func appSignsInTogether(key : Text) : Bool {
		if (appSignInOf(key) != null) return true;
		Array.any<Principal>(
			AppRecords.membersOf(appRecords, key),
			func(m) = switch (Map.get(appSignInRead, Principal.compare, m)) {
				case (??named) named != m;
				case _ false;
			}
		);
	};

	/// `id` and the other canisters of its app that take the app's config.
	func appSiblingsOf(id : Principal) : [Principal] {
		let ?key = AppRecords.appOf(appRecords, id) else return [id];
		let all = AppRecords.membersOf(appRecords, key);
		Array.filter<Principal>(Array.concat(all, if (Array.any<Principal>(all, func(m) = m == id))[] else [id]), func(m) = m == id or appConfigEligible(m));
	};

	/// The app's icon as an address: one the operator keeps, an https one, or
	/// a path on the app's address (its main canister's, else its base URL).
	func appIconUrl(app : AppRecords.App) : ?Text {
		let ?p = app.icon_path else return null;
		if (Text.startsWith(p, #text "https://")) return ?p;
		if (not Text.startsWith(p, #char '/') or Text.startsWith(p, #text "//")) return null;
		switch (AppRecords.iconHashIn(p)) {
			case (?h) if (Map.containsKey(appIcons, Text.compare, h)) return ?operatorIconUrl(h);
			case null ();
		};
		switch (app.main_canister, app.base_url) {
			case (?m, _) ?("https://" # Principal.toText(m) # ".icp0.io" # p);
			case (null, ?base) ?(Text.trimEnd(base, #char '/') # p);
			case (null, null) null;
		};
	};

	/// What `id` is sent: every canister of its app under its name in the app
	/// (its id when it has none), or its own entry alone.
	func appConfigOf(id : Principal) : Bundles.ConfigUpdate {
		let key = AppRecords.appOf(appRecords, id);
		let members = switch (key) {
			case (?k) {
				let all = AppRecords.membersOf(appRecords, k);
				if (Array.any<Principal>(all, func(m) = m == id)) all else Array.concat(all, [id]);
			};
			case null [id];
		};
		let app = switch (key) {
			case (?k) Map.get(appRecords.apps, Text.compare, k);
			case null null;
		};
		let signIn = switch (key) {
			case (?k) appSignInOf(k);
			case null null;
		};
		// Without a sign-in of the app's own, each canister keeps the one its
		// own file names among the app's canisters.
		let signInOf = func(m : Principal) : ?Principal {
			if (signIn != null) return signIn;
			switch (Map.get(appSignInRead, Principal.compare, m)) {
				// One that takes no config lists nobody, whoever wrote its name
				// there: Internet Identity would refuse the canister.
				case (??named) if (Array.any<Principal>(members, func(c) = c == named) and (named == m or takesAppSignIn(named))) ?named else null;
				case _ null;
			};
		};
		let used = Set.empty<Text>();
		Array.map<Principal, (Text, Bundles.CanisterConfig)>(
			members,
			func(m) {
				let named = switch (Map.get(appRecords.canisters, Principal.compare, m)) {
					case (?{ name = ?n }) n;
					case _ Principal.toText(m);
				};
				let name = if (Set.insert(used, Text.compare, named)) named else {
					let unique = named # "/" # Principal.toText(m);
					Set.add(used, Text.compare, unique);
					unique;
				};
				(
					name,
					Bundles.entryOf(
						m,
						CanisterRegistry.domainNamesOf(canisterRegistry, m),
						signInOf(m),
						switch (app) { case (?a) ?a.name; case null null },
						switch (app) { case (?a) appIconUrl(a); case null null }
					)
				);
			}
		);
	};

	/// Whether `id` took the config its app has now.
	func appConfigCurrent(id : Principal) : Bool {
		Map.get(appConfigSent, Principal.compare, id) == ?to_candid (appConfigOf(id)) and (
			switch (Map.get(configStates, Principal.compare, id)) {
				case (?{ status = ?#applied }) true;
				case _ false;
			}
		);
	};

	func queueAppConfig<system>(ids : [Principal]) {
		for (id in ids.vals()) {
			if (Set.insert(appConfigQueued, Principal.compare, id)) Queue.pushBack(appConfigQueue, id);
		};
		if (Queue.isEmpty(appConfigQueue) or appConfigDraining) return;
		appConfigDraining := true;
		ignore Timer.setTimer<system>(
			#nanoseconds(0),
			func() : async () {
				try { await* drainAppConfig<system>() } finally { appConfigDraining := false };
			}
		);
	};

	/// After an app or a suite changed: every canister of an app, and every
	/// canister with domains, is sent its app's config if it changed.
	func queueAppConfigAll<system>() {
		let ids = Set.empty<Principal>();
		for (id in CanisterRegistry.ids(canisterRegistry).vals()) Set.add(ids, Principal.compare, id);
		for ((id, e) in Map.entries(appRecords.canisters)) if (e.app != null) Set.add(ids, Principal.compare, id);
		queueAppConfig<system>(Array.filter<Principal>(Iter.toArray(Set.values(ids)), appConfigEligible));
	};

	/// After a write: each of `before` (the canisters in an app before it)
	/// that is in no app now is sent its own entry alone. `queueAppConfigAll`
	/// does not find it, and the config it took last names its old app.
	func queueAppLeavers<system>(before : [Principal]) {
		queueAppConfig<system>(Array.filter<Principal>(before, func(id) = AppRecords.appOf(appRecords, id) == null and appConfigEligible(id)));
	};

	/// `id` is no longer the operator's (released, deleted): the send queued
	/// for it goes, the sweep does not retry it, and a call out to it now
	/// records nothing when it answers.
	func forgetAppConfig(id : Principal) {
		Set.remove(appConfigQueued, Principal.compare, id);
		Set.remove(appSignInReading, Principal.compare, id);
		Map.remove(configStates, Principal.compare, id);
	};

	/// One canister at a time. A canister that answers it has no such method
	/// goes back to the operator's own file writing.
	func drainAppConfig<system>() : async* () {
		label drain loop {
			let ?id = Queue.popFront(appConfigQueue) else return;
			// Forgotten since it was queued (`forgetAppConfig`).
			if (not Set.contains(appConfigQueued, Principal.compare, id)) continue drain;
			Set.remove(appConfigQueued, Principal.compare, id);
			let forced = Set.contains(appConfigForced, Principal.compare, id);
			Set.remove(appConfigForced, Principal.compare, id);
			if (not appConfigEligible(id)) {
				if (Bundles.of(bundles, id) == null and not leaving(id)) queueLegacyFiles<system>(id);
				continue drain;
			};
			Set.add(appSignInReading, Principal.compare, id);
			let read = await* readAppSignIns(id);
			// Forgotten while the read was out (`forgetAppConfig`): nothing more goes to it.
			if (not Set.contains(appSignInReading, Principal.compare, id)) continue drain;
			Set.remove(appSignInReading, Principal.compare, id);
			// The read let the app change, and this canister with it.
			if (not appConfigEligible(id)) continue drain;
			switch (read) {
				case (#ok) ();
				// A canister of the app no longer exists: it leaves the app, and the app is asked again without it.
				case (#gone(m)) {
					canisterGone<system>(m);
					if (m != id) queueAppConfig<system>([id]);
					continue drain;
				};
				// The app changed under the read: ask again with the canisters it has now.
				case (#stale) {
					if (forced) Set.add(appConfigForced, Principal.compare, id);
					queueAppConfig<system>([id]);
					continue drain;
				};
				// A canister could not be asked. Sending now would put each
				// canister's own address over a sign-in the app may have set
				// up, so nothing is sent: the sweep tries again.
				case (#failed(message)) {
					let note = "could not read the app's sign-in: " # message;
					// The sweep asks again every period: one entry per failure, not one per try.
					let known = switch (Map.get(configStates, Principal.compare, id)) {
						case (?state) state.message == ?note;
						case null false;
					};
					if (not known) logActivity(#signInReadFailed, ?id, null, message # "; its app's config was not sent");
					setConfigState(id, #busy, ?note);
					Map.remove(appConfigSent, Principal.compare, id);
					continue drain;
				};
			};
			let config = appConfigOf(id);
			let arg = to_candid (config);
			if (not forced and appConfigCurrent(id)) continue drain;
			setConfigState(id, #pending, null);
			let { refused; gone } = await* sendConfig(id, arg);
			logConfigSent(id, "app", null, config, refused);
			if (gone) {
				canisterGone<system>(id);
				continue drain;
			};
			// Joined a bundle, or became part of a sign-in link, meanwhile: the
			// bundle or the operator's own files take it from here.
			if (Bundles.of(bundles, id) != null) continue drain;
			// Forgotten while the call was out (`forgetAppConfig`): its answer is
			// kept nowhere, and nothing more goes to it.
			if (not Map.containsKey(configStates, Principal.compare, id)) {
				if (refused == null) settleReleases(id);
				continue drain;
			};
			switch (refused) {
				case null {
					setConfigState(id, #applied, null);
					Map.add(appConfigSent, Principal.compare, id, arg);
					Map.remove(appConfigUnsupportedAt, Principal.compare, id);
					queueAppSignInChange<system>(id);
					settleReleases(id);
				};
				case (?message) {
					let status = Bundles.refusalStatus(message);
					setConfigState(id, status, ?message);
					Map.remove(appConfigSent, Principal.compare, id);
					if (status == #unsupported) {
						Map.add(appConfigUnsupportedAt, Principal.compare, id, Time.now());
						queueLegacyFiles<system>(id);
						queueAppSignInChange<system>(id);
					};
				};
			};
			// The app may have changed while the call was out.
			if (to_candid (appConfigOf(id)) != arg and appConfigEligible(id)) queueAppConfig<system>([id]);
		};
	};

	/// Queue `id` for the operator's own file writing, read afresh.
	func queueLegacyFiles<system>(id : Principal) {
		if (not CanisterRegistry.contains(canisterRegistry, id)) return;
		readAgain(id);
		queueDomainFiles<system>([id]);
	};

	/// Whether a canister that left a bundle still waits for its last config.
	/// Until it took it, the operator writes none of its files: a pass could
	/// read the bundle's origins it still lists and keep them as its own.
	func leaving(id : Principal) : Bool {
		Set.contains(bundleConfigLeavers, Principal.compare, id) or Set.contains(bundleConfigLeaversOwed, Principal.compare, id) or Set.contains(bundleConfigLeaverInFlight, Principal.compare, id);
	};

	/// A leaver took its last config: its files are the operator's to write
	/// again, read afresh.
	func handBackToFiles<system>(id : Principal) {
		if (not CanisterRegistry.contains(canisterRegistry, id)) {
			// No file pass reaches a canister outside the registry, so its
			// app's config, which names whom its app signs in through, is
			// queued here.
			if (appConfigEligible(id)) queueAppConfig<system>([id]);
			return;
		};
		readAgain(id);
		queueDomainFiles<system>([id]);
	};

	/// Whether `l`'s files hold what they should: for a bundle member, the
	/// config the operator holds now, taken by every canister of the bundle;
	/// for any other canister, what the operator last wrote there.
	func filesCurrent(l : Principal) : Bool {
		switch (Bundles.of(bundles, l)) {
			case (?b) bundleConfigCurrent(b);
			case null if (appConfigEligible(l)) appConfigCurrent(l) else filesWritten(l);
		};
	};

	/// Every canister of the bundle `name` is to be sent its config: the
	/// console reads `pending` and keeps reading until each one answered,
	/// not the statuses of the send before.
	func markBundlePending(name : Text) {
		let ?b = Bundles.get(bundles, name) else return;
		for (c in b.canisters.vals()) setConfigState(c.canister_id, #pending, null);
	};

	// --- bundle config: `on_config_update` ---
	//
	// The operator holds each bundle's config and sends all of it to every
	// canister of the bundle; each canister applies what it needs (an asset
	// canister writes its own `ic-domains` and `ii-alternative-origins`, a
	// launcher keeps its siblings' names). The operator writes no file of a
	// bundle canister itself.

	/// Whether a reject may come from a canister that no longer exists: only
	/// then is the management canister asked, so a busy or older canister costs
	/// no extra call.
	func mayBeGone(message : Text) : Bool = Text.contains(message, #text "not found");

	/// Call `on_config_update` on `id`: why it refused, or `null` if it took
	/// it, and whether `id` no longer exists (`gone`, asked of the management
	/// canister after a reject that says "not found"), which the caller hands
	/// to `canisterGone`. Refused as unauthorized, the
	/// operator joins the canister's controllers, as it does to write files (a
	/// subnet admin may, but the canister counts only its controllers), and
	/// asks once more.
	func sendConfig(id : Principal, arg : Blob) : async* { refused : ?Text; gone : Bool } {
		let call = func() : async* { refused : ?Text; gone : Bool } {
			try {
				let reply = await (with timeout = DomainFiles.CALL_TIMEOUT_SECONDS) Prim.call_raw(id, "on_config_update", arg);
				{ refused = Bundles.replyRefusal(reply); gone = false };
			} catch (e) {
				let message = Error.message(e);
				{
					refused = ?message;
					gone = mayBeGone(message) and (await* Management.presence(id)) == #gone;
				};
			};
		};
		let first = await* call();
		switch (first.refused) {
			case (?message) if (DomainFiles.isUnauthorized(message)) {
				let canister : DomainFiles.AssetCanister = actor (Principal.toText(id));
				let joined = func() = logActivity(#controllerJoined, ?id, null, "to send it its config");
				switch (await* DomainFiles.becomeController(canister, id, selfId, proxyLocks, joined)) {
					case (#ok) return await* call();
					case (#err(_)) return first;
				};
			};
			case _ ();
		};
		first;
	};

	func queueBundleConfig<system>(names : [Text]) {
		for (n in names.vals()) {
			if (Set.insert(bundleConfigQueued, Text.compare, n)) Queue.pushBack(bundleConfigQueue, n);
		};
		if ((Queue.isEmpty(bundleConfigQueue) and Set.isEmpty(bundleConfigLeavers)) or bundleConfigDraining) return;
		bundleConfigDraining := true;
		ignore Timer.setTimer<system>(
			#nanoseconds(0),
			func() : async () {
				try { await* drainBundleConfig<system>() } finally { bundleConfigDraining := false };
			}
		);
	};

	func setConfigState(id : Principal, status : Types.ConfigStatus, message : ?Text) {
		Map.add(configStates, Principal.compare, id, { status = ?status; message; at = ?Time.now() });
	};

	func logActivity(kind : ActivityLog.Kind, canisterId : ?Principal, caller : ?Principal, detail : Text) {
		ActivityLog.record(activityLog, Time.now(), kind, canisterId, caller, detail);
	};

	/// Log one `on_config_update` call on `id`: `source` is what sent it,
	/// `caller` who asked for it (`null` on a timer), `refused` what
	/// `sendConfig` answered.
	func logConfigSent(id : Principal, source : Text, caller : ?Principal, config : Bundles.ConfigUpdate, refused : ?Text) {
		let result = switch (refused) {
			case null "applied";
			case (?m) switch (Bundles.refusalStatus(m)) {
				case (#unsupported) "unsupported";
				case (#busy) "busy";
				case (#failed) "failed";
			};
		};
		let own = Option.map<(Text, Bundles.CanisterConfig), { derivation_origin : ?Text; domains : [Text] }>(
			Array.find<(Text, Bundles.CanisterConfig)>(config, func((_, c)) = c.canister_id == id),
			func((_, c)) = { derivation_origin = c.derivation_origin; domains = c.domains }
		);
		logActivity(#configSent, ?id, caller, ActivityLog.configDetail(source, result, refused, own));
	};

	func textOf(id : ?Principal) : Text {
		switch (id) { case (?p) Principal.toText(p); case null "none" };
	};

	/// What every canister of `b` is sent: domains as they stand, and the name
	/// and icon of the app each belongs to where the bundle sets none.
	func bundleConfig(b : Bundles.Bundle) : Bundles.ConfigUpdate {
		Bundles.configUpdateWith(
			b,
			func(id) = CanisterRegistry.domainNamesOf(canisterRegistry, id),
			func(id) {
				let ?key = AppRecords.appOf(appRecords, id) else return { name = null; icon = null };
				let ?app = Map.get(appRecords.apps, Text.compare, key) else return {
					name = null;
					icon = null;
				};
				{ name = ?app.name; icon = appIconUrl(app) };
			}
		);
	};

	/// Whether the config last sent to `b` is the one it has now, and every
	/// canister took it or does not need it.
	func bundleConfigCurrent(b : Bundles.Bundle) : Bool {
		Map.get(bundleConfigSent, Text.compare, b.name) == ?to_candid (bundleConfig(b)) and bundleConfigSettled(b);
	};

	/// Whether every canister of `b` took the config last sent, or does not
	/// need it.
	func bundleConfigSettled(b : Bundles.Bundle) : Bool {
		Array.all<Bundles.Canister>(
			b.canisters,
			func(c) = switch (Map.get(configStates, Principal.compare, c.canister_id)) {
				case (?{ status = ?(#applied or #unsupported) }) true;
				case _ false;
			}
		);
	};

	/// One bundle at a time, one canister at a time: a bundle is a handful of
	/// canisters, and a call that hangs costs its own timeout only. Then the
	/// canisters that left a bundle, each with its own entry alone.
	func drainBundleConfig<system>() : async* () {
		label drain loop {
			// Leavers first, one before each bundle: however long a bundle's
			// calls take, a former sign-in canister gets its last config.
			switch (Set.values(bundleConfigLeavers).next()) {
				case (?id) {
					Set.remove(bundleConfigLeavers, Principal.compare, id);
					// Joined a bundle again since: that bundle's config reaches it.
					if (Bundles.of(bundles, id) != null) continue drain;
					let config = Bundles.leaverConfig(id, CanisterRegistry.domainNamesOf(canisterRegistry, id));
					let arg = to_candid (config);
					Set.add(bundleConfigLeaverInFlight, Principal.compare, id);
					let { refused; gone } = await* sendConfig(id, arg);
					logConfigSent(id, "left its suite: own", null, config, refused);
					Set.remove(bundleConfigLeaverInFlight, Principal.compare, id);
					if (gone) {
						canisterGone<system>(id);
						continue drain;
					};
					if (Bundles.of(bundles, id) != null) continue drain;
					switch (refused) {
						// Refused (a deploy under way, a timeout): the sweep tries
						// again, and the operator's own file writing waits for it.
						case (?m) if (Bundles.refusalStatus(m) != #unsupported) {
							Set.add(bundleConfigLeaversOwed, Principal.compare, id);
							continue drain;
						};
						case _ ();
					};
					// Took it: when that is also the config of its app, it is
					// not sent again by the app path.
					// Otherwise what the app path sent it before it joined is not
					// what it holds any more, and must not pass for it.
					if (refused == null) {
						setConfigState(id, #applied, null);
						if (to_candid (appConfigOf(id)) == arg) Map.add(appConfigSent, Principal.compare, id, arg) else Map.remove(appConfigSent, Principal.compare, id);
					};
					// Took it, or has no method and never listed anyone: the
					// operator writes its files from now on, from a fresh read.
					handBackToFiles<system>(id);
					continue drain;
				};
				case null ();
			};
			let ?name = Queue.popFront(bundleConfigQueue) else return;
			Set.remove(bundleConfigQueued, Text.compare, name);
			let forced = Set.contains(bundleConfigForced, Text.compare, name);
			Set.remove(bundleConfigForced, Text.compare, name);
			let ?b = Bundles.get(bundles, name) else {
				Map.remove(bundleConfigSent, Text.compare, name);
				continue drain;
			};
			let config = bundleConfig(b);
			let arg = to_candid (config);
			if (not forced and Map.get(bundleConfigSent, Text.compare, name) == ?arg and bundleConfigSettled(b)) continue drain;
			var allTook = true;
			for (c in b.canisters.vals()) {
				let id = c.canister_id;
				setConfigState(id, #pending, null);
				let { refused; gone } = await* sendConfig(id, arg);
				logConfigSent(id, "suite " # Option.get(suiteKeyOf(name), name), null, config, refused);
				// It leaves its app, and so the bundle, whose config goes out again without it.
				if (gone) {
					canisterGone<system>(id);
					allTook := false;
				} else switch (refused) {
					case null setConfigState(id, #applied, null);
					case (?message) {
						let status = Bundles.refusalStatus(message);
						setConfigState(id, status, ?message);
						if (status != #unsupported) allTook := false;
					};
				};
			};
			// The bundle may have changed while the calls were out; then what
			// went is not its config any more, and it goes out again.
			let now = switch (Bundles.get(bundles, name)) {
				case (?b2) ?to_candid (bundleConfig(b2));
				case null null;
			};
			if (allTook and now == ?arg) {
				Map.add(bundleConfigSent, Text.compare, name, arg);
				// An app waiting for a canister of the bundle to stop listing it
				// stops waiting: that canister wrote its files from this config.
				for (c in b.canisters.vals()) settleReleases(c.canister_id);
			} else {
				Map.remove(bundleConfigSent, Text.compare, name);
				if (now != null and now != ?arg) queueBundleConfig<system>([name]);
			};
		};
	};

	// --- suites that sign in together ---------------------------------------
	//
	// A suite (the app records' group of apps that belong together) with a
	// sign-in app is kept as a bundle: every canister of its apps, under
	// `<app>/<canister>`, signing in through the sign-in app's main canister.
	// The bundle is derived from the app records and never written directly,
	// so the suite stays the one place that says which apps sign in together.

	/// The bundle a suite with a sign-in app is, or `null` without one (each
	/// app signs in on its own) or when the sign-in app has no canister.
	func suiteBundleFor(key : Text, apps : [Text], signInApp : ?Text) : ?{
		name : Text;
		signIn : ?Text;
		canisters : [Bundles.Canister];
	} {
		let ?signInKey = signInApp else return null;
		let used = Set.empty<Text>();
		let canisters = List.empty<Bundles.Canister>();
		var signIn : ?Text = null;
		for (app in apps.vals()) {
			let members = AppRecords.membersOf(appRecords, app);
			let main = switch (Map.get(appRecords.apps, Text.compare, app)) {
				case (?a) switch (a.main_canister) {
					case (?m) ?m;
					case null if (members.size() > 0) ?members[0] else null;
				};
				case null null;
			};
			for (m in members.vals()) {
				let canisterName = switch (Map.get(appRecords.canisters, Principal.compare, m)) {
					case (?{ name = ?n }) n;
					case _ Principal.toText(m);
				};
				let base = Bundles.slug(app) # "/" # Bundles.slug(canisterName);
				var name = base;
				var n = 2;
				while (Set.contains(used, Text.compare, name)) {
					name := base # "-" # Nat.toText(n);
					n += 1;
				};
				Set.add(used, Text.compare, name);
				List.add(canisters, { name; canister_id = m; domains = CanisterRegistry.domainNamesOf(canisterRegistry, m); display_name = null; icon = null });
				if (app == signInKey and main == ?m) signIn := ?name;
			};
		};
		if (signIn == null) return null;
		?{ name = Bundles.slug(key); signIn; canisters = List.toArray(canisters) };
	};

	/// The suite a bundle stands for, by its key.
	func suiteKeyOf(bundleName : Text) : ?Text {
		for (key in Map.keys(appRecords.suites)) if (Bundles.slug(key) == bundleName) return ?key;
		null;
	};

	/// The sign-in canister `signIn` names among `canisters`.
	func signInIdOf(canisters : [Bundles.Canister], signIn : ?Text) : ?Principal {
		let ?s = signIn else return null;
		Option.map<Bundles.Canister, Principal>(Array.find<Bundles.Canister>(canisters, func(c) = c.name == s), func(c) = c.canister_id);
	};

	/// Why a suite may not become `wanted` (or stop signing in together, when
	/// `null`): the checks a bundle write makes, as of now.
	func suiteRefusal(key : Text, wanted : ?{ name : Text; signIn : ?Text; canisters : [Bundles.Canister] }, force : ?Bool) : ?Text {
		let name = Bundles.slug(key);
		switch (wanted) {
			case (?w) {
				switch (Bundles.refusal(bundles, w.name, w.signIn, w.canisters)) {
					case (?m) return ?m;
					case null ();
				};
				let signIn = signInIdOf(w.canisters, w.signIn);
				switch (signInChangeRefusal(name, signIn, force)) {
					case (?m) return ?m;
					case null ();
				};
				protectedTrustRefusal(name, w.canisters, signIn);
			};
			// Dropping the sign-in app gives every user of the suite's other
			// apps a new identity too. A suite with none drops nothing, even
			// when another suite's bundle has its slug.
			case null switch (Map.get(appRecords.suites, Text.compare, key)) {
				case (?{ sign_in_app = ?_ }) signInChangeRefusal(name, null, force);
				case _ null;
			};
		};
	};

	/// Make the bundles match the suites: a suite with a sign-in app gets
	/// its bundle written when its canisters or its sign-in canister
	/// changed, and a bundle no suite stands for goes (its canisters get
	/// their last config). A suite the checks refuse keeps its bundle as it
	/// was; `setSuite` refuses such a write before it is made, so this
	/// happens only when an app of the suite changed (a canister added to
	/// an app, a protected canister).
	func syncSuiteBundles<system>() {
		let wanted = Map.empty<Text, { name : Text; signIn : ?Text; canisters : [Bundles.Canister] }>();
		for ((key, suite) in Map.entries(appRecords.suites)) {
			switch (suiteBundleFor(key, suite.apps, suite.sign_in_app)) {
				case (?w) Map.add(wanted, Text.compare, w.name, w);
				case null ();
			};
		};
		for (b in Bundles.list(bundles).vals()) {
			if (not Map.containsKey(wanted, Text.compare, b.name)) {
				let before = bundleFileCanisters(b.name);
				ignore Bundles.remove(bundles, b.name);
				bundleChanges += 1;
				relinkBundle<system>(b.name, before);
			};
		};
		for ((name, w) in Map.entries(wanted)) {
			let same = switch (Bundles.get(bundles, name)) {
				case (?b) b.sign_in == w.signIn and Array.map<Bundles.Canister, (Text, Principal)>(b.canisters, func(c) = (c.name, c.canister_id)) == Array.map<Bundles.Canister, (Text, Principal)>(w.canisters, func(c) = (c.name, c.canister_id));
				case null false;
			};
			let refused = Bundles.refusal(bundles, name, w.signIn, w.canisters) != null or protectedTrustRefusal(name, w.canisters, signInIdOf(w.canisters, w.signIn)) != null;
			if (not same and not refused) {
				let before = bundleFileCanisters(name);
				switch (Bundles.set(bundles, name, w.signIn, w.canisters, selfId, nowNat64())) {
					case (#ok) {
						switch (signInIdOf(w.canisters, w.signIn)) {
							case (?l) ignore CanisterRegistry.ensure(canisterRegistry, l);
							case null ();
						};
						bundleChanges += 1;
						relinkBundle<system>(name, Array.concat(before, Array.map<Bundles.Canister, Principal>(w.canisters, func(c) = c.canister_id)));
					};
					case (#err(_)) ();
				};
			};
		};
	};

	/// After a write to the app records: suites' bundles follow, and every
	/// canister outside a bundle is sent its app's config if it changed.
	func appRecordsChanged<system>() {
		// Which canisters an app has decides whom a file may name.
		Map.clear(appSignInRead);
		appSignInEpoch += 1;
		syncSuiteBundles<system>();
		queueAppConfigAll<system>();
	};

	func suiteCanisters(b : Bundles.Bundle) : [Types.SuiteCanister] = Array.map<Bundles.Canister, Types.SuiteCanister>(
		b.canisters,
		func(c) = {
			name = ?c.name;
			canister_id = ?c.canister_id;
			app = AppRecords.appOf(appRecords, c.canister_id);
			domains = ?CanisterRegistry.domainNamesOf(canisterRegistry, c.canister_id);
			config = Map.get(configStates, Principal.compare, c.canister_id);
		}
	);

	/// Send the suite `key`'s config to every canister of it now, as after a
	/// change: for a canister reinstalled since, which lost what it held.
	/// The same right as `setSuite` on it.
	public shared ({ caller }) func pushSuiteConfig(args : Types.PushSuiteConfigArgs) : async Types.Result<()> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let key = switch (AppRecords.cleanText(args.key, "key", AppRecords.MAX_KEY_CHARS)) {
			case (#ok(?k)) k;
			case (#ok(null)) return #err(#BadRequest("key is required"));
			case (#err(m)) return #err(#BadRequest(m));
		};
		let name = Bundles.slug(key);
		if (Bundles.get(bundles, name) == null or not Map.containsKey(appRecords.suites, Text.compare, key)) return #err(#NotFound);
		switch (await* appWriteRefusal(caller, suiteKeys(key, []), [])) {
			case (?refusal) return refusal;
			case null ();
		};
		Set.add(bundleConfigForced, Text.compare, name);
		markBundlePending(name);
		queueBundleConfig<system>([name]);
		#ok(());
	};

	/// Every suite with a sign-in app, as the operator sends it. Members.
	public shared query ({ caller }) func getSuiteConfigs() : async Types.Result<Types.GetSuiteConfigsResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		#ok({
			suites = ?Array.map<Bundles.Bundle, Types.SuiteConfigView>(
				Bundles.list(bundles),
				func(b) = {
					suite = suiteKeyOf(b.name);
					sign_in = Bundles.signInOf(b);
					canisters = ?suiteCanisters(b);
				}
			);
		});
	};

	/// What the operator did to the engine's canisters, newest first: the
	/// configs it sent and how each canister took them, the files it wrote
	/// itself, the controllers it joined, and the domain, sign-in, app, suite
	/// and manifest changes behind them. The most recent
	/// `ActivityLog.CAPACITY` since the last upgrade. Members.
	public shared query ({ caller }) func listActivity(args : Types.ListActivityArgs) : async Types.Result<Types.ListActivityResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		#ok({
			entries = ?Array.map<ActivityLog.Entry, Types.ActivityEntry>(
				ActivityLog.page(activityLog, args.before_id, args.limit),
				func(e) = {
					id = ?e.id;
					at = ?e.at;
					kind = ?e.kind;
					canister_id = e.canister_id;
					caller = e.caller;
					detail = ?e.detail;
				}
			);
		});
	};

	/// The changes made without a proposal, newest first: the most recent
	/// `AuditLog.CAPACITY`, across upgrades. What a proposal did is in
	/// `listProposals` only. `oldest_seq` is the oldest entry still held, so a
	/// value above zero means older ones are gone. Members.
	public shared query ({ caller }) func listAuditEvents(args : Types.ListAuditEventsArgs) : async Types.Result<Types.ListAuditEventsResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		#ok({
			events = ?Array.map<AuditLog.Entry, Types.AuditEvent>(
				AuditLog.page(auditLog, args.before_seq, args.limit),
				func(e) = {
					seq = ?e.seq;
					at = ?e.at;
					kind = ?e.kind;
					actor_id = e.actor_id;
					subject = e.subject;
					canister_ids = ?e.canister_ids;
					role = e.role;
					detail = e.detail;
					count = ?e.count;
				}
			);
			oldest_seq = ?Ring.oldest(auditLog);
		});
	};

	/// Whether `canister_id` is in the caller's suite: what a canister asks
	/// before it trusts a caller. False for a caller in no suite that signs
	/// in together. Any caller.
	public shared query ({ caller }) func suiteMember(args : Types.SuiteMemberArgs) : async Types.SuiteMemberResult {
		let member = switch (args.canister_id) {
			case (?id) Bundles.together(bundles, caller, id);
			case null false;
		};
		{ member = ?member };
	};

	/// The caller's suite: its key, its canisters, and the one they sign in
	/// through. Every field null for a caller in none. Any caller.
	public shared query ({ caller }) func suitePeers() : async Types.SuitePeersResult {
		switch (Bundles.of(bundles, caller)) {
			case (?b) ({
				suite = suiteKeyOf(b.name);
				sign_in = Bundles.signInOf(b);
				canisters = ?suiteCanisters(b);
			});
			case null ({ suite = null; sign_in = null; canisters = null });
		};
	};

	/// The id of the canister `name` (`<app>/<canister>`, "open-team/backend").
	/// `suite` null is the caller's own suite when the caller is in one; for
	/// any other caller, the one suite of the engine that has the name, and
	/// nothing when several have it. Open to any caller, anonymous included,
	/// so a page can ask from the browser: canister ids are public.
	public shared query ({ caller }) func resolve(args : Types.ResolveArgs) : async Types.ResolveResult {
		let nothing : Types.ResolveResult = { suite = null; canister_id = null };
		let ?name = args.name else return nothing;
		let ?b = Bundles.scope(bundles, caller, Option.map<Text, Text>(args.suite, Bundles.slug), name) else return nothing;
		switch (Bundles.idOf(b, name)) {
			case (?id) ({ suite = suiteKeyOf(b.name); canister_id = ?id });
			case null nothing;
		};
	};

	/// The suite `canister_id` is in and the canister its apps sign in
	/// through. Open to any caller, so a page asks it for the
	/// `derivationOrigin` it passes to Internet Identity, and a change of
	/// the suite's sign-in app reaches every app without a rebuild.
	public query func signInOf(args : Types.SignInOfArgs) : async Types.SignInOfResult {
		let ?id = args.canister_id else return { suite = null; sign_in = null };
		switch (Bundles.of(bundles, id)) {
			case (?b) ({ suite = suiteKeyOf(b.name); sign_in = Bundles.signInOf(b) });
			case null ({ suite = null; sign_in = null });
		};
	};

	/// Why `name` may not move to sign in through `signIn`: Internet Identity derives each user's principal from the sign-in
	/// canister, so a change gives every user of every app of the bundle a new identity. Only a write that says so may.
	func signInChangeRefusal(name : Text, signIn : ?Principal, force : ?Bool) : ?Text {
		let ?b = Bundles.get(bundles, name) else return null;
		let ?was = Bundles.signInOf(b) else return null;
		if (signIn == ?was or force == ?true) return null;
		?("changing the sign-in canister of " # name # " from " # Principal.toText(was) # " gives every user of its apps a new identity; pass force_sign_in to do it all the same");
	};

	/// Why the bundle `name` may not take `canisters` and `signIn` while a
	/// protected canister is in it: whom a protected canister trusts changes
	/// only through proposals, so a bundle with one in it takes no new
	/// canister and no new sign-in canister. Taking canisters out, and
	/// names, icons and the domains of canisters that are not protected,
	/// stay open. Put a canister in its bundle before protecting it.
	func protectedTrustRefusal(name : Text, canisters : [Bundles.Canister], signIn : ?Principal) : ?Text {
		let isProtected = func(c : Bundles.Canister) : Bool = protectedApi.contains(protectedCanisters, c.canister_id);
		let ?guarded = Array.find<Bundles.Canister>(canisters, isProtected) else return null;
		let before = switch (Bundles.get(bundles, name)) { case (?b) b.canisters; case null [] };
		let was = func(id : Principal) : Bool = Array.any<Bundles.Canister>(before, func(o) = o.canister_id == id);
		let wasSignIn = switch (Bundles.get(bundles, name)) {
			case (?b) Bundles.signInOf(b);
			case null null;
		};
		if (Array.any<Bundles.Canister>(canisters, func(c) = not was(c.canister_id)) or signIn != wasSignIn) {
			return ?("the protected canister " # Principal.toText(guarded.canister_id) # " is in this bundle: whom it trusts changes only through proposals, so the bundle takes no new canister and no new sign-in canister");
		};
		null;
	};

	/// Ask the registry again where every canister of a bundle is, and take
	/// out of its bundle one that moved to another subnet: its peers would
	/// go on trusting it otherwise, as nothing else looks at a canister
	/// without files. A canister whose answer does not come stays.
	func recheckBundleCanisters<system>() : async* () {
		let ids = Bundles.canisterIds(bundles);
		var from = 0;
		// In batches: one call to the registry per canister, out together.
		while (from < ids.size()) {
			let batch = Array.tabulate<Principal>(Nat.min(BUNDLE_CHECK_BATCH, ids.size() - from : Nat), func(i) = ids[from + i]);
			from += batch.size();
			let checks = List.empty<(Principal, async EngineCallers.Verdict)>();
			for (id in batch.vals()) List.add(checks, (id, EngineCallers.verify(engineCallers, id, Prim.canisterSubnet())));
			for ((id, check) in List.values(checks)) {
				switch (await check) {
					case (#other) forgetCanister<system>(id);
					case (#sameEngine or #unknown(_)) ();
				};
			};
		};
	};

	transient let BUNDLE_CHECK_BATCH : Nat = 50;

	/// The canister this engine serves `domain` for, by its own records: what
	/// the platform mapped and what owners or bundles added. A gateway or
	/// Internet Identity can ask here instead of trusting a file the app's own
	/// deploy may rewrite. Open to any caller: domains are public.
	public query func canisterOfDomain(args : Types.CanisterOfDomainArgs) : async Types.CanisterOfDomainResult {
		let ?raw = args.domain else return { canister_id = null };
		let #ok(domain) = CanisterRegistry.normalizeDomain(raw) else return { canister_id = null };
		switch (CanisterRegistry.holder(canisterRegistry, domain)) {
			case (?(id, _)) ({ canister_id = ?id });
			case null ({ canister_id = null });
		};
	};

	/// The domains this engine serves `canister_id` at, sorted. Open to any
	/// caller, so an app can link to another by its domain.
	public query func domainsOfCanister(args : Types.DomainsOfCanisterArgs) : async Types.DomainsOfCanisterResult {
		let ?id = args.canister_id else return { domains = null };
		{ domains = ?CanisterRegistry.domainNamesOf(canisterRegistry, id) };
	};

	// --- app records ---
	//
	// Which canisters form an app, its name, main canister, links and icon
	// (see `AppRecords.mo`). The operator writes them after checking the
	// caller, so the console takes them as they are. It used to read them
	// from `__META_*` variables that whoever controls a canister can set, and
	// had to compare controllers to decide whether to believe them.

	func creatorOf(id : Principal) : ?Principal = Map.get(canisterCreators, Principal.compare, id);

	func nowNat64() : Nat64 = Nat64.fromIntWrap(Time.now());

	/// The canisters whose rights a write on `keys` and `canisters` needs:
	/// each canister, and the main canister of each app (every canister of an
	/// app with none).
	func rightsNeeded(keys : [Text], canisters : [Principal]) : [Principal] {
		let needed = Set.empty<Principal>();
		for (c in canisters.vals()) Set.add(needed, Principal.compare, c);
		for (key in keys.vals()) {
			switch (Map.get(appRecords.apps, Text.compare, key)) {
				case (?app) switch (app.main_canister) {
					case (?m) Set.add(needed, Principal.compare, m);
					case null for (c in AppRecords.membersOf(appRecords, key).vals()) Set.add(needed, Principal.compare, c);
				};
				case null ();
			};
		};
		Iter.toArray(Set.values(needed));
	};

	/// Why `caller` may not write the apps `keys` and put `canisters` into
	/// one, or `null` when it may. The owner, admins and the platform admin
	/// may always. Another member, or Caffeine, may when it controls each
	/// canister and the main canister of each app (every canister of one
	/// without a main): what it could change anyway. Caffeine needs no
	/// controller read for a canister it created through this operator. The
	/// awaits let the role and the apps change, so both are checked again
	/// after them.
	func appWriteRefusal(caller : Principal, keys : [Text], canisters : [Principal]) : async* ?Types.Result<()> {
		if (canManageCanisterDomains(caller)) return null;
		let caffeine = Caffeine.isAuthorized(caller);
		if (not caffeine and not acl.isMember(members, caller)) return ?#err(#Unauthorized);
		let needed = rightsNeeded(keys, canisters);
		for (c in needed.vals()) {
			if (not (caffeine and creatorOf(c) == ?caller)) {
				switch (await Management.controllersOf(c)) {
					case (#ok(controllers)) {
						if (not Array.any<Principal>(controllers, func(p) = p == caller)) return ?#err(#Unauthorized);
					};
					case (#err(e)) return ?#err(#Internal("could not read the controllers of " # Principal.toText(c) # ": " # Types.errorText(e)));
				};
			};
		};
		if (not caffeine and not acl.isMember(members, caller)) return ?#err(#Unauthorized);
		for (c in rightsNeeded(keys, canisters).vals()) {
			if (not Array.any<Principal>(needed, func(p) = p == c)) {
				return ?#err(#BadRequest("the app changed while the operator checked it; try again"));
			};
		};
		null;
	};

	/// Why one of `canisters` cannot be in an app, or `null`: the operator
	/// itself, or a canister not on this engine. A record proves nothing
	/// here: a canister can migrate off the engine after it was recorded.
	/// `EngineCallers` caches each yes for an hour.
	func appCanisterRefusal(canisters : [Principal]) : async* ?Types.Result<()> {
		for (c in canisters.vals()) {
			if (c == selfId) return ?#err(#BadRequest("the operator is not an app canister"));
			switch (await EngineCallers.verify(engineCallers, c, Prim.canisterSubnet())) {
				case (#sameEngine) ();
				case (#other) return ?#err(#BadRequest(Principal.toText(c) # " is not a canister on this engine"));
				case (#unknown(message)) return ?#err(#Internal("could not check " # Principal.toText(c) # ": " # message));
			};
		};
		null;
	};

	/// The apps a write listing `canisters` under `key` touches: `key`, and the
	/// apps those canisters leave.
	func appsTouched(key : Text, canisters : [Principal]) : [Text] {
		let keys = List.singleton<Text>(key);
		for (id in canisters.vals()) {
			switch (AppRecords.appOf(appRecords, id)) {
				case (?other) if (other != key and not List.contains(keys, Text.equal, other)) List.add(keys, other);
				case null ();
			};
		};
		List.toArray(keys);
	};

	/// Every app on the engine, the canisters named outside any app, and the
	/// requests waiting for an owner or admin. Members and Caffeine.
	public shared query ({ caller }) func getApps() : async Types.Result<Types.GetAppsResult> {
		if (not acl.isMember(members, caller) and not Caffeine.isAuthorized(caller)) return #err(#Unauthorized);
		#ok(AppRecords.view(appRecords));
	};

	/// Write the app `key` as given: its fields, its whole list of canisters
	/// and its main canister. The canisters' `__META_*` variables are ignored
	/// for it from then on. See `appWriteRefusal` for who may.
	public shared ({ caller }) func setApp(args : Types.SetAppArgs) : async Types.Result<()> {
		// Before the engine check below, which costs the operator a call.
		if (not acl.isMember(members, caller) and not Caffeine.isAuthorized(caller)) return #err(#Unauthorized);
		let key = switch (AppRecords.cleanText(args.key, "key", AppRecords.MAX_KEY_CHARS)) {
			case (#ok(?k)) k;
			case (#ok(null)) return #err(#BadRequest("key is required"));
			case (#err(m)) return #err(#BadRequest(m));
		};
		let listed = Option.get(args.canisters, []);
		if (listed.size() > AppRecords.MAX_CANISTERS_PER_APP) {
			return #err(#BadRequest("an app holds at most " # Nat.toText(AppRecords.MAX_CANISTERS_PER_APP) # " canisters"));
		};
		let appMembers = List.empty<AppRecords.Member>();
		for (m in listed.vals()) {
			let ?id = m.canister_id else return #err(#BadRequest("every canister needs a canister_id"));
			List.add(appMembers, { canister = id; name = m.name });
		};
		let icon = switch (args.icon) {
			case (?data) switch (iconOf(data, args.icon_path)) {
				case (#ok(i)) ?i;
				case (#err(m)) return #err(#BadRequest(m));
			};
			case null null;
		};
		let ids = Array.map<AppRecords.Member, Principal>(List.toArray(appMembers), func(m) = m.canister);
		switch (await* appCanisterRefusal(ids)) {
			case (?refusal) return refusal;
			case null ();
		};
		// The apps the canisters leave need the same right as the one they join.
		let keys = appsTouched(key, ids);
		switch (await* appWriteRefusal(caller, keys, ids)) {
			case (?refusal) return refusal;
			case null ();
		};
		// The awaits let a listed canister move into another app, which was not checked.
		for (k in appsTouched(key, ids).vals()) {
			if (not Array.any<Text>(keys, func(c) = c == k)) {
				return #err(#BadRequest("the apps changed while the operator checked them; try again"));
			};
		};
		let fields : AppRecords.Fields = {
			name = args.name;
			base_url = args.base_url;
			open_url = args.open_url;
			icon_path = args.icon_path;
			site_protection_secret_path = args.site_protection_secret_path;
			caffeine_chat_url = args.caffeine_chat_url;
			description = args.description;
		};
		switch (appOriginsRefusal(key, args.main_canister, ids)) {
			case (?m) return #err(#BadRequest(m));
			case null ();
		};
		let before = AppRecords.membersOf(appRecords, key);
		switch (AppRecords.setApp(appRecords, key, fields, List.toArray(appMembers), args.main_canister, creatorOf, caller, nowNat64())) {
			case (#ok(())) {
				switch (icon) {
					case (?(hash, i)) {
						Map.add(appIcons, Text.compare, hash, i);
						http.certifyIcon(ct, hash, i);
						ct.setCertifiedData();
					};
					case null ();
				};
				settleIcons();
				logActivity(#appSet, args.main_canister, ?caller, "app " # key # "; main canister " # textOf(args.main_canister) # "; canisters " # ActivityLog.listOf(Array.map<Principal, Text>(ids, Principal.toText)));
				appRecordsChanged<system>();
				queueAppLeavers<system>(before);
				#ok(());
			};
			case (#err(m)) #err(#BadRequest(m));
		};
	};

	/// Why the app `key` may not hold `ids` with `main` as its main canister:
	/// an app that signs in through its main canister lists every canister's
	/// domains there, and certified assets would refuse more than Internet
	/// Identity reads. Asked of the app as it will be: a main canister the
	/// write takes out of a suite's bundle signs its app in afterwards. One
	/// that stays in a bundle lists at least as much there.
	func appOriginsRefusal(key : Text, main : ?Principal, ids : [Principal]) : ?Text {
		let ?m = main else return null;
		if (keepsOwnFiles(m) or Map.containsKey(appConfigUnsupportedAt, Principal.compare, m)) return null;
		let counts = Array.map<Principal, Nat>(ids, func(id) = Bundles.listedOf(id, CanisterRegistry.domainNamesOf(canisterRegistry, id)).size());
		switch (Bundles.originsRefusal(true, counts)) {
			case (?refusal) ?("the app " # key # ": " # refusal);
			case null null;
		};
	};

	/// The icon `setApp` serves for `data`, by its hash, when `data` is a
	/// picture it takes and `iconPath` names it.
	func iconOf(data : Blob, iconPath : ?Text) : { #ok : (Text, Types.AppIcon); #err : Text } {
		if (data.size() > AppRecords.MAX_ICON_BYTES) {
			return #err("the icon is larger than " # Nat.toText(AppRecords.MAX_ICON_BYTES / 1024) # " KB");
		};
		let ?contentType = AppRecords.iconType(data) else return #err("the icon must be a PNG, JPEG or WebP picture");
		let sha256 = Sha256.fromBlob(#sha256, data);
		let hash = AppRecords.hexOf(sha256);
		let named = switch (iconPath) {
			case (?p) AppRecords.iconHashIn(p);
			case null null;
		};
		if (named != ?hash) return #err("icon_path must end with " # AppRecords.ICONS_PATH # hash);
		#ok((hash, { content_type = contentType; data; sha256 }));
	};

	/// Where the operator serves the icon `hash` it keeps, as an address a
	/// bundle canister's siblings can load.
	func operatorIconUrl(hash : Text) : Text = "https://" # Principal.toText(selfId) # ".icp0.io" # AppRecords.ICONS_PATH # hash;

	/// Stop serving the icons no app, suite or bundle canister shows any
	/// more. Every app-record and bundle write ends with it, so the operator
	/// keeps at most one icon per app, suite and bundle canister, and those
	/// of the ones dropped since the last write.
	func settleIcons() {
		if (Map.size(appIcons) == 0) return;
		let named = AppRecords.iconsNamed(appRecords);
		let own = operatorIconUrl("");
		for (b in Bundles.list(bundles).vals()) {
			for (c in b.canisters.vals()) {
				switch (c.icon) {
					case (?i) if (Text.startsWith(i, #text own)) {
						switch (AppRecords.iconHashIn(i)) {
							case (?hash) Set.add(named, Text.compare, hash);
							case null ();
						};
					};
					case null ();
				};
			};
		};
		var dropped = false;
		for ((hash, icon) in Iter.toArray(Map.entries(appIcons)).vals()) {
			if (not Set.contains(named, Text.compare, hash)) {
				Map.remove(appIcons, Text.compare, hash);
				http.uncertifyIcon(ct, hash, icon);
				dropped := true;
			};
		};
		if (dropped) ct.setCertifiedData();
	};

	/// Drop the app `key`; its canisters belong to no app afterwards. The
	/// same right as `setApp` on it.
	public shared ({ caller }) func removeApp(args : Types.RemoveAppArgs) : async Types.Result<()> {
		let key = switch (AppRecords.cleanText(args.key, "key", AppRecords.MAX_KEY_CHARS)) {
			case (#ok(?k)) k;
			case (#ok(null)) return #err(#BadRequest("key is required"));
			case (#err(m)) return #err(#BadRequest(m));
		};
		if (not Map.containsKey(appRecords.apps, Text.compare, key)) return #err(#NotFound);
		switch (await* appWriteRefusal(caller, [key], [])) {
			case (?refusal) return refusal;
			case null ();
		};
		let before = AppRecords.membersOf(appRecords, key);
		let main = switch (Map.get(appRecords.apps, Text.compare, key)) {
			case (?app) app.main_canister;
			case null null;
		};
		// False when another call removed it during the checks above: that call logged it.
		if (AppRecords.removeApp(appRecords, key)) logActivity(#appRemoved, main, ?caller, "app " # key # "; main canister was " # textOf(main));
		settleIcons();
		appRecordsChanged<system>();
		queueAppLeavers<system>(before);
		#ok(());
	};

	/// Take canisters out of their apps and forget their records and
	/// requests: a reclaimed draft, a canister moved elsewhere. Whoever
	/// controls each canister (Caffeine: or created it here), the owner,
	/// admins and the platform admin.
	public shared ({ caller }) func releaseCanisters(args : Types.ReleaseCanistersArgs) : async Types.Result<()> {
		let ?ids = args.canister_ids else return #err(#BadRequest("canister_ids is required"));
		if (ids.size() > AppRecords.MAX_IMPORT_BATCH) {
			return #err(#BadRequest("at most " # Nat.toText(AppRecords.MAX_IMPORT_BATCH) # " canisters per call"));
		};
		switch (await* appWriteRefusal(caller, [], ids)) {
			case (?refusal) return refusal;
			case null ();
		};
		AppRecords.release(appRecords, ids, creatorOf, caller, nowNat64());
		for (id in ids.vals()) forgetAppConfig(id);
		settleIcons();
		appRecordsChanged<system>();
		#ok(());
	};

	/// Import what the canisters' `__META_*` variables ask for, while `icp
	/// deploy` and Caffeine still write them: the operator reads them itself
	/// and accepts them when the app's canisters agree, the rule the console
	/// used to apply (`AppRecords.disagreement`). The rest waits as requests
	/// for an owner or admin (`resolveAppRequest`). Any member.
	public shared ({ caller }) func importAppRecords(args : Types.ImportAppRecordsArgs) : async Types.Result<Types.ImportAppRecordsResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let ?ids = args.canister_ids else return #err(#BadRequest("canister_ids is required"));
		if (ids.size() > AppRecords.MAX_IMPORT_BATCH) {
			return #err(#BadRequest("at most " # Nat.toText(AppRecords.MAX_IMPORT_BATCH) # " canisters per call"));
		};
		let observed = Map.empty<Principal, AppRecords.Observation>();
		let failures = List.empty<Types.ImportFailure>();
		// Only canisters on this engine: the operator can read the status of a canister elsewhere that lists it as a controller.
		let onEngine = await* canistersOnEngine(ids, failures);
		await* observeCanisters(onEngine, observed, failures);
		// The rule weighs every canister of an app a newcomer asks to join, and of an imported app an observed member belongs to.
		let others = List.empty<Principal>();
		let addMembers = func(k : Text) {
			for (c in AppRecords.membersOf(appRecords, k).vals()) {
				if (not Map.containsKey(observed, Principal.compare, c) and not List.contains(others, Principal.equal, c) and List.size(others) < AppRecords.MAX_IMPORT_MEMBER_READS) List.add(others, c);
			};
		};
		for (o in Map.values(observed)) {
			switch (AppRecords.appOf(appRecords, o.canister)) {
				case (?k) addMembers(k);
				case null ();
			};
			switch (o.seen) {
				case (#status(s)) switch (AppRecords.claimOf(s.vars)) {
					case (?{ key = ?k }) addMembers(k);
					case _ ();
				};
				case (#gone) ();
			};
		};
		// The same engine check as the canisters asked about: a member that moved off the engine, or one refused above, is not read.
		// Left unread, it holds any change to its app as a request for an owner or admin. Its check is not the caller's failure.
		if (List.size(others) > 0) {
			let membersHere = await* canistersOnEngine(List.toArray(others), List.empty<Types.ImportFailure>());
			await* observeCanisters(membersHere, observed, failures);
		};
		// The awaits let the role change.
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		// A canister the management canister no longer knows is sent nothing.
		let before = Array.filterMap<AppRecords.Observation, Principal>(
			Iter.toArray(Map.values(observed)),
			func(o) = switch (o.seen, AppRecords.appOf(appRecords, o.canister)) {
				case (#status(_), ?_) ?o.canister;
				case _ null;
			}
		);
		let outcome = AppRecords.applyImport(appRecords, Iter.toArray(Map.values(observed)), selfId, creatorOf, caller, nowNat64());
		for (o in Map.values(observed)) if (o.seen == #gone) forgetAppConfig(o.canister);
		settleIcons();
		appRecordsChanged<system>();
		queueAppLeavers<system>(before);
		for ((c, reason) in outcome.failed.vals()) List.add(failures, { canister_id = c; reason });
		#ok({
			accepted = ?outcome.accepted;
			pending = ?outcome.pending;
			released = ?outcome.released;
			failed = ?List.toArray(failures);
		});
	};

	/// The canisters of `ids` on this engine, the checks out together. The rest
	/// go to `failures`.
	func canistersOnEngine(ids : [Principal], failures : List.List<Types.ImportFailure>) : async* [Principal] {
		let checks = List.empty<(Principal, async EngineCallers.Verdict)>();
		for (id in ids.vals()) {
			if (id != selfId) List.add(checks, (id, EngineCallers.verify(engineCallers, id, Prim.canisterSubnet())));
		};
		let here = List.empty<Principal>();
		for ((id, check) in List.values(checks)) {
			switch (await check) {
				case (#sameEngine) List.add(here, id);
				case (#other) List.add(failures, { canister_id = id; reason = "not a canister on this engine" });
				case (#unknown(message)) List.add(failures, { canister_id = id; reason = "could not check it: " # message });
			};
		};
		List.toArray(here);
	};

	/// Read each canister's variables and controllers into `into`, the calls
	/// out together. A canister the management canister does not know is
	/// `#gone`; another failure is reported and the canister left out.
	func observeCanisters(
		ids : [Principal],
		into : Map.Map<Principal, AppRecords.Observation>,
		failures : List.List<Types.ImportFailure>
	) : async* () {
		let scheduled = Set.empty<Principal>();
		let calls = List.empty<(Principal, async Management.CanisterStatusResult)>();
		for (id in ids.vals()) {
			if (id != selfId and not Map.containsKey(into, Principal.compare, id) and not Set.contains(scheduled, Principal.compare, id)) {
				Set.add(scheduled, Principal.compare, id);
				List.add(calls, (id, Management.management.canister_status({ canister_id = id })));
			};
		};
		for ((id, call) in List.values(calls)) {
			try {
				let s = await call;
				Map.add(
					into,
					Principal.compare,
					id,
					{
						canister = id;
						seen = #status({
							vars = s.settings.environment_variables;
							controllers = s.settings.controllers;
						});
					}
				);
			} catch (e) {
				let message = Error.message(e);
				if (Text.contains(Text.toLower(message), #text "not found")) {
					Map.add(into, Principal.compare, id, { canister = id; seen = #gone });
				} else {
					List.add(failures, { canister_id = id; reason = message });
				};
			};
		};
	};

	/// Write the suite `key`: its name, its whole list of apps and its links.
	/// The same right as `setApp` on every app it lists and every app it held.
	public shared ({ caller }) func setSuite(args : Types.SetSuiteArgs) : async Types.Result<()> {
		if (not acl.isMember(members, caller) and not Caffeine.isAuthorized(caller)) return #err(#Unauthorized);
		let key = switch (AppRecords.cleanText(args.key, "key", AppRecords.MAX_KEY_CHARS)) {
			case (#ok(?k)) k;
			case (#ok(null)) return #err(#BadRequest("key is required"));
			case (#err(m)) return #err(#BadRequest(m));
		};
		let apps = Option.get(args.apps, []);
		if (apps.size() > AppRecords.MAX_APPS_PER_SUITE) {
			return #err(#BadRequest("a suite holds at most " # Nat.toText(AppRecords.MAX_APPS_PER_SUITE) # " apps"));
		};
		let keys = suiteKeys(key, apps);
		switch (await* appWriteRefusal(caller, keys, [])) {
			case (?refusal) return refusal;
			case null ();
		};
		if (suiteChanged(key, apps, keys)) return #err(#BadRequest("the suite changed while the operator checked it; try again"));
		switch (suiteWriteRefusal(key, apps, args.sign_in_app, args.force_sign_in)) {
			case (?m) return #err(#BadRequest(m));
			case null ();
		};
		switch (AppRecords.setSuite(appRecords, key, args.name, apps, args.base_url, args.icon_path, args.sign_in_app, args.subdomain == ?true, caller, nowNat64())) {
			case (#ok(())) {
				settleIcons();
				logActivity(#suiteSet, null, ?caller, "suite " # key # "; sign-in app " # Option.get(args.sign_in_app, "none") # "; apps " # ActivityLog.listOf(apps));
				appRecordsChanged<system>();
				#ok(());
			};
			case (#err(m)) #err(#BadRequest(m));
		};
	};

	/// Why the suite `key` may not be written with `apps` and `signInApp`: the
	/// apps that sign in together are checked as a bundle write is, before
	/// anything is written.
	func suiteWriteRefusal(key : Text, apps : [Text], signInApp : ?Text, force : ?Bool) : ?Text {
		let wanted = suiteBundleFor(key, apps, signInApp);
		switch (signInApp, wanted) {
			case (?s, null) if (Array.any<Text>(apps, func(a) = a == s)) {
				return ?("the sign-in app " # s # " has no canister");
			};
			case _ ();
		};
		switch (suiteNameRefusal(key, signInApp)) {
			case (?m) return ?m;
			case null ();
		};
		switch (suiteRefusal(key, wanted, force)) {
			case (?m) return ?m;
			case null ();
		};
		movedSignInRefusal(key, apps, force);
	};

	/// The apps a write of `manifest` touches: its own, the apps its canisters
	/// leave, and the ones its suite holds now.
	func manifestKeys(manifest : AppRecords.Manifest) : [Text] {
		let keys = Set.empty<Text>();
		for (app in manifest.apps.vals()) {
			let ids = Array.map<AppRecords.Member, Principal>(app.members, func(m) = m.canister);
			for (k in appsTouched(app.key, ids).vals()) Set.add(keys, Text.compare, k);
		};
		switch (manifest.suite) {
			case (?suite) for (k in suiteKeys(suite.key, []).vals()) Set.add(keys, Text.compare, k);
			case null ();
		};
		Iter.toArray(Set.values(keys));
	};

	/// Write every app of `manifest` and then its suite, as `setApp` and
	/// `setSuite` would one after the other, or write nothing. Gives the
	/// canisters that were in the apps before. There is no await here, so no
	/// other call sees the records between two of the writes, and a refusal
	/// puts back the records as they were. The suite is checked against the
	/// apps as just written.
	///
	/// A field the manifest has no word for (an app's `base_url`, `open_url`,
	/// `site_protection_secret_path` and `caffeine_chat_url`, a suite's
	/// `base_url` and `icon_path`) keeps the value it has. `subdomain` is one
	/// it has a word for, so a manifest without it turns it off.
	func writeManifest(manifest : AppRecords.Manifest, by : Principal) : {
		#ok : [Principal];
		#err : Text;
	} {
		let saved = AppRecords.clone(appRecords);
		let before = List.empty<Principal>();
		let now = nowNat64();
		let refusal : ?Text = label attempt : ?Text {
			// Asked before the apps are written: a write that takes the last
			// canister of the suite's sign-in app drops it from the suite, and
			// the check would then find nothing to refuse.
			switch (manifest.suite) {
				case (?{ key; sign_in = null }) switch (suiteRefusal(key, null, null)) {
					case (?m) break attempt(?m);
					case null ();
				};
				case _ ();
			};
			for (app in manifest.apps.vals()) {
				let ids = Array.map<AppRecords.Member, Principal>(app.members, func(m) = m.canister);
				switch (appOriginsRefusal(app.key, app.main, ids)) {
					case (?m) break attempt(?m);
					case null ();
				};
				for (c in AppRecords.membersOf(appRecords, app.key).vals()) List.add(before, c);
				// From the copy: an earlier app of the manifest that took this app's last canister dropped its record.
				let held = Map.get(saved.apps, Text.compare, app.key);
				let fields : AppRecords.Fields = {
					name = app.name;
					base_url = Option.chain<AppRecords.App, Text>(held, func(a) = a.base_url);
					open_url = Option.chain<AppRecords.App, Text>(held, func(a) = a.open_url);
					icon_path = app.icon_path;
					site_protection_secret_path = Option.chain<AppRecords.App, Text>(held, func(a) = a.site_protection_secret_path);
					caffeine_chat_url = Option.chain<AppRecords.App, Text>(held, func(a) = a.caffeine_chat_url);
					description = app.description;
				};
				switch (AppRecords.setApp(appRecords, app.key, fields, app.members, app.main, creatorOf, by, now)) {
					case (#ok(())) ();
					case (#err(m)) break attempt(?("the app " # app.key # ": " # m));
				};
			};
			// `setApp` drops an app left with no canister, and its place in a
			// suite with it. An app of the manifest that a later write brought
			// back is the same app: it stays where it was, so no suite loses
			// its sign-in app to the order the apps were written in.
			AppRecords.keepSuites(appRecords, saved);
			switch (manifest.suite) {
				case (?suite) {
					let apps = Array.map<AppRecords.ManifestApp, Text>(manifest.apps, func(a) = a.key);
					switch (suiteWriteRefusal(suite.key, apps, suite.sign_in, null)) {
						case (?m) break attempt(?m);
						case null ();
					};
					let held = Map.get(saved.suites, Text.compare, suite.key);
					let baseUrl = Option.chain<AppRecords.Suite, Text>(held, func(s) = s.base_url);
					let iconPath = Option.chain<AppRecords.Suite, Text>(held, func(s) = s.icon_path);
					switch (AppRecords.setSuite(appRecords, suite.key, suite.name, apps, baseUrl, iconPath, suite.sign_in, suite.subdomain, by, now)) {
						case (#ok(())) ();
						case (#err(m)) break attempt(?m);
					};
				};
				case null ();
			};
			null;
		};
		switch (refusal) {
			case (?m) {
				AppRecords.restore(appRecords, saved);
				#err(m);
			};
			case null #ok(List.toArray(before));
		};
	};

	/// Record a whole manifest in one call: every app as `setApp` writes it,
	/// then the suite as `setSuite` writes it, with the manifest's apps and
	/// the sign-in app it names. Without a suite, no suite is touched. All or
	/// nothing: when any app or the suite is refused, no record changes (see
	/// `writeManifest`). The same right as `setApp` on every app and `setSuite`
	/// on the suite, checked together before anything is written.
	///
	/// The checks read the suites' bundles as they are before the call. So a
	/// canister that is in another suite's sign-in group now is refused here,
	/// where `setApp` followed by `setSuite` would take it: move it out first.
	/// A suite's sign-in app changes only through `setSuite` with
	/// `force_sign_in`.
	public shared ({ caller }) func applyManifest(args : Types.ApplyManifestArgs) : async Types.Result<()> {
		// Before the engine check below, which costs the operator a call.
		if (not acl.isMember(members, caller) and not Caffeine.isAuthorized(caller)) return #err(#Unauthorized);
		let manifest = switch (AppRecords.manifestOf(args)) {
			case (#ok(m)) m;
			case (#err(m)) return #err(#BadRequest(m));
		};
		let ids = Array.flatten<Principal>(
			Array.map<AppRecords.ManifestApp, [Principal]>(
				manifest.apps,
				func(app) = Array.map<AppRecords.Member, Principal>(app.members, func(m) = m.canister)
			)
		);
		switch (await* appCanisterRefusal(ids)) {
			case (?refusal) return refusal;
			case null ();
		};
		let keys = manifestKeys(manifest);
		switch (await* appWriteRefusal(caller, keys, ids)) {
			case (?refusal) return refusal;
			case null ();
		};
		// The awaits let a canister move into another app, or the suite take in another one, which was not checked.
		for (k in manifestKeys(manifest).vals()) {
			if (not Array.any<Text>(keys, func(c) = c == k)) {
				return #err(#BadRequest("the apps changed while the operator checked them; try again"));
			};
		};
		switch (writeManifest(manifest, caller)) {
			case (#ok(before)) {
				settleIcons();
				logActivity(
					#manifestApplied,
					null,
					?caller,
					"apps " # ActivityLog.listOf(Array.map<AppRecords.ManifestApp, Text>(manifest.apps, func(a) = a.key)) # (
						switch (manifest.suite) {
							case (?suite) "; suite " # suite.key # "; sign-in app " # Option.get(suite.sign_in, "none");
							case null "; no suite";
						}
					)
				);
				appRecordsChanged<system>();
				queueAppLeavers<system>(before);
				#ok(());
			};
			case (#err(m)) #err(#BadRequest(m));
		};
	};

	/// Drop the suite `key`; its apps stay. The same right as `setSuite`.
	public shared ({ caller }) func removeSuite(args : Types.RemoveSuiteArgs) : async Types.Result<()> {
		if (not acl.isMember(members, caller) and not Caffeine.isAuthorized(caller)) return #err(#Unauthorized);
		// Cleaned as `setSuite` cleans it, so the key it wrote finds the suite.
		let key = switch (AppRecords.cleanText(args.key, "key", AppRecords.MAX_KEY_CHARS)) {
			case (#ok(?k)) k;
			case (#ok(null)) return #err(#BadRequest("key is required"));
			case (#err(m)) return #err(#BadRequest(m));
		};
		if (not Map.containsKey(appRecords.suites, Text.compare, key)) return #err(#NotFound);
		let keys = suiteKeys(key, []);
		switch (await* appWriteRefusal(caller, keys, [])) {
			case (?refusal) return refusal;
			case null ();
		};
		if (suiteChanged(key, [], keys)) return #err(#BadRequest("the suite changed while the operator checked it; try again"));
		let signInApp = switch (Map.get(appRecords.suites, Text.compare, key)) {
			case (?suite) suite.sign_in_app;
			case null null;
		};
		// False when another call removed it during the checks above: that call logged it.
		if (AppRecords.removeSuite(appRecords, key)) logActivity(#suiteRemoved, null, ?caller, "suite " # key # "; sign-in app was " # Option.get(signInApp, "none"));
		settleIcons();
		appRecordsChanged<system>();
		#ok(());
	};

	/// Why the suite `key` may not sign in together: its bundle is named after
	/// the key's slug, so another suite that signs in together under the same
	/// slug (`Sales` and `sales`) would share it.
	func suiteNameRefusal(key : Text, signInApp : ?Text) : ?Text {
		if (signInApp == null) return null;
		let name = Bundles.slug(key);
		for ((k, suite) in Map.entries(appRecords.suites)) {
			if (k != key and suite.sign_in_app != null and Bundles.slug(k) == name) {
				return ?("the suite " # k # " signs in together under the same name, " # name # "; pick another key");
			};
		};
		null;
	};

	/// Why `apps` may not move into the suite `key`: one of them is the
	/// sign-in app of the suite it is in now, which would be left without
	/// one, and every user of its other apps would get a new identity.
	func movedSignInRefusal(key : Text, apps : [Text], force : ?Bool) : ?Text {
		if (force == ?true) return null;
		for (app in apps.vals()) {
			switch (AppRecords.suiteOf(appRecords, app)) {
				case (?other) if (other != key) {
					switch (Map.get(appRecords.suites, Text.compare, other)) {
						case (?suite) if (suite.sign_in_app == ?app) {
							return ?("moving " # app # " out of " # other # " leaves that suite without its sign-in app, which gives every user of its apps a new identity; pass force_sign_in to do it all the same");
						};
						case _ ();
					};
				};
				case null ();
			};
		};
		null;
	};

	/// The apps a write on the suite `key` touches: `apps`, and the ones it holds now.
	func suiteKeys(key : Text, apps : [Text]) : [Text] {
		let current = switch (Map.get(appRecords.suites, Text.compare, key)) {
			case (?suite) suite.apps;
			case null [];
		};
		Array.concat<Text>(apps, Array.filter<Text>(current, func(a) = not Array.any<Text>(apps, func(b) = a == b)));
	};

	/// Whether the suite `key` took in an app outside `checked` while the
	/// operator awaited the controller reads: that app's right was not checked.
	func suiteChanged(key : Text, apps : [Text], checked : [Text]) : Bool {
		Array.any<Text>(suiteKeys(key, apps), func(k) = not Array.any<Text>(checked, func(c) = c == k));
	};

	/// Accept or deny the requests that ask to join the app `key`. Accepted,
	/// those canisters join it; denied, they stay denied until their
	/// variables change. Owner, admins, platform admin.
	public shared ({ caller }) func resolveAppRequest(args : Types.ResolveAppRequestArgs) : async Types.Result<()> {
		if (not canManageCanisterDomains(caller)) return #err(#Unauthorized);
		let ?key = args.key else return #err(#BadRequest("key is required"));
		let ?accept = args.accept else return #err(#BadRequest("accept is required"));
		switch (AppRecords.resolve(appRecords, key, accept, creatorOf, caller, nowNat64())) {
			case (#ok(_)) {
				settleIcons();
				appRecordsChanged<system>();
				#ok(());
			};
			case (#err(m)) #err(#BadRequest(m));
		};
	};

	// --- permission reads ---

	/// Permissions granted to `role`. A `null` `role` yields an empty
	/// permission list.
	public query func getPermissions(args : Types.GetPermissionsArgs) : async Types.GetPermissionsResult {
		switch (args.role) {
			case (?role) { { permissions = ?acl.permissionsFor(role) } };
			case null { { permissions = ?[] } };
		};
	};

	/// Whether the caller's role grants `perm`. A `null` `permission`
	/// yields `{ has_permission = ?false }`.
	public shared query ({ caller }) func hasPermission(args : Types.HasPermissionArgs) : async Types.HasPermissionResult {
		switch (args.permission) {
			case (?perm) { { has_permission = ?acl.hasPermission(members, caller, perm) } };
			case null { { has_permission = ?false } };
		};
	};

	// --- caffeine integration -------------------------------------------
	//
	// Drop-in replacement for the cycles-ledger `create_canister` on a
	// Free-schedule CloudEngine subnet. Mirrors the
	// caffeine-integration-canister. Authorization checks the Caffeine
	// allow-list first (gated on the integration being enabled), then
	// falls back to an engine member whose role grants the
	// `#CreateCanister` permission (every role, engine developer included —
	// see the ACL above).

	/// The current Caffeine settings.
	public query func getCaffeineSettings() : async Caffeine.GetSettingsResult {
		{ settings = ?caffeineSettings };
	};

	/// Enable / disable the Caffeine integration on this engine.
	/// Platform admin or engine owner only. A `null` `enabled` is a
	/// bad request.
	public shared ({ caller }) func setCaffeineEnabled(args : Types.SetCaffeineEnabledArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdminOrEngineOwner(members, caller)) {
			return #err(#Unauthorized);
		};
		switch (args.enabled) {
			case (?enabled) {
				caffeineSettings := Caffeine.withEnabled(caffeineSettings, enabled);
				#ok(());
			};
			case null #err(#BadRequest("enabled is required"));
		};
	};

	public shared ({ caller }) func create_canister(
		args : Caffeine.CreateCanisterArgs
	) : async Caffeine.CreateCanisterResult {
		// Authorize the Caffeine allow-list first (gated on the feature
		// flag), then fall back to the `#CreateCanister` permission.
		if (Caffeine.isAuthorized(caller) and not Caffeine.isEnabled(caffeineSettings)) {
			return #Err(#TemporarilyUnavailable);
		} else if (not Caffeine.isAuthorized(caller) and not acl.hasPermission(members, caller, #CreateCanister)) {
			return #Err(#GenericError({ error_code = 401; message = "Caller " # Principal.toText(caller) # " is not authorized" }));
		};

		// Ignored cycles-ledger-only fields:
		//   args.amount          — no creation fee on Free schedule.
		//   args.from_subaccount — no balances.
		//   args.created_at_time — no dedup log.
		//   args.creation_args.subnet_selection — same-subnet only.
		let userSettings = switch (args.creation_args) {
			case (?c) switch (c.settings) {
				case (?s) s;
				case null Caffeine.defaultSettings();
			};
			case null Caffeine.defaultSettings();
		};
		let settings = Caffeine.toMgmtSettings(userSettings, caller);

		try {
			let reply = await Caffeine.management.create_canister({ settings = ?settings });
			Map.add(canisterCreators, Principal.compare, reply.canister_id, caller);
			logCanisters(AuditLog.CANISTER_CREATED, caller, [reply.canister_id], null);
			#Ok({ block_id = 0; canister_id = reply.canister_id });
		} catch (e) {
			#Err(#FailedToCreate({ fee_block = null; refund_block = null; error = Error.message(e) }));
		};
	};

	// --- management-canister proxy --------------------------------------
	//
	// How an ICP MCP agent creates and installs canisters; also icp-cli's
	// `--proxy` interface (see `Proxy.mo`). Needs `#CreateCanister`;
	// Caffeine's allow-list does not apply. The management canister checks
	// the operator, so the operator checks the caller: a relayed call acts
	// only on canisters that list the caller as a controller, and never on
	// the operator itself or a protected canister.

	// Relayed calls in flight per canister (see `Proxy.Locks`). Transient: a
	// canister is stopped, so idle, before it upgrades.
	transient let proxyLocks = Proxy.Locks();

	/// Why the proxy refuses to touch one of `targets`, if it does.
	func proxyRefusal(targets : [Principal]) : ?Text {
		for (t in targets.vals()) {
			if (Principal.equal(t, Principal.fromActor(self))) {
				return ?"refusing to act on the operator's own canister";
			};
			if (protectedApi.contains(protectedCanisters, t)) {
				return ?("canister is protected — change it with a proposal: " # Principal.toText(t));
			};
		};
		null;
	};

	/// Relay a management-canister call. `create_canister` makes the caller
	/// a controller, and the operator only when the caller lists it; the
	/// other `Proxy.RELAYED_METHODS` and `install_chunked_code` go through
	/// unchanged. `cycles` is ignored.
	public shared ({ caller }) func proxy(args : Proxy.ProxyArgs) : async Proxy.ProxyResult {
		if (not acl.hasPermission(members, caller, #CreateCanister)) return #Err(#UnauthorizedUser);
		let managementId = Principal.fromActor(Proxy.management);
		if (not Principal.equal(args.canister_id, managementId)) {
			return #Err(#CallFailed({ reason = "the operator relays only management-canister calls" }));
		};

		if (args.method == "create_canister") {
			let createArgs = switch (from_candid (args.args) : ?Proxy.CreateCanisterArgs) {
				case (?a) a;
				case null return #Err(#CallFailed({ reason = "cannot decode the create_canister args" }));
			};
			// Never the operator unasked: as a controller it would expose the
			// canister to `canisterStatus`, which does not check who controls
			// it. Without it `proxy` cannot reach the canister again, so a
			// caller who wants that lists the operator.
			let settings = Proxy.withControllers(createArgs.settings, [caller]);
			try {
				let reply = await Proxy.management.create_canister({
					settings = ?settings;
					sender_canister_version = null;
				});
				Map.add(canisterCreators, Principal.compare, reply.canister_id, caller);
				logCanisters(AuditLog.CANISTER_CREATED, caller, [reply.canister_id], null);
				return #Ok({ result = to_candid (reply) });
			} catch (e) {
				return #Err(#CallFailed({ reason = Error.message(e) }));
			};
		};

		let targets = switch (Proxy.targets(args.method, args.args)) {
			case (#ok(ts)) ts;
			case (#err(reason)) return #Err(#CallFailed({ reason }));
		};
		switch (proxyRefusal(targets)) {
			case (?reason) {
				ignore refused(caller, args.method, targets, #BadRequest(reason));
				return #Err(#CallFailed({ reason }));
			};
			case null ();
		};
		// Checked before the hold as well, so a caller who does not control
		// a canister can never hold it against those who do. `relayHeld`
		// checks again under the hold, where no relayed controller change
		// can slip in between the check and the call.
		switch (await* controlRefusal(caller, args.method, targets)) {
			case (?refused) return refused;
			case null ();
		};
		switch (proxyLocks.hold(targets, Proxy.changesControllers(args.method))) {
			case (?busy) return #Err(#CallFailed({ reason = "another proxy call on " # Principal.toText(busy) # " is in flight; retry once it completes" }));
			case null ();
		};
		try { await* relayHeld(caller, args, targets, managementId) } finally {
			proxyLocks.release(targets);
		};
	};

	/// Why `caller` may not act on `targets` through the proxy, if it may
	/// not: it must be a controller of each.
	func controlRefusal(caller : Principal, method : Text, targets : [Principal]) : async* ?Proxy.ProxyResult {
		for (t in targets.vals()) {
			let controllers = switch (await Management.controllersOf(t)) {
				case (#ok(cs)) cs;
				case (#err(#Internal(m))) return ?#Err(#CallFailed({ reason = m }));
				case (#err(_)) return ?#Err(#CallFailed({ reason = "cannot read the controllers of " # Principal.toText(t) }));
			};
			if (not contains(controllers, caller)) {
				let reason = "caller is not a controller of " # Principal.toText(t);
				ignore refused(caller, method, [t], #BadRequest(reason));
				return ?#Err(#CallFailed({ reason }));
			};
		};
		null;
	};

	/// The rest of a relayed call, its `targets` held: check the caller
	/// controls each, then relay.
	func relayHeld(caller : Principal, args : Proxy.ProxyArgs, targets : [Principal], managementId : Principal) : async* Proxy.ProxyResult {
		switch (await* controlRefusal(caller, args.method, targets)) {
			case (?refused) return refused;
			case null ();
		};
		// The awaits above let the member list and the protected set change.
		if (not acl.hasPermission(members, caller, #CreateCanister)) return #Err(#UnauthorizedUser);
		switch (proxyRefusal(targets)) {
			case (?reason) return #Err(#CallFailed({ reason }));
			case null ();
		};
		try {
			let result = await InternetComputer.call(managementId, args.method, args.args);
			switch (AuditLog.relayedKind(args.method)) {
				// The first target is the canister; a second is its chunk store.
				case (?kind) logCanisters(kind, caller, [targets[0]], null);
				case null ();
			};
			#Ok({ result });
		} catch (e) {
			#Err(#CallFailed({ reason = Error.message(e) }));
		};
	};

	// --- custom domains -------------------------------------------------
	//
	// Served by `http_request` at `/.well-known/ic-domains` (see
	// `Http.mo`). Mutations re-certify the asset so the response stays
	// verifiable at the boundary node. Platform admin / engine owner
	// only; adds and removes are idempotent.

	func logDomain(kind : Text, by : Principal, canisterId : ?Principal, domain : Text) {
		logAudit({
			kind;
			actor_id = ?by;
			subject = null;
			canister_ids = switch (canisterId) {
				case (?id) [id];
				case null [];
			};
			role = null;
			detail = ?domain;
		});
	};

	/// Add a custom domain the engine claims. Idempotent.
	public shared ({ caller }) func addDomain(args : Types.DomainArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdminOrEngineOwner(members, caller)) {
			return #err(refused(caller, "addDomain", [], #Unauthorized));
		};
		switch (args.domain) {
			case (?domain) {
				if (domain == "") return #err(#BadRequest("domain must not be empty"));
				if (domainsApi.add(domains, domain)) logDomain(AuditLog.DOMAIN_ADDED, caller, null, domain);
				certifyHttp();
				#ok(());
			};
			case null #err(#BadRequest("domain is required"));
		};
	};

	/// Remove a custom domain the engine claims. Idempotent.
	public shared ({ caller }) func removeDomain(args : Types.DomainArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdminOrEngineOwner(members, caller)) {
			return #err(refused(caller, "removeDomain", [], #Unauthorized));
		};
		switch (args.domain) {
			case (?domain) {
				if (domain == "") return #err(#BadRequest("domain must not be empty"));
				if (domainsApi.remove(domains, domain)) logDomain(AuditLog.DOMAIN_REMOVED, caller, null, domain);
				certifyHttp();
				#ok(());
			};
			case null #err(#BadRequest("domain is required"));
		};
	};

	/// The engine's claimed custom domains.
	public query func listDomains() : async Types.ListDomainsResult {
		{ domains = ?domainsApi.list(domains) };
	};

	// --- canister registry ----------------------------------------------

	/// Every canister the registry holds, with its domains and how writing its files went. Any member.
	public shared query ({ caller }) func getCanisterRegistry() : async Types.Result<Types.GetCanisterRegistryResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let records = Array.map<Principal, Types.CanisterRecord>(
			CanisterRegistry.ids(canisterRegistry),
			func(id) = canisterRecord(id)
		);
		#ok({ canisters = ?records });
	};

	func canisterRecord(id : Principal) : Types.CanisterRecord {
		let domainsView = Array.map<(Text, CanisterRegistry.DomainSource), Types.CanisterDomain>(
			CanisterRegistry.domainsOf(canisterRegistry, id),
			func((d, source)) = { domain = ?d; source = ?source }
		);
		let s = Option.get(Map.get(domainFileSyncs, Principal.compare, id), DomainFiles.initSync());
		let throughLogin = switch (Map.get(loginClaims, Principal.compare, id)) {
			case (?{ canister; state = #confirmed }) filesCurrent(canister);
			case _ true;
		};
		let released = Array.all<Principal>(Option.get(Map.get(loginReleases, Principal.compare, id), []), filesCurrent);
		// A bundle member's files are its own, written from the config: they
		// are current once every canister of the bundle took the config the
		// operator holds now, the sign-in canister's list included.
		let bundle = Bundles.of(bundles, id);
		let viaAppConfig = bundle == null and appConfigEligible(id);
		let current = switch (bundle) {
			case (?b) bundleConfigCurrent(b) and released;
			case null if (viaAppConfig) appConfigCurrent(id) and released else filesWritten(id) and throughLogin and released;
		};
		// A member's files come from the bundle's config, so its status and
		// times do too, not from a file pass from before it joined: settled
		// only once the whole bundle took the config the operator holds now.
		let delivered = switch (bundle) {
			case (?b) ?bundleConfigCurrent(b);
			case null if (viaAppConfig) ?appConfigCurrent(id) else null;
		};
		let memberState = switch (delivered) {
			case (?settled) {
				let state = Map.get(configStates, Principal.compare, id);
				let at = switch (state) { case (?st) st.at; case null null };
				let status : Types.DomainFilesStatus = if (settled) {
					switch (state) {
						case (?{ status = ?#unsupported }) #unsupported;
						case _ #synced;
					};
				} else {
					switch (state) {
						case (?{ status = ?#failed; message }) #failed(Option.get(message, "the canister refused the config"));
						case (?{ status = ?#busy }) #busy;
						case _ #pending;
					};
				};
				?(status, at);
			};
			case null null;
		};
		{
			canister_id = ?id;
			domains = ?domainsView;
			domain_files = ?{
				// A write in flight settles whatever the last one found, an unsupported canister included. A protected canister says so
				// from the set, not from a pass that may still be queued behind another canister's write.
				status = ?(
					if (protectedApi.contains(protectedCanisters, id)) #governed else switch (memberState) {
						case (?(status, _)) status;
						case null if (domainFileWriting == ?id) #pending else s.status;
					}
				);
				written_at = switch (memberState) { case (?(_, at)) at; case null s.writtenAt };
				checked_at = switch (memberState) { case (?(_, at)) at; case null s.checkedAt };
				current = ?current;
			};
			login = switch (Map.get(loginClaims, Principal.compare, id), Map.get(derivationProblems, Principal.compare, id)) {
				case (?c, _) ?{ canister_id = ?c.canister; state = ?c.state };
				case (null, ?why) ?{ canister_id = null; state = ?#unreadable(why) };
				case (null, null) null;
			};
			sign_in_canister = ?Set.contains(signInCanisters, Principal.compare, id);
			config = if (delivered == null) null else Map.get(configStates, Principal.compare, id);
		};
	};

	/// Whether the files last written to `id` hold what the operator wants there now. A write in flight may carry names the
	/// registry has dropped since it started.
	func filesWritten(id : Principal) : Bool {
		let s = Option.get(Map.get(domainFileSyncs, Principal.compare, id), DomainFiles.initSync());
		s.writtenHash == ?DomainFiles.plannedHash(domainFileRecords, id, domainFileWants(id)(confirmedOf(id))) and domainFileWriting != ?id;
	};

	/// As the backend's `ManageCustomDomains`: owner, admins, platform admin.
	func canManageCanisterDomains(caller : Principal) : Bool {
		switch (acl.roleOf(members, caller)) {
			case (?#PlatformAdmin or ?#EngineOwner or ?#EngineAdmin) true;
			case _ false;
		};
	};

	func protectedRefusal() : Types.Error = #BadRequest("a protected canister changes only through proposals");

	/// Why `caller` may not add `domain` to `canisterId` as things stand.
	func ownerDomainRefusal(caller : Principal, canisterId : Principal, domain : Text) : ?Types.Result<()> {
		if (not canManageCanisterDomains(caller)) return ?#err(refused(caller, "addCanisterDomain", [canisterId], #Unauthorized));
		if (protectedApi.contains(protectedCanisters, canisterId)) {
			return ?#err(refused(caller, "addCanisterDomain", [canisterId], protectedRefusal()));
		};
		if (CanisterRegistry.isPlatformName(domain, domainsApi.list(domains))) {
			return ?#err(#BadRequest(domain # " is the platform's to assign; map a subdomain to the canister instead"));
		};
		null;
	};

	/// Serve the canister at a domain of the tenant's own. Idempotent.
	public shared ({ caller }) func addCanisterDomain(args : Types.CanisterDomainArgs) : async Types.Result<()> {
		if (not canManageCanisterDomains(caller)) return #err(refused(caller, "addCanisterDomain", idList(args.canister_id), #Unauthorized));
		let ?canisterId = args.canister_id else return #err(#BadRequest("canister_id is required"));
		let ?raw = args.domain else return #err(#BadRequest("domain is required"));
		let domain = switch (CanisterRegistry.normalizeDomain(raw)) {
			case (#ok(d)) d;
			case (#err(message)) return #err(#BadRequest(message));
		};
		if (canisterId == selfId) return #err(#BadRequest("the operator is not an app canister"));
		switch (ownerDomainRefusal(caller, canisterId, domain)) {
			case (?refusal) return refusal;
			case null ();
		};
		switch (await EngineCallers.verify(engineCallers, canisterId, Prim.canisterSubnet())) {
			case (#sameEngine) ();
			case (#other) return #err(#BadRequest(Principal.toText(canisterId) # " is not a canister on this engine"));
			case (#unknown(message)) return #err(#Internal("could not check the canister: " # message));
		};
		// Again: the role, the protection or the engine's domains may have changed during the await.
		switch (ownerDomainRefusal(caller, canisterId, domain)) {
			case (?refusal) return refusal;
			case null ();
		};
		if (not Array.any<Text>(CanisterRegistry.domainNamesOf(canisterRegistry, canisterId), func(d) = d == domain)) {
			switch (originsRefusal(func(id) = Array.concat(CanisterRegistry.domainNamesOf(canisterRegistry, id), if (id == canisterId)[domain] else []), [canisterId])) {
				case (?m) return #err(#BadRequest(m));
				case null ();
			};
		};
		switch (CanisterRegistry.addOwnerDomain(canisterRegistry, canisterId, domain)) {
			case (#ok(changed)) {
				if (changed) {
					logActivity(#domainAdded, ?canisterId, ?caller, domain);
					logDomain(AuditLog.DOMAIN_ADDED, caller, ?canisterId, domain);
					queueDomainFiles<system>(withLogins([canisterId]));
				};
				#ok(());
			};
			case (#err(message)) #err(#BadRequest(message));
		};
	};

	/// Stop serving the canister at a tenant domain; a platform subdomain is refused. Idempotent.
	public shared ({ caller }) func removeCanisterDomain(args : Types.CanisterDomainArgs) : async Types.Result<()> {
		if (not canManageCanisterDomains(caller)) return #err(refused(caller, "removeCanisterDomain", idList(args.canister_id), #Unauthorized));
		let ?canisterId = args.canister_id else return #err(#BadRequest("canister_id is required"));
		let ?raw = args.domain else return #err(#BadRequest("domain is required"));
		// The files of a protected canister stay as they are, so its registry must too.
		if (protectedApi.contains(protectedCanisters, canisterId)) {
			return #err(refused(caller, "removeCanisterDomain", [canisterId], protectedRefusal()));
		};
		if (heldByProtectedLogin(canisterId, Text.toLower(raw))) {
			let e = #BadRequest(raw # " is in the list of a protected canister the app signs in through, which changes only through proposals");
			return #err(refused(caller, "removeCanisterDomain", [canisterId], e));
		};
		switch (CanisterRegistry.removeOwnerDomain(canisterRegistry, canisterId, Text.toLower(raw))) {
			case (#ok(changed)) {
				if (changed) {
					logActivity(#domainRemoved, ?canisterId, ?caller, Text.toLower(raw));
					logDomain(AuditLog.DOMAIN_REMOVED, caller, ?canisterId, Text.toLower(raw));
					queueDomainFiles<system>(withLogins([canisterId]));
				};
				#ok(());
			};
			case (#err(message)) #err(#BadRequest(message));
		};
	};

	/// Replace every platform subdomain on the engine. Platform admin (the backend) only. `BadRequest` names what was left out;
	/// the rest is applied, so the caller reads the registry to learn where a name it moved ended up.
	public shared ({ caller }) func setPlatformDomains(args : Types.SetPlatformDomainsArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdmin(members, caller)) return #err(#Unauthorized);
		let ?mappings = args.mappings else return #err(#BadRequest("mappings is required"));
		let normalized = List.empty<(Principal, [Text])>();
		for (m in mappings.values()) {
			let names = List.empty<Text>();
			for (raw in m.domains.values()) {
				switch (CanisterRegistry.normalizeDomain(raw)) {
					case (#ok(d)) List.add(names, d);
					case (#err(message)) return #err(#BadRequest(message));
				};
			};
			List.add(normalized, (m.canister_id, List.toArray(names)));
		};
		let pinned = func(id : Principal) : Bool = protectedApi.contains(protectedCanisters, id) or Array.any<Text>(
			CanisterRegistry.domainNamesOf(canisterRegistry, id),
			func(d) = heldByProtectedLogin(id, d)
		);
		// A sign-in list that would outgrow what Internet Identity reads
		// refuses the whole set: certified assets would refuse its config.
		// Counted on a copy the set is applied to first, so a name the
		// registry moves, keeps in place or refuses is where it will be.
		let after = CanisterRegistry.clone(canisterRegistry);
		ignore CanisterRegistry.setPlatformDomains(after, List.toArray(normalized), pinned);
		switch (
			originsRefusal(
				func(id) = CanisterRegistry.domainNamesOf(after, id),
				Array.map<(Principal, [Text]), Principal>(List.toArray(normalized), func((id, _)) = id)
			)
		) {
			case (?m) return #err(#BadRequest(m));
			case null ();
		};
		let outcome = CanisterRegistry.setPlatformDomains(canisterRegistry, List.toArray(normalized), pinned);
		for (id in outcome.changed.values()) {
			logActivity(#platformDomainsSet, ?id, ?caller, "domains now " # ActivityLog.listOf(CanisterRegistry.domainNamesOf(canisterRegistry, id)));
		};
		if (outcome.refused.size() > 0) logActivity(#platformDomainsSet, null, ?caller, "left out: " # Text.join(outcome.refused.values(), "; "));
		// A refused set may still have taken names away, and the files must follow: the canisters that lost a name, and the lists
		// they sign in through, first.
		queueDomainFiles<system>(withLogins(outcome.changed));
		if (outcome.refused.size() > 0) return #err(#BadRequest(Text.join(outcome.refused.values(), "; ")));
		#ok(());
	};

	/// Mark `canister_id` as the canister the apps its own `ii-alternative-origins` names sign in through, or unmark it. An app that
	/// serves no `ii-derivation-origin` then has its domains added to that list too; its own file, when it serves one, decides
	/// instead. The list itself is the suite's consent: the operator adds only the domains of an app it already names. A canister
	/// with domains is read the same way unmarked. Owner, admins, platform admin.
	public shared ({ caller }) func setSignInCanister(args : Types.SetSignInCanisterArgs) : async Types.Result<()> {
		if (not canManageCanisterDomains(caller)) return #err(#Unauthorized);
		let ?canisterId = args.canister_id else return #err(#BadRequest("canister_id is required"));
		let ?enabled = args.enabled else return #err(#BadRequest("enabled is required"));
		if (canisterId == selfId) return #err(#BadRequest("the operator is not an app canister"));
		// A refusal changes nothing, so it says how the canister stands, which may be marked from an earlier call.
		let leftUnmarked = func(why : Text) = logActivity(
			#signInCanisterSet,
			?canisterId,
			?caller,
			(if (Set.contains(signInCanisters, Principal.compare, canisterId)) "left marked: " else "left unmarked: ") # why
		);
		if (not enabled) {
			if (Set.contains(signInCanisters, Principal.compare, canisterId)) {
				Set.remove(signInCanisters, Principal.compare, canisterId);
				logActivity(#signInCanisterSet, ?canisterId, ?caller, "unmarked");
				// Its standing changed: its next pass must not take the unchanged-files shortcut.
				readAgain(canisterId);
				// The apps linked through its list look again; one that names it in its own file stays.
				for (m in claimantsOf(canisterId).values()) readAgain(m);
				queueDomainFiles<system>(Array.concat(claimantsOf(canisterId), [canisterId]));
			} else leftUnmarked("it was not marked");
			return #ok(());
		};
		if (protectedApi.contains(protectedCanisters, canisterId)) {
			leftUnmarked("a protected canister changes only through proposals");
			return #err(protectedRefusal());
		};
		if (not CanisterRegistry.contains(canisterRegistry, canisterId)) {
			switch (await EngineCallers.verify(engineCallers, canisterId, Prim.canisterSubnet())) {
				case (#sameEngine) ();
				case (#other) {
					leftUnmarked("it is not a canister on this engine");
					return #err(#BadRequest(Principal.toText(canisterId) # " is not a canister on this engine"));
				};
				case (#unknown(message)) {
					leftUnmarked("could not check the canister: " # message);
					return #err(#Internal("could not check the canister: " # message));
				};
			};
			// Again: the role or the protection may have changed during the await.
			if (not canManageCanisterDomains(caller)) return #err(#Unauthorized);
			if (protectedApi.contains(protectedCanisters, canisterId)) {
				leftUnmarked("a protected canister changes only through proposals");
				return #err(protectedRefusal());
			};
			switch (CanisterRegistry.ensure(canisterRegistry, canisterId)) {
				case (#ok(_)) ();
				case (#err(message)) {
					leftUnmarked(message);
					return #err(#BadRequest(message));
				};
			};
		};
		// The canisters of an app sign in through its main canister by the
		// app's config, and a mark would take that canister off the config
		// and send the others back to their own address. The console marks
		// the canister an app's list names after every domain change, which
		// for such an app is this one. So a main canister that takes the
		// config is left unmarked: asked now, since what it answered before
		// is not kept across an upgrade. One without the method is marked as
		// before, and the operator keeps writing its list.
		let signsItsAppIn = switch (AppRecords.appOf(appRecords, canisterId)) {
			// Its main canister, or the one another canister of the app names
			// in its own file.
			case (?key) appSignInOf(key) == ?canisterId or Array.any<Principal>(
				AppRecords.membersOf(appRecords, key),
				func(m) = m != canisterId and Map.get(appSignInRead, Principal.compare, m) == ??canisterId
			);
			case null false;
		};
		if (signsItsAppIn) {
			let config = appConfigOf(canisterId);
			let { refused } = await* sendConfig(canisterId, to_candid (config));
			logConfigSent(canisterId, "app (asked by setSignInCanister)", ?caller, config, refused);
			let takesConfig = switch (refused) {
				case null true;
				case (?message) Bundles.refusalStatus(message) != #unsupported;
			};
			// Again: the role or the protection may have changed during the await.
			if (not canManageCanisterDomains(caller)) return #err(#Unauthorized);
			if (protectedApi.contains(protectedCanisters, canisterId)) {
				leftUnmarked("a protected canister changes only through proposals");
				return #err(protectedRefusal());
			};
			// The app may have changed while the call was out, and this send
			// went outside the queue: what the queue remembers having sent is
			// dropped, so its next pass sends the config as it stands now.
			Map.remove(appConfigSent, Principal.compare, canisterId);
			if (appConfigEligible(canisterId)) queueAppConfig<system>([canisterId]);
			// Joined a suite that signs in together meanwhile: that suite's
			// config goes out again over what this send may have written.
			switch (Bundles.of(bundles, canisterId)) {
				case (?b) {
					Map.remove(bundleConfigSent, Text.compare, b.name);
					// Forced, so a pass of the suite already under way does not
					// leave it skipped as unchanged.
					Set.add(bundleConfigForced, Text.compare, b.name);
					queueBundleConfig<system>([b.name]);
				};
				case null ();
			};
			if (takesConfig) {
				leftUnmarked("its app signs in through it by the app's config");
				return #ok(());
			};
		};
		logActivity(#signInCanisterSet, ?canisterId, ?caller, if (Set.contains(signInCanisters, Principal.compare, canisterId)) "marked (it already was)" else "marked");
		Set.add(signInCanisters, Principal.compare, canisterId);
		readAgain(canisterId);
		queueDomainFiles<system>([canisterId]);
		#ok(());
	};

	/// Write the canister's files now, as after a deploy, or a minute after the last refresh of it. Any member; `NotFound` if the registry lacks it.
	/// A canister of an app or of a suite that signs in together is sent its config again all the same, in the registry or not.
	public shared ({ caller }) func refreshCanister(args : Types.RefreshCanisterArgs) : async Types.Result<()> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let ?canisterId = args.canister_id else return #err(#BadRequest("canister_id is required"));
		// A deploy may have written another sign-in file, on a canister without
		// a domain too: it is read again, and the canisters of its app sent
		// what it says now.
		Map.remove(appSignInRead, Principal.compare, canisterId);
		appSignInEpoch += 1;
		// A deploy may have brought certified assets with `on_config_update`.
		Map.remove(appConfigUnsupportedAt, Principal.compare, canisterId);
		if (AppRecords.appOf(appRecords, canisterId) != null and appConfigEligible(canisterId)) {
			// The deploy may have deleted the files too, with the config
			// unchanged: sent again all the same, at most once a minute.
			// A canister with domains is forced by its own refresh below.
			if (not CanisterRegistry.contains(canisterRegistry, canisterId) and DomainFiles.refreshDelay(Map.get(domainFileForcedAt, Principal.compare, canisterId), Time.now()) == 0) {
				Map.add(domainFileForcedAt, Principal.compare, canisterId, Time.now());
				Set.add(appConfigForced, Principal.compare, canisterId);
			};
			queueAppConfig<system>(appSiblingsOf(canisterId));
		};
		if (not CanisterRegistry.contains(canisterRegistry, canisterId)) {
			// A suite's canister with no domain (a backend) is in no file pass, and
			// a reinstall lost the config it held: its suite's goes out again, at
			// most once a minute.
			switch (Bundles.of(bundles, canisterId)) {
				case (?b) if (DomainFiles.refreshDelay(Map.get(domainFileForcedAt, Principal.compare, canisterId), Time.now()) == 0) {
					Map.add(domainFileForcedAt, Principal.compare, canisterId, Time.now());
					Set.add(bundleConfigForced, Text.compare, b.name);
					markBundlePending(b.name);
					queueBundleConfig<system>([b.name]);
				};
				case null ();
			};
			return #err(#NotFound);
		};
		// A fresh record writes whatever the state hash says (a reinstall between the two uploads can leave a file missing
		// behind an unchanged hash), and a write in flight records into the old one, so it cannot undo the refresh.
		Map.add(domainFileSyncs, Principal.compare, canisterId, DomainFiles.initSync());
		// A deploy may have brought certified assets with `on_config_update`.
		Map.remove(appConfigUnsupportedAt, Principal.compare, canisterId);
		refreshDomainFiles<system>(canisterId);
		#ok(());
	};

	/// Forced passes on one canister start at least a minute apart; the refreshes in between share the next. Timed from when a forced pass
	/// starts, not when it is queued, so a long queue cannot run two back to back. Unpaced, any member could keep a canister's files being
	/// written back to back, and so keep `doProtect` refusing it.
	func refreshDomainFiles<system>(id : Principal) {
		if (Set.contains(domainFileRefreshWaiting, Principal.compare, id)) return;
		let delay = DomainFiles.refreshDelay(Map.get(domainFileForcedAt, Principal.compare, id), Time.now());
		if (delay == 0) {
			// Already queued: that pass, once it starts, is the forced one.
			Set.add(domainFileForced, Principal.compare, id);
			queueDomainFiles<system>([id]);
			return;
		};
		Set.add(domainFileRefreshWaiting, Principal.compare, id);
		ignore Timer.setTimer<system>(
			#nanoseconds(delay),
			func() : async () {
				Set.remove(domainFileRefreshWaiting, Principal.compare, id);
				if (not CanisterRegistry.contains(canisterRegistry, id)) return;
				// A sweep since the refresh may have filled the record it reset; reset it again so this pass writes too.
				Map.add(domainFileSyncs, Principal.compare, id, DomainFiles.initSync());
				refreshDomainFiles<system>(id);
			}
		);
	};

	func domainFileSync(id : Principal) : DomainFiles.Sync {
		switch (Map.get(domainFileSyncs, Principal.compare, id)) {
			case (?s) s;
			case null {
				let s = DomainFiles.initSync();
				Map.add(domainFileSyncs, Principal.compare, id, s);
				s;
			};
		};
	};

	func queueDomainFiles<system>(ids : [Principal]) {
		let bundleNames = List.empty<Text>();
		for (id in ids.values()) {
			switch (Bundles.of(bundles, id)) {
				// Its own canister writes its files, from the bundle's config. A
				// refresh (after a deploy that deleted them) sends it again even
				// when nothing changed; `refreshDomainFiles` paces those.
				case (?b) {
					if (Set.contains(domainFileForced, Principal.compare, id)) {
						Set.remove(domainFileForced, Principal.compare, id);
						// The pace of refreshes counts from this send, as from a forced pass.
						Map.add(domainFileForcedAt, Principal.compare, id, Time.now());
						Set.add(bundleConfigForced, Text.compare, b.name);
						markBundlePending(b.name);
					};
					if (not List.contains<Text>(bundleNames, Text.equal, b.name)) List.add(bundleNames, b.name);
				};
				// A canister that takes the config writes its own files from
				// it, its app's siblings' entries included; one that does not
				// gets them from the operator, as before.
				case null if (appConfigEligible(id)) {
					if (Set.contains(domainFileForced, Principal.compare, id)) {
						Set.remove(domainFileForced, Principal.compare, id);
						Map.add(domainFileForcedAt, Principal.compare, id, Time.now());
						Set.add(appConfigForced, Principal.compare, id);
						setConfigState(id, #pending, null);
					};
					queueAppConfig<system>(appSiblingsOf(id));
				} else {
					if (Set.insert(domainFileQueued, Principal.compare, id)) Queue.pushBack(domainFileQueue, id);
					// The operator writes this canister's files, but the other
					// canisters of its app read its domains from the app's config.
					queueAppConfig<system>(Array.filter<Principal>(appSiblingsOf(id), func(m) = m != id));
				};
			};
		};
		queueBundleConfig<system>(List.toArray(bundleNames));
		if (Queue.isEmpty(domainFileQueue) or domainFileDraining) return;
		domainFileDraining := true;
		ignore Timer.setTimer<system>(
			#nanoseconds(0),
			func() : async () {
				// `finally` runs on a trap after an await too, so a pass that traps never blocks the next.
				try { await* drainDomainFiles<system>() } finally {
					domainFileDraining := false;
					endDomainFilePass();
				};
			}
		);
	};

	// --- the canister an app signs in through ---------------------------------

	/// The domains a canister address is spelled with: the gateway's, and an all-in-one engine's base domains.
	func addressHosts() : [Text] = Array.concat(DomainFiles.GATEWAY_DOMAINS, domainsApi.list(baseDomains));

	/// Where to read a canister's files through a gateway, in order: icp.net, then an all-in-one engine's base domains. Prod's
	/// all-in-one engine serves its canisters at icp.net while `<canister-id>.<base domain>` answers 400.
	func fetchHosts() : [Text] = Array.concat(["icp.net"], domainsApi.list(baseDomains));

	/// The apps whose `ii-derivation-origin` names `id`.
	func claimantsOf(id : Principal) : [Principal] {
		Iter.toArray(Iter.map<(Principal, DomainFiles.Claim), Principal>(Iter.filter<(Principal, DomainFiles.Claim)>(Map.entries(loginClaims), func((_, c)) = c.canister == id), func((m, _)) = m));
	};

	/// The ones `id`'s own list took at its last pass.
	func confirmedOf(id : Principal) : [Principal] {
		Array.filter<Principal>(claimantsOf(id), func(m) = switch (Map.get(loginClaims, Principal.compare, m)) { case (?{ state = #confirmed }) true; case _ false });
	};

	/// The canisters whose files a change to `ids`' domains touches, in order: each, then the canister it signs in through.
	func withLogins(ids : [Principal]) : [Principal] {
		let out = List.empty<Principal>();
		func add(id : Principal) {
			if (not List.contains<Principal>(out, Principal.equal, id)) List.add(out, id);
		};
		for (id in ids.values()) {
			add(id);
			switch (Map.get(loginClaims, Principal.compare, id)) {
				case (?c) add(c.canister);
				case null ();
			};
		};
		List.toArray(out);
	};

	/// Whether `id`'s own list is read for the apps it names: it serves domains, an owner marked it, or a bundle signs in through it.
	func readsAppsFromList(id : Principal) : Bool {
		Set.contains(signInCanisters, Principal.compare, id) or Bundles.isSignIn(bundles, id) or CanisterRegistry.domainNamesOf(canisterRegistry, id).size() > 0;
	};

	/// `l`'s own list as last read; `null` before the first read.
	func listOf(l : Principal) : ?[Text] {
		Option.map<DomainFiles.FileRecord, [Text]>(DomainFiles.recordOf(domainFileRecords, l, DomainFiles.ALTERNATIVE_ORIGINS_KEY), func(r) = r.shipped);
	};

	/// Whether `l`'s own list, as last read, names `m`'s canister address.
	func listNames(l : Principal, m : Principal) : Bool {
		switch (DomainFiles.recordOf(domainFileRecords, l, DomainFiles.ALTERNATIVE_ORIGINS_KEY)) {
			case (?r) DomainFiles.namesCanister(r.shipped, m, addressHosts());
			case null false;
		};
	};

	/// The canisters whose own list names `m`: those it may sign in through when it serves no `ii-derivation-origin`.
	func listedBy(m : Principal) : [Principal] {
		Array.filter<Principal>(CanisterRegistry.ids(canisterRegistry), func(l) = l != m and readsAppsFromList(l) and listNames(l, m));
	};

	/// The other canisters whose list holds one of `names` as the operator added it there.
	func listsHolding(id : Principal, names : [Text]) : [Principal] {
		Array.filter<Principal>(
			CanisterRegistry.ids(canisterRegistry),
			func(p) = p != id and (
				switch (DomainFiles.recordOf(domainFileRecords, p, DomainFiles.ALTERNATIVE_ORIGINS_KEY)) {
					case (?r) Array.any<Text>(names, func(d) = Array.any<Text>(r.added, func(o) = o == "https://" # d));
					case null false;
				}
			)
		);
	};

	/// Whether another protected canister's list holds `domain`, as the operator added it there: that list changes only through
	/// proposals, so the name must stay where it is, whatever the app it came from claims now.
	func heldByProtectedLogin(id : Principal, domain : Text) : Bool {
		Array.any<Principal>(
			protectedApi.list(protectedCanisters),
			func(p) = p != id and (
				switch (DomainFiles.recordOf(domainFileRecords, p, DomainFiles.ALTERNATIVE_ORIGINS_KEY)) {
					case (?r) Array.any<Text>(r.added, func(o) = o == "https://" # domain);
					case null false;
				}
			)
		);
	};

	/// A name the app's own entries may not keep: one the registry gives a canister outside `group`, or a platform name it gives
	/// none. Kept, a name that moved would still sign in where it no longer points.
	func foreignTo(group : [Principal]) : Text -> Bool {
		func(host) {
			switch (CanisterRegistry.holder(canisterRegistry, host)) {
				case (?(holder, _)) not Array.any<Principal>(group, func(g) = g == holder);
				case null CanisterRegistry.isPlatformName(host, domainsApi.list(domains));
			};
		};
	};

	/// What the operator wants in `id`'s files, given the apps its own list takes.
	func domainFileWants(id : Principal) : [Principal] -> [DomainFiles.Want] {
		let names = CanisterRegistry.domainNamesOf(canisterRegistry, id);
		let base = domainsApi.list(baseDomains);
		let hosts = addressHosts();
		// Addresses, so the list need not change when a domain does.
		let bundleAddresses = Bundles.signInAddresses(bundles, id);
		func(members) {
			let group = Array.concat<Principal>([id], members);
			let origins = Array.concat<Text>(
				Array.flatten<Text>(
					Array.map<Principal, [Text]>(group, func(m) = DomainFiles.alternativeOrigins(CanisterRegistry.domainNamesOf(canisterRegistry, m), m, base))
				),
				bundleAddresses
			);
			[
				{
					kind = #icDomains;
					entries = func(_ : [Text]) : [Text] = names;
					foreign = foreignTo([id]);
				},
				{
					kind = #alternativeOrigins;
					entries = func(_ : [Text]) : [Text] = origins;
					foreign = foreignTo(group);
				},
				{
					kind = #authCallbacks;
					entries = func(shipped : [Text]) : [Text] = DomainFiles.mirroredCallbacks(shipped, id, hosts, names);
					foreign = foreignTo([id]);
				}
			];
		};
	};

	/// A pass on `id` reads its files again, whatever its state hash says: it has an app to answer.
	func readAgain(id : Principal) {
		domainFileSync(id).writtenHash := null;
	};

	/// `id` no longer signs in through another canister, which drops its origins at its next pass.
	func dropClaim<system>(id : Principal) {
		Map.remove(derivationProblems, Principal.compare, id);
		let ?c = Map.get(loginClaims, Principal.compare, id) else return;
		Map.remove(loginClaims, Principal.compare, id);
		holdRelease(id, c);
		queueDomainFiles<system>([c.canister]);
	};

	/// `m`'s origins may still be in the list of the canister it signed in through until that one's next write. Not when the
	/// operator writes no files there, or never added `m`'s origins: nothing would ever release the wait.
	func holdRelease(m : Principal, c : DomainFiles.Claim) {
		if (not CanisterRegistry.contains(canisterRegistry, c.canister)) return;
		switch (c.state) {
			case (#confirmed or #pending or #governed) ();
			case _ return;
		};
		let held = Option.get(Map.get(loginReleases, Principal.compare, m), []);
		if (not Array.any<Principal>(held, func(p) = p == c.canister)) Map.add(loginReleases, Principal.compare, m, Array.concat(held, [c.canister]));
	};

	/// The apps whose release waited on `l` stop waiting once `l`'s files are what the operator wants there.
	func settleReleases(l : Principal) {
		if (CanisterRegistry.contains(canisterRegistry, l) and not filesCurrent(l)) return;
		for ((m, held) in Iter.toArray(Map.entries(loginReleases)).values()) {
			if (Array.any<Principal>(held, func(p) = p == l)) {
				let rest = Array.filter<Principal>(held, func(p) = p != l);
				if (rest.size() == 0) Map.remove(loginReleases, Principal.compare, m) else Map.add(loginReleases, Principal.compare, m, rest);
			};
		};
	};

	func setClaimState(m : Principal, l : Principal, state : Types.LoginState) {
		switch (Map.get(loginClaims, Principal.compare, m)) {
			case (?c) if (c.canister == l) Map.add(loginClaims, Principal.compare, m, { c with state });
			case null ();
		};
	};

	/// Where a claim on `l` stands before any pass of `l`. A canister the registry holds was placed on this engine when it got
	/// there: by its owner's domain, or the platform admin.
	func claimStateOf(l : Principal) : async* Types.LoginState {
		if (l == selfId) return #refused("it names the engine's operator");
		if (protectedApi.contains(protectedCanisters, l)) return #governed;
		if (CanisterRegistry.contains(canisterRegistry, l)) return #pending;
		switch (await EngineCallers.verify(engineCallers, l, Prim.canisterSubnet())) {
			case (#sameEngine) switch (CanisterRegistry.ensure(canisterRegistry, l)) {
				case (#ok(_)) #pending;
				case (#err(message)) #refused(message);
			};
			case (#other) #refused(Principal.toText(l) # " is not a canister on this engine");
			case (#unknown(message)) #refused("could not check " # Principal.toText(l) # ": " # message);
		};
	};

	/// `l` may be taken now: unprotected, and outside the registry, whose passes would settle its claims themselves.
	func reclaimable(l : Principal) : Bool {
		not protectedApi.contains(protectedCanisters, l) and not CanisterRegistry.contains(canisterRegistry, l);
	};

	/// The apps whose claim on `l` was marked governed while `l` may be taken now.
	func governedOn(l : Principal) : [Principal] {
		if (not reclaimable(l)) return [];
		Array.filter<Principal>(
			claimantsOf(l),
			func(m) = switch (Map.get(loginClaims, Principal.compare, m)) {
				case (?{ state = #governed }) true;
				case _ false;
			}
		);
	};

	/// A claim taken while `l` was protected left it out of the registry, and only its passes settle claims: unprotected, the
	/// claims are taken again as new ones would be. A lookup that fails, or a full registry, leaves them governed for the sweep
	/// to try again.
	func reclaimGoverned<system>(l : Principal) : async* () {
		if (governedOn(l).size() == 0) return;
		let verdict = await EngineCallers.verify(engineCallers, l, Prim.canisterSubnet());
		// After the await: protected again, taken into the registry, or the claims moved on, nothing is taken or overwritten.
		let governed = governedOn(l);
		if (governed.size() == 0) return;
		let state : Types.LoginState = switch (verdict) {
			case (#sameEngine) switch (CanisterRegistry.ensure(canisterRegistry, l)) {
				case (#ok(_)) #pending;
				// Refused, an unchanged app is never read again to retry once a slot frees.
				case (#err(_)) return;
			};
			case (#other) #refused(Principal.toText(l) # " is not a canister on this engine");
			case (#unknown(_)) return;
		};
		for (m in governed.values()) setClaimState(m, l, state);
		if (state == #pending) {
			readAgain(l);
			queueDomainFiles<system>([l]);
		};
	};

	/// The sweep's turn at every reclaim still owed: one whose lookup failed, or that an upgrade cut off.
	func reclaimAllGoverned<system>() : async* () {
		let owed = Set.empty<Principal>();
		for ((_, c) in Map.entries(loginClaims)) {
			if (c.state == #governed and reclaimable(c.canister)) Set.add(owed, Principal.compare, c.canister);
		};
		for (l in Set.values(owed)) await* reclaimGoverned<system>(l);
	};

	/// `m`'s `ii-derivation-origin` names `l`: the operator takes it only for a canister of this engine it may write to, and `l`'s
	/// next pass says whether `l`'s own list takes `m`.
	func claim<system>(m : Principal, l : Principal, via : DomainFiles.Via) : async* () {
		Map.remove(derivationProblems, Principal.compare, m);
		let before = Map.get(loginClaims, Principal.compare, m);
		switch (before) {
			// Known already: `l`'s passes keep its state.
			case (?c) if (c.canister == l) switch (c.state) {
				case (#refused(_)) ();
				case _ {
					if (c.via != via) Map.add(loginClaims, Principal.compare, m, { c with via });
					return;
				};
			};
			case _ ();
		};
		let state = await* claimStateOf(l);
		// After the await: a canister that joined a bundle since signs in
		// through the bundle only.
		if (Bundles.of(bundles, m) != null) return;
		// Another pass may have changed the claim.
		switch (Map.get(loginClaims, Principal.compare, m)) {
			case (?c) if (c.canister != l) {
				holdRelease(m, c);
				queueDomainFiles<system>([c.canister]);
			};
			case null ();
		};
		Map.add(loginClaims, Principal.compare, m, { canister = l; state; via });
		if (state == #pending) {
			readAgain(l);
			queueDomainFiles<system>([l]);
		};
	};

	/// What `m`'s own pass read of its `ii-derivation-origin`.
	func applyDerivation<system>(m : Principal, derivation : DomainFiles.Derivation) : async* () {
		switch (derivation) {
			// No file: the canister its bundle signs in through; else the canister whose own list names the app, if exactly one does.
			case (#none) {
				switch (Bundles.signInFor(bundles, m)) {
					case (?l) return await* claim<system>(m, l, #list);
					case null ();
				};
				let lists = listedBy(m);
				if (lists.size() == 1) {
					await* claim<system>(m, lists[0], #list);
				} else {
					dropClaim<system>(m);
					if (lists.size() > 1) {
						let names = Text.join(Iter.map<Principal, Text>(lists.values(), Principal.toText), ", ");
						Map.add(derivationProblems, Principal.compare, m, "the lists of " # names # " all name it; serve /.well-known/ii-derivation-origin to say which one it signs in through");
					};
				};
			};
			// A claim stands through a file the operator cannot read: dropping it would take the app's domains out of the list.
			case (#unreadable(why)) if (not Map.containsKey(loginClaims, Principal.compare, m)) Map.add(derivationProblems, Principal.compare, m, why);
			case (#origin(origin)) switch (DomainFiles.canisterOfOrigin(origin, addressHosts())) {
				case (?l) if (l == m) dropClaim<system>(m) else await* claim<system>(m, l, #file);
				case null {
					dropClaim<system>(m);
					Map.add(derivationProblems, Principal.compare, m, "it names " # origin # ", not a canister address");
				};
			};
		};
	};

	/// A canister the subnet says no longer exists, found by a call to it: deleted without this operator, by a controller
	/// say. The same bookkeeping as `doDelete` after a delete, so its app and suite let go of it and the backend can free its
	/// names. A canister id is never given out again, so nothing that lives is touched.
	func canisterGone<system>(id : Principal) {
		ignore protectedApi.remove(protectedCanisters, id);
		Map.remove(canisterCreators, Principal.compare, id);
		switch (AppRecords.appOf(appRecords, id)) {
			case (?key) logActivity(#appSet, ?id, null, "app " # key # ": the canister no longer exists and leaves it");
			case null ();
		};
		AppRecords.release(appRecords, [id], creatorOf, selfId, nowNat64());
		forgetCanister<system>(id);
		settleIcons();
		appRecordsChanged<system>();
	};

	/// Forget a canister that no longer exists. What signed in through it falls back to its own list, and reads its
	/// `ii-derivation-origin` again at its next pass.
	func forgetCanister<system>(id : Principal) {
		let bundleOf = Bundles.of(bundles, id);
		Bundles.forget(bundles, id);
		bundleChanges += 1;
		forgetAppConfig(id);
		switch (bundleOf) {
			case (?b) queueBundleConfig<system>([b.name]);
			case null ();
		};
		// Its own link first: dropping it leaves a wait on that list, which counts below.
		dropClaim<system>(id);
		// Another list still naming one of its domains would let that name sign in wherever it goes next: the gone canister stays in
		// the registry, its `current` false, so a release waits, until no list holds the names (a protected list's also pin them).
		let names = Array.concat<Text>(
			Option.get(Map.get(goneButPinned, Principal.compare, id), []),
			CanisterRegistry.domainNamesOf(canisterRegistry, id)
		);
		let holding = listsHolding(id, names);
		let waiting = Option.get(Map.get(loginReleases, Principal.compare, id), []);
		if (holding.size() > 0 or waiting.size() > 0) {
			Map.add(goneButPinned, Principal.compare, id, names);
			queueDomainFiles<system>(Array.concat(holding, waiting));
		} else {
			ignore CanisterRegistry.remove(canisterRegistry, id);
			Map.remove(goneButPinned, Principal.compare, id);
		};
		Map.remove(domainFileSyncs, Principal.compare, id);
		DomainFiles.forget(domainFileRecords, id);
		Set.remove(signInCanisters, Principal.compare, id);
		for ((m, held) in Iter.toArray(Map.entries(loginReleases)).values()) {
			if (Array.any<Principal>(held, func(p) = p == id)) Map.add(loginReleases, Principal.compare, m, Array.filter<Principal>(held, func(p) = p != id));
		};
		let claimants = claimantsOf(id);
		for (m in claimants.values()) {
			Map.remove(loginClaims, Principal.compare, m);
			readAgain(m);
		};
		queueDomainFiles<system>(claimants);
	};

	/// A gone canister leaves the registry once no list holds its names and none it signed in through still may.
	func releaseGone(id : Principal, names : [Text]) {
		if (listsHolding(id, names).size() > 0) return;
		if (Option.get(Map.get(loginReleases, Principal.compare, id), []).size() > 0) return;
		ignore CanisterRegistry.remove(canisterRegistry, id);
		Map.remove(goneButPinned, Principal.compare, id);
		Map.remove(loginReleases, Principal.compare, id);
	};

	/// One canister at a time, in the order queued, until the queue is empty: a canister queued again waits at the back.
	func drainDomainFiles<system>() : async* () {
		label drain loop {
			let ?id = Queue.popFront(domainFileQueue) else return;
			Set.remove(domainFileQueued, Principal.compare, id);
			// Joined a bundle since it was queued, or left one and waits for its
			// last config: its files are not the operator's to write now.
			if (Bundles.of(bundles, id) != null or leaving(id) or appConfigEligible(id)) continue drain;
			let forced = Set.contains(domainFileForced, Principal.compare, id);
			Set.remove(domainFileForced, Principal.compare, id);
			if (not CanisterRegistry.contains(canisterRegistry, id)) continue drain;
			switch (Map.get(goneButPinned, Principal.compare, id)) {
				case (?names) {
					releaseGone(id, names);
					continue drain;
				};
				case null ();
			};
			let s = domainFileSync(id);
			let claimants = claimantsOf(id);
			if (protectedApi.contains(protectedCanisters, id)) {
				s.status := #governed;
				s.checkedAt := ?Time.now();
				for (m in claimants.values()) setClaimState(m, id, #governed);
				continue drain;
			};
			// An app still waiting for this canister's answer, or told it was governed, is read for whatever the state hash says.
			let unsettled = Array.any<Principal>(
				claimants,
				func(m) = switch (Map.get(loginClaims, Principal.compare, m)) {
					case (?{ state = #pending or #governed }) true;
					case _ false;
				}
			);
			if (unsettled) readAgain(id);
			// Only an app with domains has any to add to another canister's list.
			let hasDomains = CanisterRegistry.domainNamesOf(canisterRegistry, id).size() > 0;
			if (not hasDomains) dropClaim<system>(id);
			domainFileWriting := ?id;
			if (forced) Map.add(domainFileForcedAt, Principal.compare, id, Time.now());
			let names = CanisterRegistry.domainNamesOf(canisterRegistry, id);
			let base = domainsApi.list(baseDomains);
			let listBefore = listOf(id);
			let eligibleBefore = Map.get(listEligible, Principal.compare, id);
			let bundlesBefore = bundleChanges;
			let statusBefore = s.status;
			let result = await* DomainFiles.sync(
				id,
				selfId,
				proxyLocks,
				s,
				domainFileRecords,
				{
					readDerivation = hasDomains;
					claimants;
					confirmed = confirmedOf(id);
					consents = func(m) = Bundles.signInFor(bundles, m) == ?id;
					wants = domainFileWants(id);
					legacy = func(kind) {
						let atUpgrade = Option.get(Map.get(domainsAtUpgrade, Principal.compare, id), names);
						let bodies = List.empty<Text>();
						for (domainsThen in [names, atUpgrade].values()) {
							switch (DomainFiles.legacyBody(kind, domainsThen, id, base)) {
								case (?body) List.add(bodies, body);
								case null ();
							};
						};
						List.toArray(bodies);
					};
					fetchHosts = fetchHosts();
					addressHosts = addressHosts();
					joinedControllers = func() = logActivity(#controllerJoined, ?id, null, "to write its files");
				}
			);
			endDomainFilePass();
			if (result.written.size() > 0) logActivity(#filesWritten, ?id, null, ActivityLog.listOf(result.written));
			// A failure the sweep meets again at every pass is logged once.
			switch (s.status) {
				case (#failed(message)) if (s.status != statusBefore) logActivity(#filesWritten, ?id, null, "failed (" # message # ")");
				case _ ();
			};
			if (result.outcome == #gone) {
				canisterGone<system>(id);
				continue drain;
			};
			// Joined a bundle while this pass was out: the bundle's config is
			// what it holds now. What the pass wrote or claimed is stale, so
			// its claim goes and the config is sent again, unconditionally.
			switch (Bundles.of(bundles, id)) {
				case (?b) {
					dropClaim<system>(id);
					Map.remove(bundleConfigSent, Text.compare, b.name);
					Set.add(bundleConfigForced, Text.compare, b.name);
					queueBundleConfig<system>([b.name]);
					continue drain;
				};
				case null ();
			};
			// Left a bundle while this pass was out: what it read is stale, and
			// the leaver's files are written again once its last config lands.
			if (leaving(id)) continue drain;
			// A bundle changed while this pass was out: what it wrote may hold
			// origins of a canister that has left the bundle since.
			if (bundleChanges != bundlesBefore) {
				readAgain(id);
				queueDomainFiles<system>([id]);
			};
			switch (result.consented) {
				case (?taken) {
					for (m in claimants.values()) {
						let took = Array.any<Principal>(taken, func(t) = t == m);
						// A list that took the app and no longer does may still hold its domains until its write lands.
						switch (Map.get(loginClaims, Principal.compare, m)) {
							case (?c) if (not took and c.canister == id) holdRelease(m, c);
							case _ ();
						};
						setClaimState(m, id, if took #confirmed else #notListed);
					};
					// Links found through lists follow the lists, so a list that changed reads again the apps with domains it names now
					// or named before, unless their own file says where they sign in: one linked nowhere, through another list, or
					// through this one. A list read unchanged moves nothing, so two apps can never keep requeuing each other.
					let listAfter = listOf(id);
					let eligibleNow = readsAppsFromList(id);
					Map.add(listEligible, Principal.compare, id, eligibleNow);
					if (listBefore != listAfter or eligibleBefore != ?eligibleNow) {
						let relink = Array.filter<Principal>(
							CanisterRegistry.ids(canisterRegistry),
							func(m) {
								if (m == id or CanisterRegistry.domainNamesOf(canisterRegistry, m).size() == 0) return false;
								if (not (DomainFiles.namesCanister(Option.get(listBefore, []), m, addressHosts()) or listNames(id, m))) return false;
								switch (Map.get(loginClaims, Principal.compare, m)) {
									case (?{ via = #file }) false;
									case _ true;
								};
							}
						);
						for (m in relink.values()) readAgain(m);
						queueDomainFiles<system>(relink);
					};
				};
				case null ();
			};
			if (s.status == #governed) for (m in claimants.values()) setClaimState(m, id, #governed);
			settleReleases(id);
			// A gone canister waits on lists only: once they dropped its names and its own waits settled, it can go.
			for ((gone, names) in Iter.toArray(Map.entries(goneButPinned)).values()) releaseGone(gone, names);
			switch (result.derivation) {
				case (?d) await* applyDerivation<system>(id, d);
				case null ();
			};
		};
	};

	func endDomainFilePass() {
		let ?id = domainFileWriting else return;
		domainFileWriting := null;
		domainFilePassesEnded += 1;
		Map.add(domainFilePassEnded, Principal.compare, id, domainFilePassesEnded);
	};

	// --- all-in-one node config ------------------------------------------
	//
	// What an all-in-one node needs to run its `ic-gateway` and terminate TLS
	// for the engine: the base domains it serves, a DNS provider API (used
	// for the ACME dns-01 challenge), and an ACME account.
	//
	// Writes are platform-admin-or-engine-owner throughout. Reads are split
	// by FIELD, not just by method:
	//   * any ACL member, and the engine's own nodes — base domains, the DNS
	//     API URLs, and the ACME `id` + `directory`;
	//   * the engine's own nodes ONLY — the DNS API key and `key_pkcs8`,
	//     via the two `getHttpGateway*` endpoints.
	// So an ACL member — even the engine owner — can see WHICH provider and
	// account are configured but never the credentials. Those are written
	// blind and read only by the machines that use them.
	//
	// All reads are queries: a node gets a cheap, non-replicated read.
	// (Motoko also emits an update entry point for a query function, so an
	// inter-canister caller could reach these later if a proxy is added.)

	/// Add a base domain — a zone the engine serves. Idempotent.
	public shared ({ caller }) func addBaseDomain(args : Types.BaseDomainArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdminOrEngineOwner(members, caller)) {
			return #err(#Unauthorized);
		};
		switch (args.domain) {
			case (?domain) {
				if (domain == "") return #err(#BadRequest("domain must not be empty"));
				ignore domainsApi.add(baseDomains, domain);
				// The manifest's app URLs depend on `allInOne()`.
				certifyHttp();
				#ok(());
			};
			case null #err(#BadRequest("domain is required"));
		};
	};

	/// Remove a base domain. Idempotent.
	public shared ({ caller }) func removeBaseDomain(args : Types.BaseDomainArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdminOrEngineOwner(members, caller)) {
			return #err(#Unauthorized);
		};
		switch (args.domain) {
			case (?domain) {
				if (domain == "") return #err(#BadRequest("domain must not be empty"));
				ignore domainsApi.remove(baseDomains, domain);
				certifyHttp();
				#ok(());
			};
			case null #err(#BadRequest("domain is required"));
		};
	};

	/// The zones the engine serves. Readable by any ACL member and by the
	/// engine's own nodes.
	public shared query ({ caller }) func listBaseDomains() : async Types.Result<Types.ListBaseDomainsResult> {
		if (not isMemberOrNode(caller)) return #err(#Unauthorized);
		#ok({ base_domains = ?domainsApi.list(baseDomains) });
	};

	/// Set the DNS provider endpoints and API key. One key, many endpoints:
	/// the credential authenticates against the DNS *service*, so an engine
	/// holds one secret and a list of addresses that accept it.
	///
	/// `urls` REPLACES the stored list — it is the whole desired set, not an
	/// addition.
	///
	/// **Omitting `key` keeps the existing one**, and generates one only when
	/// there is none yet — 20 characters from `raw_rand` (see
	/// `DnsApi.keyFromEntropy`). That split is what makes the endpoint list
	/// editable: re-pointing an engine at new addresses must not rotate the
	/// secret out from under a node midway through a renewal. First write
	/// mints, later writes carry it forward. Pass an explicit `key` to adopt
	/// a credential issued elsewhere, or to rotate on purpose. An explicitly
	/// EMPTY key is still a bad request — that is a mistake, not a request to
	/// generate.
	///
	/// Note a generated key is not returned: the caller here is an admin or
	/// owner, and neither may read the key (only the engine's own nodes may).
	/// Generating is therefore write-only by design — the point is that no
	/// human ever needs to see it.
	public shared ({ caller }) func setDnsApi(args : Types.SetDnsApiArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdminOrEngineOwner(members, caller)) {
			return #err(#Unauthorized);
		};
		let urls = switch (args.urls) {
			case null return #err(#BadRequest("urls is required"));
			case (?urls) urls;
		};
		// The ACL check above is before the `await` below, so an unauthorized
		// caller never reaches the entropy call. Two concurrent setters can
		// interleave across it; the later write simply wins, which is the
		// same outcome as two sequential calls.
		let key = switch (args.key, dnsApiApi.key(dnsApi)) {
			case (?key, _) key;
			case (null, ?existing) existing;
			case (null, null) switch (await Management.rawRand()) {
				case (#err e) return #err(e);
				case (#ok entropy) switch (dnsApiApi.keyFromEntropy(entropy)) {
					case (#err msg) return #err(#Internal("could not generate an API key: " # msg));
					case (#ok generated) generated;
				};
			};
		};
		switch (dnsApiApi.make(urls, key)) {
			case (#err msg) #err(#BadRequest(msg));
			case (#ok config) { dnsApi := ?config; #ok(()) };
		};
	};

	/// The DNS provider endpoints — no credential. Readable by any ACL member
	/// and by the engine's own nodes; the key is not.
	public shared query ({ caller }) func getDnsApiUrls() : async Types.Result<Types.GetDnsApiUrlsResult> {
		if (not isMemberOrNode(caller)) return #err(#Unauthorized);
		#ok({ urls = dnsApiApi.urls(dnsApi) });
	};

	/// Set the ACME account the engine's nodes renew certificates with. All
	/// three fields are required — see `Acme.mo` on why `directory` is not
	/// optional here.
	public shared ({ caller }) func setAcmeAccount(args : Types.SetAcmeAccountArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdminOrEngineOwner(members, caller)) {
			return #err(#Unauthorized);
		};
		switch (args.id, args.key_pkcs8, args.directory) {
			case (?id, ?keyPkcs8, ?directory) {
				switch (acmeApi.make(id, keyPkcs8, directory)) {
					case (#err msg) #err(#BadRequest(msg));
					case (#ok account) { acmeAccount := ?account; #ok(()) };
				};
			};
			case (null, _, _) #err(#BadRequest("id is required"));
			case (_, null, _) #err(#BadRequest("key_pkcs8 is required"));
			case (_, _, null) #err(#BadRequest("directory is required"));
		};
	};

	/// The non-secret half of the ACME account. Readable by any ACL member
	/// and by the engine's own nodes; carries no key material.
	public shared query ({ caller }) func getAcmeAccountInfo() : async Types.Result<Types.GetAcmeAccountInfoResult> {
		if (not isMemberOrNode(caller)) return #err(#Unauthorized);
		switch (acmeAccount) {
			case null #ok({ id = null; directory = null });
			case (?account) #ok({ id = ?account.id; directory = ?account.directory });
		};
	};

	/// Everything the node's `ic-gateway` needs to serve the engine's DNS in
	/// one call: the base domains, the DNS provider URLs and their API key.
	///
	/// Readable by the engine's own nodes and by the **engine-canister**,
	/// which proxies the base domains + key onward to the DNS load balancer.
	/// Still NOT readable by ACL members — this carries the credential.
	public shared query ({ caller }) func getHttpGatewayConfig() : async Types.Result<Types.GetHttpGatewayConfigResult> {
		if (not (nodesApi.isNode(subnetNodes, caller) or isEngineCanister(caller))) {
			return #err(#Unauthorized);
		};
		#ok({
			base_domains = ?domainsApi.list(baseDomains);
			dns_api_urls = dnsApiApi.urls(dnsApi);
			dns_api_key = dnsApiApi.key(dnsApi);
		});
	};

	/// NODE ONLY. The full ACME account, `key_pkcs8` included, so the node's
	/// `ic-gateway` can build an `instant_acme::AccountCredentials` from it
	/// directly.
	public shared query ({ caller }) func getHttpGatewayAcmeCredentials() : async Types.Result<Types.GetHttpGatewayAcmeCredentialsResult> {
		if (not nodesApi.isNode(subnetNodes, caller)) return #err(#Unauthorized);
		switch (acmeAccount) {
			case null #ok({ id = null; key_pkcs8 = null; directory = null });
			case (?account) #ok({
				id = ?account.id;
				key_pkcs8 = ?account.key_pkcs8;
				directory = ?account.directory;
			});
		};
	};

	/// Whether `caller` may see the non-secret node config: any ACL member,
	/// or one of the engine's own subnet nodes.
	func isMemberOrNode(caller : Principal) : Bool {
		acl.isMember(members, caller) or nodesApi.isNode(subnetNodes, caller);
	};

	/// Whether `caller` is the recorded engine-canister — the one non-ACL,
	/// non-node principal trusted to read `getHttpGatewayConfig` (to proxy the
	/// base domains + DNS API key to the DNS load balancer) and to relay
	/// `enrollDeveloperFromRegistry`. `false` until `engineCanister` is
	/// recorded, so the trust edge is closed by default.
	func isEngineCanister(caller : Principal) : Bool {
		switch (engineCanister) {
			case null false;
			case (?id) id == caller;
		};
	};

	/// Record the engine-canister principal. Platform admin only (the
	/// backend is one). Exists to backfill operators installed before
	/// `InitArgs.engine_canister` — a fresh install seeds it from init args.
	/// Idempotent: it overwrites.
	public shared ({ caller }) func setEngineCanister(args : Types.SetEngineCanisterArgs) : async Types.Result<()> {
		// Platform admin ONLY, not the engine owner: this is a platform-level
		// trust edge, and an owner pointing it at a principal of their
		// choosing would hand that principal their DNS API key.
		if (not acl.isPlatformAdmin(members, caller)) {
			return #err(#Unauthorized);
		};
		switch (args.engine_canister) {
			case (?p) {
				engineCanister := ?p;
				// A backfilled operator reports now, not at the next hour.
				armMembersReport<system>();
				#ok(());
			};
			case null #err(#BadRequest("engine_canister is required"));
		};
	};

	/// The recorded engine-canister principal, the engine the members are
	/// reported under and how the last report went. ACL members only — none
	/// of it is secret, but there is no reason to publish the trust edge.
	public shared query ({ caller }) func getEngineCanister() : async Types.Result<Types.GetEngineCanisterResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		#ok({
			engine_canister = engineCanister;
			engine_id = engineId;
			members_reported_at = memberReports.reportedAt;
			members_report_error = memberReports.lastError;
		});
	};

	// --- member reports -------------------------------------------------
	//
	// The whole member list goes to the engine canister's `reportMembers`
	// after every roster change, once after every install or upgrade, and
	// hourly (see `MemberReports.mo`). Calls are bounded-wait and carry no
	// cycles: the engine canister is off this CloudEngine subnet.

	/// Arm a member report when `result` is a roster change that went
	/// through, and hand `result` back.
	func afterRosterChange<system>(result : Types.Result<()>) : Types.Result<()> {
		switch (result) {
			case (#ok(())) armMembersReport<system>();
			case (#err(_)) ();
		};
		result;
	};

	/// Report the members in a timer of its own, so the call that arms it
	/// stands whatever becomes of the report.
	func armMembersReport<system>() {
		if (MemberReports.arm(memberReports)) {
			ignore Timer.setTimer<system>(
				#nanoseconds(0),
				func() : async () {
					MemberReports.start(memberReports);
					await reportMembers();
				}
			);
		};
	};

	/// Send the whole member list to the engine canister. Never traps on a
	/// failure: it records why, and the hourly report tries again.
	func reportMembers() : async () {
		let canisterId = switch (engineCanister) {
			case (?id) id;
			case null return reportFailed("no engine canister recorded (setEngineCanister)");
		};
		let id = switch (engineId) {
			case (?id) id;
			case null switch (await* resolveEngineId(canisterId)) {
				case (#ok(id)) id;
				case (#err(reason)) return reportFailed(reason);
			};
		};
		// Read after any await above, so a report carries the roster as it is
		// when sent: of two reports, the later one sent is the newer roster.
		let report = {
			engine_id = id;
			members = MemberReports.principals(acl.members(members));
		};
		try {
			switch (await (with timeout = EngineCanister.CALL_TIMEOUT_SECONDS) EngineCanister.at(canisterId).reportMembers(report)) {
				case (#ok) MemberReports.succeeded(memberReports, Time.now());
				case (#err(e)) reportFailed("the engine canister refused the report for engine " # id # ": " # EngineCanister.errorText(e));
			};
		} catch (e) {
			reportFailed("the engine canister did not take the report: " # Error.message(e));
		};
	};

	/// Learn the engine from the engine canister, for an operator whose
	/// install did not name it: the engine on this operator's subnet, kept
	/// only if it records this canister as its operator. The engine canister
	/// answers its engine's subnet admins, which an operator it installed is.
	func resolveEngineId(canisterId : Principal) : async* { #ok : Text; #err : Text } {
		let subnetId = Prim.canisterSubnet();
		try {
			let answer = await (with timeout = EngineCanister.CALL_TIMEOUT_SECONDS) EngineCanister.at(canisterId).getEngineBySubnet(subnetId);
			switch (EngineCanister.engineIdOf(answer, subnetId, selfId)) {
				case (#ok(id)) {
					engineId := ?id;
					certifyHttp(); // `/` now links to the engine's page
					#ok(id);
				};
				case (#err(reason)) #err(reason);
			};
		} catch (e) {
			#err("the engine canister did not name this subnet's engine: " # Error.message(e));
		};
	};

	func reportFailed(reason : Text) {
		MemberReports.failed(memberReports, reason);
		Debug.print("member report: " # reason);
	};

	// --- IIG registration -----------------------------------------------
	//
	// A recurring timer, armed while the engine is unregistered and an IIG
	// canister is known, attempts with back-off and cancels itself on success
	// (see `Iig.mo`).

	/// Platform admin only, like `setEngineCanister`: it decides where the
	/// engine gets an account. Another canister than the one registered with
	/// makes the operator register again.
	public shared ({ caller }) func setIigCanister(args : Types.SetIigCanisterArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdmin(members, caller)) {
			return #err(#Unauthorized);
		};
		switch (args.iig_canister) {
			case null #err(#BadRequest("iig_canister is required"));
			case (?p) {
				if (iigCanister != ?p) {
					iigCanister := ?p;
					Iig.reset(iigProgress);
				};
				armIigRegistration<system>();
				#ok(());
			};
		};
	};

	public shared query ({ caller }) func getIigRegistration() : async Types.Result<Types.GetIigRegistrationResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let registration = if (Iig.isRegisteredWith(iigRegistration, iigCanister)) iigRegistration else null;
		#ok({
			iig_canister = iigCanister;
			api_key_hint = switch (iigApiKey) { case (?k) ?Iig.apiKeyHint(k); case null null };
			account_id = switch (registration) { case (?r) ?r.accountId; case null null };
			registered_at = switch (registration) { case (?r) ?r.registeredAt; case null null };
			attempts = ?iigProgress.attempts;
			last_attempt_at = iigProgress.lastAttemptAt;
			last_error = iigProgress.lastError;
			next_attempt_at = if (iigTimer == null) null else ?iigProgress.nextAttemptAt;
		});
	};

	func armIigRegistration<system>() {
		if (iigTimer != null) return;
		if (iigCanister == null or Iig.isRegisteredWith(iigRegistration, iigCanister)) return;
		iigTimer := ?Timer.recurringTimer<system>(#nanoseconds(Iig.TICK_NS), iigTick);
	};

	func disarmIigRegistration() {
		switch (iigTimer) {
			case (?id) { Timer.cancelTimer(id); iigTimer := null };
			case null ();
		};
	};

	func iigTick() : async () {
		let iigId = switch (iigCanister) {
			case null { disarmIigRegistration(); return };
			case (?id) id;
		};
		if (Iig.isRegisteredWith(iigRegistration, iigCanister)) {
			disarmIigRegistration();
			return;
		};
		if (Iig.busy(iigProgress) or Time.now() < iigProgress.nextAttemptAt) return;
		iigProgress.inFlight := true;
		Iig.recordAttempt(iigProgress);
		// Stored before it is sent, so a retry after a lost reply sends the key
		// IIG may already hold.
		let apiKey = switch (iigApiKey) {
			case (?k) k;
			case null {
				switch (await mintIigApiKey()) {
					case (#ok(k)) { iigApiKey := ?k; k };
					case (#err(reason)) {
						iigProgress.inFlight := false;
						Iig.recordFailure(iigProgress, reason);
						return;
					};
				};
			};
		};
		let subnetId = Prim.canisterSubnet();
		// The operator owns the account, not the engine owner: IIG lets its
		// owner read and rotate the key, and the engine owner's opencloud.org
		// principal can call IIG directly.
		var outcome = await Iig.register(iigId, { engineOwner = selfId; subnetId; apiKey });
		// An existing account keeps its key, which may be older than ours (an
		// IIG canister switched away from and back to), so push ours.
		switch (outcome) {
			case (#accepted({ status })) if (status == Iig.STATUS_ALREADY_REGISTERED and iigCanister == ?iigId) {
				outcome := switch (await Iig.setKey(iigId, { subnetId; apiKey })) {
					case (#accepted(_)) outcome;
					case (#refused(reason)) #refused("the account exists but its key could not be updated: " # reason);
					case (#unknown(reason)) #unknown("the account exists but its key update got no answer: " # reason);
				};
			};
			case _ ();
		};
		iigProgress.inFlight := false;
		// Repointed meanwhile: the outcome is the old canister's, so neither its
		// success nor its back-off may stick to the new one.
		if (iigCanister != ?iigId) return;
		switch (outcome) {
			case (#accepted({ accountId })) {
				iigRegistration := ?{ iigCanister = iigId; accountId; registeredAt = Time.now() };
				Iig.recordSuccess(iigProgress);
				disarmIigRegistration();
			};
			// A retry also settles an unknown outcome: `already_registered`,
			// then the key again.
			case (#refused(reason) or #unknown(reason)) Iig.recordFailure(iigProgress, reason);
		};
	};

	func mintIigApiKey() : async { #ok : Text; #err : Text } {
		switch (await Management.rawRand()) {
			case (#ok(entropy)) Iig.apiKeyFromEntropy(entropy);
			case (#err(#Internal(message))) #err("raw_rand failed: " # message);
			case (#err(_)) #err("raw_rand failed");
		};
	};

	// --- IIG API key ----------------------------------------------------------
	//
	// `#ManageInference` (engine owner, engine admin, platform admin). Once the
	// engine is registered a new key goes to IIG first and is stored only if
	// IIG accepts it; a lost answer keeps the new key and registers again,
	// which sends it until IIG confirms it. Before registration the key is just
	// stored, and the registration sends it.

	public shared ({ caller }) func rotateIigApiKey() : async Types.Result<()> {
		if (not acl.hasPermission(members, caller, #ManageInference)) {
			return #err(#Unauthorized);
		};
		if (Iig.busy(iigProgress)) return #err(iigBusyError());
		iigProgress.keyChangeInFlight := true;
		switch (await mintIigApiKey()) {
			case (#ok(key)) await changeIigApiKey<system>(key);
			case (#err(reason)) {
				iigProgress.keyChangeInFlight := false;
				#err(#Internal(reason));
			};
		};
	};

	/// E.g. a key rotated on IIG's side, brought back by the owner.
	public shared ({ caller }) func setIigApiKey(args : Types.SetIigApiKeyArgs) : async Types.Result<()> {
		if (not acl.hasPermission(members, caller, #ManageInference)) {
			return #err(#Unauthorized);
		};
		let key = switch (args.api_key) {
			case null return #err(#BadRequest("api_key is required"));
			case (?k) k;
		};
		if (not Iig.isValidApiKey(key)) {
			return #err(#BadRequest("api_key must be sk-iig-v1- followed by 32 base64url characters, or iig_sk_ followed by 48 lowercase hex characters"));
		};
		if (Iig.busy(iigProgress)) return #err(iigBusyError());
		iigProgress.keyChangeInFlight := true;
		await changeIigApiKey<system>(key);
	};

	/// Not for the engine's canisters: one holding the key could go on calling
	/// IIG after the owner turned it off.
	public shared query ({ caller }) func getIigApiKey() : async Types.Result<Types.GetIigApiKeyResult> {
		if (not acl.hasPermission(members, caller, #ManageInference)) {
			return #err(#Unauthorized);
		};
		#ok({ api_key = iigApiKey });
	};

	func iigBusyError() : Types.Error = #BadRequest("an IIG call is in progress; retry shortly");

	/// The caller has set `keyChangeInFlight`; this clears it on every path.
	/// `iigRegistration` means "that IIG canister holds our key", so a key it
	/// may not hold drops the registration, and registering again brings IIG
	/// to the key (`already_registered`, then `setKey`).
	func changeIigApiKey<system>(key : Text) : async Types.Result<()> {
		let target = if (Iig.isRegisteredWith(iigRegistration, iigCanister)) iigCanister else null;
		let iigId = switch (target) {
			case null {
				// A registration with another IIG canister holds the old key.
				iigApiKey := ?key;
				iigRegistration := null;
				iigProgress.keyChangeInFlight := false;
				return #ok(());
			};
			case (?id) id;
		};
		let outcome = await Iig.setKey(iigId, { subnetId = Prim.canisterSubnet(); apiKey = key });
		iigProgress.keyChangeInFlight := false;
		switch (outcome) {
			case (#refused(reason)) #err(#Internal("IIG did not accept the key: " # reason));
			case (#unknown(reason)) {
				// IIG holds the old key or the new one: keep the new one.
				iigApiKey := ?key;
				iigRegistration := null;
				Iig.reset(iigProgress);
				armIigRegistration<system>();
				#err(#Internal("IIG's answer did not arrive, so the operator keeps the new key and sends it again until IIG confirms it (" # reason # ")"));
			};
			case (#accepted(_)) {
				// Stored even if repointed meanwhile: the old canister holds this
				// key now, and the new one gets it on registration.
				iigApiKey := ?key;
				#ok(());
			};
		};
	};

	// --- IIG claim ------------------------------------------------------------
	//
	// The operator keeps IIG's last answer (`iigClaim`), so members read the
	// claim with a query. An answer that lands after the engine left the
	// account it asked about is dropped (`iigRegistrationChangedError`), and
	// so is one that lands after a later call's (`recordIigClaim`).

	/// The engine owner only: whoever opens the link gets the account.
	public shared ({ caller }) func createIigClaim() : async Types.Result<Types.CreateIigClaimResult> {
		if (acl.principalWithRole(members, #EngineOwner) != ?caller) return #err(#Unauthorized);
		let ?(iigId, accountId) = iigAccount() else return #err(noIigAccountError());
		let call = nextIigClaimCall();
		iigLinkCall := call;
		let outcome = await Iig.createClaim(iigId, Prim.canisterSubnet());
		if (iigAccount() != ?(iigId, accountId)) return #err(iigRegistrationChangedError());
		switch (outcome) {
			case (#created(link)) {
				if (iigLinkCall != call) return #err(#BadRequest("a newer claim link replaced this one"));
				recordIigClaim({
					iigCanister = iigId;
					accountId;
					claimedAt = null;
					checkedAt = Time.now();
					call;
				});
				#ok({ url = ?link.url; expires_at = ?link.expiresAt });
			};
			case (#refused(status)) {
				if (status != Iig.STATUS_ALREADY_CLAIMED) {
					return #err(#Internal("IIG did not create a claim link: " # status));
				};
				// The copy may still say unclaimed.
				ignore await* checkIigClaim(iigId, accountId);
				#err(#BadRequest("the engine's IIG account is already claimed"));
			};
			case (#unknown(reason)) #err(#Internal(reason # "; try again, a new link replaces it"));
		};
	};

	/// Any engine member. All null until the operator has asked IIG about the
	/// current account since its last install or upgrade.
	public shared query ({ caller }) func getIigClaim() : async Types.Result<Types.GetIigClaimResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		#ok(iigClaimView());
	};

	/// Any engine member: asks IIG now.
	public shared ({ caller }) func refreshIigClaim() : async Types.Result<Types.GetIigClaimResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let ?(iigId, accountId) = iigAccount() else return #err(noIigAccountError());
		await* checkIigClaim(iigId, accountId);
	};

	/// The IIG canister and account the engine is registered with now.
	func iigAccount() : ?(Principal, Text) {
		let ?r = iigRegistration else return null;
		if (Iig.isRegisteredWith(iigRegistration, iigCanister)) ?(r.iigCanister, r.accountId) else null;
	};

	func noIigAccountError() : Types.Error = #BadRequest("the engine has no IIG account yet");

	func iigRegistrationChangedError() : Types.Error = #BadRequest("the engine's IIG registration changed while IIG answered; retry shortly");

	func checkIigClaim(iigId : Principal, accountId : Text) : async* Types.Result<Types.GetIigClaimResult> {
		let call = nextIigClaimCall();
		let outcome = await Iig.claimStatus(iigId, Prim.canisterSubnet());
		if (iigAccount() != ?(iigId, accountId)) return #err(iigRegistrationChangedError());
		switch (outcome) {
			case (#checked({ claimedAt })) {
				recordIigClaim({ iigCanister = iigId; accountId; claimedAt; checkedAt = Time.now(); call });
				#ok(iigClaimView());
			};
			case (#refused(reason) or #unknown(reason)) #err(#Internal("IIG did not say whether the account is claimed: " # reason));
		};
	};

	func nextIigClaimCall() : Nat {
		iigClaimCalls += 1;
		iigClaimCalls;
	};

	/// An answer to an earlier call than the kept one's is older news.
	func recordIigClaim(copy : Iig.ClaimCopy) {
		let ?kept = iigClaim else { iigClaim := ?copy; return };
		if (kept.call < copy.call) iigClaim := ?copy;
	};

	func iigClaimView() : Types.GetIigClaimResult {
		let none : Types.GetIigClaimResult = { claimed = null; claimed_at = null; checked_at = null };
		let ?c = iigClaim else return none;
		if (iigAccount() != ?(c.iigCanister, c.accountId)) return none;
		{ claimed = ?Option.isSome(c.claimedAt); claimed_at = c.claimedAt; checked_at = ?c.checkedAt };
	};

	// --- IIG account ----------------------------------------------------------

	/// ManageInference, like `getCaffeineAccount`: the balance, the spend and the last calls.
	public shared ({ caller }) func getIigAccount() : async Types.Result<Types.HttpReply> {
		if (not acl.hasPermission(members, caller, #ManageInference)) return #err(#Unauthorized);
		let ?key = providerInferenceKey(Inference.IIG) else return #err(noIigAccountError());
		let ?provider = Inference.get(inferenceProviders, Inference.IIG) else {
			return #err(#BadRequest("iig is not an inference provider of this engine"));
		};
		try {
			let reply = await Inference.outcall(Iig.accountRequest(provider.baseUrl, key));
			#ok({ status = ?reply.status; body = ?reply.body });
		} catch (e) {
			#err(#Internal("the outcall to iig failed: " # Error.message(e)));
		};
	};

	// --- inference ------------------------------------------------------------
	//
	// `inference_request` serves canisters on this engine only (see
	// `Inference.mo`, `EngineCallers.mo`).

	/// IIG's key is the engine's IIG account key, once IIG has accepted it.
	/// Every other provider's is the inference key the platform admin stored.
	func providerInferenceKey(id : Text) : ?Text {
		if (id == Inference.IIG) {
			if (Iig.isRegisteredWith(iigRegistration, iigCanister)) iigApiKey else null;
		} else Inference.getKeys(inferenceProviderKeys, id).inferenceKey;
	};

	/// The key, and the calling canister as the provider's usage tag.
	func inferenceHeaders(id : Text, caller : Principal, key : Text) : [Inference.HttpHeader] {
		let auth = { name = "Authorization"; value = "Bearer " # key };
		let tagsHeader = if (id == Inference.IIG) ?Iig.TAGS_HEADER else if (id == Caffeine.PROVIDER) ?Caffeine.TAGS_HEADER else null;
		switch (tagsHeader) {
			case (?name) [auth, { name; value = "canister=" # Principal.toText(caller) }];
			case null [auth];
		};
	};

	/// Platform admin only: it decides where the engine's keys go.
	public shared ({ caller }) func setInferenceProviders(args : Types.SetInferenceProvidersArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdmin(members, caller)) {
			return #err(#Unauthorized);
		};
		let ?configs = args.providers else return #err(#BadRequest("providers is required"));
		switch (Inference.configure(inferenceProviders, configs)) {
			case (#ok) #ok(());
			case (#err(message)) #err(#BadRequest(message));
		};
	};

	/// Public: no key or account, and the engine's canisters read it to pick a
	/// provider.
	public query func listInferenceProviders() : async Types.ListInferenceProvidersResult {
		{ providers = ?Inference.list(inferenceProviders, func(id) = providerInferenceKey(id) != null) };
	};

	/// One provider is on at a time: on turns every other provider off, and
	/// off leaves none on (`Inference.setEnabled`).
	public shared ({ caller }) func setInferenceProviderEnabled(args : Types.SetInferenceProviderEnabledArgs) : async Types.Result<()> {
		if (not acl.hasPermission(members, caller, #ManageInference)) {
			return #err(#Unauthorized);
		};
		let ?id = args.provider else return #err(#BadRequest("provider is required"));
		let ?enabled = args.enabled else return #err(#BadRequest("enabled is required"));
		if (Inference.setEnabled(inferenceProviders, id, enabled)) #ok(()) else #err(#NotFound);
	};

	/// Platform admin only: the backend gets the keys from the provider. Kept
	/// for any valid id, since the keys can arrive before the provider is
	/// listed.
	public shared ({ caller }) func setInferenceProviderKeys(args : Types.SetInferenceProviderKeysArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdmin(members, caller)) {
			return #err(#Unauthorized);
		};
		let ?id = args.provider else return #err(#BadRequest("provider is required"));
		// A renewal's late reply would bring back a key cleared here.
		if (id == Caffeine.PROVIDER and caffeineKeyRenewing) {
			return #err(#BadRequest("a key renewal is running"));
		};
		let keyBefore = Inference.getKeys(inferenceProviderKeys, id).inferenceKey;
		switch (Inference.setKeys(inferenceProviderKeys, id, args.inference_key, args.account_key)) {
			case (#ok) {
				// A new key has had no refusal yet.
				if (id == Caffeine.PROVIDER and Inference.getKeys(inferenceProviderKeys, id).inferenceKey != keyBefore) {
					caffeineInferenceKeyRefused := false;
				};
				armCaffeineKey<system>();
				#ok(());
			};
			case (#err(message)) #err(#BadRequest(message));
		};
	};

	/// Platform admin only. The account key in full, for the backend to manage
	/// the provider account; the inference key only as a hint, since the operator is
	/// the one that sends it.
	public shared query ({ caller }) func getInferenceProviderKeys(args : Types.GetInferenceProviderKeysArgs) : async Types.Result<Types.InferenceProviderKeys> {
		if (not acl.isPlatformAdmin(members, caller)) {
			return #err(#Unauthorized);
		};
		let ?id = args.provider else return #err(#BadRequest("provider is required"));
		let keys = Inference.getKeys(inferenceProviderKeys, id);
		#ok({
			inference_key_hint = Option.map(keys.inferenceKey, Inference.keyHint);
			account_key = keys.accountKey;
		});
	};

	/// Send `path` under the provider's base URL with the provider's key,
	/// replacing any `Authorization` the caller sent. The provider is the one
	/// named, or the one that is on when the caller names none, so a canister
	/// need not know which provider the engine uses. A JSON body without a
	/// `model` gets the provider's default model (`Inference.withModel`).
	/// Non-replicated, so the provider runs and bills it once; replicas could
	/// not agree on an LLM answer anyway. The answer comes back as the provider
	/// gave it, with the provider's id.
	public shared ({ caller }) func inference_request(args : Inference.RequestArgs) : async Types.Result<Inference.Response> {
		switch (await EngineCallers.verify(engineCallers, caller, Prim.canisterSubnet())) {
			case (#sameEngine) ();
			case (#other) return #err(#Unauthorized);
			case (#unknown(message)) return #err(#Internal("could not verify the caller: " # message));
		};
		let (id, provider) = switch (args.provider) {
			case (?id) {
				let ?provider = Inference.get(inferenceProviders, id) else return #err(#NotFound);
				if (not provider.enabled) return #err(#BadRequest("inference provider " # id # " is off"));
				(id, provider);
			};
			case null {
				let ?on = Inference.enabledProvider(inferenceProviders) else return #err(#BadRequest("no inference provider is on"));
				on;
			};
		};
		let ?key = providerInferenceKey(id) else return #err(#BadRequest("inference provider " # id # " has no API key yet"));
		let ?path = args.path else return #err(#BadRequest("path is required"));
		if (not Inference.isValidPath(path)) {
			return #err(#BadRequest("path must start with / and hold only URL path and query characters: " # path));
		};
		let method = switch (args.method, args.body) {
			case (?m, _) m;
			case (null, ?_) #post;
			case (null, null) #get;
		};
		let headers = Inference.withHeaders(Option.get(args.headers, []), inferenceHeaders(id, caller, key));
		let body = Option.map(args.body, func(b : Blob) : Blob = Inference.withModel(b, provider.defaultModel));
		try {
			let reply = await Inference.outcall({
				url = provider.baseUrl # path;
				max_response_bytes = args.max_response_bytes;
				method;
				headers;
				body;
				is_replicated = ?false;
			});
			// A late answer to a key since replaced says nothing about the new one.
			if (id == Caffeine.PROVIDER and providerInferenceKey(id) == ?key) {
				caffeineInferenceKeyRefused := Caffeine.keyRefused(caffeineInferenceKeyRefused, reply.status);
			};
			#ok({ status = ?reply.status; headers = ?reply.headers; body = ?reply.body; provider = ?id });
		} catch (e) {
			#err(#Internal("the outcall to " # id # " failed: " # Error.message(e)));
		};
	};

	// --- the Caffeine account --------------------------------------------
	//
	// The console calls these signed by the user. The `cek_` stays here, and
	// Caffeine's answer goes back as it came, except on a key renewal (see
	// `Caffeine.mo` and the README, "Caffeine account").

	/// Platform admin only: it decides where the engine's account key goes.
	public shared ({ caller }) func setCaffeineAccountApi(args : Types.SetCaffeineAccountApiArgs) : async Types.Result<()> {
		if (not acl.isPlatformAdmin(members, caller)) {
			return #err(#Unauthorized);
		};
		let ?url = args.url else return #err(#BadRequest("url is required"));
		switch (Inference.normalizeBaseUrl(url)) {
			case (#ok(api)) {
				// A running renewal stores what the origin it asked answers.
				if (caffeineKeyRenewing and caffeineAccountApi != ?api) {
					return #err(#BadRequest("a key renewal is running"));
				};
				caffeineAccountApi := ?api;
				armCaffeineKey<system>();
				#ok(());
			};
			case (#err(message)) #err(#BadRequest(message));
		};
	};

	/// No message here holds a key: a reject comes from the IC, which never
	/// quotes the request's headers or the answer.
	func callCaffeineAccount(path : Text, body : ?Blob) : async* Types.Result<Inference.OutcallResult> {
		let ?accountKey = Inference.getKeys(inferenceProviderKeys, Caffeine.PROVIDER).accountKey else {
			return #err(#BadRequest("caffeine has no account key yet"));
		};
		let ?api = caffeineAccountApi else return #err(#BadRequest("caffeine has no account API yet"));
		try {
			#ok(await Inference.outcall(Caffeine.accountRequest(api, accountKey, path, body)));
		} catch (e) {
			#err(#Internal("the outcall to caffeine failed: " # Error.message(e)));
		};
	};

	public shared ({ caller }) func getCaffeineAccount() : async Types.Result<Types.CaffeineAccountReply> {
		if (not acl.hasPermission(members, caller, #ManageInference)) {
			return #err(#Unauthorized);
		};
		switch (await* callCaffeineAccount(Caffeine.ACCOUNT_PATH, null)) {
			case (#ok(reply)) #ok({
				status = ?reply.status;
				body = ?reply.body;
				inference_key_refused = ?caffeineInferenceKeyRefused;
			});
			case (#err(e)) #err(e);
		};
	};

	/// Mint a new `cic_` for this operator and store it. Caffeine's body stays
	/// here, on every status, so the key can never reach a caller.
	public shared ({ caller }) func renewCaffeineInferenceKey() : async Types.Result<Types.HttpReply> {
		if (not acl.hasPermission(members, caller, #ManageInference)) {
			return #err(#Unauthorized);
		};
		await* mintCaffeineKey();
	};

	/// The one path to a new `cic_`, for the renewal and the timer.
	func mintCaffeineKey() : async* Types.Result<Types.HttpReply> {
		if (caffeineKeyRenewing) return #err(#BadRequest("a key renewal is running"));
		caffeineKeyRenewing := true;
		try {
			let reply = switch (await* callCaffeineAccount(Caffeine.CANISTER_KEYS_PATH, ?Caffeine.canisterKeysBody(selfId))) {
				case (#ok(r)) r;
				case (#err(e)) return #err(e);
			};
			if (reply.status != 200) return #ok({ status = ?reply.status; body = null });
			let ?key = Caffeine.canisterKey(reply.body) else return #err(#Internal("caffeine answered 200 without a readable key"));
			switch (Inference.setKeys(inferenceProviderKeys, Caffeine.PROVIDER, ?key, null)) {
				case (#ok) ();
				case (#err(message)) return #err(#Internal(message));
			};
			caffeineInferenceKeyRefused := false;
			#ok({ status = ?200; body = null });
		} finally {
			caffeineKeyRenewing := false;
		};
	};

	// The timer mints the `cic_` that the operator lacks. It backs off like the
	// IIG registration. Its first tick comes after `Iig.TICK_NS`, so the console's
	// own mint on the first "on" goes first and the tick finds nothing to do. It
	// leaves a refused key alone: only `renewCaffeineInferenceKey` replaces one.

	func caffeineKeyNeeded() : Bool {
		let keys = Inference.getKeys(inferenceProviderKeys, Caffeine.PROVIDER);
		Caffeine.keyNeeded(keys.accountKey, caffeineAccountApi, keys.inferenceKey);
	};

	func armCaffeineKey<system>() {
		if (caffeineKeyTimer != null or not caffeineKeyNeeded()) return;
		caffeineKeyFailures := 0;
		caffeineKeyNextAttemptAt := 0;
		caffeineKeyTimer := ?Timer.recurringTimer<system>(#nanoseconds(Iig.TICK_NS), caffeineKeyTick);
	};

	func disarmCaffeineKey() {
		switch (caffeineKeyTimer) {
			case (?id) { Timer.cancelTimer(id); caffeineKeyTimer := null };
			case null ();
		};
	};

	func caffeineKeyTick() : async () {
		if (not caffeineKeyNeeded()) { disarmCaffeineKey(); return };
		if (caffeineKeyRenewing or Time.now() < caffeineKeyNextAttemptAt) return;
		let minted = switch (await* mintCaffeineKey()) {
			case (#ok(reply)) reply.status == ?200;
			case (#err(_)) false;
		};
		if (minted) {
			caffeineKeyFailures := 0;
			disarmCaffeineKey();
		} else {
			caffeineKeyFailures += 1;
			caffeineKeyNextAttemptAt := Time.now() + Iig.retryDelayNs(caffeineKeyFailures);
		};
	};

	// --- fleet inspection -----------------------------------------------
	//
	// Read-only views of the engine's subnet for its members. `composite
	// query` methods: the management canister now exports these read
	// endpoints as query methods reachable from a composite query, so the
	// operator forwards them without the round-trip cost of an update.

	/// The node ids that make up the engine's own subnet, as last tracked
	/// from the NNS registry (see `refreshNodes` / the node timer).
	///
	/// PUBLIC and unauthenticated: subnet membership is public registry
	/// data, so anyone may read it. A `query` (no downstream call — it
	/// serves the timer-maintained cache), and it never errors: freshness
	/// is surfaced via `last_success_at` / `last_error` rather than as a
	/// failure. Before the first successful refetch `node_ids` is `[]`.
	public query func getNodes() : async Types.GetNodesResult {
		nodesView();
	};

	/// The current node state as the shared `GetNodesResult`, shared by
	/// `getNodes` and `refreshSubnetNodes`.
	func nodesView() : Types.GetNodesResult {
		{
			subnet_id = subnetNodes.subnetId;
			node_ids = ?nodesApi.nodes(subnetNodes);
			last_success_at = subnetNodes.lastSuccessAt;
			last_error = subnetNodes.lastError;
		};
	};

	/// Refresh the subnet node set on demand (instead of waiting for the
	/// timer), returning the freshly-fetched, cached state. Requires the
	/// `#RefreshSubnetNodes` permission (engine owner / platform admin /
	/// engine admin).
	public shared ({ caller }) func refreshSubnetNodes() : async Types.Result<Types.GetNodesResult> {
		if (not acl.hasPermission(members, caller, #RefreshSubnetNodes)) {
			return #err(#Unauthorized);
		};
		await refreshNodes();
		#ok(nodesView());
	};

	/// List the canister-id ranges hosted on the engine's subnet. Any engine
	/// member may call it; a non-member gets `#err(#Unauthorized)`.
	public shared composite query ({ caller }) func list_canisters() : async Types.Result<Types.ListCanistersResult> {
		if (not acl.isMember(members, caller)) {
			return #err(#Unauthorized);
		};
		// Catch a management-canister reject (e.g. a transient failure) so it
		// surfaces as `#err(#Internal)` instead of trapping the whole call.
		try {
			let result = await Management.managementQuery.list_canisters();
			#ok({
				ranges = ?result.canisters;
			});
		} catch (e) {
			#err(#Internal(Error.message(e)));
		};
	};

	/// Report a canister's status (the fields the frontend renders), and who
	/// asked the operator to create it, when it did. Any engine member may
	/// call it; a non-member gets `#err(#Unauthorized)`, and a `null`
	/// `canister_id` is a `#BadRequest`.
	public shared composite query ({ caller }) func canisterStatus(args : Types.CanisterStatusArgs) : async Types.Result<Types.CanisterStatusResult> {
		if (not acl.isMember(members, caller)) {
			return #err(#Unauthorized);
		};
		switch (args.canister_id) {
			case null #err(#BadRequest("canister_id is required"));
			case (?canisterId) {
				// Catch a management-canister reject (e.g. unknown canister_id
				// or a transient failure) so it surfaces as `#err(#Internal)`
				// instead of trapping the whole call.
				try {
					let s = await Management.managementQuery.canister_status({
						canister_id = canisterId;
					});
					#ok({
						status = ?s.status;
						cycles = ?s.cycles;
						memory_size = ?s.memory_size;
						module_hash = s.module_hash;
						idle_cycles_burned_per_day = ?s.idle_cycles_burned_per_day;
						controllers = ?s.settings.controllers;
						freezing_threshold = ?s.settings.freezing_threshold;
						reserved_cycles_limit = ?s.settings.reserved_cycles_limit;
						wasm_memory_limit = ?s.settings.wasm_memory_limit;
						compute_allocation = ?s.settings.compute_allocation;
						memory_allocation = ?s.settings.memory_allocation;
						environment_variables = ?s.settings.environment_variables;
						memory_metrics = ?{
							wasm_memory_size = ?s.memory_metrics.wasm_memory_size;
							stable_memory_size = ?s.memory_metrics.stable_memory_size;
							global_memory_size = ?s.memory_metrics.global_memory_size;
							wasm_binary_size = ?s.memory_metrics.wasm_binary_size;
							custom_sections_size = ?s.memory_metrics.custom_sections_size;
							canister_history_size = ?s.memory_metrics.canister_history_size;
							wasm_chunk_store_size = ?s.memory_metrics.wasm_chunk_store_size;
							snapshots_size = ?s.memory_metrics.snapshots_size;
						};
						query_stats = ?{
							num_calls_total = ?s.query_stats.num_calls_total;
							num_instructions_total = ?s.query_stats.num_instructions_total;
							request_payload_bytes_total = ?s.query_stats.request_payload_bytes_total;
							response_payload_bytes_total = ?s.query_stats.response_payload_bytes_total;
						};
						created_by = Map.get(canisterCreators, Principal.compare, canisterId);
					});
				} catch (e) {
					#err(#Internal(Error.message(e)));
				};
			};
		};
	};

	/// Report a canister's cycles-consumed breakdown. Any engine member may
	/// call it; a non-member gets `#err(#Unauthorized)`, and a `null`
	/// `canister_id` is a `#BadRequest`.
	public shared composite query ({ caller }) func canisterMetrics(args : Types.CanisterMetricsArgs) : async Types.Result<Types.CanisterMetricsResult> {
		if (not acl.isMember(members, caller)) {
			return #err(#Unauthorized);
		};
		switch (args.canister_id) {
			case null #err(#BadRequest("canister_id is required"));
			case (?canisterId) {
				// Catch a management-canister reject (e.g. unknown canister_id
				// or a transient failure) so it surfaces as `#err(#Internal)`
				// instead of trapping the whole call.
				try {
					let m = await Management.managementQuery.canister_metrics({
						canister_id = canisterId;
					});
					let c = m.cycles_consumed;
					#ok({
						cycles_consumed = ?{
							memory = ?c.memory;
							compute_allocation = ?c.compute_allocation;
							ingress_induction = ?c.ingress_induction;
							instructions = ?c.instructions;
							request_and_response_transmission = ?c.request_and_response_transmission;
							uninstall = ?c.uninstall;
							canister_creation = ?c.canister_creation;
							http_outcalls = ?c.http_outcalls;
							burned_cycles = ?c.burned_cycles;
						};
					});
				} catch (e) {
					#err(#Internal(Error.message(e)));
				};
			};
		};
	};

	/// Report the newest entries of a canister's log that fit the reply size
	/// limit, oldest entry first. Any engine member may
	/// call it; a non-member gets `#err(#Unauthorized)`, and a `null`
	/// `canister_id` or the operator's own id is a `#BadRequest`. The
	/// operator reads the log as a subnet admin, so the canister's
	/// `log_visibility` does not apply.
	public shared composite query ({ caller }) func canisterLogs(args : Types.CanisterLogsArgs) : async Types.Result<Types.CanisterLogsResult> {
		if (not acl.isMember(members, caller)) {
			return #err(#Unauthorized);
		};
		switch (args.canister_id) {
			case null #err(#BadRequest("canister_id is required"));
			case (?canisterId) {
				if (canisterId == selfId) return #err(#BadRequest("the operator is not an app canister"));
				try {
					let logs = await Management.managementQuery.fetch_canister_logs({
						canister_id = canisterId;
					});
					#ok({
						records = ?Array.map<Management.CanisterLogRecord, Types.CanisterLogRecord>(
							logs.canister_log_records,
							func(r) = {
								idx = ?r.idx;
								timestamp_nanos = ?r.timestamp_nanos;
								content = ?r.content;
							}
						);
					});
				} catch (e) {
					#err(#Internal(Error.message(e)));
				};
			};
		};
	};

	// --- protected canisters --------------------------------------------
	//
	// A protected canister is one whose SOLE controller is this operator.
	// Managing the set requires the `#ManageProtectedCanisters` permission
	// (engine owner / platform admin / engine admin); the read is open to
	// any member. `update` methods — they fan out to the management canister.

	// Both mutations are governed actions (see `Actions.mo`): an
	// `#EngineAdmin` caller must go through `submitProposal` (both default
	// to `1 approval`). Super users keep the direct bypass. The effect logic
	// lives in `doProtect` / `doUnprotect` so the direct endpoints and the
	// governance executor (`runAction`) share one implementation.

	/// The controllers to remove for the operator to be the sole controller:
	/// the current set minus the operator.
	func extraControllers(controllers : [Principal], selfId : Principal) : [Principal] {
		Array.filter<Principal>(controllers, func(c) = not Principal.equal(c, selfId));
	};

	/// Mark a batch of canisters protected, first making the operator the
	/// sole controller of each. On a cloud engine the operator is a subnet
	/// admin, so the management canister lets it replace the controllers of
	/// any canister on the engine. So that protect cannot seize a canister,
	/// `requester` must be one of its controllers, unless it is a super user
	/// (a subnet admin already) or the operator is the only controller.
	/// Holds the proxy locks on the batch until it is in the set, so no
	/// relayed controller change lands in between. Nothing changes if a read
	/// fails, a canister is busy, the requester may not protect one, or a
	/// domain-file pass touched one since the reads. If a controller change
	/// is rejected, or a domain-file pass touches a canister during the
	/// changes, NOTHING is protected and the operator puts back the
	/// controllers it read; `#failed` reports, per rejected canister, the
	/// controllers still to remove. Refuses the operator's own canister.
	/// Shared by the direct endpoint (requester = caller) and the governance
	/// executor (requester = proposer); the caller has already authorized
	/// and structurally validated `ids`. `by` is who called the direct
	/// endpoint, for the audit log; the proposal is the record of the other.
	func doProtect(ids : [Principal], requester : Principal, by : ?Principal) : async Types.ProtectCanistersResponse {
		let selfId = Principal.fromActor(self);
		for (id in ids.vals()) {
			if (Principal.equal(id, selfId)) {
				return #err(#BadRequest("refusing to protect the operator's own canister"));
			};
		};
		switch (proxyLocks.hold(ids, true)) {
			case (?busy) return #err(#BadRequest("another call on " # Principal.toText(busy) # " is in flight; retry shortly"));
			case null ();
		};
		try { await* protectHeld(ids, requester, by, selfId) } finally {
			proxyLocks.release(ids);
		};
	};

	/// Whether a domain-file pass is writing to `id`, or ended on it since
	/// `passesBefore`: either may have changed the controllers read before.
	func domainFilesTouched(id : Principal, passesBefore : Nat) : Bool {
		let endedSince = switch (Map.get(domainFilePassEnded, Principal.compare, id)) {
			case (?n) n > passesBefore;
			case null false;
		};
		domainFileWriting == ?id or endedSince;
	};

	func domainFilesBusy(id : Principal) : Types.Error = #BadRequest("domain files are being written to " # Principal.toText(id) # "; retry shortly");

	/// The rest of `doProtect`, the batch held.
	func protectHeld(ids : [Principal], requester : Principal, by : ?Principal, selfId : Principal) : async* Types.ProtectCanistersResponse {
		let passesBefore = domainFilePassesEnded;
		let pending = List.empty<{ canisterId : Principal; controllers : [Principal]; extra : [Principal] }>();
		for (id in ids.vals()) {
			switch (await Management.controllersOf(id)) {
				case (#err(e)) return #err(e);
				case (#ok(controllers)) {
					let extra = extraControllers(controllers, selfId);
					let operatorOnly = extra.size() == 0 and contains(controllers, selfId);
					if (not operatorOnly and not contains(controllers, requester) and not isSuperUser(requester)) {
						return #err(#BadRequest("only a controller of " # Principal.toText(id) # " may protect it"));
					};
					if (not operatorOnly) {
						List.add(pending, { canisterId = id; controllers; extra });
					};
				};
			};
		};
		for (id in ids.vals()) {
			if (domainFilesTouched(id, passesBefore)) return #err(domainFilesBusy(id));
		};
		let changed = List.empty<{ canisterId : Principal; controllers : [Principal] }>();
		let failures = List.empty<Types.ProtectFailure>();
		for (change in List.values(pending)) {
			switch (await* Management.setControllers(change.canisterId, [selfId])) {
				case (#ok(())) List.add(changed, { canisterId = change.canisterId; controllers = change.controllers });
				case (#err(_)) List.add(failures, { canister_id = change.canisterId; controllers_to_remove = change.extra });
			};
		};
		// After the awaits, with none before the flip: a write that lands after the protect would bypass the proposals, and a pass that
		// ended since the reads may have put back the controllers that the change removed.
		let touched = Array.find<Principal>(ids, func(id) = domainFilesTouched(id, passesBefore));
		if (List.size(failures) > 0 or touched != null) {
			// Best effort: a canister whose list cannot be put back keeps the operator as its sole controller.
			for (c in List.values(changed)) {
				ignore await* Management.setControllers(c.canisterId, c.controllers);
			};
			switch (touched) {
				case (?id) return #err(domainFilesBusy(id));
				case null return #failed({ failures = ?List.toArray(failures) });
			};
		};
		let added = ids.filter(func(id) = protectedApi.add(protectedCanisters, id));
		switch (by) {
			case (?p) logCanisters(AuditLog.CANISTER_PROTECTED, p, added, null);
			case null ();
		};
		// The record says governed from the set; the pass tells the apps that sign in through them.
		queueDomainFiles<system>(ids);
		#ok({ protected = ?protectedApi.list(protectedCanisters) });
	};

	/// Unprotect a batch, handing control back to `beneficiary`: for each
	/// currently-protected id, add `beneficiary` as a controller (keeping the
	/// operator too) and drop it from the set. Unknown ids are skipped. A
	/// management reject fails the whole call; canisters already handed back
	/// are not rolled back. Shared by the direct endpoint (beneficiary =
	/// caller) and the governance executor (beneficiary = proposer). `by` is
	/// as in `doProtect`.
	func doUnprotect(ids : [Principal], beneficiary : Principal, by : ?Principal) : async Types.Result<Types.UnprotectCanistersResult> {
		let selfId = Principal.fromActor(self);
		let unprotected = List.empty<Principal>();
		for (id in ids.vals()) {
			if (protectedApi.contains(protectedCanisters, id)) {
				// Read the current controllers so we ADD the beneficiary/operator
				// rather than clobbering the existing set.
				let controllers = switch (await Management.controllersOf(id)) {
					case (#err(e)) return #err(e);
					case (#ok(cs)) cs;
				};
				// Re-checked on every canister: the beneficiary's role can be
				// revoked while this loop awaits, and a governed handover
				// must not outlive it.
				if (not acl.hasPermission(members, beneficiary, #ManageProtectedCanisters)) return #err(#Unauthorized);
				let next = if (contains(controllers, beneficiary)) controllers else Array.concat<Principal>(controllers, [beneficiary]);
				let withSelf = if (contains(next, selfId)) next else Array.concat<Principal>(next, [selfId]);
				switch (await* Management.setControllers(id, withSelf)) {
					case (#err(e)) return #err(e);
					case (#ok(())) {
						// Recorded before the next await: another call may protect it again while the rest of the batch runs.
						switch (protectedApi.remove(protectedCanisters, id), by) {
							case (true, ?p) logCanisters(AuditLog.CANISTER_UNPROTECTED, p, [id], null);
							case _ ();
						};
						List.add(unprotected, id);
						// Owed a write now, not at the next sweep: a read meanwhile finds it pending, not governed.
						switch (Map.get(domainFileSyncs, Principal.compare, id)) {
							case (?sync) sync.status := #pending;
							case null ();
						};
						queueDomainFiles<system>([id]);
						// Off the call: its registry lookup can take seconds, which the reply and the rest of the batch needn't wait for.
						ignore Timer.setTimer<system>(#nanoseconds(0), func() : async () { await* reclaimGoverned<system>(id) });
					};
				};
			};
		};
		#ok({ unprotected = ?List.toArray(unprotected) });
	};

	public shared ({ caller }) func protectCanisters(args : Types.ProtectCanistersArgs) : async Types.ProtectCanistersResponse {
		switch (requireDirectAccess(caller, Actions.KIND_PROTECT_CANISTERS)) {
			case (?#err(e)) return #err(refused(caller, "protectCanisters", Option.get(args.canister_ids, []), e));
			case _ ();
		};
		if (not acl.hasPermission(members, caller, #ManageProtectedCanisters)) {
			return #err(refused(caller, "protectCanisters", Option.get(args.canister_ids, []), #Unauthorized));
		};
		let ids = switch (args.canister_ids) {
			case (?ids) ids;
			case null return #err(#BadRequest("canister_ids is required"));
		};
		if (ids.size() == 0) return #err(#BadRequest("canister_ids must not be empty"));
		await doProtect(ids, caller, ?caller);
	};

	public shared ({ caller }) func unprotectCanisters(args : Types.ProtectCanistersArgs) : async Types.Result<Types.UnprotectCanistersResult> {
		switch (requireDirectAccess(caller, Actions.KIND_UNPROTECT_CANISTERS)) {
			case (?_) return #err(refused(caller, "unprotectCanisters", Option.get(args.canister_ids, []), #BadRequest("this action requires a proposal — use submitProposal")));
			case null ();
		};
		if (not acl.hasPermission(members, caller, #ManageProtectedCanisters)) {
			return #err(refused(caller, "unprotectCanisters", Option.get(args.canister_ids, []), #Unauthorized));
		};
		let ids = switch (args.canister_ids) {
			case (?ids) ids;
			case null return #err(#BadRequest("canister_ids is required"));
		};
		if (ids.size() == 0) return #err(#BadRequest("canister_ids must not be empty"));
		await doUnprotect(ids, caller, ?caller);
	};

	// --- deleting canisters ---------------------------------------------
	//
	// Two paths, split by whether protected canisters are in scope:
	//   * `deleteCanisters` (direct) deletes NON-protected canisters. Needs
	//     the `#DeleteCanisters` permission (owner / platform admin / admin),
	//     no proposal. Rejects the whole batch if ANY target is protected —
	//     a protected canister can only be removed via a proposal. An admin
	//     must also control every target; super users need not.
	//   * `#DeleteCanisters` (governed action) may delete ANY canisters,
	//     protected or not; going through governance is what authorizes
	//     removing protected ones. See `runAction`.

	/// Stop + delete each id, then drop any that were protected from the set
	/// (a deleted canister can no longer be controlled), and its creator. Only
	/// the ids actually deleted are pruned. Shared by the direct endpoint and
	/// the governance executor. `by` is who called the direct endpoint, for the
	/// audit log; the proposal is the record of the other.
	func doDelete(ids : [Principal], by : ?Principal) : async Types.Result<()> {
		let outcome = await Management.deleteCanisters(ids, Principal.fromActor(self));
		switch (by) {
			case (?p) logCanisters(AuditLog.CANISTER_DELETED, p, outcome.deleted, null);
			case null ();
		};
		for (id in outcome.deleted.vals()) {
			ignore protectedApi.remove(protectedCanisters, id);
			Map.remove(canisterCreators, Principal.compare, id);
			AppRecords.release(appRecords, [id], creatorOf, selfId, nowNat64());
			forgetCanister<system>(id);
		};
		settleIcons();
		appRecordsChanged<system>();
		outcome.result;
	};

	/// The subset of `ids` that ARE currently protected (used to reject a
	/// direct delete that touches protected canisters).
	func protectedSubset(ids : [Principal]) : [Principal] {
		Array.filter<Principal>(ids, func(id) = protectedApi.contains(protectedCanisters, id));
	};

	// --- upgrading a protected canister ---------------------------------
	//
	// `upgrade_canister` is a governed action with NO direct endpoint. The
	// executor enforces the world-state invariants `Actions.validate` cannot:
	// the target must be currently protected, and never the operator itself.

	/// Reinstall / upgrade a single protected canister's code. Rejects a
	/// target that is not protected or is the operator itself. When
	/// `take_snapshot` is set, snapshots first (a failure aborts). Shared by
	/// the governance executor only.
	func doUpgrade(args : Types.UpgradeCanisterArgs) : async Types.Result<()> {
		let canisterId = switch (args.canister_id) {
			case (?c) c;
			case null return #err(#BadRequest("canister_id is required"));
		};
		if (Principal.equal(canisterId, Principal.fromActor(self))) {
			return #err(#BadRequest("refusing to upgrade the operator's own canister"));
		};
		if (not protectedApi.contains(protectedCanisters, canisterId)) {
			return #err(#BadRequest("canister is not protected: " # Principal.toText(canisterId)));
		};
		let mode = switch (args.mode) {
			case (?m) m;
			case null return #err(#BadRequest("mode is required"));
		};
		let wasm = switch (args.wasm_module) {
			case (?w) w;
			case null return #err(#BadRequest("wasm_module is required"));
		};
		let arg = switch (args.arg) { case (?a) a; case null "" : Blob };
		let skipPreUpgrade = switch (args.skip_pre_upgrade) { case (?b) b; case null false };
		let takeSnapshot = switch (args.take_snapshot) { case (?b) b; case null false };

		if (takeSnapshot) {
			switch (await Management.takeSnapshot(canisterId)) {
				case (#err(e)) return #err(e);
				case (#ok(_)) ();
			};
		};

		await Management.installCode(
			canisterId,
			Management.toMgmtMode(mode, skipPreUpgrade, args.wasm_memory_persistence),
			wasm,
			arg
		);
	};

	// --- canister snapshots ---------------------------------------------
	//
	// list: any engine member. take: direct, `#ManageProtectedCanisters`
	// permission, protected canisters only. restore and delete:
	// proposal-only (see `#RestoreCanisterSnapshot` / `doRestore` and
	// `#DeleteCanisterSnapshot` / `doDeleteSnapshot`).

	/// Map a management snapshot record onto the public view.
	func snapshotView(s : Management.Snapshot) : Types.SnapshotView {
		{
			id = ?s.id;
			taken_at_timestamp = ?s.taken_at_timestamp;
			total_size = ?s.total_size;
		};
	};

	/// List a PROTECTED canister's snapshots. Any engine member; a non-member
	/// gets `#err(#Unauthorized)`, a `null` `canister_id` a `#BadRequest`, and
	/// a non-protected canister a `#BadRequest` (only the operator's
	/// sole-controlled canisters have operator-managed snapshots).
	public shared ({ caller }) func listCanisterSnapshots(args : Types.SnapshotCanisterArgs) : async Types.Result<Types.ListCanisterSnapshotsResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let canisterId = switch (args.canister_id) {
			case (?c) c;
			case null return #err(#BadRequest("canister_id is required"));
		};
		if (not protectedApi.contains(protectedCanisters, canisterId)) {
			return #err(#BadRequest("canister is not protected: " # Principal.toText(canisterId)));
		};
		switch (await Management.listSnapshots(canisterId)) {
			case (#err(e)) #err(e);
			case (#ok(snapshots)) {
				#ok({
					snapshots = ?Array.map<Management.Snapshot, Types.SnapshotView>(snapshots, snapshotView);
				});
			};
		};
	};

	/// Take a snapshot of a PROTECTED canister. Owner / platform admin /
	/// admin (the `#ManageProtectedCanisters` permission). Only protected
	/// canisters (the operator's sole-controlled ones) may be snapshotted;
	/// the operator refuses to snapshot itself. Direct call — no proposal.
	public shared ({ caller }) func takeCanisterSnapshot(args : Types.SnapshotCanisterArgs) : async Types.Result<Types.TakeCanisterSnapshotResult> {
		if (not acl.hasPermission(members, caller, #ManageProtectedCanisters)) {
			return #err(refused(caller, "takeCanisterSnapshot", idList(args.canister_id), #Unauthorized));
		};
		let canisterId = switch (args.canister_id) {
			case (?c) c;
			case null return #err(#BadRequest("canister_id is required"));
		};
		if (Principal.equal(canisterId, Principal.fromActor(self))) {
			return #err(#BadRequest("refusing to snapshot the operator's own canister"));
		};
		if (not protectedApi.contains(protectedCanisters, canisterId)) {
			return #err(#BadRequest("canister is not protected: " # Principal.toText(canisterId)));
		};
		switch (await Management.takeSnapshot(canisterId)) {
			case (#err(e)) #err(e);
			case (#ok(s)) {
				logCanisters(AuditLog.SNAPSHOT_TAKEN, caller, [canisterId], null);
				#ok({ snapshot = ?snapshotView(s) });
			};
		};
	};

	/// Restore a single PROTECTED canister to `snapshot_id`. Rejects a target
	/// that is not protected or is the operator itself. Shared by the
	/// governance executor only (`#RestoreCanisterSnapshot`).
	func doRestore(args : Types.RestoreCanisterSnapshotArgs) : async Types.Result<()> {
		let canisterId = switch (args.canister_id) {
			case (?c) c;
			case null return #err(#BadRequest("canister_id is required"));
		};
		if (Principal.equal(canisterId, Principal.fromActor(self))) {
			return #err(#BadRequest("refusing to restore the operator's own canister"));
		};
		if (not protectedApi.contains(protectedCanisters, canisterId)) {
			return #err(#BadRequest("canister is not protected: " # Principal.toText(canisterId)));
		};
		let snapshotId = switch (args.snapshot_id) {
			case (?s) s;
			case null return #err(#BadRequest("snapshot_id is required"));
		};
		await Management.loadSnapshot(canisterId, snapshotId);
	};

	/// Delete one snapshot of a single PROTECTED canister. Rejects a target
	/// that is not protected or is the operator itself. Shared by the
	/// governance executor only (`#DeleteCanisterSnapshot`).
	func doDeleteSnapshot(args : Types.DeleteCanisterSnapshotArgs) : async Types.Result<()> {
		let canisterId = switch (args.canister_id) {
			case (?c) c;
			case null return #err(#BadRequest("canister_id is required"));
		};
		if (Principal.equal(canisterId, Principal.fromActor(self))) {
			return #err(#BadRequest("refusing to delete a snapshot of the operator's own canister"));
		};
		if (not protectedApi.contains(protectedCanisters, canisterId)) {
			return #err(#BadRequest("canister is not protected: " # Principal.toText(canisterId)));
		};
		let snapshotId = switch (args.snapshot_id) {
			case (?s) s;
			case null return #err(#BadRequest("snapshot_id is required"));
		};
		await Management.deleteSnapshot(canisterId, snapshotId);
	};

	func joinPrincipals(ps : [Principal]) : Text {
		var msg = "";
		for (p in ps.vals()) {
			msg #= " " # Principal.toText(p);
		};
		msg;
	};

	/// Delete a batch of NON-protected canisters directly (no proposal).
	/// Owner / platform admin / engine admin (the `#DeleteCanisters`
	/// permission). All-or-nothing: if ANY target is protected, or an
	/// engine admin does not control ANY target, nothing is deleted and the
	/// caller must use a `#DeleteCanisters` proposal. The operator refuses
	/// to delete itself (rejected up front, mirroring `Actions.validate`).
	/// A batch that touches an app holds all of it, or all of its suite.
	public shared ({ caller }) func deleteCanisters(args : Types.ProtectCanistersArgs) : async Types.Result<()> {
		let ids = switch (args.canister_ids) {
			case (?ids) ids;
			case null return #err(#BadRequest("canister_ids is required"));
		};
		if (ids.size() == 0) return #err(#BadRequest("canister_ids must not be empty"));
		switch (await* settledDeleteRefusal(caller, ids)) {
			case (?e) return #err(refusedDelete(caller, ids, e));
			case null ();
		};
		// The operator is a subnet admin, so it can delete canisters it does
		// not control. Only a super user may use that reach; anyone else must
		// already control every target.
		if (isSuperUser(caller)) return await doDelete(ids, ?caller);
		// Checked before the hold as well, so a caller who does not control a
		// canister can never hold it. `deleteHeld` checks again under the
		// hold, where no relayed `update_settings` can remove the caller.
		switch (await* deleteControlRefusal(caller, ids)) {
			case (?e) return #err(e);
			case null ();
		};
		switch (proxyLocks.hold(ids, false)) {
			case (?busy) return #err(#BadRequest("another call on " # Principal.toText(busy) # " is in flight; retry once it completes"));
			case null ();
		};
		try { await* deleteHeld(caller, ids) } finally {
			proxyLocks.release(ids);
		};
	};

	/// Hand `e` back, recorded unless the only fault is a batch that holds
	/// part of an app or of a suite: that is a slip, not a lack of the right.
	func refusedDelete(caller : Principal, ids : [Principal], e : Types.Error) : Types.Error {
		if (deleteRightRefusal(caller, ids) == null) e else refused(caller, "deleteCanisters", ids, e);
	};

	/// Why `caller` may not delete `ids` directly, if a controller read fails
	/// or `caller` does not control one of them.
	func deleteControlRefusal(caller : Principal, ids : [Principal]) : async* ?Types.Error {
		for (id in ids.vals()) {
			let controllers = switch (await Management.controllersOf(id)) {
				case (#ok(cs)) cs;
				case (#err(e)) return ?#Internal("cannot read the controllers of " # Principal.toText(id) # ", so nothing was deleted; retry, or use a delete proposal: " # Types.errorText(e));
			};
			if (not contains(controllers, caller)) {
				return ?refused(caller, "deleteCanisters", [id], #BadRequest("caller is not a controller of " # Principal.toText(id) # "; use a delete proposal"));
			};
		};
		null;
	};

	/// The rest of a direct delete, its `ids` held: check the caller
	/// controls each, then delete.
	func deleteHeld(caller : Principal, ids : [Principal]) : async* Types.Result<()> {
		switch (await* deleteControlRefusal(caller, ids)) {
			case (?e) return #err(e);
			case null ();
		};
		// The awaits above let the member list and the protected set change.
		switch (directDeleteRefusal(caller, ids)) {
			case (?e) return #err(refusedDelete(caller, ids, e));
			case null ();
		};
		await doDelete(ids, ?caller);
	};

	/// `directDeleteRefusal`, after the records let go of each canister `ids`
	/// leaves behind that no longer exists. One deleted without the operator is
	/// in no canister list, so no caller would name it, and it would block the
	/// delete of its app. One that cannot be read counts as existing.
	func settledDeleteRefusal(caller : Principal, ids : [Principal]) : async* ?Types.Error {
		switch (deleteRightRefusal(caller, ids)) {
			case (?e) return ?e;
			case null ();
		};
		let observed = Map.empty<Principal, AppRecords.Observation>();
		await* observeCanisters(AppRecords.partialDelete(appRecords, ids), observed, List.empty());
		for (o in Map.values(observed)) {
			if (o.seen == #gone and (await* Management.presence(o.canister)) == #gone) canisterGone<system>(o.canister);
		};
		// The awaits above let the member list, the protected set and the apps change.
		directDeleteRefusal(caller, ids);
	};

	/// Why `caller` may not delete `ids` directly, before any controller
	/// check: `deleteRightRefusal`, or part of an app or of a suite
	/// (`AppRecords.partialDelete`).
	func directDeleteRefusal(caller : Principal, ids : [Principal]) : ?Types.Error {
		switch (deleteRightRefusal(caller, ids)) {
			case (?e) return ?e;
			case null ();
		};
		// A slip that names one canister of an app, or one app of a suite,
		// must not break the rest. The super users get the same rule; the
		// `#DeleteCanisters` proposal does not, so a broken group can still go.
		let missing = AppRecords.partialDelete(appRecords, ids);
		if (missing.size() > 0) {
			return ?#BadRequest("OPR-APP-PARTIAL: delete the whole app, or the whole suite of the app, in one call; missing:" # joinPrincipals(missing));
		};
		null;
	};

	/// Why `caller` may not delete `ids` directly, whatever apps they are in:
	/// the permission, a self-delete, or a protected target.
	func deleteRightRefusal(caller : Principal, ids : [Principal]) : ?Types.Error {
		if (not acl.hasPermission(members, caller, #DeleteCanisters)) return ?#Unauthorized;
		// Refuse a self-delete up front (a client error), instead of letting
		// `Management.deleteCanisters` surface it as an `#Internal` failure
		// after possibly deleting other targets in the batch.
		if (contains(ids, Principal.fromActor(self))) {
			return ?#BadRequest("refusing to delete the operator's own canister");
		};
		let protectedHits = protectedSubset(ids);
		if (protectedHits.size() > 0) {
			return ?#BadRequest("cannot delete protected canisters directly — use a delete proposal:" # joinPrincipals(protectedHits));
		};
		null;
	};

	/// The engine's protected canister ids. Restricted to engine members.
	public shared query ({ caller }) func listProtectedCanisters() : async Types.Result<Types.ListProtectedCanistersResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		#ok({ canister_ids = ?protectedApi.list(protectedCanisters) });
	};

	/// Whether `principal` appears in `controllers`.
	func contains(controllers : [Principal], principal : Principal) : Bool {
		for (c in controllers.vals()) {
			if (Principal.equal(c, principal)) return true;
		};
		false;
	};

	// --- governance -----------------------------------------------------
	//
	// Endpoints + execution wiring for the proposal/voting layer. The pure
	// voting logic lives in `Governance.mo`; effectful execution of an
	// adopted proposal is wired here, where the actor's capabilities live.

	/// Whether `caller` is a super user (bypasses governance).
	func isSuperUser(caller : Principal) : Bool {
		acl.isPlatformAdminOrEngineOwner(members, caller);
	};

	func canPropose(caller : Principal) : Bool {
		switch (acl.roleOf(members, caller)) {
			case (?#EngineAdmin or ?#EngineOwner or ?#PlatformAdmin) true;
			case _ false;
		};
	};

	/// The principals holding `#EngineAdmin` right now — the live eligible
	/// voter set (never snapshotted), evaluated on every vote/nudge/sweep.
	func currentAdmins() : [Principal] {
		acl.principalsWithRole(members, #EngineAdmin);
	};

	/// Gate a governed direct endpoint: for a registered action
	/// kind, an `#EngineAdmin` caller must go through `submitProposal`.
	/// Super users keep the direct bypass; non-members fall through to the
	/// endpoint's own ACL check. Returns `?#err(...)` to reject, `null` to
	/// allow.
	func requireDirectAccess(caller : Principal, kind : Text) : ?Types.Result<()> {
		if (not Actions.isRegistered(kind)) return null;
		switch (acl.roleOf(members, caller)) {
			case (?#EngineAdmin) ?#err(#BadRequest("this action requires a proposal — use submitProposal"));
			case _ null;
		};
	};

	/// Execute an adopted proposal, then record the outcome. Runs INSIDE
	/// the adopting update call. The `#open → #adopted` flip
	/// already happened before this is called (the re-entrancy guard), so a
	/// concurrent vote during the `await` can never re-adopt it.
	///
	/// Re-validates against CURRENT state (the world may have changed since
	/// submission); a validation failure is a clean `#failed`,
	/// never a trap. An unknown / undecodable stored action (a retired kind)
	/// is `#failed("unsupported action")`.
	func executeAdopted(p : Governance.Proposal) : async () {
		let action = switch (Actions.decode(p.envelope)) {
			case (?a) a;
			case null {
				governance.recordFailure(p, "unsupported action");
				return;
			};
		};
		// Re-validate against current state.
		switch (Actions.validate(action, Principal.fromActor(self))) {
			case (#err(e)) {
				governance.recordExecution(p, #err(e));
				return;
			};
			case (#ok(())) ();
		};
		// try/catch so a trap in an awaited call records `#failed` rather
		// than trapping after the `#open → #adopted` flip and stranding the
		// proposal in `#adopted`. Partial effects aren't rolled back.
		try {
			let result = await runAction(action, p.proposer);
			governance.recordExecution(p, result);
			switch (action, result) {
				case (#AddMember(_), #ok(())) nameInvitedMember(p.id);
				case _ ();
			};
		} catch (e) {
			governance.recordExecution(p, #err(#Internal(Error.message(e))));
		};
	};

	/// Write the name of the invite whose redeem submitted proposal
	/// `proposalId`, for the principal that redeemed it, authored by the
	/// invite's creator. The invite then stops holding the name.
	func nameInvitedMember(proposalId : Nat) {
		let ?(id, invite) = MemberInvites.findByProposal(memberInvites, proposalId) else return;
		let ?redeemed = invite.redeemed else return;
		let now = Time.now();
		// The creator writes it, so it follows the creator's naming rights as
		// they are now.
		let mayName = acl.canName(acl.roleOf(members, invite.createdBy), acl.roleOf(members, redeemed.by));
		if (acl.isMember(members, redeemed.by) and mayName) {
			ignore Names.set(principalNames, redeemed.by, ?invite.name, invite.createdBy, Nat64.fromIntWrap(now));
		};
		MemberInvites.setRedeemed(memberInvites, id, ?{ redeemed with proposalId = null }, now);
	};

	/// Run a governed action's effect. An adopted proposal carries
	/// owner-equivalent authority, so member mutations reuse the ordinary
	/// `acl.addMember` / `acl.removeMember` authorized as the engine owner
	/// (same caps / singleton / one-role invariants as a direct owner call).
	/// `proposer` is the principal that submitted the proposal — for
	/// `#UnprotectCanisters`, control is handed back to them.
	func runAction(action : Types.ProposalAction, proposer : Principal) : async Types.Result<()> {
		// The authorizing principal for governance-executed mutations: the
		// engine owner, seeded install-only and always present.
		let ownerAuthority = switch (acl.principalWithRole(members, #EngineOwner)) {
			case (?p) p;
			case null return #err(#Internal("engine owner not found"));
		};
		switch (action) {
			case (#AddMember(args)) {
				switch (args.principal_id, args.role) {
					case (?target, ?role) {
						let result = afterRosterChange<system>(manageToResult(acl.addMember(members, ownerAuthority, target, role)));
						// The vote covered the name. One taken since the
						// submission is dropped; the add stays.
						switch (result, checkAddName(proposer, target, args.name)) {
							case (#ok(()), #ok(name)) nameAddedMember(target, name, proposer);
							case _ ();
						};
						result;
					};
					case (null, _) #err(#BadRequest("principal_id is required"));
					case (_, null) #err(#BadRequest("role is required"));
				};
			};
			case (#RemoveMember(args)) {
				switch (args.principal_id) {
					case (?target) revokeMember<system>(ownerAuthority, target);
					case null #err(#BadRequest("principal_id is required"));
				};
			};
			case (#DeleteCanisters(args)) {
				switch (args.canister_ids) {
					// The proposal path may mix protected and non-protected
					// canisters; `doDelete` prunes any deleted ids from the
					// protected set. (The direct `deleteCanisters` endpoint is
					// the one that refuses protected targets.)
					case (?ids) await doDelete(ids, null);
					case null #err(#BadRequest("canister_ids is required"));
				};
			};
			case (#ProtectCanisters(args)) {
				switch (args.canister_ids) {
					case (?ids) {
						// A proposal executor reports only ok/err, so the rich
						// `#failed` report collapses to a `#BadRequest` listing the
						// canisters whose controllers the operator could not replace.
						switch (await doProtect(ids, proposer, null)) {
							case (#ok(_)) #ok(());
							case (#err(e)) #err(e);
							case (#failed(f)) #err(#BadRequest(protectFailureText(f.failures)));
						};
					};
					case null #err(#BadRequest("canister_ids is required"));
				};
			};
			case (#UnprotectCanisters(args)) {
				switch (args.canister_ids) {
					// Hand control back to the proposer, not the operator.
					case (?ids) {
						switch (await doUnprotect(ids, proposer, null)) {
							case (#ok(_)) #ok(());
							case (#err(e)) #err(e);
						};
					};
					case null #err(#BadRequest("canister_ids is required"));
				};
			};
			case (#UpgradeCanister(args)) await doUpgrade(args);
			case (#RestoreCanisterSnapshot(args)) await doRestore(args);
			case (#DeleteCanisterSnapshot(args)) await doDeleteSnapshot(args);
		};
	};

	/// Render a protect failure report as a single human-readable line for a
	/// failed proposal's `failure_reason`.
	func protectFailureText(failures : ?[Types.ProtectFailure]) : Text {
		let items = switch (failures) { case (?f) f; case null [] };
		var msg = "cannot protect: the operator could not become the sole controller;";
		for (f in items.vals()) {
			msg #= " " # Principal.toText(f.canister_id) # " (remove:";
			for (c in f.controllers_to_remove.vals()) {
				msg #= " " # Principal.toText(c);
			};
			msg #= ")";
		};
		msg;
	};

	/// The periodic (and post-upgrade one-shot) re-evaluation sweep
	///. Re-evaluates every open proposal against the current
	/// admin set, executing any that adopt, then prunes settled history.
	func sweepProposals() : async () {
		for (p in governance.listOpen(govState).vals()) {
			switch (governance.evaluate(p, currentAdmins(), canPropose(p.proposer))) {
				case (#adopted) await executeAdopted(p);
				case (#settled(_)) ();
			};
		};
		governance.prune(govState);
	};

	/// Submit a proposal for a governed action. Authorizes the proposer,
	/// structurally validates the action, enqueues it, and — for a super
	/// user or a `#None` policy — auto-adopts and executes in the same call.
	/// Otherwise the proposal waits for votes.
	///
	/// The `summary` is free-form text supplied by the proposer (the operator
	/// writes it only for an invite redeem, see `acceptMemberInvite`): callers
	/// write whatever human-readable
	/// description they like, capped at `MAX_SUMMARY_BYTES`. A missing
	/// `summary` is treated as the empty string.
	public shared ({ caller }) func submitProposal(args : Types.SubmitProposalArgs) : async Types.Result<Types.SubmitProposalResult> {
		if (not canPropose(caller)) return #err(refused(caller, "submitProposal", [], #Unauthorized));
		let proposed = switch (args.action) {
			case (?a) a;
			case null return #err(#BadRequest("action is required"));
		};
		// Structural validation (registry preflight).
		switch (Actions.validate(proposed, Principal.fromActor(self))) {
			case (#err(e)) return #err(e);
			case (#ok(())) ();
		};
		// A name the add would refuse is refused before the vote, and the
		// proposal stores the checked name, not the raw text.
		let action : Types.ProposalAction = switch (proposed) {
			case (#AddMember(add)) {
				switch (add.principal_id) {
					case (?target) {
						if (add.name != null and acl.isMember(members, target)) return #err(#BadRequest("principal already has a role"));
						switch (checkAddName(caller, target, add.name)) {
							case (#err(e)) return #err(e);
							case (#ok(name)) #AddMember({ add with name });
						};
					};
					case null proposed;
				};
			};
			case _ proposed;
		};
		// The proposer supplies the summary verbatim; enforce a max size so a
		// caller can't bloat stable memory with an oversized description.
		let summary = switch (args.summary) {
			case (?s) s;
			case null "";
		};
		if (Text.encodeUtf8(summary).size() > Governance.MAX_SUMMARY_BYTES) {
			return #err(#BadRequest("summary exceeds the maximum allowed size"));
		};
		let p = switch (governance.submit(govState, caller, action, summary)) {
			case (#ok(p)) p;
			case (#err(e)) return #err(e);
		};

		// Auto-execute paths: super-user proposer, or a `#None` policy.
		let autoAdopt = isSuperUser(caller) or p.policy == #None;
		if (autoAdopt) {
			ignore governance.forceAdopt(p);
			await executeAdopted(p);
		};
		governance.prune(govState);
		#ok({ proposal_id = ?p.id; status = ?p.status });
	};

	/// Cast a ballot on an open proposal, then evaluate (and possibly decide
	/// + execute) in the same call. The caller must currently
	/// hold `#EngineAdmin`, not be the proposer, and not have voted yet.
	public shared ({ caller }) func vote(args : Types.VoteArgs) : async Types.Result<()> {
		let id = switch (args.proposal_id) {
			case (?id) id;
			case null return #err(#BadRequest("proposal_id is required"));
		};
		let ballot = switch (args.ballot) {
			case (?b) b;
			case null return #err(#BadRequest("ballot is required"));
		};
		let p = switch (governance.get(govState, id)) {
			case (?p) p;
			case null return #err(#NotFound);
		};
		// Lazy expiry: flip a stale-open proposal to #expired first, then
		// reject the vote.
		switch (governance.evaluate(p, currentAdmins(), canPropose(p.proposer))) {
			case (#adopted) {
				// The proposal adopted on churn/deadline before this ballot —
				// execute it and reject the now-moot vote.
				await executeAdopted(p);
				return #err(#BadRequest("proposal is no longer open"));
			};
			case (#settled(#open)) ();
			case (#settled(_)) return #err(#BadRequest("proposal is no longer open"));
		};
		// Authorize: a current admin, not the proposer.
		if (Principal.equal(caller, p.proposer)) {
			return #err(#BadRequest("the proposer may not vote on their own proposal"));
		};
		if (acl.roleOf(members, caller) != ?#EngineAdmin) {
			return #err(refused(caller, "vote", [], #Unauthorized));
		};
		if (governance.hasVoted(p, caller)) {
			return #err(#BadRequest("already voted"));
		};
		governance.recordVote(p, caller, ballot);
		// Re-evaluate now that the ballot is in.
		switch (governance.evaluate(p, currentAdmins(), canPropose(p.proposer))) {
			case (#adopted) await executeAdopted(p);
			case (#settled(_)) ();
		};
		#ok(());
	};

	/// Withdraw / dismiss a proposal. Allowed for the proposer
	/// and super users (the owner veto). Cancellable states: `#open`,
	/// `#failed`.
	public shared ({ caller }) func cancelProposal(args : Types.CancelProposalArgs) : async Types.Result<()> {
		let id = switch (args.proposal_id) {
			case (?id) id;
			case null return #err(#BadRequest("proposal_id is required"));
		};
		let p = switch (governance.get(govState, id)) {
			case (?p) p;
			case null return #err(#NotFound);
		};
		if (not (Principal.equal(caller, p.proposer) or isSuperUser(caller))) {
			return #err(#Unauthorized);
		};
		// Returns the `Result` from `cancel` (e.g. `#err` for a proposal in a
		// non-cancellable state) — the block's value, propagated to the caller.
		return governance.cancel(p);
	};

	/// Manually re-evaluate one proposal. Callable by any
	/// engine member; useful right after an admin was added and a majority
	/// is now satisfiable, without waiting for the periodic sweep.
	public shared ({ caller }) func nudgeProposal(args : Types.NudgeProposalArgs) : async Types.Result<Types.NudgeProposalResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let id = switch (args.proposal_id) {
			case (?id) id;
			case null return #err(#BadRequest("proposal_id is required"));
		};
		let p = switch (governance.get(govState, id)) {
			case (?p) p;
			case null return #err(#NotFound);
		};
		switch (governance.evaluate(p, currentAdmins(), canPropose(p.proposer))) {
			case (#adopted) await executeAdopted(p);
			case (#settled(_)) ();
		};
		#ok({ status = ?p.status });
	};

	/// Read one proposal. Restricted to engine members (any
	/// role), matching `listMembers`.
	public shared query ({ caller }) func getProposal(args : Types.GetProposalArgs) : async Types.Result<Types.GetProposalResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let id = switch (args.proposal_id) {
			case (?id) id;
			case null return #err(#BadRequest("proposal_id is required"));
		};
		switch (governance.get(govState, id)) {
			case (?p) #ok({ proposal = ?governance.view(p, caller, currentAdmins()) });
			case null #ok({ proposal = null });
		};
	};

	/// The open proposal queue — the common actionable view.
	/// Restricted to engine members.
	public shared query ({ caller }) func listOpenProposals() : async Types.Result<Types.ListOpenProposalsResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		#ok({
			proposals = ?viewsOf(governance.listOpen(govState), caller);
		});
	};

	/// The full proposal history — settled + open, descending by id,
	/// cursor-paginated, optional status filter. Restricted to
	/// engine members.
	public shared query ({ caller }) func listProposals(args : Types.ListProposalsArgs) : async Types.Result<Types.ListProposalsResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let all = governance.listAll(govState);
		let limit = switch (args.limit) {
			case (?n) if (n == 0 or n > Governance.DEFAULT_LIST_LIMIT) Governance.DEFAULT_LIST_LIMIT else n;
			case null Governance.DEFAULT_LIST_LIMIT;
		};
		// Filter (status, cursor), then take the newest `limit` descending.
		// `all` is ascending by id, so walk it in reverse.
		let out = List.empty<Types.ProposalView>();
		var i : Int = all.size() - 1;
		label scan while (i >= 0) {
			if (List.size(out) >= limit) break scan;
			let p = all[Int.abs(i)];
			i -= 1;
			// Cursor: only ids strictly less than before_id.
			let passesCursor = switch (args.before_id) {
				case (?before) p.id < before;
				case null true;
			};
			if (not passesCursor) continue scan;
			let passesStatus = switch (args.status) {
				case (?want) statusMatches(p, want);
				case null true;
			};
			if (not passesStatus) continue scan;
			List.add(out, governance.view(p, caller, currentAdmins()));
		};
		#ok({ proposals = ?List.toArray(out) });
	};

	// Whether a proposal's REPORTED status (which surfaces #expired for a
	// stale-open one) matches the requested filter.
	func statusMatches(p : Governance.Proposal, want : Types.ProposalStatus) : Bool {
		switch (governance.view(p, Principal.fromActor(self), []).status) {
			case (?s) s == want;
			case null false;
		};
	};

	func viewsOf(ps : [Governance.Proposal], caller : Principal) : [Types.ProposalView] {
		let out = List.empty<Types.ProposalView>();
		let admins = currentAdmins();
		for (p in ps.vals()) {
			List.add(out, governance.view(p, caller, admins));
		};
		List.toArray(out);
	};

	/// Governance settings: per-kind default / override / effective policy
	/// plus the code constants the frontend renders.
	/// Restricted to engine members.
	public shared query ({ caller }) func getGovernanceSettings() : async Types.Result<Types.GetGovernanceSettingsResult> {
		if (not acl.isMember(members, caller)) return #err(#Unauthorized);
		let policies = List.empty<Types.ActionPolicyView>();
		for (kind in Actions.KINDS.vals()) {
			List.add(
				policies,
				{
					kind = ?kind;
					default_policy = ?Actions.defaultPolicy(kind);
					override_policy = governance.policyOverride(govState, kind);
					effective_policy = ?governance.effectivePolicy(govState, kind);
				}
			);
		};
		#ok({
			policies = ?List.toArray(policies);
			voting_period_ns = ?Int.abs(Governance.VOTING_PERIOD_NS);
			max_open_proposals = ?Governance.MAX_OPEN_PROPOSALS;
			max_open_per_proposer = ?Governance.MAX_OPEN_PER_PROPOSER;
			max_open_upgrade_proposals = ?Governance.MAX_OPEN_UPGRADE_PROPOSALS;
			max_proposal_history = ?Governance.MAX_PROPOSAL_HISTORY;
		});
	};

	/// Set (or clear, with a `null` policy) the per-engine override for an
	/// action kind. Super users only. Unknown kinds are rejected.
	public shared ({ caller }) func setActionPolicy(args : Types.SetActionPolicyArgs) : async Types.Result<()> {
		if (not isSuperUser(caller)) return #err(refused(caller, "setActionPolicy", [], #Unauthorized));
		let kind = switch (args.kind) {
			case (?k) k;
			case null return #err(#BadRequest("kind is required"));
		};
		let before = governance.policyOverride(govState, kind);
		let result = governance.setActionPolicy(govState, kind, args.policy);
		if (result == #ok(()) and before != args.policy) {
			logAudit({
				kind = AuditLog.POLICY_CHANGED;
				actor_id = ?caller;
				subject = null;
				canister_ids = [];
				role = null;
				detail = ?(kind # ": " # AuditLog.policyText(args.policy));
			});
		};
		result;
	};

	// --- subnet-membership tracking -------------------------------------
	//
	// Refresh the engine's own subnet membership from the NNS registry on a
	// timer (and once post-upgrade). The operator learns its own subnet id
	// from `ic0.subnet_self` (`Prim.canisterSubnet()`), then reads that
	// subnet's `membership` from the registry. Only a fully-successful
	// refetch replaces the cached nodes; a failure leaves the
	// last-known-good list untouched and only records `lastError`.

	func refreshNodes() : async () {
		// Resolve the operator's own subnet once and cache it.
		let subnetId = switch (subnetNodes.subnetId) {
			case (?id) id;
			case null {
				let id = Prim.canisterSubnet();
				nodesApi.recordSubnetId(subnetNodes, id);
				id;
			};
		};
		// `with timeout` makes this bounded-wait: the operator is on a
		// CloudEngine subnet, which rejects unbounded-wait off-subnet calls
		// (see `Registry.mo`). A reject is recorded, not propagated — a trap
		// would take down the timer's message.
		try {
			switch (await (with timeout = Registry.CALL_TIMEOUT_SECONDS) Registry.registry.get_subnet({ subnet_id = ?subnetId })) {
				case (#Ok(subnetRecord)) nodesApi.recordSuccess(subnetNodes, Registry.nodePrincipals(subnetRecord.membership));
				case (#Err(message)) nodesApi.recordError(subnetNodes, message);
			};
		} catch (e) {
			nodesApi.recordError(subnetNodes, Error.message(e));
		};
	};

	// --- OQL ------------------------------------------------------------
	//
	// The data surface for agents (service-discoverability): `schema` and
	// `execute` over the operator's own reads, behind the same gates (see
	// `Oql.mo`).

	transient let oqlRegistry : Oql.Registry = Oql.registry({
		members = func() = acl.members(members);
		canisters = func() = Array.map<Principal, Types.CanisterRecord>(CanisterRegistry.ids(canisterRegistry), canisterRecord);
		protectedCanisters = func() = protectedApi.list(protectedCanisters);
		customDomains = func() = domainsApi.list(domains);
		baseDomains = func() = domainsApi.list(baseDomains);
		nodes = nodesView;
		// The view's caller only fills `my_ballot`, which no entity has.
		proposals = func() = viewsOf(governance.listAll(govState), selfId);
		inferenceProviders = func() = Inference.list(inferenceProviders, func(id) = providerInferenceKey(id) != null);
	});

	func oqlAccess(caller : Principal) : Oql.Access = Oql.access(acl.isMember(members, caller));

	/// The OQL catalogue: the entities the caller may read, with their fields
	/// and edges, as JSON. A non-member sees only the public entities.
	public shared query ({ caller }) func schema() : async Text {
		Oql.schema(oqlRegistry, oqlAccess(caller));
	};

	/// Run one OQL query, a JSON object as text, and return its rows. Rejects
	/// a query that does not parse, names an unknown entity or field, or starts
	/// at an entity the caller may not read.
	public shared query ({ caller }) func execute(q : Text) : async Oql.Result {
		Oql.execute(oqlRegistry, q, oqlAccess(caller));
	};

	// --- http -----------------------------------------------------------

	/// Serve HTTP requests. Only `GET` of `/` (a page that opens the
	/// engine's console page), `/.well-known/ic-domains` (the
	/// engine's custom-domain list), `/.well-known/ic-architecture` (the
	/// service-discoverability manifest) and
	/// `/.well-known/ii-derivation-origin` (this operator's icp.net origin)
	/// return content; responses are certified so they validate at the HTTP
	/// Gateway. Read-only and callable by anyone.
	public query func http_request(req : HttpTypes.Request) : async HttpTypes.Response {
		http.handle(ct, req, domainsApi.list(domains), selfId, allInOne(), engineId, func(hash) = Map.get(appIcons, Text.compare, hash));
	};

	// --- governance timers ------------------------------------------------
	//
	// Registered at the END of the actor body so the sweep closure can see
	// the governance functions above. Timers are transient, so they are
	// re-armed on every install/upgrade: a one-shot sweep (also the
	// post-upgrade re-evaluation) plus a recurring sweep that keeps the
	// queue converging as thresholds/deadlines change.
	transient let _postUpgradeSweep = Timer.setTimer<system>(
		#nanoseconds(0),
		func() : async () { await sweepProposals() }
	);
	transient let _recurringSweep = Timer.recurringTimer<system>(
		#nanoseconds(Int.abs(Governance.TIMER_PERIOD_NS)),
		func() : async () { await sweepProposals() }
	);

	// --- node-tracking timers -------------------------------------------
	//
	// Refresh the subnet membership from the registry every 10 minutes, plus
	// a one-shot refetch on every install/upgrade (the cache is transient,
	// so it starts empty and must be repopulated after each upgrade). Same
	// transient / re-armed pattern as the governance sweep above.
	transient let NODE_REFRESH_PERIOD_NS : Nat = 600_000_000_000; // 10 minutes
	transient let _postUpgradeNodeRefresh = Timer.setTimer<system>(
		#nanoseconds(0),
		func() : async () { await refreshNodes() }
	);
	transient let _recurringNodeRefresh = Timer.recurringTimer<system>(
		#nanoseconds(NODE_REFRESH_PERIOD_NS),
		func() : async () { await refreshNodes() }
	);

	// --- member-report timers -------------------------------------------
	//
	// Report once on every install/upgrade, then hourly: the engine canister
	// may not have heard from this operator yet, and a report that failed
	// before is retried. Same transient / re-armed pattern as above.
	transient let _postUpgradeMembersReport = Timer.setTimer<system>(
		#nanoseconds(0),
		func() : async () { await reportMembers() }
	);
	transient let _recurringMembersReport = Timer.recurringTimer<system>(
		#nanoseconds(MemberReports.PERIOD_NS),
		func() : async () { await reportMembers() }
	);

	/// Every canister's files, and every bundle's config: a bundle whose
	/// config every canister took already is skipped.
	func sweepDomainFiles<system>() {
		for (id in Set.values(bundleConfigLeaversOwed)) Set.add(bundleConfigLeavers, Principal.compare, id);
		Set.clear(bundleConfigLeaversOwed);
		queueDomainFiles<system>(CanisterRegistry.ids(canisterRegistry));
		queueBundleConfig<system>(Array.map<Bundles.Bundle, Text>(Bundles.list(bundles), func(b) = b.name));
		// A canister with no domain is in no list above, so one that refused its
		// app's config (busy with a deploy, a failed call) is found here.
		queueAppConfig<system>(
			Array.filterMap<(Principal, Types.ConfigState), Principal>(
				Iter.toArray(Map.entries(configStates)),
				func((id, s)) = if ((s.status == ?#busy or s.status == ?#failed) and appConfigEligible(id)) ?id else null
			)
		);
	};

	// --- domain-file timers: once after every install and upgrade, then every 10 min ---
	transient let _postUpgradeDomainFiles = Timer.setTimer<system>(
		#nanoseconds(0),
		func() : async () {
			// A member signs in through its bundle only. A claim one made on an
			// outside list before (an operator from before members stopped
			// claiming) goes, and that list is written again; dropClaim keeps
			// the release bookkeeping.
			// Bundles follow the suites: one no suite stands for (written by an
			// operator from before suites signed in together) goes.
			syncSuiteBundles<system>();
			for (id in Bundles.canisterIds(bundles).vals()) dropClaim<system>(id);
			sweepDomainFiles<system>();
			await* reclaimAllGoverned<system>();
		}
	);
	transient let _recurringDomainFiles = Timer.recurringTimer<system>(
		#nanoseconds(DomainFiles.SWEEP_PERIOD_NS),
		func() : async () {
			sweepDomainFiles<system>();
			await* reclaimAllGoverned<system>();
		}
	);

	// --- bundle timer: every hour, a canister that left the engine leaves its bundle ---
	transient let _recurringBundleCheck = Timer.recurringTimer<system>(
		#nanoseconds(Int.abs(EngineCallers.CACHE_TTL_NS)),
		func() : async () { await* recheckBundleCanisters<system>() }
	);

	// --- IIG registration timer -------------------------------------------
	//
	// Re-armed on every install and upgrade until the engine is registered.
	armIigRegistration<system>();

	// --- Caffeine key timer -----------------------------------------------
	//
	// Re-armed on every install and upgrade while a `cic_` is missing.
	armCaffeineKey<system>();
};
