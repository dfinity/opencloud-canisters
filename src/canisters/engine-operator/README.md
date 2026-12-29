# engine-operator (Motoko)

> This folder is published as is, with every OpenCloud release, to
> [dfinity/opencloud-canisters](https://github.com/dfinity/opencloud-canisters),
> which is public: write the code, its comments and this
> README for its readers. Changes are made in OpenCloud's own repository.

Per-engine operator canister. Lives on every engine alongside the
engine's other canisters and hosts operator-facing functionality.

> Scope of this first PR: **skeleton only.** The canister exposes a
> single `greet` method that greets its caller. It exists so the
> operator surface can grow additively behind a stable, extensible
> interface. Structure (migration chain, extensible init args,
> lint/build wiring) mirrors the sibling `engine-canister`.

## In-scope operations

The operator has grown past the original skeleton. Today it hosts:

1. **Access control** (`Acl.mo`) — a `principal -> role` members map with
   role reads (`greet`, `getRole`, `myRole`, `listMembers`,
   `getEngineOwner`, `getPlatformAdmin`) and permission reads
   (`getPermissions`, `hasPermission`). Seeded install-only; mutations are
   still deferred.
2. **Caffeine integration** (`Caffeine.mo`) — a cycles-ledger-compatible
   `create_canister` plus `getCaffeineSettings` / `setCaffeineEnabled`.
3. **Custom domains** (`Domains.mo` / `Http.mo`) — `addDomain`,
   `removeDomain`, `listDomains`, served certified at
   `/.well-known/ic-domains` via `http_request`.
4. **Fleet inspection** (`Management.mo`) — read-only methods that surface
   the engine's subnet to its members (`list_canisters`, and — as the stack
   grows — canister status and metrics). See "Fleet inspection" below.
5. **Governance** (`Governance.mo` / `Actions.mo`) — a proposal + voting
   layer over the operator's privileged mutations. See "Governance" below.
6. **Protected canisters** (`Protected.mo`) — a set of canister ids whose
   sole controller is this operator. See "Protected canisters" below.
7. **All-in-one node config** (`DnsApi.mo` / `Acme.mo`, base domains in
   `Domains.mo`) — what a node needs to run its `ic-gateway` and terminate
   TLS for the engine. See "All-in-one node config" below.
8. **Management-canister proxy** (`Proxy.mo`) — lets an agent on ICP MCP
   create canisters on the engine and install wasm into them; compatible
   with `icp deploy --proxy <operator>` too. See "Management-canister
   proxy" below.
9. **Member reports** (`MemberReports.mo` / `EngineCanister.mo`) — the
   whole member list, sent to the engine canister so it can list the engine
   for every member. See "Member reports" below.
10. **IIG registration** (`Iig.mo`) — the engine's IIG account and its API
    key, registered by the operator itself, and the account's balance. See
    "IIG registration" and "IIG account" below.
11. **Inference** (`Inference.mo`) — `inference_request`, one endpoint for the
    engine's canisters to call the OpenAI-style inference provider that is on.
    See "Inference" below.
12. **Caffeine account** (`Caffeine.mo`) — the engine's Caffeine account: read
    it and keep the inference key. See "Caffeine account" below.
13. **Console redirect** (`Http.mo`) — `/` opens the engine's console page,
    or the engine list while the operator does not know its engine id.
14. **Canister registry** (`CanisterRegistry.mo` / `DomainFiles.mo`) — per
    canister, the domains it is served from, added to the canister's
    `/.well-known/ic-domains`, `/.well-known/ii-alternative-origins` and
    `/.well-known/ii-auth-callbacks`, and to the list of the canister it signs
    in through. See "Canister registry and domain files" below.
15. **OQL** (`Oql.mo`) — `schema` and `execute`, the queries an agent on
    ICP MCP reads the engine's data through. See "OQL" below.
16. **Principal names** (`Names.mo`) — one name for each principal, member
    or not, so the console can show a name instead of a raw principal. See
    "Principal names" below.
17. **App records** (`AppRecords.mo`): which canisters form an app, its
    name, main canister, links and icon, and the suites that show apps
    together (`getApps`, `setApp`, `setSuite`, `applyManifest`,
    `importAppRecords`, `resolveAppRequest`). A picture `setApp` takes as an app's icon is
    served certified at `/icons/<its SHA-256 in hex>` while an app or suite
    shows it. Only PNG, JPEG and WebP, at most 64 KB: the operator's origin
    is the one agents sign in through, so it serves nothing that could run a
    script.
18. **Member invites** (`MemberInvites.mo`): a link that lets a person join
    the engine with their own principal. See "Member invites" below.

Everything else is future work: add methods to `main.mo` and mirror
them in `engine-operator.did` as needs appear.

## Canister registry and domain files

A canister that takes `on_config_update` (certified assets 1.1.0 and
later) writes its own files from the config the operator sends it: its
suite's when its app is in a suite that signs in together (see "Suites that
sign in together"), or its app's otherwise. The operator writes the files
below itself for the others: a canister without the method, one in a sign-in
link of the operator's own, and a protected one. See
[`docs/suites.md`](../../../docs/suites.md), "Apps outside a suite".

The operator keeps a registry of the engine's canisters (`CanisterRegistry.mo`,
stable since the `AddCanisterRegistry` migration): per canister, the domains it
is served from beyond its default URL, each with a source.

- `#platform` — a subdomain of the engine's platform domain
  (`www.<engine>--<slug>.opencloud.me`). The backend owns these and sends the
  whole set with `setPlatformDomains` (platform admin only); a tenant cannot
  remove one. A name leaves the canister the set no longer maps it to even
  when other entries are refused. A protected canister keeps its names, since
  its files change only through proposals: a set that moves or drops one is
  refused for that name (`BadRequest`), as are a name on two canisters and the
  additions of a canister that would go over the limits below; the rest is
  applied. A record's `domain_files.current` says whether the files last
  written hold its domains (false while a write is in flight), so the backend moves a name in its gateway routing
  table only once `getCanisterRegistry` shows it off its previous canister and
  that canister's files rewritten.
- `#owner` — a domain of the tenant's own (`app.example.com`), added and
  removed with `addCanisterDomain` / `removeCanisterDomain` by the owner, an
  admin or the platform admin. Refused for a name at or under the engine's own
  domains, the operator itself, a protected canister and a canister the NNS
  registry does not place on this subnet.

A domain belongs to one canister on the engine, and a canister holds at most 100. Names are lowercased, plain FQDNs. An entry outlives its last domain (its
files keep only the app's own entries) and goes with the canister. A canister
an app signs in through gets an entry with no domains (`CanisterRegistry.ensure`).
`getCanisterRegistry` (any member) lists every entry with its domains, how
writing its files went, and the canister it signs in through (`login`).

### What the operator writes

Three files, with certified-assets' `upload_asset` (`DomainFiles.mo`). The
operator adds its entries after the ones the app's bundle ships and removes
only its own: it reads the file first, and writes nothing over a file it cannot
read.

- `/.well-known/ic-domains` (`text/plain`): the domains, one per line; the
  HTTP gateway checks a domain against it.
- `/.well-known/ii-alternative-origins` (`application/json`,
  `Access-Control-Allow-Origin: *`): the domains as `https://` origins, then on
  an all-in-one engine `https://<canister-id>.<base domain>` per base domain;
  and the same for each app that signs in through this canister (below).
  Internet Identity refuses a list of more than 100 origins, and with it every
  origin it names, so a write that would go over is `#failed` and not made.
- `/.well-known/ii-auth-callbacks` (`application/json`), only when the app
  ships it: for each callback on the app's own address
  (`https://<canister-id>.icp.net/reauth`), the same path on each domain. A
  redirect sign-in comes back only to a callback its origin declares, and a
  build cannot know the domains.

Certified-assets gives a canister only hashes of a file (`get_asset_details`),
not its content: a canister-to-canister `http_request` traps for want of a
data certificate. So the operator reads a file the app shipped from the
gateway, with a non-replicated outcall to `https://<canister-id>.icp.net`
(then `<canister-id>.<base domain>` on an all-in-one engine), and trusts the
body only when its sha256 is the one the canister reports. It keeps, per canister and file
(`domainFileRecords`, stable since the `AddDomainFileRecords` migration), the
app's entries, the sha256 of the version they came from and of its own last
write, and the entries it added, so a deploy of the same build needs no fetch.
With no record yet (an operator upgraded from one that replaced the files), a
file byte for byte as that operator wrote it is all the operator's. A name the
app's own entries hold that the registry gives a canister outside the group, or
a platform name it gives none, is dropped, so a name that moved does not keep
signing in where it no longer points. Between the read and the write the canister's `state_hash` must not
change: all zeros, or a change, is `#busy`, and the next pass reads again.

### The canister an app signs in through

Apps of a suite sign in through one canister: they pass its address as Internet
Identity's `derivationOrigin`, and Internet Identity reads only that canister's
`ii-alternative-origins`. When that canister's own list (what its bundle ships,
not what the operator added) names an app's canister address, the operator
adds the app's origins to it too. That entry is the suite's consent: only
whoever builds the suite can put it there, and a domain serving the app's
canister grants nothing the address did not.

Which canister that is, for an app with domains:

- the one its `/.well-known/ii-derivation-origin` names (one
  `https://<canister-id>.icp.net` line, the same value its code passes), when
  it serves one; a file naming the app itself means it signs in as itself;
- otherwise, the one canister whose own list names it, among the canisters the
  operator reads lists of: those with domains, and those an owner, an admin or
  the platform admin marked with `setSignInCanister` (`signInCanisters`), so a
  suite's launchpad needs no domain of its own. Several such lists leave the
  app unlinked, and its `login` says so.

`loginClaims` keeps, per app, the canister found and its `login.state`:
`#pending` until that canister's next pass, `#confirmed`, `#notListed`,
`#governed` (protected, or deploys by proposal), `#refused` (the operator, or
not a canister on this engine), `#unreadable` (the file can't be read, or
names no canister address). A record's `domain_files.current` also waits on
that canister's files. A platform name in the list of a protected canister
stays where it is, as the protected canister's own do. When a canister's list
is read, the apps with domains it names that are linked nowhere are read again,
so a launchpad marked or redeployed finds its apps without waiting for theirs.

A canister of a suite that signs in together signs in through the suite's
sign-in canister and nothing else (see "Suites that sign in together"): the
suite decides, since only who may write every app of it, or an admin, writes
it. The operator drops any claim a
member's own `ii-derivation-origin` made on another canister's list, and the
member writes that file itself from the config the operator sends it.

### When

One pass drains a queue, one canister at a time in the order queued
(`drainDomainFiles`); a canister queued again waits at the back. Queued: the
canisters a change touched; a canister named by `refreshCanister` (any member;
the console calls it after a deploy, which deletes the files unless its
`_preserve` names them), which writes its files whatever the state hash says,
at once or, within a minute of the start of the last pass a refresh forced on
that canister, at the end of that minute (refreshes in between share that one
pass); and every entry once after each install and upgrade, then every 10
minutes.

A pass asks `version()` until the canister has taken a write, and leaves one
older than 0.4.3 `#unsupported` for an hour (`refreshCanister` asks again
sooner). If the files equal those last written and `state_hash()` equals what
that write returned, nothing changed or deployed since and nothing is written;
otherwise both files are written.

Every call to the tenant's canister is bounded-wait (10 s) and every failure is
recorded, never raised: a sync in progress is `#busy` (retried next pass), a
by-proposal refusal `#governed`, a missing method or no code `#unsupported`,
anything else `#failed` with the message. The bookkeeping is transient: an
upgrade starts every canister over at `#pending`, and the first sweep writes
each once.

## Suites that sign in together

A suite is a group of apps in the app records (`AppRecords.mo`) that belong
together. With a sign-in app (`sign_in_app`, stable since the
`AddSuiteSignIn` migration) its apps share Internet Identity principals. The
operator installs nothing for it. It keeps such a suite as a bundle
(`Bundles.mo`, stable since the `AddBundles` migration), derived from the app
records and never written directly, so the suite stays the one place that
says which apps sign in together. It is the first step of
[`docs/bundles/target-model.md`](../../../docs/bundles/target-model.md).

- `setSuite` writes a suite whole: its key, name, apps and `sign_in_app`,
  which must be one of its apps and have a canister. Who may: the same right
  as `setApp` on every app the suite lists or held. An app is in one suite at
  most.
- `subdomain` (on `setSuite`, and on the suite of `applyManifest`; stable
  since the `AddSuiteSubdomain` migration) says the suite's apps want a
  platform subdomain each. The operator only records it and gives it back in
  `getApps`: platform subdomains are the backend's, which reads the switch
  there, builds the names and sends them with `setPlatformDomains` (see
  [`docs/ai/backend/custom-domains.md`](../../../docs/ai/backend/custom-domains.md)).
  Left out is `false`, on both calls, so a write that does not repeat it
  turns it off.
- `applyManifest` records a bundle's whole `icp_appmanifest.yaml` in one
  call: every app as `setApp` writes it, then the suite (when the manifest
  has one) as `setSuite` writes it, with the manifest's apps and its
  `sign_in` as `sign_in_app`. The rights are those of `setApp` on every app
  and `setSuite` on the suite, checked together before any write. The writes
  run with no await between them and a refusal puts the records back
  (`writeManifest`), so the manifest is recorded whole or not at all. A field
  the manifest has no word for (an app's `base_url`, a suite's `icon_path`)
  keeps its value; `subdomain` is one it has a word for, so a manifest
  without it turns it off. The checks read the bundles as they are before the call:
  a canister in another suite's bundle is refused until it leaves it, and a
  new sign-in app for a suite that has one needs `setSuite` with
  `force_sign_in`.
- After every write to the app records (`appRecordsChanged`) and after an
  upgrade, `syncSuiteBundles` makes the bundles match: every canister of the
  suite's apps, named `<app>/<canister>` (lowercased by `Bundles.slug`),
  signing in through the sign-in app's main canister. A bundle no suite
  stands for goes, so a suite that drops its sign-in app, or is removed, lets
  its canisters go back to their app's config. An engine holds at most 50
  such suites of at most 200 canisters.
- `setSuite` refuses, before it writes, a suite the bundle checks refuse
  (`Bundles.refusal`), a change or drop of the sign-in app without
  `force_sign_in` (`signInChangeRefusal`), and new trust for a protected
  canister (`protectedTrustRefusal`). A suite that a later app change would
  break keeps its bundle as it was.
- `getSuiteConfigs` (any member) lists every suite with a sign-in app, its
  canisters, their domains (every domain each holds now, whoever gave it) and
  how each took the last config; `pushSuiteConfig` sends one again, with the
  right of `setSuite`.
- `listActivity` (any member) lists what the operator did to the engine's
  canisters, newest first: each `on_config_update` it sent, to an app's
  canister or a suite's (what sent it, the `derivation_origin` and domains of
  the canister's own entry, and whether the canister applied it, was busy, has
  no such method or failed, with the canister's message), a config held back
  because a canister of the app could not be asked where the app signs in,
  the `.well-known` files the operator wrote itself on a canister without
  `on_config_update` (or why the write failed), each time the operator added
  itself to a canister's controllers to do either, the `addCanisterDomain`,
  `removeCanisterDomain`, `setPlatformDomains`, `setApp`, `removeApp`,
  `setSuite`, `removeSuite` and `applyManifest` calls that changed something
  (who called, which app and suite keys), and every `setSignInCanister` call
  an owner or admin made (marked, unmarked, or left as it was and why). An
  entry holds a canister id, the caller and one line of at most 300
  characters, never a payload. It is a ring of the most recent 500 entries
  (`ActivityLog.mo`), kept in memory only: an upgrade empties it.
- `listAuditEvents` is the other log, of what people did: see "Audit log".
- `suiteMember` answers the calling canister whether another principal is in
  its suite, `suitePeers` gives it its suite (names, ids, domains, and the id
  of the sign-in canister), and `resolve` gives any caller, anonymous
  included, the id behind a name: canister ids are public. All three are
  queries, and a caller in no such suite gets `false` or nothing.
- `signInOf` answers any caller, a page included, the suite a canister is in
  and the canister it signs in through.
- `canisterOfDomain` and `domainsOfCanister` answer, to any caller, which
  canister the engine serves a domain for and which domains a canister is
  served at, from the operator's records only (what the platform mapped and
  what owners added), never from a canister's own files. They are the lookup
  a gateway, Internet Identity or another app can use instead of a file that
  the app's next deploy may rewrite.
- A canister that leaves the engine leaves its app, and so its suite
  (`forgetCanister`). Every hour the operator asks the registry where each
  canister of a suite is (`recheckBundleCanisters`), since nothing else looks
  at a canister without files. The answer is cached for an hour, as for
  every engine caller, so a canister moved to another subnet is trusted by
  its peers for up to two hours more.
- A file pass on the sign-in canister that was out while a suite changed
  reads again: what it wrote may hold the origins of a canister that left.

**Sign-in.** The sign-in app's main canister is the one the others pass to
Internet Identity as `derivationOrigin`, so a person is the same principal in
every app of the suite. Internet Identity accepts a sign-in from an app only
when that canister's `/.well-known/ii-alternative-origins` lists the app's
origin. The operator writes neither file for a canister of such a suite: it
sends every canister the suite's config (`on_config_update`), and each
canister writes its own. Certified assets v1.1.0 or later does, from
what the config lists: every canister writes `ii-derivation-origin`
(`https://<sign-in canister id>.icp.net`), and the sign-in canister writes
`ii-alternative-origins` with every canister's address and every domain of
the suite. A page reads its derivation
origin from its own `/.well-known/ii-derivation-origin` at load, never a fixed
address, so every app derives the same principal. A canister without
`on_config_update` gets neither file, and shared sign-in does not work for it.
A canister that leaves gets one last config with its own entry alone, then
its app's. See [`docs/suites.md`](../../../docs/suites.md).

## All-in-one node config

An all-in-one engine node runs an `ic-gateway` and terminates TLS for its own
engine. Three things it cannot get from backend config live here:

- **Base domains** — the zones the engine serves (`addBaseDomain` /
  `removeBaseDomain` / `listBaseDomains`). A second `Domains.Domains` set,
  deliberately separate from the custom domains: base domains are **not** part
  of the certified `/.well-known/ic-domains` asset, and none of these methods
  re-certify it.
- **DNS provider API** — a list of URLs plus **one** API key (`setDnsApi`,
  `getDnsApiUrls`). Its purpose is the ACME **dns-01** challenge: renewing a
  certificate means writing an `_acme-challenge` TXT record into the zone,
  which needs a provider credential.

  **One key, many URLs.** The credential authenticates against the DNS
  _service_, not one host, so an engine holds a single secret and a list of
  endpoints that accept it. `urls` is required, must be non-empty, and
  **replaces** the stored list.

  **Omit `key` and the canister keeps the existing one**, generating a fresh
  one — 20 characters drawn from `raw_rand` via the base64url alphabet (120
  bits) — only when there is none yet. That split is what makes the endpoint
  list editable: re-pointing an engine at new addresses must not rotate the
  secret out from under a node midway through a renewal. First write mints,
  later writes carry it forward. Pass an explicit `key` to adopt a credential
  issued elsewhere or to rotate on purpose; an explicitly _empty_ key is a bad
  request, since that is a mistake rather than a request to generate.

  A generated key is deliberately **not** returned. The caller is an admin or
  owner, and neither may read the key — only the engine's own nodes may. So
  generating is write-only by design: the point is that no human ever sees it.
  The alphabet has 64 symbols because 256 is an exact multiple of 64, so
  `byte % 64` stays uniform; a 62-symbol alphanumeric alphabet would skew its
  first 8 symbols and need rejection sampling.

- **ACME account** — `setAcmeAccount` / `getAcmeAccountInfo`, plus the
  node-only read below. The fields are exactly `instant_acme::AccountCredentials`
  (`id`, `key_pkcs8`, `directory`), so a node builds one directly from a read.
  `directory` is required even though `instant_acme` treats it as optional: we
  do not model its alternative `urls`, so an account without it is unusable.

Access is split by **field**, not just by method:

| Reader                                 | May read                                                    |
| -------------------------------------- | ----------------------------------------------------------- |
| any ACL member, and the engine's nodes | base domains, the DNS API URLs, the ACME `id` + `directory` |
| the recorded engine-canister           | + `getHttpGatewayConfig`, i.e. the DNS API key              |
| the engine's own nodes only            | + the ACME account (`key_pkcs8`)                            |

All writes are platform-admin-or-engine-owner. So a member — **including the
engine owner** — can see which provider and account are configured but never
the credentials; those are written blind and read only by the machines that use
them.

That is why there are two node-only endpoints rather than one bundle that
redacts for members: with separate methods a caller can always tell "absent
because unset" from "absent because not yours to see".

- **`getHttpGatewayConfig`** — base domains + DNS API URLs + API key, in one
  call. Named for its consumer: the `ic-gateway` running on the node.
- **`getHttpGatewayAcmeCredentials`** — the full ACME account, `key_pkcs8`
  included.

`getHttpGatewayAcmeCredentials` is gated on `Nodes.isNode` alone — the ACME
key never leaves this subnet. `getHttpGatewayConfig` additionally admits the
recorded **engine-canister**, which proxies the base domains + DNS API key to
the DNS load balancer (the LB knows an engine only by its subnet id). It may
also call `enrollDeveloperFromRegistry`, which grants nothing above developer.
That principal is recorded via
`InitArgs.engine_canister` on install, or
`setEngineCanister` — platform admin only, deliberately not the engine owner,
who could otherwise point it at a principal of their choosing and hand over
their own key.

All reads here are queries, so a node pays nothing for them. The
engine-canister reaches the same `query` over an inter-canister call, which
Motoko supports by also emitting an update entry point — that call simply
executes replicated.

> **The transient-cache window.** `isNode` tests the **transient** subnet-node
> cache (see `Nodes.mo`), which is empty between an install or upgrade and the
> first successful registry refetch. During that window every node read
> returns `#Unauthorized`; the node retries and succeeds once the post-upgrade
> one-shot timer has run. That is the deliberate cost of not persisting a set
> the registry already owns.

> **This is not a vault.** Canister state is replicated, so the DNS API key
> and `key_pkcs8` are readable by every replica of this engine's subnet. Those
> replicas _are_ the engine's nodes — the intended readers — so that is not a
> leak here, but the access checks guard callers **outside** the subnet and
> nothing more. These are the first secrets stored in a canister in this repo.

## Principal names

`listPrincipalNames` and `setPrincipalName` keep one name for each
principal: a team member, a canister controller such as a CI key, both, or
neither. The console shows the name with the principal next to it. Any
member reads the names; a non-member gets `Unauthorized`.

A name can pass for another principal, so nobody names a peer or a higher
role (`Acl.canName`):

| Caller            | Names it may write         |
| ----------------- | -------------------------- |
| `EngineOwner`     | each principal, itself too |
| `PlatformAdmin`   | none                       |
| `EngineAdmin`     | developers and non-members |
| `EngineDeveloper` | none                       |

The platform admin is one principal on every engine, and the console writes
names as the signed-in user, so it names nobody.

An add can carry the new member's name (`AddMemberArgs.name`), on
`addMember` and on an `#AddMember` proposal. The right to add a principal is
the right to name it, so an admin names the admin it adds. The name is
checked with the text rules when the add is called or the proposal is
submitted, and written when the add runs. A name taken in between is
dropped, and the add stays. Later renames follow the table above.

Nobody names the anonymous principal, this operator, the management
canister or the engine canister: the console gives them their own badge.

The text rules (`Names.mo`) keep one name from passing for another:

- Printable ASCII (0x20 to 0x7E) and the Latin letters of Latin-1 and
  Latin Extended-A, plus the Romanian `Ș` `ș` `Ț` `ț`. So "Björn" and
  "Łukasz" are names, but no letter of another script can pass for a Latin
  one, and no zero-width or bidi character gets in. `×`, `÷`, combining
  marks and the compatibility letters that copy ASCII text (`Ĳ`, `ŀ`, `ſ`,
  ...) are refused. The ends are trimmed and each run of inner spaces is
  cut to one.
- At most 50 characters, at most 500 names on the engine.
- No two principals whose names match once case, accents, spaces and
  punctuation are dropped ("Alice B." and "alice b", "Björn" and "BJORN").
  The reject names the holder.
- The names of the console's badges (`Engine operator`, `You`, the roles,
  ...) are reserved.

A write is a direct call, not a governed action: a name grants no access.
Each entry keeps who wrote it last and when, so the console can show that
before a vote. A name stays when its principal leaves the team, so the
history can still show it. The map is a stable field from the
`AddPrincipalNames` migration.

## Member invites

`createMemberInvite`, `listMemberInvites`, `revokeMemberInvite`,
`getMemberInvite` and `acceptMemberInvite` (`MemberInvites.mo`) let a person
join with their own principal. The inviter gives a name and a role and gets a
link; whoever opens it and signs in redeems it. The inviter does not choose
the principal, as with a principal that someone sends them.

| Creator       | Roles it may invite to |
| ------------- | ---------------------- |
| `EngineOwner` | admin, developer       |
| `EngineAdmin` | developer              |

The platform admin names nobody, so it does not invite.

- The token is 32 bytes from `raw_rand`, as 64 hex digits. The operator keeps
  only its SHA-256, so the token shows once, in the `createMemberInvite`
  result.
- A token works once, for 7 days. `revokeMemberInvite` (the owner, or an admin
  for a developer invite) ends it at once. At most 20 invites are open.
  `createMemberInvite` refuses a role whose members and held invites reach
  its cap. A direct add does not count the invites: a redeem past the cap
  then fails on the cap and the invite stays open, and a vote that runs past
  it fails.
- The name follows the principal-name rules and is required. The invite
  holds it, and a slot of its role, while it is open and while the proposal
  its redeem submitted is pending: `setPrincipalName` and another invite
  refuse the name. A proposal that settles without adding the redeemer
  releases both.
- An owner's invite adds the redeemer at once and writes the name. An admin's
  invite submits an `AddMember` proposal with the admin as the proposer, so
  the voters approve the principal that redeemed it. The name is written only
  when that proposal executes: before the vote it is the proposer's word for
  a principal nobody has checked. The creator authors the name either way.
- `getMemberInvite` is open to any caller with the token. After the redeem it
  answers the redeemer only: open, awaiting approval, joined or declined.
- Removing a member removes the open invites they created.
- The operator keeps at most 100 invites, redeemed ones included. A new invite
  removes the oldest redeemed ones that wait for no vote.

The map is a stable field from the `AddMemberInvites` migration.

## Member reports

The engine canister keeps, per principal, the engines it is a member of, so the
console can list an engine for its admins and developers without asking every
operator (`listMyEngines` there; design in
[`team-roles-on-canisters.md`](../../../docs/ai/backend/team-roles-on-canisters.md)).
The operator feeds it: it sends its whole member list, roles left out, to the
engine canister's `reportMembers`, which replaces the engine's previous list.
Roles stay here and are always read live.

- **When:** after every roster change that goes through (`addMember`,
  `removeMember`, an executed `AddMember` / `RemoveMember` proposal), after
  `setEngineCanister`, once after every install or upgrade, and every hour.
  The hourly report is also the retry: a report replaces the whole list, so
  the next one repairs any that failed.
- **Never in the way:** a report runs in a timer of its own, never inside the
  call that changed the roster, so a failed report can neither undo nor trap
  the change. Changes made before an armed report starts ride on it, since it
  reads the roster when it runs.
- **Bounded-wait, no cycles:** the engine canister is off this CloudEngine
  subnet (see "Off-subnet calls must be bounded-wait").
- **Which engine:** `reportMembers` takes the engine id, which an operator did
  not use to know. `InitArgs.engine_id` sets it, re-applied on every install
  like `engine_canister` (the engine canister passes it to every operator it
  installs, and the fleet upgrade passes each operator's). An
  operator with none asks the engine canister `getEngineBySubnet` for the
  engine on its own subnet and keeps the id only if that engine records it as
  its operator. The engine canister answers that to its engine's subnet
  admins, which an operator it installed is. The id is stable state (the
  `AddEngineId` migration), so it is asked once.
- **No engine canister recorded:** nothing is sent until `setEngineCanister`.
- **Status:** `getEngineCanister` (any member) also returns the `engine_id`,
  when the engine canister last accepted a report (`members_reported_at`) and
  why the last attempt failed (`members_report_error`). The last two reset on
  upgrade, which reports at once. Failures are also printed to the canister
  log.

## Management-canister proxy

`proxy` is how an agent on ICP MCP creates a canister and installs a wasm.
ICP MCP is forbidden to call the management canister directly, so the agent
calls `proxy`, which calls `create_canister`, `install_code` and the like on
the management canister for it (`ApiDoc.mo`, "Creating a canister and
installing a wasm", walks through it).

`proxy` speaks the interface of `src/canisters/proxy-canister`, so icp-cli's
`--proxy` flag works against it too (`icp deploy --proxy <operator>`). Keep
it byte-compatible: icp-cli decodes the result as a closed enum.

The management canister sees the operator as the caller, so the operator
does the access check the management canister would have done for the
member:

- The caller needs `#CreateCanister`. Caffeine's allow-list does not apply.
- Only management-canister calls are relayed, and only `create_canister`,
  `canister_status`, `update_settings`, `install_code`, `upload_chunk`,
  `clear_chunk_store`, `install_chunked_code`, `start_canister` and
  `stop_canister`. Deleting and snapshots keep their own endpoints and rules.
- `create_canister` adds the caller to the requested controllers, never the
  operator: it becomes one only when the caller lists it. Without it, `proxy`
  can relay nothing more for that canister. With it, the canister is also
  open to `canisterStatus` (any member), which does not check who controls
  it.
- Every other method acts only on canisters that list the caller as a
  controller (for `install_chunked_code`, the chunk store too). The operator
  reads the controllers with `canister_status`, then checks the permission and
  the protected set again, since both can change during that call.
- A relayed call holds its canisters from that check until the management
  canister answers (`Proxy.Locks`). `update_settings` can change the
  controllers, so it holds its canister alone; a call that finds a canister
  held gets `CallFailed` and retries. Without that, two calls in flight could
  both pass the check, and a controller removed by one could still act through
  the other. Only `proxy` calls and the domain-files controller change are
  serialized: a controller change made straight on the management canister
  still races a relayed call in flight.
- The controllers are also checked once before the hold, so a caller who does
  not control a canister never holds it against those who do. That costs one
  more `canister_status` per relayed call.
- The operator itself and protected canisters are always refused.
- `cycles` is ignored: a Free-schedule engine charges nothing.

`create_canister` is decoded and re-encoded to add the caller, so
`Proxy.CanisterSettings` must list every field of the management canister's
`canister_settings`; a field it lacks is silently dropped. That includes
`minimum_incoming_canister_call_cycles`, which the replica has but
`ic-management-canister-types` does not.

## Protected canisters

A _protected_ canister is one whose **sole controller is this operator**.
Managing the set needs the `#ManageProtectedCanisters` permission (engine
owner / platform admin / engine admin); the read is open to any member.

Both mutations are **governed actions** (see "Governance"), so an
`#EngineAdmin` caller goes through `submitProposal` while super users keep
the direct bypass. Both `protect_canisters` (it removes every other
controller) and `unprotect_canisters` (it hands control back) default to
`1 approval`. Both are per-engine-overridable via `setActionPolicy`.

- **`protectCanisters`** — makes the operator the sole controller of every
  listed canister, then protects the batch. On a cloud engine the operator
  is a subnet admin, and the management canister lets a subnet admin
  manage every canister on the engine as if it were a controller
  (dfinity/ic#11835), so it can replace the controllers of a canister it
  does not control. So that protect cannot seize a canister, the caller
  (or the proposer, via a proposal) must be one of its controllers, unless
  they are a super user (a subnet admin already) or the operator is its
  only controller. It refuses the operator's own canister, at submission
  and in the executor. It holds the proxy locks on the batch until the
  batch is in the set, so no relayed `update_settings` can put a controller
  back in between; a busy canister fails the call with a retry. It reads
  every controller list first. Nothing changes if a read fails, the caller
  may not protect a canister, or a domain-file pass touched one since the
  reads. If a controller change is rejected (for example on a replica
  without that rule), **nothing** is protected, the operator puts back the
  controllers it read on the canisters it already changed, and the call
  returns `#failed` with a per-canister list of the `controllers_to_remove`
  (the current controllers minus the operator). A domain-file pass during
  the changes puts them back too and fails the call with a retry. Via a
  proposal the executor reports only ok/err, so that report collapses to a
  `#failed` proposal whose `failure_reason` lists the same canisters.
- **`unprotectCanisters`** — for each currently-protected id, adds a
  controller (keeping the operator too) and drops the id from the set. The
  new controller is the **caller** on the direct path and the **proposer**
  when executed from a proposal. Unknown ids are skipped. A management
  reject fails the whole call; canisters already handed back are not rolled
  back.
- **`listProtectedCanisters`** — the current protected id set.

> **Subnet admins bypass protection.** The same rule lets every subnet admin
> of the engine call `install_code`, `update_settings` and the snapshot
> methods on a protected canister directly. Protection stops controllers
> that are not subnet admins; it does not hold the subnet admins to the
> `upgrade_canister` approval. The subnet admins are the owner, the operator,
> the developer principal if one was set at engine creation, and any
> principal a platform admin adds with the engine canister's
> `updateSubnetAdmins`. The operator's engine admins and developers are not
> subnet admins.

Deleting canisters has two paths. The direct `deleteCanisters` endpoint
(the `#DeleteCanisters` permission — owner / platform admin / admin) deletes
**non-protected** canisters with no proposal, and rejects the whole batch if
any target is protected. The operator is a subnet admin, so it can delete a
canister it does not control. The owner and the platform admin may use that
reach directly. An engine admin must be a controller of every target: the
operator reads each target's controllers first, and deletes nothing if a
read fails or the admin does not control one. To delete any other canister,
an engine admin submits a `delete_canisters` proposal. Protected canisters
are deleted via the
`delete_canisters` governed action, which may mix protected and
non-protected targets — going through governance is what authorizes removing
a protected one. Either way a deleted canister is dropped from the protected
set (only the ids actually deleted are pruned, so a partially-failed batch
prunes only its successes).

The set is a plain stable `Set<Principal>` (see `Protected.mo`), minted
empty by the `AddProtectedCanisters` migration — no frozen-stored-form
dance (unlike governance), since there are no variants to keep upgrade-safe.

### Upgrading a protected canister

The operator is a protected canister's **sole controller**, so its code can
only be changed via the `upgrade_canister` **governed action**
(`#UpgradeCanister`) — there is **no direct endpoint** (default policy
`1 approval`, per-engine overridable). Modelled on the NNS/SNS `install_code`
/ `UpgradeSnsControlledCanister` proposals.

- **Payload** (`UpgradeCanisterArgs`): the target `canister_id`, the `mode`
  (`#reinstall` / `#upgrade` — no `#install`, the target always exists), the
  **gzip** `wasm_module`, an optional `arg`, the `wasm_sha256` / `arg_sha256`
  of each, and the upgrade options `skip_pre_upgrade`,
  `wasm_memory_persistence` (`#keep` for orthogonally-persistent — i.e.
  Motoko-default — canisters), and `take_snapshot`.
- **Submission checks** (`Actions.validate`): the wasm must be present,
  non-empty, and **gzip** (magic `1f 8b 08`); the `wasm_sha256` / `arg_sha256`
  are recomputed and must match the bytes (an absent arg hashes the empty
  blob), so the retained hash describes what ran; the target may never be the
  operator itself.
- **Execution checks** (`doUpgrade` in `main.mo`): the target must be
  **currently protected** and, defence-in-depth, never the operator. When
  `take_snapshot` is set the canister is snapshotted first; a snapshot failure
  aborts the upgrade.
- **Storage:** the wasm / arg are kept only **while the proposal is open**,
  then **nulled** from both the heap action and the frozen envelope once it
  settles (`Governance.redact`), while the hashes are retained for audit. The
  read views (`getProposal` / `listProposals` / `listOpenProposals`) **never**
  return the wasm / arg — always `null` on the wire, even for an open proposal
  (`Governance.view`) — so the bytes never leave the canister.

### Snapshots

A protected canister can be snapshotted and rolled back. Four surfaces:

- **`listCanisterSnapshots`** — any engine member; returns a **protected**
  canister's snapshot metadata (a non-protected target is a `#BadRequest`,
  since only the operator's sole-controlled canisters have operator-managed
  snapshots).
- **`takeCanisterSnapshot`** — a **direct** call (no proposal) for the
  `#ManageProtectedCanisters` permission (owner / platform admin / admin).
  Only a **protected** canister may be snapshotted, never the operator itself.
  (The `upgrade_canister` action can also take a snapshot inline via
  `take_snapshot`.)
- **`#RestoreCanisterSnapshot`** — a **proposal-only** governed action
  (default `1 approval`), restoring a protected canister to one of its
  snapshots via the management canister's `load_canister_snapshot`. Same
  world-state rules as `#UpgradeCanister`: the target must be protected and
  may never be the operator (`doRestore` in `main.mo`; structural preflight in
  `Actions.validate`). Restoring is destructive to current state, hence the
  proposal gate.
- **`#DeleteCanisterSnapshot`** — a **proposal-only** governed action
  (default `1 approval`), deleting one snapshot of a protected canister via
  the management canister's `delete_canister_snapshot`. Same rules as
  `#RestoreCanisterSnapshot` (`doDeleteSnapshot` in `main.mo`). A deleted
  snapshot is a rollback point gone for good, hence the proposal gate.

## Governance

Sensitive "meta actions" submitted by engine admins do not execute
immediately: they enter a proposal queue (`submitProposal`), collect votes
from the engine's `#EngineAdmin` body (`vote`), and execute only once the
action's frozen approval policy is satisfied. Super users (`#EngineOwner` /
`#PlatformAdmin`) bypass governance entirely — their direct endpoints and
super-user-submitted proposals auto-adopt and execute in the same call
(still recorded for the audit trail).

Key points for maintainers:

- **The proposer never votes.** With `1 approval`, one _other_ admin must
  approve; a proposal is never self-executing (unless its policy is
  `#None`, an explicit opt-out that still records on chain). Every other
  policy needs at least one approval: `unanimous` with no other admin is
  rejected at its next evaluation rather than adopted, and `0 approvals`
  waits for one approval like `1 approval`.
- **Only current admins count.** The voter set is the current admins
  minus the proposer, read on every vote, nudge and sweep, and so are the
  ballots counted: a removed admin ballot stays in the breakdown and no
  longer counts, so removing admins, which lowers the threshold, cannot
  carry a proposal on their votes.
- **A proposal goes with its proposer's role.** Removing a member (direct
  or by proposal) cancels their open proposals, and `Governance.evaluate`
  cancels any open proposal whose proposer no longer holds a proposing
  role: adopted, it would run with the owner's authority, and an
  `unprotect_canisters` one would hand canisters to the proposer.
- **Per-action policies** (`none` / `N approvals` / `majority` /
  `unanimous`): a default table lives in `Actions.mo`; per-engine overrides
  are stored and settable by super users (`setActionPolicy`).
- **Governed direct endpoints are gated:** for a registered action kind,
  `addMember` / `removeMember` reject `#EngineAdmin` callers with a
  "use submitProposal" `#BadRequest`. Super users keep the direct bypass.
- **Upgrade safety is the load-bearing design decision.** Runtime proposals
  live on the heap in rich Motoko types (`transient`); only a _frozen,
  never-changing stored form_ (`Text` / `Nat` / `Int` / `Blob` /
  `Principal` / `?T` / arrays / records — no variants, no `Map`s) crosses
  the upgrade boundary. `Governance.toStored*` serializes in a
  `system func preupgrade`; the actor body rebuilds the heap via
  `Governance.fromStored` and re-arms the sweep timer. The action / policy /
  status _variants_ are wire-and-heap-only, so they can grow without an
  M0170 stable-memory incompatibility — the same philosophy as the wire-only
  `OpsPermission`.
- **Adding an action** = a new `Text` kind + wire tag in
  `Types.ProposalAction` + args record + a case in `Actions.mo`'s
  encode/decode/validate/summary/defaultPolicy and the `runAction` dispatch
  in `main.mo`. No stored-type change, no migration. Retiring one = deleting
  its code; still-stored proposals of that kind become
  `#failed("unsupported action")` on execution.
- **Large payload blobs are redacted.** An action may carry a large blob
  (today: the `upgrade_canister` wasm / arg). Such fields are dropped from
  storage once the proposal settles (`Governance.redact` at every terminal
  transition) and are never returned by the read views (`Governance.view`
  applies `Actions.redactWire`, so even an open proposal's wasm is elided on
  the wire). `Actions.redactWire` / `redactEnvelope` own which fields are
  strippable per kind; hashes are always retained for audit. Because the
  redaction operates on the existing `?Blob` fields and the frozen envelope
  payload, it needs no stored-type change or migration.
- **Re-evaluation** keeps the dynamic-threshold queue moving: a transient
  recurring timer (re-armed on every install/upgrade) plus a manual
  `nudgeProposal` and a one-shot post-upgrade sweep.

## Fleet inspection

`list_canisters`, `canisterStatus`, and `canisterMetrics` let engine
members inspect their subnet by fanning out to the IC management canister.
Authorization: **any** engine member via `Acl.isMember`; a non-member gets
`#err(#Unauthorized)`. The management calls are authorized by the operator
being a subnet admin of its engine's subnet (see
`engine_operator_worker.rs`).

These are `composite query` methods. The management canister now exports
`list_canisters`, `canister_status`, and `canister_metrics` as query
methods reachable from a composite query (the replica routes such calls
through `handle_ic00_request`), so the operator forwards them from its own
`composite query` methods. The trade-off is a fast, non-replicated read
(no consensus, no cycle cost) instead of the previous update round-trip;
the reply is not certified. A composite query can only inspect canisters
hosted on the operator's own subnet, which is exactly the fleet these
methods target.

### Canister logs

`canisterLogs` forwards to the management canister's `fetch_canister_logs`
the same way, with the same authorization. On a cloud engine a subnet admin
can read the log of every canister, so the canister's `log_visibility` does
not apply: every engine member can read every canister's log, except the
operator's own log, which is a `#BadRequest`. The reply is
the newest entries that fit the replica's reply size limit, oldest entry
first, so older entries the canister still keeps can be missing. Each
`content` is the raw bytes the canister printed, usually UTF-8.

### Who created a canister

`canisterStatus` also returns `created_by`: the caller of the
`create_canister` or `proxy` call through which the operator created the
canister. The operator records it when the management canister answers,
keeps it in stable state (`canisterCreators`, the `AddCanisterCreators`
migration) and drops it when `deleteCanisters` or a `DeleteCanisters`
proposal deletes the canister. A canister created another way (by a subnet
admin straight on the management canister, or by another canister), or
before an operator kept the record, has none.

A canister's controllers and environment variables, `__META_*` included,
say whatever its controller sets them to. `created_by` is written by the
operator alone, so the console uses it to tell which canisters of an app
came from the same principal before it lets one of them name the app, open
it or receive its domain.

## OQL

`schema` and `execute` are the operator's OQL surface (Object Query Layer,
the [`caffeineai-oql`](https://mops.one/caffeineai-oql) package). ICP MCP
finds them in `candid:service` and lets an agent ask one JSON query, with
filters, joins over edges, aggregates and paging, where it would otherwise
call several reads and filter the answers itself. The dialect is ICP MCP's:
`{"start": <entity>, "where", "groupBy", "aggregate", "orderBy", "offset",
"limit", "select"}`.

Each entity projects a read the operator already has, behind that read's
gate:

| Entity               | Rows                                                      | Who reads |
| -------------------- | --------------------------------------------------------- | --------- |
| `member`             | `listMembers`                                             | members   |
| `canister`           | `getCanisterRegistry`, plus `listProtectedCanisters`      | members   |
| `canister_domain`    | each canister's domains in `getCanisterRegistry`          | members   |
| `base_domain`        | `listBaseDomains`                                         | members   |
| `proposal`           | `listProposals`, as `getProposal` reports them, no action | members   |
| `ballot`             | each proposal's ballots                                   | members   |
| `custom_domain`      | `listDomains`                                             | anyone    |
| `node`               | `getNodes`                                                | anyone    |
| `inference_provider` | `listInferenceProviders`                                  | anyone    |

No secret is an entity: no key, no ACME account, no DNS API.

The package's `Expose` mixin authorizes controllers and per-row owners only,
so `main.mo` declares `schema` and `execute` itself and resolves access with
`Oql.access`: the member entities keep the package's default level,
`#controllerOnly`, but membership alone opens them, as it opens `listMembers`.
A controller that is not a member (the engine canister) reads only the public
entities, where the package's `Auth.resolve` would let it read them all.
`schema` hides what the caller may not read; `execute` traps on it, as the
package does.

The registry is transient: entities are closures over the actor's state, so
it is rebuilt on every install and upgrade and adds nothing to stable memory.
Every entity has a `.sample`, so building it reads no state. Rows are computed
on each query from the same views the read methods return.

## Subnet nodes

The operator tracks the node ids that make up **its own subnet** and exposes
them publicly. This is the groundwork for a node-side ACL (nodes calling the
operator), on top of the existing member ACL.

- **Discovery** (`Registry.mo`) — the operator resolves its own subnet id via
  `Prim.canisterSubnet()` (`ic0.subnet_self`), then reads that subnet's
  `membership` from the NNS registry's candid `get_subnet` query. Only the
  `membership` field of the registry's `SubnetRecord` is declared; candid
  decodes a record by field name, so the record's other fields are tolerated
  and dropped.
- **Storage** (`Nodes.mo`) — the node set is **transient** (a plain cache of
  registry state, refetched after every upgrade — nothing to persist), plus
  the resolved `subnet_id` and two bits of freshness metadata:
  `last_success_at` (time of the last successful refetch) and `last_error`
  (message of the most recent failed one). The node set is replaced **only on
  a fully-successful refetch**; a failed registry read leaves the
  last-known-good set untouched and records `last_error`.
- **Refresh** (`main.mo`) — a recurring timer refreshes every **10 minutes**,
  plus a one-shot on every install/upgrade (timers are transient, so they are
  re-armed each time, which also repopulates the transient cache).
- **`getNodes`** — a **public, unauthenticated** query serving the cache
  (subnet membership is public registry data). It never errors: freshness is
  surfaced via `last_success_at` / `last_error` rather than as a failure.
- **`refreshSubnetNodes`** — an on-demand refresh (an `update`) that returns
  the freshly-fetched, cached state. Gated by the `#RefreshSubnetNodes`
  permission (engine owner / platform admin / engine admin).

### Off-subnet calls must be bounded-wait

The operator lives on a **CloudEngine subnet**, whose replica rejects any
inter-canister request crossing the subnet boundary (in either direction)
that is unbounded-wait or carries cycles
(`rs/messaging/src/routing/stream_builder.rs`). Motoko's plain `await` is
unbounded-wait, so the registry `get_subnet` call attaches
`(with timeout = …)` to make it a best-effort-response (bounded-wait) call.
This constraint applies to **every** off-subnet call this canister makes — it
fails at runtime only (it compiles and installs fine). Same-subnet traffic is
exempt, which is why `Management.mo`'s calls to `aaaaa-aa` (the management
canister, same subnet) need no such treatment.

## IIG registration

Every engine gets an account on IIG (the Internet Intelligence Gateway)
**without open-cloud calling IIG**: the operator registers its engine itself
(`Iig.mo`), so engine creation never depends on IIG.

- **Contract** — [`iig-engine-registration.did`](./iig-engine-registration.did),
  which IIG's Orchestrator implements (mainnet `2yday-bqaaa-aaaa6-qabya-cai`).
  Its Candid is fixed: a change is coordinated with the IIG team. IIG accepts
  the caller only if the engine-canister's `getEngineOperatorBySubnet`
  names it. [`mock-iig`](../mock-iig) implements the contract for the tests.
- **Where** — `InitArgs.iig_canister`, re-applied on every install and upgrade
  like `engine_canister`, or `setIigCanister` (platform admin only). Another
  canister makes the operator register again, with the key it holds.
- **When** — while unregistered, a timer (every 30 s) makes the call, with the
  operator itself as the account's owner (IIG lets the owner read and rotate
  the key, so it is never a person) and the subnet from `ic0.subnet_self`. A
  refusal or reject backs off from 1 min, doubling up to 1 h. The call is
  bounded-wait (see "Subnet nodes"), so one that timed out may still have
  registered; the retry then answers `already_registered`, and the operator
  pushes its key (`iig_set_engine_account_key`) before it counts as
  registered.
- **State** — the success (`iigRegistration`) is stable, so an upgrade never
  registers again; the attempt bookkeeping starts over.
- **API key** — minted by the operator in IIG's format (`sk-iig-v1-` plus
  base64url of 24 `raw_rand` bytes) and stored (`iigApiKey`) before the first
  attempt, so every retry sends the same key. `rotateIigApiKey` mints a new
  one; `setIigApiKey` takes one in either IIG format (`sk-iig-v1-…`, or the
  legacy `iig_sk_…` the IIG canister mints). Once registered, a new key goes to
  IIG first and is stored only if IIG accepts it; a refusal keeps the old key
  and is `#err(#Internal)`. Only `getIigApiKey` returns the key in full. All
  three need `ManageInference` (engine owner, engine admin, platform admin).
  Like the DNS API key, the engine's own replicas can read it.
- **`getIigRegistration`** — any engine member: the IIG canister, the masked
  key (`api_key_hint`), the account once registered, and the attempts, last
  error and next attempt.

## IIG claim

The engine owner claims the engine's IIG account for their own IIG sign-in,
which then sees the account's credit and usage but never its key. IIG never
says who claimed it, and only IIG's operators reset a claim.

- **`createIigClaim`** — the engine owner only, since whoever opens the link
  gets the account. Returns the `url` from `iig_create_engine_claim` (IIG's
  claim page, the one-time code after `#`) and `expires_at`, 10 minutes on. The
  operator neither stores nor logs the link. A new link replaces the earlier
  one, so a retry is safe; a claimed account is `#err(#BadRequest)`.
- **`getIigClaim`** — any engine member, a query: the operator's copy of IIG's
  last answer (`claimed`, `claimed_at`, `checked_at`). Transient, so it is
  empty after an install or upgrade, and for any account but the current one.
- **`refreshIigClaim`** — any engine member: asks IIG
  (`iig_engine_claim_status`) and updates the copy, as `createIigClaim` does.
- Without an IIG account both calls are `#err(#BadRequest)`; a failed call to
  IIG is `#err(#Internal)`. An answer that lands after the engine's
  registration changed (repointed, or registered again after a lost key change)
  is about the old account, so it is dropped as `#err(#BadRequest)`, without a
  link or a copy.
- Claim calls can overlap (a double click, a member refreshing meanwhile).
  IIG gets them in the order the operator sends them, so only the last
  `createIigClaim` returns its link (an earlier one is `#err(#BadRequest)`),
  and an answer never replaces the copy of a later call's.

## IIG account

- **`getIigAccount`** (`ManageInference`) — IIG's account view,
  `GET /v1/account` (the `iig` provider's base URL plus `/account`), with the
  engine's IIG key. IIG's status and body as they came: JSON with the balance
  (`balanceMicroUsd`), the spend, the standing alerts (a low balance among
  them) and the last 50 calls.
- Non-replicated, like `inference_request`, so the caller treats the body as
  unverified. At most 64 KiB.
- Without an IIG account, or without the `iig` provider, it is
  `#err(#BadRequest)`; a failed outcall is `#err(#Internal)`. A 401 right after
  a key rotation clears within 15 seconds.

## Inference

`inference_request` (`Inference.mo`) lets the engine's canisters call AI models
through an **inference provider**. Every provider speaks the OpenAI wire
format, and the engine has one provider on at a time, so a canister calls the
operator without naming a provider or a model and the engine owner decides
which provider answers.

- **Providers** — an id (`iig`; 1 to 32 lowercase letters, digits and `-`), a
  name that people read (`IIG`; 1 to 64 characters), an OpenAI base URL with
  the API version (`https://host[:port][/path]`, e.g. `https://host/v1`) and a
  default model, as the provider names it (`class/default`, `router`; 1 to 64
  characters). The default model is optional: without one, a request that
  names no model goes as it is. The platform admin sets the providers as a
  whole: `InitArgs.inference_providers` (re-applied on every install and
  upgrade) or `setInferenceProviders`. A malformed entry fails the install, or
  is a `#BadRequest`. `listInferenceProviders` (public) shows each with
  `enabled` and `ready`.
- **One on at a time** — `setInferenceProviderEnabled` (`ManageInference`)
  turns a provider on, which turns every other provider off, or off, which
  leaves none on. Every provider starts off: the owner picks the one the
  engine uses, from the console. A provider listed again keeps its switch. Off
  stops calls at once, which is why canisters never get a key.
- **Keys** — each provider's own: `iig`'s is the engine's IIG account key, once
  IIG has accepted it (`providerInferenceKey` in `main.mo`). Every other provider's is
  the inference key that the platform admin stores with `setInferenceProviderKeys`.
  A provider without a key is not `ready`.
- **Provider keys** — for each provider other than `iig`, the operator holds
  an inference key, which it sends as `Authorization: Bearer`, and an account key,
  which manages the provider account and never goes out on an inference call
  (Caffeine: the engine's `cek_`, see "Caffeine account"). Both are platform
  admin only.
  - `setInferenceProviderKeys({ provider; inference_key; account_key })`: for each
    key, `null` keeps it, `""` removes it, and other text sets it. A key is 1
    to 512 visible ASCII characters (0x21 to 0x7E), so it has no whitespace.
    `iig`, a bad provider id or a bad key is `#BadRequest`, and nothing
    changes. The keys are kept for any valid id, because they can arrive
    before the provider is listed.
  - `getInferenceProviderKeys({ provider })`: the inference key's last 4 characters
    (`inference_key_hint`) and the account key in full. A provider with no keys
    reads as both `null`.
- **The call** — only canisters on this engine: the caller must be a canister,
  and the NNS registry's routing table (`get_subnet_for_canister`) must place
  it on the operator's subnet; a yes is cached for 1 h (`EngineCallers.mo`).
  The canister names a `path` (`/chat/completions`), which must start with
  `/`, and may name the provider; left out, the provider is the one that is
  on. The operator sends it under the base URL with
  `Authorization: Bearer <key>`, replacing any the caller sent, without the
  caller's `Content-Length`, since the body may change. It also sets the
  calling canister as the provider's usage tag, replacing any the caller
  sent: `x-iig-tags: canister=<caller>` for `iig`, and
  `x-caffeine-tags: canister=<caller>` for `caffeine`. `method` defaults
  to POST with a body and GET without. The provider's answer comes back as it
  is, any status included, with the id of the provider that answered
  (`provider`). An unknown provider is `#NotFound`; one off, none on, one
  without a key, or a bad path, `#BadRequest`; a caller elsewhere
  `#Unauthorized`; a failed outcall `#Internal`.
- **The model** — a JSON body with no `model` gets the provider's default
  model as its first field (`Inference.withModel`, `Json.insertField`), so a
  canister that leaves the model out works with whichever provider is on. A
  body with a `model`, at the top level and of any type, goes as it is; so does
  a body with a top-level key written with an escape, which could be `model`,
  and a body that is not a JSON object or not UTF-8. The operator parses
  nothing else: it finds the top-level keys and the first `{`.
- **Non-replicated** — one node makes the outcall, so the provider runs and
  bills the request once; replicas could not agree on an LLM answer anyway.
  Engine subnets charge no cycles, so it carries none.

## Caffeine account

The console manages the engine's Caffeine account through the operator, signed
by the user, because the operator holds the keys
([`caffeine-inference-keys.md`](../../../docs/ai/backend/caffeine-inference-keys.md)).
The keys are the `caffeine` provider's: the account key (`cek_`) and the
inference key (`cic_`). The backend mints only the `cek_`, because the `cmk_`
lives there. The operator mints its own `cic_`.

- **The API** — `setCaffeineAccountApi({ url })` (platform admin only) sets
  where the operator calls Caffeine, `caffeineAccountApi`. The URL follows the
  rule of a provider's base URL (`Inference.normalizeBaseUrl`). The backend sets
  it before it stores an account key.
- **Every call** — a non-replicated outcall under that URL to a fixed path, with
  `Authorization: Bearer <cek_>` and at most 8192 response bytes. A POST carries
  `content-type: application/json`. Without the account key or the URL the
  method is `#BadRequest`. A failed outcall is `#Internal`. No message holds a
  key.
- **`getCaffeineAccount`** (`ManageInference`) — `GET /cloud-engines/v1/account`.
  Caffeine's status and body as they came, and `inference_key_refused`.
- **`renewCaffeineInferenceKey`** (`ManageInference`) — `POST
/cloud-engines/v1/canister-keys` for the operator's own canister id. Caffeine
  revokes the old `cic_` at once.
  - On a 200 the operator stores the new `cic_` and answers the status. A 200
    without a key it can store is `#Internal`, and the old key stays.
  - Any other status comes back without the body. The body never leaves the
    operator on this method, so a key can never reach a caller.
  - A second call while one runs is `#BadRequest`, and so are
    `setInferenceProviderKeys` for `caffeine` and a change of the URL: two replies
    could leave a revoked key stored, a late reply could bring back a key that was
    cleared, and it would come from the old URL. `caffeineKeyRenewing` is transient, and every path
    clears it.
- **The key timer** — once the operator holds a `cek_` and the URL and has no
  `cic_`, a timer mints one through the same code as
  `renewCaffeineInferenceKey`, under the same guard. It ticks every 30 s, backs
  off from 1 min, doubling up to 1 h, like the IIG registration, and stops when
  the key is in place. It is re-armed on every install and upgrade. It leaves a
  refused key alone: a revoke on caffeine.ai is a deliberate stop, and only
  `renewCaffeineInferenceKey` replaces that key.
- **`inference_key_refused`** — `caffeineInferenceKeyRefused`, how the console learns that
  someone revoked the `cic_` in Caffeine. A 401 on `inference_request` for
  `caffeine` sets it. A 2xx, a renewal or a new key clears it. Any other status says nothing,
  and a 402 is an account without credit. A late answer to a key that
  is no longer stored changes nothing. It is transient, so it is `false` after
  an upgrade, until the next inference call.

## Audit log

`listAuditEvents` (any member) lists the changes made without a proposal,
newest first (`AuditLog.mo`). The proposal record already says who asked for a
governed change, who voted and how it ended, so this log leaves those changes
out. A client that wants the whole history reads both.

- `member.added`: an `addMember` call, a person who joined with an owner's
  invite link (`detail` is `invite`), or an enrolment the engine canister
  relayed (`engine-canister`). `actor_id` is the member whose authority it
  used. A redeemed admin's invite is a proposal, so it is not here.
- `member.removed`: a `removeMember` call, with the role the member had.
- `invite.created` and `invite.revoked`: `detail` is the invite's id. Its name
  stays out, because every member reads the log and only the owner and the
  admins may list invites.

- `canister.created` (`create_canister` and `proxy`), `canister.installed` and
  `canister.settings_changed` (`proxy`), `canister.protected`,
  `canister.unprotected` and `canister.deleted` (the direct calls), and
  `snapshot.taken`: `canister_ids` are the canisters it changed, at most 20 an
  entry, so a larger batch is several entries. `canister.unprotected` names
  one canister an entry, since a batch hands them back one by one.
- `domain.added` and `domain.removed`: `detail` is the domain. The platform's
  own subdomains (`setPlatformDomains`) stay out.
- `policy.changed`: `detail` is `<action kind>: <policy>`.
- `call.refused`: a member's call the operator refused because of their role,
  because the action needs a proposal, or because they do not control the
  canister. `detail` is `<call>: <reason>`. Refusals of one call by one member
  within an hour are one entry with a `count`, so a script that keeps trying
  cannot push the changes out. A stranger's refused call is never recorded: it
  would let anybody write here. Only the calls above, `submitProposal` and
  `vote` record refusals: a call whose change is not in the log records none.

The operator sees only what goes through it. A controller who installs code,
restores a snapshot or changes settings straight on the management canister
leaves a trace in that canister's own change history, not here.

A change is recorded once it went through, in the same message as the
change. A batch of deletes is recorded when the batch ends, which a canister
that is slow to stop can hold up until `stop_canister` times out. The log is a
ring of the most recent 2,000 entries (`Ring.mo`), stable since the
`AddAuditLog` migration. `seq` goes on across upgrades, and
`oldest_seq` above zero says older entries are gone. To add a kind, add a
constant to `AuditLog.mo` and record it: `kind` is a `Text`, so it needs no
migration. Never change the string of a kind already stored.

## API convention: wrap scalar args & payloads in nullable records

In **this** canister, a public method's non-empty argument and its
non-empty success payload are carried in a dedicated `record` whose
fields are all `opt` (nullable), rather than as a bare scalar or `vec`.

Why: candid compatibility. Wrapping a value in a per-method record with
optional fields lets us add, remove, or replace fields later **without a
breaking change** — candid decodes an absent `opt` field as `null`, so
old and new clients keep interoperating and the drift check
(`.did.baseline`) stays green across intentional API evolution. A bare
`text` return, by contrast, can never change shape without breaking
callers.

This is a good default for a new, still-evolving canister and is applied
uniformly here. It is **not** a repo-wide mandate: older canisters (e.g.
`engine-canister`) predate it and expose bare scalars/`vec`s in places;
don't churn them to match. Reach for the pattern when starting a fresh
canister or adding a method whose shape is likely to change.

Rules of thumb:

- One `…Args` record per method for inputs, one `…Result` record per
  method for outputs (per-method, not shared, so each method evolves
  independently). Shared result shapes (e.g. `RoleResult` for both
  `getRole` and `myRole`) are fine when the shape is genuinely identical.
- All fields inside these records are `opt` — including fields that are
  always populated today (a `bool`, a `vec`, a `text`). That optionality
  is exactly what makes a future field change non-breaking.
- The convention is about scalar/collection payloads, **not** variants. A
  `Result` variant (`UnitResult`) is itself an extensible tag, so
  returning it directly is fine; the convention then applies to the
  `#ok` payload it carries.
- Method bodies handle a `null` required input explicitly (sensible
  default or `#BadRequest`); they always populate result fields with
  `?value`.
- Declare the wrapper types in `Types.mo` (or the owning module, e.g.
  the Caffeine result lives in `Caffeine.mo`) and mirror them in
  `engine-operator.did` + `engine-operator.did.baseline`.

**Exceptions:** `create_canister` is intentionally left byte-compatible
with the cycles-ledger interface (it's a drop-in replacement), and `proxy`
with the proxy canister's, so their args and results are **not** wrapped.
Compatibility with an external, fixed interface overrides this convention.

## Init args

The actor is a `shared actor class EngineOperator(_initArgs : ?InitArgs)`.
Init args are **sent on both install and upgrade** (mirroring
`engine-canister`). They are deliberately extensible:

- the whole record is `opt` on the wire, so a caller may pass `null`;
- `InitArgs` is currently an **empty record** — every future field is
  added as an optional field, so the interface can grow without
  breaking existing install/upgrade call-sites;
- on an upgrade the arg is still carried, but the actor-class
  initializer body only runs on a fresh install (stable state is
  preserved by enhanced orthogonal persistence), so passing `null` /
  an empty record on upgrade leaves configured state untouched.

There is nothing to configure yet; the record is threaded through the
actor body so configuration can be read there as fields are added.

## Persistence & migration

State lives in stable `var`s whose initial values come from the
enhanced-migration chain in `src/migrations/` (built with
`--default-persistent-actors --enhanced-migration src/migrations`, see
`icp.yaml`). This mirrors `engine-canister`:

- Stable `var`s are declared **without initializers**; their initial
  values come from the migration chain. Install-arg-derived seeding
  runs afterwards in the actor body (plain, non-async assignment —
  allowed under enhanced migration).
- Each schema change is a **new, immutable, timestamp-prefixed file**
  under `src/migrations/` exporting `public func migration(old) : new`.
  Files apply in lexicographic order; a lagging canister is
  fast-forwarded through every unapplied step, so migrations must
  **never be deleted** while any environment might still be behind
  them. Current chain: `20260101_000000_Init` →
  `20260729_000000_DropPermissions` → `20260729_000001_AddCustomDomains`
  → `20260730_000000_AddGovernance` (adds the frozen governance stored
  fields: `storedProposals`, `storedPolicyOverrides`, `nextProposalId`)
  → `20260731_000000_AddProtectedCanisters` (adds `protectedCanisters`,
  the `Set<Principal>` of protected canister ids) → … →
  `20261030_000000_AddEngineId` (adds `engineId`, see "Member reports") →
  `20261103_000000_AddInference` (adds `iigCanister`, `iigRegistration`,
  `iigApiKey` and `inferenceProviders`, see "IIG registration" and
  "Inference") → `20261103_000100_AddInferenceProviderKeys` (adds
  `inferenceProviderKeys`, see "Inference") →
  `20261104_000000_AddCaffeineAccountApi` (adds `caffeineAccountApi`, see
  "Caffeine account") → `20261105_000000_InferenceDefaultModel` (gives each
  stored provider its `defaultModel` and leaves at most one provider on, see
  "Inference") → `20261110_000000_AddCanisterRegistry` (adds
  `canisterRegistry`, see "Canister registry and domain files"; its type is
  spelled out in the migration so a later change to the entry arrives as a
  migration of its own) → `20261113_153605_AddCanisterCreators` (adds
  `canisterCreators`, see "Who created a canister") →
  `20261118_120000_AddDomainFileRecords` (adds `domainFileRecords`,
  `loginClaims` and `signInCanisters`, see "Canister registry and domain
  files") → `20261119_074920_AddPrincipalNames` (adds `principalNames`, see
  "Principal names"; its type is spelled out in the migration) → … →
  `20261222_120000_AddAuditLog` (adds `auditLog`, see "Audit log"; its type
  is spelled out in the migration).
- The migration chain only mints/evolves stable fields. Governance's
  heap⇄stored conversion additionally uses a `system func preupgrade`
  (serialize heap → stored) plus an actor-body rebuild (stored → heap);
  that is orthogonal to the migration chain (see "Governance" above).
  There is otherwise no `schemaVersion` / `postupgrade` data hook.

> **Build/tooling gotcha:** moc resolves the migration chain's module
> paths relative to the `main.mo` path string, and a leading `./` on
> that path breaks discovery (`M0251: no valid migration modules`).
> `icp.yaml` therefore writes `main:` **without** `./`, and the
> baseline-refresh script passes **absolute** paths.

Refresh the stable-type baseline after an intentional stable-safe
change:
`./local-env/manage.sh refresh-engine-operator-most-baseline`.

## Development

Fast type-check while iterating (no wasm build):

```
./local-env/manage.sh tool mops check engine-operator
```

Formatting and linting go through mops and are enforced by the lint
gate (`./local-env/manage.sh tool lint`):

```
./local-env/manage.sh tool mops format        # apply formatting
./local-env/manage.sh tool mops format --check # verify (CI gate)
./local-env/manage.sh tool mops lint           # lintoko rules (CI gate)
```

## Upgrading the deployed fleet

There is one operator per live engine. The engine canister's roll-out
upgrades them to the wasm it holds, which each release's deploy uploads, on
dev and on mainnet. That wasm is gzipped by the build (`compress` in
`icp.yaml`), so that the one message that uploads it and the one call that
installs it can carry it: an operator's module hash is the gzipped file's.
See
[`docs/ai/backend/canister-deploy.md`](../../../docs/ai/backend/canister-deploy.md#upgrading-the-engine-operator-fleet).

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
