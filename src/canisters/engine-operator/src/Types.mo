/// engine-operator — shared type definitions.

module {
	/// A member's role. Each principal has exactly one role (see the
	/// `Members` map in `Acl.mo`).
	///   * `#PlatformAdmin`   — the platform administrator (exactly one).
	///   * `#EngineOwner`     — the engine owner (exactly one).
	///   * `#EngineAdmin`     — engine administrator (any number).
	///   * `#EngineDeveloper` — engine developer (any number).
	public type Role = {
		#PlatformAdmin;
		#EngineOwner;
		#EngineAdmin;
		#EngineDeveloper;
	};

	/// A principal paired with its role — the shared (candid) shape
	/// returned by `listUsers`.
	public type Member = {
		principal_id : Principal;
		role : Role;
	};

	/// Operational permissions a role may be granted. A role maps to many
	/// permissions (see `Acl.mo`). Extend as new capabilities appear.
	///   * `#CreateCanister` — create a canister via `create_canister` or
	///     `proxy` (granted to every role, `#EngineDeveloper` included).
	///
	/// This is a **wire-only** type: it is used in the candid interface
	/// (`getPermissions` / `hasPermission`) and to drive the static
	/// role→permission table in `Acl.mo`, but is deliberately NOT stored
	/// in stable memory. The role→permission mapping is derived from the
	/// static table in `Acl.defaultPermissionsFor`, so extending this
	/// variant is a pure wire change and never a stable-memory
	/// incompatibility.
	public type OpsPermission = {
		#ManageEngine;
		#ManageMembers;
		#Deploy;
		#ViewEngine;
		#CreateCanister;
		#ManageProtectedCanisters;
		#DeleteCanisters;
		#RefreshSubnetNodes;
		#ManageInference;
	};

	/// Install / upgrade arguments. The initial engine owner and
	/// platform admin are set on install only (see `main.mo`); the
	/// record is `opt` so more optional fields can be added later
	/// without breaking callers.
	public type InitArgs = {
		engine_owner : ?Principal;
		platform_admin : ?Principal;
		/// The engine-canister (engine management canister). NOT an ACL
		/// member: trusted only where `main.mo`'s `isEngineCanister` is
		/// checked.
		///
		/// Unlike the two singleton roles this is re-applied on every
		/// install, so a redeploy can correct it; a `null` leaves whatever
		/// is stored, making an upgrade that omits it a no-op rather than a
		/// wipe.
		engine_canister : ?Principal;
		/// The engine this operator serves, as the engine canister names it:
		/// what the operator reports its members under. Re-applied on every
		/// install like `engine_canister`, and a `null` likewise leaves what
		/// is stored; an operator that has none asks the engine canister by
		/// its subnet.
		engine_id : ?Text;
		/// The IIG orchestrator canister to register the engine with (see
		/// `Iig.mo`). Re-applied like `engine_canister`; until one is set,
		/// the operator does not register.
		iig_canister : ?Principal;
		/// The inference providers (see `Inference.mo`), as a whole.
		/// Re-applied like `engine_canister`; a malformed entry fails the
		/// install.
		inference_providers : ?[InferenceProviderConfig];
	};

	/// `base_url` is OpenAI's style, the API version included
	/// (`https://host/v1`). `default_model` is the model the operator puts in a
	/// request that names none, as the provider names it (`class/default`,
	/// `router`). Without one, such a request goes as it is.
	public type InferenceProviderConfig = {
		id : Text;
		name : Text;
		base_url : Text;
		default_model : ?Text;
	};

	/// Replaces the stored list as a whole.
	public type SetInferenceProvidersArgs = { providers : ?[InferenceProviderConfig] };

	public type SetInferenceProviderEnabledArgs = { provider : ?Text; enabled : ?Bool };

	/// `ready`: the operator holds a key the provider accepts.
	public type InferenceProviderView = {
		id : ?Text;
		name : ?Text;
		base_url : ?Text;
		enabled : ?Bool;
		ready : ?Bool;
	};

	public type ListInferenceProvidersResult = {
		providers : ?[InferenceProviderView];
	};

	/// A provider other than `iig`. For each key, `null` keeps it, `""` removes
	/// it, and other text sets it (`Inference.isValidKey`).
	public type SetInferenceProviderKeysArgs = {
		provider : ?Text;
		inference_key : ?Text;
		account_key : ?Text;
	};

	public type GetInferenceProviderKeysArgs = { provider : ?Text };

	/// `inference_key_hint`: the inference key's last 4 characters (`Inference.keyHint`).
	/// `account_key` in full.
	public type InferenceProviderKeys = {
		inference_key_hint : ?Text;
		account_key : ?Text;
	};

	/// `api_key` is null until the first registration attempt mints it.
	public type GetIigApiKeyResult = { api_key : ?Text };

	public type SetIigCanisterArgs = { iig_canister : ?Principal };

	/// `api_key` in one of IIG's formats (`Iig.isValidApiKey`).
	public type SetIigApiKeyArgs = { api_key : ?Text };

	/// `account_id` / `registered_at` are set once the current `iig_canister`
	/// has accepted the registration; the rest describes the attempts since
	/// the last install or upgrade. `next_attempt_at` is null when none is
	/// scheduled.
	public type GetIigRegistrationResult = {
		iig_canister : ?Principal;
		/// IIG's masked form of the key (`Iig.apiKeyHint`).
		api_key_hint : ?Text;
		account_id : ?Text;
		registered_at : ?Int;
		attempts : ?Nat;
		last_attempt_at : ?Int;
		last_error : ?Text;
		next_attempt_at : ?Int;
	};

	/// `createIigClaim` result: IIG's claim page with the one-time code, and
	/// when it stops working.
	public type CreateIigClaimResult = { url : ?Text; expires_at : ?Int };

	/// `getIigClaim` / `refreshIigClaim` result: IIG's answer when the
	/// operator last asked (`checked_at`); all null until it has.
	public type GetIigClaimResult = {
		claimed : ?Bool;
		claimed_at : ?Int;
		checked_at : ?Int;
	};

	/// `setEngineCanister` argument — the platform-admin backfill for
	/// operators installed before `InitArgs.engine_canister` existed.
	public type SetEngineCanisterArgs = { engine_canister : ?Principal };

	/// `getEngineCanister` result: the engine-canister principal, the engine
	/// the operator reports its members under (`null` until it knows), and
	/// how the last member report went (see `MemberReports.mo`).
	///   * `members_reported_at`  — nanoseconds since epoch of the last report
	///     the engine canister accepted (`null` since the last upgrade until
	///     one is accepted).
	///   * `members_report_error` — why the last attempt failed; `null` once
	///     one succeeds.
	public type GetEngineCanisterResult = {
		engine_canister : ?Principal;
		engine_id : ?Text;
		members_reported_at : ?Int;
		members_report_error : ?Text;
	};

	public type Error = {
		#Unauthorized;
		#NotFound;
		#BadRequest : Text;
		// A downstream call failed (e.g. a management-canister reject when
		// fanning out for fleet inspection). Carries the reject message so
		// the failure surfaces through `Result` instead of trapping.
		#Internal : Text;
	};

	public type Result<T> = { #ok : T; #err : Error };

	public func errorText(e : Error) : Text {
		switch (e) {
			case (#Unauthorized) "unauthorized";
			case (#NotFound) "not found";
			case (#BadRequest(m)) "bad request: " # m;
			case (#Internal(m)) "internal: " # m;
		};
	};

	// --- Public-API argument / result wrappers ---------------------------
	//
	// Convention: a public method's non-empty argument and its non-empty
	// success payload are carried in a dedicated `record` whose fields are
	// all `opt`. Wrapping bare scalars/collections in a per-method record
	// with optional fields is what keeps the candid interface
	// non-breaking: a future change can add, remove, or replace a field
	// without altering the method's argument/return type (candid treats an
	// absent `opt` field as `null`). So: no bare scalar or `vec` on the
	// wire — wrap it.
	//
	// This is about SCALAR/COLLECTION payloads, not variants. A `Result`
	// variant (`UnitResult`) is itself an extensible tag and is fine as a
	// return type; the wrapper convention applies to the `#ok` payload it
	// carries (which is why `#ok` is `()` here rather than a bare value).
	//
	// Exceptions: `create_canister` is intentionally left byte-compatible
	// with the cycles-ledger interface (see `Caffeine.mo`), and `proxy` with
	// the proxy canister's (see `Proxy.mo`) — their shapes are fixed by
	// those external interfaces and are NOT wrapped.

	/// `greet` result.
	public type GreetResult = { greeting : ?Text };

	/// `getRole` argument.
	public type GetRoleArgs = { principal_id : ?Principal };
	/// `getRole` / `myRole` result.
	public type RoleResult = { role : ?Role };

	// --- user management ---

	/// `addMember` argument. A `null` `principal_id`/`role` is a bad request.
	/// `name` is the new member's name, written when the add runs; `null` or
	/// blank adds no name.
	public type AddMemberArgs = {
		principal_id : ?Principal;
		role : ?Role;
		name : ?Text;
	};

	/// `removeMember` argument. A `null` `principal_id` is a bad request.
	public type RemoveMemberArgs = { principal_id : ?Principal };

	/// `enrollDeveloperFromRegistry` argument: the engine owner as the
	/// engine-canister records it, and the principal to enroll. A `null` field
	/// is a bad request.
	public type EnrollMemberArgs = {
		owner : ?Principal;
		principal_id : ?Principal;
	};

	/// `listMembers` result — the `principal -> role` map.
	public type ListMembersResult = { members : ?[Member] };

	// --- principal names ---

	/// `setPrincipalName` argument. A `null` `principal_id` is a bad request;
	/// a `null` or blank `name` clears the name.
	public type SetPrincipalNameArgs = {
		principal_id : ?Principal;
		name : ?Text;
	};

	/// A principal's name and its last write (`updated_at` in nanoseconds).
	public type PrincipalName = {
		principal_id : ?Principal;
		name : ?Text;
		updated_by : ?Principal;
		updated_at : ?Nat64;
	};

	/// `listPrincipalNames` result.
	public type ListPrincipalNamesResult = { names : ?[PrincipalName] };

	/// `createMemberInvite` argument. `engine_name` is what the page that
	/// opens the link shows; a `null` `role` is a bad request.
	public type CreateMemberInviteArgs = {
		name : ?Text;
		role : ?Role;
		engine_name : ?Text;
	};

	/// `createMemberInvite` result. `token` is in this result only.
	public type CreateMemberInviteResult = {
		invite_id : ?Nat;
		token : ?Text;
		expires_at : ?Int;
	};

	/// An open invite, as `listMemberInvites` returns it.
	public type MemberInvite = {
		invite_id : ?Nat;
		name : ?Text;
		role : ?Role;
		created_by : ?Principal;
		created_at : ?Int;
		expires_at : ?Int;
	};

	public type ListMemberInvitesResult = { invites : ?[MemberInvite] };

	public type RevokeMemberInviteArgs = { invite_id : ?Nat };

	/// `getMemberInvite` and `acceptMemberInvite` argument.
	public type MemberInviteTokenArgs = { token : ?Text };

	/// Where an invite stands for the caller. `declined`: the caller redeemed
	/// it and is not a member, and no proposal to add them is open.
	public type MemberInviteState = {
		#open;
		#awaiting_approval : { proposal_id : ?Nat };
		#joined;
		#declined;
	};

	/// What the link shows. `caller_role` is the caller's role on the engine.
	public type MemberInvitePreview = {
		engine_id : ?Text;
		engine_name : ?Text;
		name : ?Text;
		role : ?Role;
		invited_by : ?Principal;
		invited_by_name : ?Text;
		expires_at : ?Int;
		state : ?MemberInviteState;
		caller_role : ?Role;
	};

	public type AcceptMemberInviteResult = { state : ?MemberInviteState };

	/// `getEngineOwner` result.
	public type GetEngineOwnerResult = { engine_owner : ?Principal };
	/// `getPlatformAdmin` result.
	public type GetPlatformAdminResult = { platform_admin : ?Principal };

	/// `getPermissions` argument.
	public type GetPermissionsArgs = { role : ?Role };
	/// `getPermissions` result.
	public type GetPermissionsResult = { permissions : ?[OpsPermission] };

	/// `hasPermission` argument.
	public type HasPermissionArgs = { permission : ?OpsPermission };
	/// `hasPermission` result.
	public type HasPermissionResult = { has_permission : ?Bool };

	/// `setCaffeineEnabled` argument.
	public type SetCaffeineEnabledArgs = { enabled : ?Bool };

	/// `setCaffeineAccountApi` argument.
	public type SetCaffeineAccountApiArgs = { url : ?Text };

	/// A provider's answer as it came: IIG's account view, or Caffeine's
	/// (`renewCaffeineInferenceKey` never fills `body`).
	public type HttpReply = { status : ?Nat; body : ?Blob };

	/// `getCaffeineAccount` result. `inference_key_refused`: Caffeine answered the
	/// last inference call that used the operator's `cic_` with a 401.
	public type CaffeineAccountReply = {
		status : ?Nat;
		body : ?Blob;
		inference_key_refused : ?Bool;
	};

	/// `addDomain` / `removeDomain` argument. A `null` `domain` is a bad
	/// request.
	public type DomainArgs = { domain : ?Text };

	/// `listDomains` result — the engine's claimed custom-domain FQDNs.
	public type ListDomainsResult = { domains : ?[Text] };

	// --- canister registry ---------------------------------------------------

	public type CanisterDomainArgs = { canister_id : ?Principal; domain : ?Text };

	public type PlatformDomainMapping = { canister_id : Principal; domains : [Text] };

	/// The whole set; an empty one removes every platform subdomain.
	public type SetPlatformDomainsArgs = { mappings : ?[PlatformDomainMapping] };

	public type RefreshCanisterArgs = { canister_id : ?Principal };

	/// `#platform`: a subdomain the backend maps; `#owner`: the tenant's own domain.
	public type DomainSource = { #platform; #owner };

	public type CanisterDomain = { domain : ?Text; source : ?DomainSource };

	public type DomainFilesStatus = {
		#pending;
		#synced;
		/// Not certified-assets 0.4.3 or newer, or no code at all.
		#unsupported;
		/// A deploy, or a `proxy` call on the canister, was running.
		#busy;
		/// Changes only by proposal: a by-proposal canister, or a protected one.
		#governed;
		#failed : Text;
	};

	/// Times in ns since epoch.
	public type DomainFiles = {
		status : ?DomainFilesStatus;
		written_at : ?Int;
		checked_at : ?Int;
		/// The files last written hold the domains of the record, and so does the list of the canister the app signs in through when
		/// it takes the app; false until the first write after an upgrade.
		current : ?Bool;
	};

	/// Whether an app's domains go into the list of the canister its `/.well-known/ii-derivation-origin` names, the one whose
	/// `ii-alternative-origins` Internet Identity reads when the app signs in.
	public type LoginState = {
		/// That canister's next pass tells.
		#pending;
		/// Its own list names the app's canister address, so the app's domains are added to it.
		#confirmed;
		/// Its own list does not name the app's canister address: the engine adds nothing there.
		#notListed;
		/// It changes only through proposals.
		#governed;
		/// The engine writes no files there: not a canister on this engine, or the operator.
		#refused : Text;
		/// The app's `ii-derivation-origin` can't be read, or names no canister address.
		#unreadable : Text;
	};

	public type LoginCanister = { canister_id : ?Principal; state : ?LoginState };

	public type CanisterRecord = {
		canister_id : ?Principal;
		domains : ?[CanisterDomain];
		domain_files : ?DomainFiles;
		/// `null` while the app signs in as itself.
		login : ?LoginCanister;
		/// An owner marked it as the canister the apps its own list names sign in through (`setSignInCanister`).
		sign_in_canister : ?Bool;
		/// How it took the last config the operator sent it (`on_config_update`): its suite's, or its app's. `null` when the
		/// operator writes its files itself, or sent it none yet.
		config : ?ConfigState;
	};

	public type SetSignInCanisterArgs = { canister_id : ?Principal; enabled : ?Bool };

	public type GetCanisterRegistryResult = { canisters : ?[CanisterRecord] };

	// --- app records ------------------------------------------------------
	//
	// Which canisters form an app, its name, main canister, links and icon:
	// what the console used to read from each canister's `__META_*`
	// variables (see `AppRecords.mo`).

	/// `#direct`: written with `setApp`, and the canisters' variables are
	/// ignored from then on. `#imported`: built from the variables, and
	/// rebuilt when they change.
	public type AppSource = { #direct; #imported };

	/// A canister of an app and its own name ("Frontend").
	public type AppCanister = { canister_id : ?Principal; name : ?Text };

	/// The whole record: `canisters` replaces the app's list, and a field
	/// left out clears it. `icon` is a picture for the operator to serve at
	/// `/icons/<its SHA-256 in hex>`, which `icon_path` must then end with; a
	/// call without one keeps the icons already served.
	public type SetAppArgs = {
		key : ?Text;
		name : ?Text;
		canisters : ?[AppCanister];
		main_canister : ?Principal;
		base_url : ?Text;
		open_url : ?Text;
		icon_path : ?Text;
		icon : ?Blob;
		site_protection_secret_path : ?Text;
		caffeine_chat_url : ?Text;
		description : ?Text;
	};

	/// A picture an app's writer gave the operator to serve as its icon.
	/// `sha256` is the hash of `data`, kept so certifying it again after an
	/// upgrade costs no hashing.
	public type AppIcon = { content_type : Text; data : Blob; sha256 : Blob };

	public type App = {
		key : ?Text;
		name : ?Text;
		canisters : ?[AppCanister];
		main_canister : ?Principal;
		base_url : ?Text;
		open_url : ?Text;
		icon_path : ?Text;
		site_protection_secret_path : ?Text;
		caffeine_chat_url : ?Text;
		description : ?Text;
		source : ?AppSource;
		updated_by : ?Principal;
		updated_at : ?Nat64;
	};

	/// What a canister's variables ask for, when the import could not
	/// accept it: `key` is the app it asks to join, `name` that app's name
	/// and `canister_name` its own.
	public type AppRequest = {
		canister_id : ?Principal;
		key : ?Text;
		name : ?Text;
		canister_name : ?Text;
		main : ?Bool;
		base_url : ?Text;
		open_url : ?Text;
		icon_path : ?Text;
		site_protection_secret_path : ?Text;
		caffeine_chat_url : ?Text;
		description : ?Text;
		reason : ?Text;
		denied : ?Bool;
		seen_at : ?Nat64;
	};

	/// Apps shown together under one name. `apps` holds app keys; an app
	/// belongs to one suite at most.
	public type AppSuite = {
		key : ?Text;
		name : ?Text;
		apps : ?[Text];
		base_url : ?Text;
		icon_path : ?Text;
		/// The app the others sign in through; null when each signs in on its own.
		sign_in_app : ?Text;
		/// Each app of the suite gets a platform subdomain made from its key
		/// and the suite's. The platform maps the names; see `setSuite`.
		subdomain : ?Bool;
		updated_by : ?Principal;
		updated_at : ?Nat64;
	};

	/// The whole suite: `apps` replaces its list, and a field left out
	/// clears it.
	public type SetSuiteArgs = {
		key : ?Text;
		name : ?Text;
		apps : ?[Text];
		base_url : ?Text;
		icon_path : ?Text;
		/// One of `apps`: every app of the suite signs in through its main
		/// canister, so a person has one identity in all of them.
		sign_in_app : ?Text;
		/// Needed to change or drop the sign-in app of a suite that has one:
		/// every user of the suite's apps gets a new identity.
		force_sign_in : ?Bool;
		/// `true`: the platform gives each app of the suite a subdomain of
		/// the engine's domain, made from the app's key and the suite's.
		/// Left out or `false`: it gives none, and keeps the ones it gave.
		subdomain : ?Bool;
	};

	public type RemoveSuiteArgs = { key : ?Text };

	/// A canister of an app in a manifest. `name` is its name in `icp.yaml`,
	/// which the app's `main` refers to. `label_` (`label` in Candid) is the
	/// name the app shows for it ("Frontend").
	public type ManifestCanister = {
		name : ?Text;
		label_ : ?Text;
		canister_id : ?Principal;
	};

	/// One app of a manifest. `main` is the `name` of one of `canisters`.
	public type ManifestApp = {
		key : ?Text;
		name : ?Text;
		description : ?Text;
		icon_path : ?Text;
		main : ?Text;
		canisters : ?[ManifestCanister];
	};

	/// `sign_in` is the key of one of the manifest's apps.
	public type ManifestSuite = {
		key : ?Text;
		name : ?Text;
		sign_in : ?Text;
		/// As `SetSuiteArgs.subdomain`.
		subdomain : ?Bool;
	};

	/// A bundle's `icp_appmanifest.yaml` with the ids of its deployed
	/// canisters: every app, and the suite they form when there is one.
	public type ApplyManifestArgs = {
		suite : ?ManifestSuite;
		apps : ?[ManifestApp];
	};

	/// `canisters`: the canisters outside any app the operator keeps an entry
	/// for: named alone, waiting, or taken out of an app with `setApp`.
	public type GetAppsResult = {
		apps : ?[App];
		canisters : ?[AppCanister];
		requests : ?[AppRequest];
		suites : ?[AppSuite];
	};

	public type RemoveAppArgs = { key : ?Text };

	/// A canister of a suite that signs in through one app: its name in the
	/// suite (`<app>/<canister>`), the app it belongs to, the domains it is
	/// served at now, and how it took the last `on_config_update`.
	public type SuiteCanister = {
		name : ?Text;
		canister_id : ?Principal;
		app : ?Text;
		domains : ?[Text];
		config : ?ConfigState;
	};

	/// `#unsupported`: the canister has no `on_config_update`, so it is
	/// taken not to need one. `#busy`: it refused while a deploy was
	/// writing to it; the operator tries again at its next sweep.
	public type ConfigStatus = { #pending; #applied; #unsupported; #busy; #failed };

	public type ConfigState = { status : ?ConfigStatus; message : ?Text; at : ?Int };

	/// Send the suite's config to every canister of it again, as after a
	/// change, even when nothing changed since the last send.
	public type PushSuiteConfigArgs = { key : ?Text };

	/// A suite with a sign-in app, as the operator sends it: its canisters,
	/// the one they sign in through, and how each took the config.
	public type SuiteConfigView = {
		suite : ?Text;
		sign_in : ?Principal;
		canisters : ?[SuiteCanister];
	};

	public type GetSuiteConfigsResult = { suites : ?[SuiteConfigView] };

	/// What an entry of the activity log is about (`ActivityLog.Kind`).
	public type ActivityKind = {
		#configSent;
		#domainAdded;
		#domainRemoved;
		#platformDomainsSet;
		#signInCanisterSet;
		#appSet;
		#appRemoved;
		#suiteSet;
		#suiteRemoved;
		#manifestApplied;
		#signInReadFailed;
		#controllerJoined;
		#filesWritten;
	};

	/// One thing the operator did: when (nanoseconds), to which canister when
	/// it concerns one, for which caller (`null` on the operator's own
	/// timers), and a line of detail. `id` grows by one per entry and starts
	/// again at zero after an upgrade.
	public type ActivityEntry = {
		id : ?Nat;
		at : ?Int;
		kind : ?ActivityKind;
		canister_id : ?Principal;
		caller : ?Principal;
		detail : ?Text;
	};

	/// `listActivity` argument: newest first, at most `limit` entries (100
	/// when null), older than `before_id` when given.
	public type ListActivityArgs = { before_id : ?Nat; limit : ?Nat };

	public type ListActivityResult = { entries : ?[ActivityEntry] };

	/// One change made without a proposal, or a refused call. `kind` is a string of `AuditLog.mo`
	/// (`member.added`), and a client shows one it does not know as it is.
	/// `at` is in nanoseconds, `actor_id` is on whose authority the change was
	/// made, `count` how many times in a row the entry stands for.
	public type AuditEvent = {
		seq : ?Nat;
		at : ?Int;
		kind : ?Text;
		actor_id : ?Principal;
		subject : ?Principal;
		canister_ids : ?[Principal];
		role : ?Role;
		detail : ?Text;
		count : ?Nat;
	};

	/// `listAuditEvents` argument: newest first, at most `limit` entries (100
	/// when null, and never more), older than `before_seq` when given.
	public type ListAuditEventsArgs = { before_seq : ?Nat; limit : ?Nat };

	public type ListAuditEventsResult = {
		events : ?[AuditEvent];
		oldest_seq : ?Nat;
	};

	public type SuiteMemberArgs = { canister_id : ?Principal };

	public type SuiteMemberResult = { member : ?Bool };

	/// The asker's suite; every field null for an asker in none.
	public type SuitePeersResult = {
		suite : ?Text;
		sign_in : ?Principal;
		canisters : ?[SuiteCanister];
	};

	public type ResolveArgs = { suite : ?Text; name : ?Text };

	public type ResolveResult = { suite : ?Text; canister_id : ?Principal };

	public type SignInOfArgs = { canister_id : ?Principal };

	public type SignInOfResult = { suite : ?Text; sign_in : ?Principal };

	public type CanisterOfDomainArgs = { domain : ?Text };

	public type CanisterOfDomainResult = { canister_id : ?Principal };

	public type DomainsOfCanisterArgs = { canister_id : ?Principal };

	public type DomainsOfCanisterResult = { domains : ?[Text] };

	public type ReleaseCanistersArgs = { canister_ids : ?[Principal] };

	public type ImportAppRecordsArgs = { canister_ids : ?[Principal] };

	public type ImportFailure = { canister_id : Principal; reason : Text };

	public type ImportAppRecordsResult = {
		accepted : ?[Principal];
		pending : ?[Principal];
		released : ?[Principal];
		failed : ?[ImportFailure];
	};

	public type ResolveAppRequestArgs = { key : ?Text; accept : ?Bool };

	// --- all-in-one node config ------------------------------------------
	//
	// What an all-in-one engine node needs to run its `ic-gateway` and
	// terminate TLS for the engine: the base domains it serves, a DNS
	// provider API (for the ACME dns-01 challenge), and an ACME account.
	//
	// Base domains are the zones the engine SERVES — distinct from the
	// custom domains above, which are FQDNs a tenant points AT the engine
	// and which are served certified at `/.well-known/ic-domains`.
	//
	// Read access is split by field, not just by method: an ACL member may
	// see the DNS API URL and the ACME `id`/`directory`, but only the
	// engine's own nodes may see the API key and `key_pkcs8`. Hence the
	// separate node-only endpoints rather than one redacted payload — a
	// caller can always tell "unset" from "not yours to see".

	/// `addBaseDomain` / `removeBaseDomain` argument. A `null` `domain` is a
	/// bad request.
	public type BaseDomainArgs = { domain : ?Text };

	/// `listBaseDomains` result — the zones the engine serves. Readable by
	/// any ACL member and by the engine's own nodes.
	public type ListBaseDomainsResult = { base_domains : ?[Text] };

	/// `setDnsApi` argument. One key, many endpoints: the credential
	/// authenticates against the DNS service rather than a single host.
	///
	/// `urls` is required and must be non-empty — it REPLACES the stored
	/// list. Omitting `key` **keeps the existing one**, or generates one (20
	/// random characters — see `DnsApi.keyFromEntropy`) when there is none
	/// yet; that is the expected path when the DNS API is ours. So editing
	/// the endpoint list never rotates the secret out from under a node
	/// mid-renewal. Pass an explicit `key` to adopt a credential issued
	/// elsewhere, or to rotate deliberately. An explicitly empty `key` is a
	/// bad request: that is a mistake, not a request to generate.
	public type SetDnsApiArgs = {
		urls : ?[Text];
		key : ?Text;
	};

	/// `getDnsApiUrls` result — the endpoints only, no credential. Readable
	/// by any ACL member and by the engine's own nodes. `null` until
	/// `setDnsApi` has run.
	public type GetDnsApiUrlsResult = { urls : ?[Text] };

	/// `setAcmeAccount` argument — the fields of
	/// `instant_acme::AccountCredentials`. All three are required (see
	/// `Acme.mo` for why `directory` is not optional here).
	public type SetAcmeAccountArgs = {
		id : ?Text;
		key_pkcs8 : ?Text;
		directory : ?Text;
	};

	/// `getAcmeAccountInfo` result — the non-secret half of the ACME
	/// account. Readable by any ACL member and by the engine's own nodes;
	/// deliberately carries NO key material. `null` fields until
	/// `setAcmeAccount` has run.
	public type GetAcmeAccountInfoResult = {
		id : ?Text;
		directory : ?Text;
	};

	/// `getHttpGatewayConfig` result — the first of the two node-only
	/// endpoints: everything the node's `ic-gateway` needs to serve the
	/// engine's DNS, in one call. Carries the API key, so it is readable
	/// ONLY by the engine's own nodes.
	public type GetHttpGatewayConfigResult = {
		base_domains : ?[Text];
		dns_api_urls : ?[Text];
		dns_api_key : ?Text;
	};

	/// `getHttpGatewayAcmeCredentials` result — the second node-only
	/// endpoint: the full ACME account, `key_pkcs8` included, so the node's
	/// `ic-gateway` can build an `instant_acme::AccountCredentials` from it.
	/// Readable ONLY by the engine's own nodes.
	public type GetHttpGatewayAcmeCredentialsResult = {
		id : ?Text;
		key_pkcs8 : ?Text;
		directory : ?Text;
	};

	// --- fleet inspection ------------------------------------------------

	/// An inclusive canister-id range `[start, end]` on the engine's subnet.
	public type CanisterIdRange = {
		start : Principal;
		end : Principal;
	};

	/// `list_canisters` result — the canister-id ranges on the engine's
	/// subnet.
	public type ListCanistersResult = { ranges : ?[CanisterIdRange] };

	// --- subnet nodes ----------------------------------------------------
	//
	// The node ids that make up the engine's own subnet, tracked on a timer
	// from the NNS registry (see `Nodes.mo` / `Registry.mo`). Publicly
	// readable; the freshness metadata lets a caller tell a stale / failing
	// refetch apart from a healthy one.

	/// `getNodes` / `refreshSubnetNodes` result — the tracked subnet
	/// membership plus freshness metadata. Every field is `opt` per the
	/// wrapper convention.
	///   * `subnet_id`       — the engine's subnet, resolved from
	///     `ic0.subnet_self` (`null` until the first refresh runs).
	///   * `node_ids`        — the node ids in the engine's subnet, sorted.
	///   * `last_success_at` — nanoseconds since epoch of the last
	///     SUCCESSFUL refetch (`null` before the first one completes).
	///   * `last_error`      — the message of the most recent FAILED refetch
	///     (`null` when the last refetch succeeded).
	public type GetNodesResult = {
		subnet_id : ?Principal;
		node_ids : ?[Principal];
		last_success_at : ?Int;
		last_error : ?Text;
	};

	/// `canisterStatus` argument — the canister to report on.
	public type CanisterStatusArgs = { canister_id : ?Principal };

	/// A canister's run state.
	public type CanisterStatus = { #running; #stopping; #stopped };

	/// A canister environment variable.
	public type EnvironmentVariable = { name : Text; value : Text };

	/// Per-store memory breakdown (mirrors the management canister's
	/// `memory_metrics`).
	public type MemoryMetrics = {
		wasm_memory_size : ?Nat;
		stable_memory_size : ?Nat;
		global_memory_size : ?Nat;
		wasm_binary_size : ?Nat;
		custom_sections_size : ?Nat;
		canister_history_size : ?Nat;
		wasm_chunk_store_size : ?Nat;
		snapshots_size : ?Nat;
	};

	/// Cumulative query-call stats (mirrors the management canister's
	/// `query_stats`).
	public type QueryStats = {
		num_calls_total : ?Nat;
		num_instructions_total : ?Nat;
		request_payload_bytes_total : ?Nat;
		response_payload_bytes_total : ?Nat;
	};

	/// `canisterStatus` result — the fields the frontend renders, drawn from
	/// the management canister's `canister_status`, plus `created_by`. Every
	/// field is `opt` per the wrapper convention; the operator populates them
	/// all but `created_by`.
	public type CanisterStatusResult = {
		status : ?CanisterStatus;
		cycles : ?Nat;
		memory_size : ?Nat;
		module_hash : ?Blob;
		idle_cycles_burned_per_day : ?Nat;
		controllers : ?[Principal];
		freezing_threshold : ?Nat;
		reserved_cycles_limit : ?Nat;
		wasm_memory_limit : ?Nat;
		compute_allocation : ?Nat;
		memory_allocation : ?Nat;
		environment_variables : ?[EnvironmentVariable];
		memory_metrics : ?MemoryMetrics;
		query_stats : ?QueryStats;
		/// The caller of the `create_canister` or `proxy` call through which
		/// the operator created the canister. `null` for a canister it did
		/// not create, or created before it kept a record.
		created_by : ?Principal;
	};

	/// `canisterMetrics` argument — the canister to report on.
	public type CanisterMetricsArgs = { canister_id : ?Principal };

	/// Cycles consumed per category (mirrors the management canister's
	/// `cycles_consumed`).
	public type CyclesConsumed = {
		memory : ?Nat;
		compute_allocation : ?Nat;
		ingress_induction : ?Nat;
		instructions : ?Nat;
		request_and_response_transmission : ?Nat;
		uninstall : ?Nat;
		canister_creation : ?Nat;
		http_outcalls : ?Nat;
		burned_cycles : ?Nat;
	};

	/// `canisterMetrics` result — the cycles-consumed breakdown from the
	/// management canister's `canister_metrics`. Every field is `opt` per
	/// the wrapper convention; the operator populates them all.
	public type CanisterMetricsResult = { cycles_consumed : ?CyclesConsumed };

	/// `canisterLogs` argument — the canister whose logs to read.
	public type CanisterLogsArgs = { canister_id : ?Principal };

	/// One entry of a canister's log (mirrors the management canister's
	/// `canister_log_record`). `content` is the raw bytes the canister
	/// printed, usually UTF-8.
	public type CanisterLogRecord = {
		idx : ?Nat64;
		timestamp_nanos : ?Nat64;
		content : ?Blob;
	};

	/// `canisterLogs` result — the newest log entries that fit the reply
	/// size limit, oldest first.
	public type CanisterLogsResult = { records : ?[CanisterLogRecord] };

	// --- protected canisters ---------------------------------------------
	//
	// A protected canister is one whose SOLE controller is this operator.
	// See `Protected.mo` / `main.mo` for the protect / unprotect semantics.

	/// `protectCanisters` / `unprotectCanisters` argument. A `null` / empty
	/// `canister_ids` is a bad request.
	public type ProtectCanistersArgs = { canister_ids : ?[Principal] };

	/// A canister whose controllers the operator could not replace, with the
	/// controllers still to remove (the current set minus the operator).
	public type ProtectFailure = {
		canister_id : Principal;
		controllers_to_remove : [Principal];
	};

	/// `protectCanisters` success payload — the protected ids.
	public type ProtectCanistersResult = { protected : ?[Principal] };

	/// `protectCanisters` response: `#ok` (all protected), `#failed` (the
	/// per-canister report of rejected controller changes; nothing
	/// protected), or `#err`.
	public type ProtectCanistersResponse = {
		#ok : ProtectCanistersResult;
		#failed : { failures : ?[ProtectFailure] };
		#err : Error;
	};

	/// `unprotectCanisters` success payload — the ids unprotected in this
	/// call. Ids that were not protected are skipped and omitted.
	public type UnprotectCanistersResult = { unprotected : ?[Principal] };

	/// `listProtectedCanisters` result — the engine's protected canister ids.
	public type ListProtectedCanistersResult = { canister_ids : ?[Principal] };

	// --- canister snapshots ----------------------------------------------
	//
	// Snapshots let a protected canister be rolled back. Listing is open to
	// any engine member; taking is a direct call (owner / platform admin /
	// admin); restoring and deleting are proposal-only (see
	// `#RestoreCanisterSnapshot` / `#DeleteCanisterSnapshot`).

	/// A canister snapshot's metadata, mirroring the management canister's
	/// `snapshot` record. All fields `opt` per the wrapper convention.
	public type SnapshotView = {
		id : ?Blob;
		taken_at_timestamp : ?Nat64;
		total_size : ?Nat64;
	};

	/// `listCanisterSnapshots` / `takeCanisterSnapshot` argument. A `null`
	/// `canister_id` is a bad request.
	public type SnapshotCanisterArgs = { canister_id : ?Principal };

	/// `listCanisterSnapshots` result — the canister's snapshots.
	public type ListCanisterSnapshotsResult = { snapshots : ?[SnapshotView] };

	/// `takeCanisterSnapshot` success payload — the snapshot just taken.
	public type TakeCanisterSnapshotResult = { snapshot : ?SnapshotView };

	/// `#RestoreCanisterSnapshot` payload — restore a single PROTECTED
	/// canister to `snapshot_id`. A `null` field is a bad request.
	public type RestoreCanisterSnapshotArgs = {
		canister_id : ?Principal;
		snapshot_id : ?Blob;
	};

	/// `#DeleteCanisterSnapshot` payload — delete one snapshot of a single
	/// PROTECTED canister. A `null` field is a bad request.
	public type DeleteCanisterSnapshotArgs = {
		canister_id : ?Principal;
		snapshot_id : ?Blob;
	};

	// --- governance ------------------------------------------------------
	//
	// Wire types for the proposal/voting layer (see `Governance.mo` /
	// `Actions.mo`). The variants below are wire-and-heap only; only a
	// frozen stored form is persisted (see `Governance.mo`), so they can
	// grow without an M0170 stable-memory incompatibility.

	/// A single governed action, a normal extensible candid variant.
	///   * `#AddMember`          — grant a member a role.
	///   * `#RemoveMember`       — revoke a member's role.
	///   * `#DeleteCanisters`    — stop + delete a batch of canisters (protected
	///     or not) + unmark any that were protected. Going through governance
	///     is what authorizes deleting protected canisters; deleting
	///     NON-protected ones can also use the direct `deleteCanisters`
	///     endpoint (no proposal).
	///   * `#ProtectCanisters`   — mark a batch protected (operator-sole-controlled).
	///   * `#UnprotectCanisters` — hand a batch back to the proposer + unmark.
	///   * `#UpgradeCanister`    — install/reinstall/upgrade the code of a
	///     single PROTECTED canister. The only path to change a protected
	///     canister's code (the operator is its sole controller); the target
	///     must be in the protected set and may never be the operator itself.
	///   * `#RestoreCanisterSnapshot` — restore a single PROTECTED canister to
	///     one of its snapshots. Same protected-only / not-self rules as
	///     `#UpgradeCanister`.
	///   * `#DeleteCanisterSnapshot` — delete one snapshot of a single
	///     PROTECTED canister. Same protected-only / not-self rules.
	public type ProposalAction = {
		#AddMember : AddMemberArgs;
		#RemoveMember : RemoveMemberArgs;
		#DeleteCanisters : DeleteCanistersArgs;
		#ProtectCanisters : ProtectCanistersArgs;
		#UnprotectCanisters : ProtectCanistersArgs;
		#UpgradeCanister : UpgradeCanisterArgs;
		#RestoreCanisterSnapshot : RestoreCanisterSnapshotArgs;
		#DeleteCanisterSnapshot : DeleteCanisterSnapshotArgs;
	};

	/// `#DeleteCanisters` payload — the batch of canisters to stop + delete.
	/// All-`opt` per the wrapper convention so the shape can evolve without
	/// breaking previously stored payload blobs.
	public type DeleteCanistersArgs = { canister_ids : ?[Principal] };

	// --- upgrade canister ------------------------------------------------
	//
	// The `#UpgradeCanister` governed action installs, reinstalls, or
	// upgrades the code of a single protected canister via the management
	// canister's `install_code`. It exists ONLY as a governed action —
	// there is no direct endpoint — because a protected canister's sole
	// controller is the operator, so this is the only way to change its code.

	/// The install mode passed to `install_code`. Only `#reinstall`
	/// (wipe + install fresh) and `#upgrade` (preserve stable memory) —
	/// `#install` is omitted since the target is always an existing protected
	/// canister, never an empty one.
	public type CanisterInstallMode = {
		#reinstall;
		#upgrade;
	};

	/// The wasm-memory-persistence option for an `#upgrade`. `#keep` (preserve
	/// main memory) is REQUIRED to upgrade an enhanced-orthogonal-persistence
	/// (Motoko-default) canister; `#replace` discards it.
	public type WasmMemoryPersistence = {
		#keep;
		#replace;
	};

	/// `#UpgradeCanister` payload.
	///
	/// The proposer supplies the gzip `wasm_module`, an optional `arg`, and
	/// the SHA-256 of each; the operator recomputes and rejects a mismatch at
	/// submission. `wasm_module` / `arg` are kept only while the proposal is
	/// open and nulled once it settles (see `Governance.redact`);
	/// `wasm_sha256` / `arg_sha256` are retained for audit.
	public type UpgradeCanisterArgs = {
		canister_id : ?Principal;
		mode : ?CanisterInstallMode;
		wasm_module : ?Blob;
		arg : ?Blob;
		wasm_sha256 : ?Blob;
		arg_sha256 : ?Blob;
		/// Skip the canister's `pre_upgrade` hook. Defaults to `false`.
		skip_pre_upgrade : ?Bool;
		/// The `#upgrade` memory option (use `#keep` for an
		/// orthogonally-persistent canister); `null` forwards nothing.
		wasm_memory_persistence : ?WasmMemoryPersistence;
		/// Snapshot the canister before upgrading so a bad upgrade can be
		/// rolled back; a snapshot failure aborts. Defaults to `false`.
		take_snapshot : ?Bool;
	};

	/// The adoption rule attached to an action kind. One policy value per
	/// kind (not per role, not per payload). Wire/runtime variant; the
	/// persisted form is the frozen `StoredPolicy` record (see
	/// `Governance.mo`), so this variant stays freely extensible.
	///   * `#None`      — no approvals; execute immediately, recorded on chain.
	///   * `#Approvals` — `count` approvals from non-proposer admins.
	///   * `#Majority`  — strictly more than `percent` % of eligible voters.
	///   * `#Unanimous` — every eligible voter approves.
	/// Every rule but `#None` needs at least one approval, and counts only
	/// the ballots of the current admins.
	public type Policy = {
		#None;
		#Approvals : { count : ?Nat };
		#Majority : { percent : ?Nat };
		#Unanimous;
	};

	/// A single voter's ballot on a proposal.
	public type Ballot = { #approve; #reject };

	/// A cast ballot paired with the principal that cast it — the per-voter
	/// record surfaced by the proposal getters so the UI can show who voted
	/// what.
	public type BallotView = {
		voter : Principal;
		ballot : Ballot;
	};

	/// A proposal's lifecycle status.
	///   * `#open`      — accepting votes.
	///   * `#adopted`   — threshold met, execution not yet finished.
	///   * `#executed`  — action ran successfully.
	///   * `#failed`    — adopted but execution returned/trapped with an error.
	///   * `#rejected`  — explicitly defeated (adoption became impossible).
	///   * `#expired`   — deadline passed without a decision.
	///   * `#cancelled` — withdrawn by the proposer or vetoed by a super user.
	public type ProposalStatus = {
		#open;
		#adopted;
		#executed;
		#failed;
		#rejected;
		#expired;
		#cancelled;
	};

	/// The public read view of a proposal. `kind` and `summary` are always
	/// present (so even a stale client can render an unknown action);
	/// `action` is `opt` inside the record so an old client that doesn't
	/// know a new tag decodes it as `null` instead of failing. `approvals` /
	/// `rejects` count the ballots that count: those of the current admins
	/// other than the proposer. `ballots` is the per-voter breakdown (who
	/// voted what), a since-removed admin ballot included. `decided_at_ns` is set once the
	/// proposal leaves `#open` (adopted / rejected / expired / cancelled).
	public type ProposalView = {
		id : ?Nat;
		proposer : ?Principal;
		kind : ?Text;
		summary : ?Text;
		action : ?ProposalAction;
		policy : ?Policy;
		status : ?ProposalStatus;
		created_at_ns : ?Int;
		deadline_ns : ?Int;
		decided_at_ns : ?Int;
		approvals : ?Nat;
		rejects : ?Nat;
		ballots : ?[BallotView];
		my_ballot : ?Ballot;
		failure_reason : ?Text;
	};

	/// `submitProposal` argument.
	public type SubmitProposalArgs = {
		action : ?ProposalAction;
		summary : ?Text;
	};

	/// `submitProposal` success payload — the created proposal's id and its
	/// (possibly already terminal, for super-user / `#None` auto-execute)
	/// status.
	public type SubmitProposalResult = {
		proposal_id : ?Nat;
		status : ?ProposalStatus;
	};

	/// `vote` argument.
	public type VoteArgs = {
		proposal_id : ?Nat;
		ballot : ?Ballot;
	};

	/// `cancelProposal` argument.
	public type CancelProposalArgs = { proposal_id : ?Nat };

	/// `nudgeProposal` argument.
	public type NudgeProposalArgs = { proposal_id : ?Nat };

	/// `nudgeProposal` success payload — the proposal's status after
	/// re-evaluation.
	public type NudgeProposalResult = { status : ?ProposalStatus };

	/// `getProposal` argument.
	public type GetProposalArgs = { proposal_id : ?Nat };

	/// `getProposal` result.
	public type GetProposalResult = { proposal : ?ProposalView };

	/// `listOpenProposals` result — the actionable open queue (bounded by
	/// `MAX_OPEN_PROPOSALS`, unpaginated).
	public type ListOpenProposalsResult = { proposals : ?[ProposalView] };

	/// `listProposals` argument — full history, cursor-paginated
	/// (descending by id), with an optional status filter.
	public type ListProposalsArgs = {
		status : ?ProposalStatus;
		before_id : ?Nat;
		limit : ?Nat;
	};

	/// `listProposals` result.
	public type ListProposalsResult = { proposals : ?[ProposalView] };

	/// Per-action policy view returned by `getGovernanceSettings`: the code
	/// default, the stored override (if any), and the resulting effective
	/// policy.
	public type ActionPolicyView = {
		kind : ?Text;
		default_policy : ?Policy;
		override_policy : ?Policy;
		effective_policy : ?Policy;
	};

	/// `getGovernanceSettings` result — per-kind policies plus the code
	/// constants the frontend renders ("needs N approvals", voting period,
	/// caps).
	public type GetGovernanceSettingsResult = {
		policies : ?[ActionPolicyView];
		voting_period_ns : ?Nat;
		max_open_proposals : ?Nat;
		max_open_per_proposer : ?Nat;
		max_open_upgrade_proposals : ?Nat;
		max_proposal_history : ?Nat;
	};

	/// `setActionPolicy` argument — set (or, with a `null` `policy`, clear)
	/// the per-engine override for an action kind. Super users only.
	public type SetActionPolicyArgs = {
		kind : ?Text;
		policy : ?Policy;
	};
};
