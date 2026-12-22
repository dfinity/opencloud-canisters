# engine-canister (Motoko)

> This folder is published as is, with every OpenCloud release, to
> [dfinity/opencloud-canisters](https://github.com/dfinity/opencloud-canisters),
> which is public: write the code, its comments and this
> README for its readers. Changes are made in OpenCloud's own repository.

Authoritative record and lifecycle for engines. First step in moving
the engine-lifecycle logic out of the Rust backend and onto the
Internet Computer.

## In-scope operations

1. `createEngine` — persist an engine row + owner ACL entry, then
   drive subnet creation through the `engine-controller-canister`. It
   builds an engine nothing bills (a free engine): a node another engine
   holds is refused first (see **Node exclusivity** below), and a build the
   controller refuses or rejects takes the fresh record and its row with
   it, so nothing holds the nodes for a subnet that does not exist. A
   retry under the same id resumes a create that lost its reply; an id
   taken by a deleted engine, a reservation or an engine the canister
   bills or has parked is `#AlreadyExists`.
2. `deleteEngine` — soft-delete + downstream `delete_engine` call. The
   engine's owner (the record's `owner`, from the console) or a platform
   admin.
3. Listing:
   - `listAllEngines` — platform-admin only.
   - `listVisibleEngines` — engines the caller owns or admins, each with
     its `platform_domain`, `<slugify(name)>--<slug>.<base-domain>`. The
     domain is built on read from the current metadata and the base domain
     the backend keeps in sync (`setPlatformBaseDomain`, from
     `APP__CUSTOM_DOMAINS__BASE_DOMAIN` while domain registration is on). It
     is `null` while no base domain is set. Agents use it to find the engine's
     `/.well-known/ic-architecture` without a call to the operator.
   - `getEngineViews(ids)` / `getEngineNodes(id)` — engines by id, to
     anyone; `listEngineViews(args)` — every engine not deleted, a page at a
     time, to anyone. An engine's name, slug and platform domain only to a
     caller on it. See [Reading an engine by id](#reading-an-engine-by-id).
   - `listMyEngines` — the caller's own engines: owned, or reported by the
     engine's operator as having the caller as a member;
     `listUnreportedEngines` — the engines whose operator has not reported,
     to anyone. See [Who is on which engine](#who-is-on-which-engine).
4. `updateSubnetAdmins` — adopt the full desired subnet-admin set
   supplied by the backend, force-keep `owner`.
5. `upgradeSubnet` — roll a replica version out to every node of an
   engine's subnet via the shell's
   `deploy_guestos_to_all_subnet_nodes`. Keyed by `subnet_id` like
   `changeSubnetMembership`, and refused for subnets no live engine is
   bound to. Pass-through only: the registry's subnet record stays the
   truth for the version an engine runs, so nothing is persisted here.
6. `renameEngine` — change an engine's display name, and with it the
   label the platform builds its domain from. The engine's owner, its
   operator's owners and admins, or a platform admin. See
   [Renaming](#renaming-an-engine).
7. `setSubnetResourceLimits` — set the state limits (`maximum_state_size`,
   `maximum_state_delta`) of an engine's subnet through the shell's
   `update_subnet`. Platform-admin only. `FromNodes` sizes them off the
   engine's smallest node (`ResourceLimits.mo`, node types from the registry
   copy); `Custom` sets the ones given. A new engine is sized off its
   nodes the same way when its subnet is built.

Everything else (`change_engine_membership`, templates / async
provisioning, Stripe / vouchers, custom domains, registry enrichment,
emails, RBAC beyond Owner/Admin) stays in the backend for now — see
`docs/ai/backend/engine-billing-lifecycle.md` for the existing feature
surface.

## Data model

Deliberately minimal for this first slice:

- `Engine { id, owner, subnetId, nodeIds, createdAt, deletedAt }` —
  `nodeIds` is the creation-time snapshot of the engine's node
  principals (powers subnet-recovery of crashed paid creates; empty
  for engines backfilled before the field existed).
- `Metadata { name, slug }` — stored in its own map keyed by
  `EngineId`; list/get calls that don't need it don't pay for it, and
  the metadata shape can evolve independently. (`description`/`tags`
  were removed in v2 — never populated.)
- **ACL** (`engineId -> principal -> Role`) — the tenant map.
  `owner` is baked immutably into `Engine`, plus recorded here as
  `#Owner`. The ACL doubles as the engine's **subnet-admin set**
  (owner + admins). **Platform admins** are implicit subnet admins on
  every engine and live in their own map — NOT in the ACL.
- **`Engine.engine_operator_id`** — the per-engine **engine-operator**
  canister (see `src/canisters/engine-operator/`) installed on the
  engine's subnet. `null` until it is installed: by this canister once a
  platform admin has uploaded the operator wasm (`setOperatorWasm`; see
  "Engine operators" below), or by the off-chain backend, which records it
  via the platform-admin `setEngineOperator`. It is a **mandatory subnet
  admin**: `updateSubnetAdmins`
  refuses to run while it is `null`, and once set the canister
  **validates** that both the owner and the operator appear in the
  submitted `admins` set — rejecting with `#BadRequest` if either is
  missing rather than force-keeping them. The canister adopts the set
  verbatim; computing what the caller actually wanted (folding the
  mandatory principals in) is the backend's job
  (`EngineService::update_subnet_admins`).

Fields deliberately dropped from the earlier draft (backend still
owns them for now, canister proxies through as needed): `orgId`,
`replicaVersion`, an explicit `subnetAdmins` list. (`nodeIds` was
re-added in v2 as a creation-time snapshot — see above.)

### Subscriptions

The engine lifecycle state machine lives on a first-class
**`Subscription`** entity, not as a status field on the engine (migration
spec §3). Each engine is linked to its current subscription via
`Engine.subscription_id`; the reverse link is `Subscription.engine_id`,
plus a `subscriptionsByEngine` index. Every engine has one, of two kinds:
a **canister-managed** row (bought through `quoteEngine` and billed from
its balance by the machine below) and the row of an **engine nothing
bills** (free, voucher or backfilled: made by `createEngine` or
`backfillEngine`, `#Active` until `deleteEngine` ends it).

- **`Subscription { id, engine_id, state, state_since, created_at }`** —
  **status only** (`Subscriptions.mo` caches the latest `state`). A
  managed row's billing lives beside it, in `Billing.mo`.
- **`SubscriptionState`** = `#Pending | #ReadyToCreate | #Active |
#Canceling | #Frozen | #Deleting { cause } | #Terminated { reason; at }`.
  Terminal states are **collapsed** into `#Terminated` carrying the cause
  (`#Cancelled` = commercial end, `#Deleted` = subnet torn down) and the
  time (decision Q10). `#Frozen` is a managed engine halted for
  non-payment, only at its halt line (below); a platform admin can resume
  it by hand (`reactivateSubscription`), never halt it. Nothing enters `#Canceling` any more: a delete
  from before the managed teardown left rows there, and they keep their
  ways out. `#Deleting` is a canister-managed teardown in
  flight — the engine goes, and the row waits there until the controller
  has deleted the subnet — carrying why (`#Drained` = could not pay a
  day-check, `#Canceled` = the buyer ended it, `#Deleted` = the owner
  deleted the engine, `#Forced` = a platform admin did). Entered only by the
  canister-managed lifecycle; see `Lifecycle.mo`.
- **Transition log** (`Log.mo`) — an append-only, `(subscriptionId,
seq)`-keyed history behind an archive-shaped interface
  (`append` / `getTransitions` / `head` + an `archivedBefore` cursor), so
  cold entries can later move to an archive canister without touching
  callers. Every transition appends here; the record's cached `state`
  always equals the head entry's `to` (`checkSubscriptionLogConsistency`
  verifies this).
- **Funding subaccounts** (`Subaccounts.mo`) — each subscription has a
  **billing** and a **freeze** subaccount, _derived_ (never stored) as
  `sha256("engine-canister/subaccount" || [SCHEME_VERSION] || tag || id)`
  (decision Q11; needs the `sha2` mops dependency). The version byte lets
  the scheme evolve without rehoming already-funded (permanent)
  addresses. Exposed via `billingSubaccount` / `freezeSubaccount` (32-byte
  ICRC-1 subaccounts) and `billingAccount` / `freezeAccount` (full
  ICRC-1 accounts, this canister as holder).

**Auth:** every mutating subscription endpoint is **platform-admin
only** — the backend is the one caller. The canister's own timers drive
the managed machine.

### Node marketplace

Node providers set the price of their nodes on chain, per node type,
optionally scoped down to a datacenter; a global per-type default is the
fallback. Prices are **cycles per day** (`Nat`), and every stored price keeps
**both** sides of the split:

- **`Price { net_cycles; gross_cycles }`** — `net_cycles` is what the
  provider is paid (the net share, the value the provider inputs);
  `gross_cycles = net_cycles + the network fee` is what the customer is
  charged. The protocol burns the fee portion of `gross_cycles`.
- **Per day, not per month.** Every amount — `net_cycles`, `gross_cycles`, and
  the `net_cycles` on both mutators — is a rate for a single day; a consumer
  multiplies by the period it bills. Daily rather than monthly because a
  "month" is a consumer-side convention, not a protocol one: the backend prices
  and measures one at 31 days (`pricing::DAYS_PER_MONTH`, the longest calendar
  month), and quoting a monthly figure here would bake that one consumer's
  choice into the canister for every other reader.

  The unit is in the field docs, not the field names (`price`, not
  `price_per_day`), so candid and the stable types are unchanged — and a
  consumer that skips the docs can still read a daily rate as monthly. Encoding
  it in the names would need a breaking bump and a migration.

- **Network fee** — `networkFee` (a `Float` fraction, e.g. `0.25` = +25%)
  lives in stable state, seeded to `Marketplace.DEFAULT_NETWORK_FEE = 0.25`
  and **changeable by a platform admin** (`setNetworkFee`, validated to
  `[0.0, 1.0]`; readable by anyone via `getNetworkFee`). It applies to
  prices set from then on — stored `gross_cycles` values are not
  retroactively recomputed. (A `Float` rather than basis points so it reads
  as a plain percentage; mirrors the `engine-controller-canister`'s
  `provider_share : float64`.)
- **Node type** is a `NodeType` variant mirroring the registry
  `node_reward_type` values (`#type4`, `#type4_1 … #type4_5`), so callers pass
  a well-formed type rather than an unvalidated string. Plain `#type4` is
  priced only for the engines adopted on it; the backend sells none of it.
- **One flat store** (`Marketplace.mo`): `prices : Map<Text, PriceEntry>`
  keyed by a flattened composite of increasing specificity, plus
  `vettedProviders` (the principals allowed to self-serve). The key is:
  - `"provider,type,dc"` — a provider's price for a type in one dc;
  - `"provider,type"` — a provider's price for a type, any dc;
  - `"type"` — the global default for a type (no provider).

  `PriceEntry.provider` / `.dc` are optional and `null` at the broader
  scopes. (Per-node overrides are a future addition — omitted for now.)

- **Resolution** walks the chain most-specific-first —
  `prices["provider,type,dc"] ?? prices["provider,type"] ?? prices["type"]`.
  The canister does not expose a resolve endpoint yet (dropped
  `getNodePrice` until a consumer needs it); a reader walks the chain over
  `listMarketplacePrices`.
- **Auth**: platform admins `vetProvider` / `unvetProvider` and set the
  network fee. A vetted provider self-serves via `setPrice` / `clearPrice`
  — the row is always keyed to the **caller**, so a provider can only ever
  write its own prices; an unvetted caller gets `#NotVetted`. Platform
  admins use `adminSetPrice` / `adminClearPrice`, which do the same thing
  but can additionally target any `provider` (or the global default with
  `provider = null`) and bypass the vetting requirement.
- **Dropping a provider's rows**: `adminClearProviderPrices(provider)`
  (platform admin) removes every public and customer price the provider
  owns without naming a key, rows an admin set for it included, and leaves
  its vetting as it is. Its nodes then price off the defaults (a node
  already priced keeps its locked price). `unvetProvider` only unvets and
  leaves the rows in place, since an admin also prices providers it never
  vetted; to drop a provider entirely, unvet it and then clear its rows.
- **Bounded rows** (`Marketplace.mo`, "row bounds"). The public reads
  answer whole tables, so every write path (`setPrice`, `adminSetPrice`,
  `setCustomerPrice`, `adminSetCustomerPrice`, the `initial_prices` seed)
  refuses with `#BadRequest`, before storing anything:
  - a `dc` that is not a plausible registry datacenter id: 1 to 32
    (`MAX_DC_BYTES`) letters, digits, `-` or `_` (mainnet's run to nine,
    `br-sp-001`);
  - a daily net above 10^15 cycles (`MAX_NET_CYCLES`, some 40 times the
    dearest type on mainnet);
  - a **new** row past 128 public rows for its provider
    (`MAX_PROVIDER_PRICES`; the defaults count as one more owner) or 128
    customer rows (`MAX_PROVIDER_CUSTOMER_PRICES`), or past 4,096 rows in
    either table (`MAX_PRICES`, `MAX_CUSTOMER_PRICES`). An update of an
    existing row is never refused by a cap.

  A public row is at most ~200 bytes of Candid and a customer row ~115, so
  `listMarketplacePrices` answers in at most ~820 KB and
  `listCustomerPrices` in ~470 KB, inside the 2 MiB reply limit whatever
  the tables hold (mainnet on 11-17: 20 public rows, at most 8 for one
  provider, and 4 customer rows). The clears take any `dc`, so a row stored
  before the bounds can still be removed.

- **Non-breaking args** — every price mutator takes a single request
  record (`SetPriceArgs` / `ClearPriceArgs` / `AdminSetPriceArgs` /
  `AdminClearPriceArgs`) rather than positional arguments, so a new
  optional field can be added later without breaking existing callers.
- **All reads are public** (unauthenticated queries): `getNetworkFee`,
  `listProviderPrices`, `listMarketplacePrices`, `isVettedProvider`,
  `listVettedProviders`, `listCustomerPrices`.
- **Customer prices** — a provider's price for one customer, the **owner of
  the engine** its nodes join, in a second store `customerPrices` keyed
  `"customer,provider,type[,dc]"` (resolved `customer,provider,type,dc` →
  `customer,provider,type`). Separate from `prices` because the console and
  the backend read `listMarketplacePrices` as the price anyone pays. A node
  is quoted (`Marketplace.quote`, at reservation, addition, adoption and in
  `previewFunding`) at the customer's net where it is **below** the public
  net, with the public row's fee share (`gross - net`) on top; otherwise at
  the public price. So a provider lowers its own share, down to `0` (the
  customer then pays only the network fee), but never the protocol's, and
  never raises its price for one customer. Refused for `type4` and
  `type4_5`: they pay their provider nothing (`Payments.paysProvider`), so
  their whole price is the burn. Locked at the quote like every price. A
  vetted provider, or a principal linked to one, uses `setCustomerPrice` /
  `clearCustomerPrice` (keyed to the provider); a platform admin `adminSetCustomerPrice` /
  `adminClearCustomerPrice` for any provider.
- **Linked console principals** (`ProviderLinks.mo`). A provider's key is
  usually a hardware key: it signs a command but can't sign in to the
  console. So the provider signs in with Internet Identity and links that
  principal to itself, calling `linkProviderPrincipal(principal)` with its
  own key. Only a vetted provider links, at most 16 principals
  (`MAX_LINKS_PER_PROVIDER`), and each principal links to one provider:
  never the anonymous one, the provider itself or another vetted provider.
  A linked principal acts for the provider (`actingProvider` in `main.mo`):
  `setPrice`, `clearPrice`, `setCustomerPrice` and `clearCustomerPrice`
  write the provider's rows, and it reads `listProviderLinks`,
  `listProviderNodes`, `listProviderAccruals` and `listProviderPayments`
  for it. It links no one. `unlinkProviderPrincipal` is open to the
  provider, the linked principal and platform admins. A link acts only
  while its provider is vetted: unvetting leaves it in place, inert.
  `getMyProvider` answers the provider the caller acts for;
  `getProviderLink` answers any principal's link, public.
  `listProviderNodes` is the provider's registry nodes with the engine each
  is in and that engine's owner, the principal a customer price names, so
  it answers only the provider, its linked principals and platform admins.
  The console's node provider page (flag `nodeProviders`) is built on these
  calls.
- **Seeded only when asked, and only into an empty table.** Both must hold:
  `initArgs.initial_prices` (`opt vec AdminSetPriceArgs`) is present **and** the
  table has no rows. Omit it and nothing is written. The guard is
  `Marketplace.isEmpty`, not the deploy kind, so an upgrade seeds too if the
  table is empty then — including after an admin clears every row, so a default
  you clear comes back. Not the migration's job: an FX rate must not be baked
  into a replayed-forever file, whereas an install argument is per deploy.

  Who supplies it:

  - **staging** — `./local-env/manage.sh deploy-engine-canister-staging` passes
    one global default per node type, all five
    (`src/backend/tests/deploy_engine_canister_staging.rs`).
  - **local and tests** — the PocketIC harness seeds one default per node type
    the test registry declared, so `./local-env/manage.sh seed` gets three
    (`type4.1`/`4.2`/`4.3`) and a test declaring no nodes gets none. Rates are
    hardcoded in `src/backend/tests/integration/common/engine_canister.rs`, from
    the `NODE_COST_TABLE` floors at the XDR peg over the backend's 30-day month.
  - **dev / dev-public** — nothing automated. The workflow that installed the
    testnet canisters was removed, so it is whatever an operator passes to
    `icp deploy --args`; absent it a platform admin fills the table with
    `adminSetPrice`.

  A rejected row traps, so a malformed table fails the deploy rather than
  installing silently.

- **Deferred**: the backend does **not** consume this table yet (it still
  prices in USD cents via `catalog.rs`), converting at this canister's
  cycles/USD rate (see [The cycles/USD rate](#the-cyclesusd-rate)). Wiring
  the backend to read the marketplace is a follow-up.

### Canister-managed billing

The engine-canister can own an engine's whole billing lifecycle, paid in
cycles, instead of leaving it to the off-chain backend. Three rules decide
every money question, and everything else follows from them:

1. **A day is prepaid at its checkpoint.** The check at a cycle's
   `next_check_at` charges the day that _starts_ there, for every node that
   was in the subnet by then. A node that leaves later in the day was already
   paid for it, and an engine that cannot prepay a day is torn down before
   serving it. A node entering between checks — at activation or by a join —
   prepays its first day on entry and is billed by the checks after that, so
   a pass running late never bills a node for a day it was not there for, nor
   twice for the day it entered on. A rollover opens with its first check due,
   which prepays the carried nodes' first day of the new cycle.
2. **A guarantee is a count of day-checks.** Every node that joins is
   guaranteed `GUARANTEE_DAYS` (7) checks of pay, funded before it joins:
   `BilledNode.guaranteed_days_left` starts at 7, drops by one per charged
   day, and is reserved in full by every check while it runs. A node removed
   inside it stays **reserved** for its engine: out of the subnet, held from
   every other engine, and charged by the daily checks until the counter
   reaches zero — across the cycle boundary too, since a rollover carries a
   reserved line with its counter. That is the days a lump sum would have
   paid, one check at a time. Only a teardown pays what is left at once,
   since no check follows it. A node past its guarantee owes nothing on the
   way out and is quotable by another engine from that instant.
3. **A removed node rejoins on its own line.** A node the engine removed
   earlier in the open cycle can be added back: its line is reopened with its
   locked price and counters, with no second guarantee and no fresh quote, and
   it prepays the day it rejoins on only when nothing paid for that day yet (a
   reserved line has, and so has a line that left that same day). The one
   exception is a line removed before reserved lines existed: that rule paid
   the rest of its guarantee at once, so it may not rejoin until the day its
   guarantee marker names (`Billing.isPaidAhead`), or its paid days would be
   charged again. `previewFunding` answers the funding position a membership
   change, a deposit or both would leave, on a copy of the cycle, before
   anyone acts.
4. **A price is locked at join.** A node bills at the price it was quoted for
   as long as it stays; a rollover carries it unchanged. A marketplace change
   applies to new quotes and joins at once, and never to a running engine.

Two day-counts: `GUARANTEE_DAYS` (7), the floor above, and `CYCLE_DAYS` (30),
the payout period. How much runway a checkout deposits above the floor is the
backend's decision, not a canister constant.

**Two kinds of engine, one discriminator.** A subscription is
_canister-managed_ iff it has an open billing cycle (`openBillingCycles[subId]`)
or a live quote waiting to be funded (`Lifecycle.isManaged`). A row with
neither is an engine nothing bills: `#Active` from `createEngine` or
`backfillEngine` until `deleteEngine`. `quoteEngine` /
`reserveNodes` / `cancelQuote` / `forceTerminateManagedSubscription` /
`changeSubnetMembershipManaged` / `changeEngineNodes` / `tickSubscription`
are the managed side; `createEngine` / `backfillEngine` make the other kind.
`reactivateSubscription` is the resume from a halt for non-payment by a
platform admin's hand, on a row the canister bills: it refuses a row with no
open cycle (`#InvalidTransition`), a free engine or a parked one alike. There
is no halt by hand: only the halt line its owner draws halts an engine, so no
platform halt is left for that owner to undo.

**The halt line** (`Halts.mo`). An engine's owner or admin draws it with
`setHaltDays` — one to thirty days; none by default, and `null` rubs it out.
Every tick (`tickSubscription`, after the machine's steps) holds a billed
engine to it, off the balance that tick read — a tick whose read failed holds
nothing, rather than act on a reading a payment may have overtaken — and no
halt is made while a proxy's top-up out of the account is unresolved, as no
drain is: an `#Active` row whose
`drains_at` is that many days away or less is halted (`#Frozen`,
`#RenewalFailed`, the subnet halted controller-first), and a `#Frozen` row
whose drain is further away — or that has no line — runs again
(`#PaymentReceived`). Both moves are recorded with the canister itself as
caller. One line serves both ways: `drains_at` is a fixed date that moves only
when money lands, so the runway crosses it once on the way down. A payment
processor ticks the engine as its cycles land, so a top-up runs a halted
engine again within seconds. A failed controller call leaves the row where it
was for the next tick. A drain under `deferred_delete` halts a running engine
before it parks it, line or not (`freeze`), whatever drives the billing — a
tick catching up on missed days, a proxy's request — so no engine is parked
running; a refused halt leaves the drain to the next step. `FundingPosition.halt_days` / `halts_at` say where the line falls. The line is keyed by engine, so it follows the engine across
subscriptions, and goes with it on `hardDeleteEngine`. Halting buys the owner
notice, not money: a halted engine bills like a running one, so the drain date
does not move.

> **One delete for both.** `deleteEngine` on a managed row — on a live
> quote or in an open cycle — runs the managed teardown (cause `#Deleted`):
> guarantees paid at once, cycle closed into intents, nodes released, row
> terminated — nothing is left for a later pass. On any other row it
> deletes the subnet and terminates the row `#Deleted`. A
> `changeSubnetMembership` on a managed row is the managed membership
> change (joiners priced, guaranteed and billed, leavers paid off).
> `hardDeleteEngine` and `backfillEngine` refuse a managed or parked row
> (delete it first); the two deletes take the engine's write claim, so
> neither interleaves with a managed step's await. A managed row halted for
> non-payment (at its halt line) bills exactly like an active one — its
> nodes are held whether or not the subnet serves.

**What a deleted engine leaves** stays on its billing account until a
platform admin returns it. `setReturnAccount` names the one account returns go
to — the payment processor's that funded it; never one of this canister's own,
which would land on a billing account — and `returnUnspent(subscription)` opens
a `#Return` payment of the whole balance less the ledger fee, which the
settlement pass sends and records like a payout. Only for a `#Terminated` row,
or one no longer kept (a quote that ended unpaid, removed a week on, or a hard
delete's), with no payment waiting (the teardown's payouts and burn go first) and no
`buyEngine` return owed; a balance the fee would swallow opens nothing. Cycles
that reach the account later, a proxy's reclaim, are returned by calling
again. The return holds the subscription's write claim from its balance read
to the payment it opens, so the settlement pass moves nothing in between.

**The machine** (`Lifecycle.mo`): one function per state, and a driver.

| State                                        | Kind     | The step awaits                    | Then, synchronously                                                                                                                                                                                |
| -------------------------------------------- | -------- | ---------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `#Pending`                                   | decision | the balance, while the quote lives | funded → `#ReadyToCreate`; lapsed → `#Terminated`                                                                                                                                                  |
| `#ReadyToCreate`                             | effect   | `create_engine`                    | stamp the subnet, open cycle 0 with its first day prepaid → `#Active`                                                                                                                              |
| `#Active` (and a halted or `#Canceling` row) | decision | the balance, at a due check        | covered → prepay the day, roll over at the cycle's end; short → `#Deleting { #Drained }`, day uncharged (under `deferred_delete`: the cycle closes and the engine is parked, see the switch below) |
| `#Deleting { cause }`                        | effect   | `delete_engine`                    | soft-delete, pay every guarantee left at once, close the cycle → `#Terminated`                                                                                                                     |
| `#Terminated`                                | terminal | —                                  | —                                                                                                                                                                                                  |

A decision state awaits at most one read, the billing balance, and only before
it writes anything. An effect state awaits exactly one downstream call and
records the outcome with a few writes; a refused call leaves the row where it
is, with nothing charged, and the next pass retries it — so a teardown is owed
rather than forgotten. No step calls another. `drive` runs steps until neither
the state nor the billing clock moves, bounded at `MAX_STEPS` (8): a funded
quote reaches its first served day in one call, a shortfall is torn down in
the tick that found it, and a long catch-up after downtime spreads over
several passes. The transition table itself is `Subscriptions.allowed`, one
`switch` the machine, the deletes and the halt share. Every `await` is a real
inter-canister call: the functions are `async*`, so no step adds a self-send
or a commit point of its own.

**The flow.**

0. **Adopt** (`adoptEngine`) — the migration's mid state, for an engine the
   backend has billed so far, and the way back for a parked one: its nodes
   are priced at today's marketplace and locked, a 30-day cycle opens with
   the first day prepaid — cycle 0 for an engine new to the canister, the
   next number for a parked one, so no closed cycle is written over — and
   the row keeps its state: the open cycle is what makes it managed. It runs
   30 days like every cycle, however far the balance reaches: a cycle's end
   only settles what it accrued. No balance is asked for: the engine runs as
   far as its billing account reaches and drains at the first check it
   cannot prepay, so the treasury funds it for the days it should run.
   Adopted nodes start past any guarantee: their floor was the old model's, and a
   teardown owes nothing beyond the days served. Idempotent.
1. **Reserve** (`quoteEngine`, `reserveEngine` until the release after the
   rename) — at least 4 nodes, each resolved against the
   NNS registry (`Registry.fetchNodeRecord` → `node_reward_type`,
   `fetchNodeOperatorRecord` → provider + datacenter) and priced from the
   marketplace, so a caller cannot claim a node belongs to a cheaper provider.
   The replica version is checked against the registry too
   (`Registry.fetchReplicaVersion`): any version but a blank one needs an
   elected `replica_version_<id>`, and one without is `#BadRequest`, since its
   build would fail only once funded and be retried until the engine is
   deleted. A blank one runs the standard engine version; on a network without
   that record (the dev testnet, a local stack) the reservation takes the NNS
   subnet's version instead (`Registry.fetchNnsReplicaVersion`), so the
   console sends `""` everywhere.
   Answers with a `Quote`: the priced nodes, the billing account to fund,
   `required` (7 checks of every quoted node's gross — the guarantee floor,
   exactly what a later join has to prove) and an expiry an hour out
   (`Billing.RESERVATION_VALIDITY_NS`; the backend's checkout page expires a
   quarter of an hour before it). Re-requesting a pending engine's live
   quote returns it unchanged, any other engine under the id is
   `#AlreadyExists`, and a refused reserve persists nothing. **Node exclusivity** — a
   node on a quote that stands, in a managed subnet, reserved on a line its
   engine removed inside the guarantee, or listed on a live engine record
   (one with a subnet, or one whose build is owed) is refused — by a reserve,
   a join, a free engine's `createEngine` and a free engine's
   `changeSubnetMembership` alike, and `listHeldNodeIds` lists them for the
   backend, which offers none of them. A lapsed quote
   holds nothing from the instant it lapses, whether or not the pass has
   swept the pending row yet, and the id it was made under can be reserved
   again at once by the owner it was made for, and nobody else, until the
   pass removes what it left behind a week on (**Quotes that ended
   unpaid**): what a
   lapse or a cancel left behind — a never-built record, its row terminated
   with no cycle — is purged for the owner's new reservation, in the
   message that persists it, so a payment that lands late can re-reserve
   under the order's own id. An id another owner's record holds is
   `#AlreadyExists`, whatever became of that record. `cancelQuote` (`cancelReservation`, its former name, until the release after the rename) ends a pending engine's reservation
   on request the way a lapse does (quote dropped, record soft-deleted, row
   `#Terminated { #Cancelled }` with `#UserCanceled` on the log), and its
   nodes are free at once — a platform admin's call, or the engine's
   owner's for their own engine while it is `#Pending` (the buyer who
   backs out of the payment; never a funded engine's, nor a running
   engine's addition). The money decides here too: a pending reservation
   whose account already covers it is not cancelled, and a tick starts it —
   unless another engine took some of its nodes, so no tick ever will: that
   one ends like an unpaid one, what landed staying on its account. The same mechanism reserves an addition to a
   running engine: see **Reserving an addition** below.
2. **Start** (a tick: the 5-minute pass, or `tickSubscription`) — one
   `drive`, and the money decides: the balance is read first, and an account
   that covers `required` builds the subnet (its state limits sized off the
   smallest quoted node by `ResourceLimits.mo`),
   opens cycle 0 and prepays its first day, even
   past `expires_at`. Only an account still short after
   `expires_at` lapses: terminated on the spot (no subnet was built), unless
   a `buyEngine` paying for it holds its write claim (see **Buying a reserved
   engine**). The quote holds its nodes only once paid for, and then until a
   tick decides
   it, however late; a covered quote some of whose nodes were taken before
   its money landed waits, unbuilt, for its owner to move it; a failed
   balance read decides nothing. `tickSubscription` on a reservation that ended — lapsed
   or cancelled — is refused with that reason, so the buyer's console knows
   to reserve again. Once funds are proven the build is owed: a refused
   `create_engine` is retried by the periodic pass, and the nodes stay held
   by the record until it lands, however old the quote is by then.
3. **The day** (the tick pass, every 5 minutes; `tickSubscription` the moment
   a deposit lands) — at a due check, `uncommitted = balance − accrued this cycle −
unsettled obligations`, and the check passes iff nothing unguaranteed bills
   or `uncommitted ≥ every guaranteed check still to come + the unguaranteed
nodes' day`. Passed → every node in the subnet since before the check is
   charged one day and the guaranteed counters count down. Failed → the day
   is not charged and the engine goes: `#Deleting { #Drained }`, then
   `delete_engine`, lump sums, `#Terminated` — or, under `deferred_delete`,
   the cycle closes and the engine is parked for the admin (see the switch
   below). The warning is `drains_at`, the check that fails; there is no
   canister-side freeze or grace, and a deposit after a deletion revives
   nothing. A parked engine comes back through `adoptEngine`, or at its next
   tick once a deposit leaves its account covering 30 days past its halt
   line (see the switch below).
4. **Cycles** — 30 checks at the prices the nodes joined at, adopted ones
   included (until migration 11 an adopted cycle 0 ran to the period end it
   was given; the migration ended every open cycle 30 days after its start,
   or at its next check for one whose clock was already past that day).
   Closing turns the accrual
   into `PaymentIntent`s (a `#Payout` per node, one `#Burn` for the protocol
   share — plus every dense or plain type4 node's whole gross, which raises
   no payout at all) and carries every node still in the subnet into the next cycle,
   counters and prices unchanged, with its first check due at the boundary. A
   cycle whose end comes before its next check closes at its end, charging
   nothing more: its last day was prepaid.
5. **Membership** (`changeSubnetMembershipManaged`) — the clock is settled
   (a due check is charged first, and can end the engine; a clock more than
   one drive behind, after an outage, is refused until a retry has caught it
   up, so no exit is priced on a stale clock); a node new to the cycle has to
   be reserved for the engine, and is refused otherwise; additions are quoted
   (a reserved node at its reserved price, a rejoiner at its line's locked
   price; only the preview prices an unreserved node, off the marketplace by
   what the registry copy records of the node) and must be covered
   by the free balance, the
   uncommitted balance less every guaranteed check still to come: 7 days for
   a node new to the cycle, the rejoin day for a node back on its own line
   when that day is unpaid; the shell is told; then removals leave the subnet
   (inside their guarantee they stay reserved and are charged a day at a
   time), and joiners start at 7 with their first day prepaid, a rejoiner on
   its line as it was; a join that took from the engine's reservation consumes
   it. `previewFunding` runs the same quoting and arithmetic on a copy of the
   cycle, with an optional deposit, as a query open to anyone: off the
   account's last balance reading (see the funding position below) and on
   the clock as it stands. A check already due is not charged first, so in
   the hour before the pass charges it the answer can be a day behind the
   change it names; the change settles the clock itself. Nothing is written.
   On a quote waiting on its funding it previews a deposit alone, against
   the quote.
6. **Teardown** — `deleteEngine` (the owner's delete, from the console,
   or a platform admin's), the shortfall above, or
   `forceTerminateManagedSubscription` (a platform admin): the clock is
   settled (as for a membership change), `#Deleting { cause }` records why
   (`#Deleted`, `#Drained`, `#Forced`), the subnet is deleted, every node is
   paid what its guarantee still owes at once, the cycle closes into
   intents, the engine is soft-deleted and the row terminates (`#Deleted`,
   or `#Cancelled` on a shortfall). The nodes are quotable again
   immediately. Forcing differs only by its log reason — and is recorded
   over the cause of a row already on its way out, so an admin's force
   shows on the log whatever started the exit. Every teardown is
   idempotent, and a row already terminal that still held an open cycle
   would be settled by any of them or by the next pass — no path produces
   one. The `deferred_delete` switch below holds none of these back: each
   is someone asking.

**Reserving an addition** (`reserveNodes`). The reservation an engine is
bought under is the one a running engine adds nodes under. `reserveNodes`
quotes the additions as the change would (`quoteAdditions`: a node back on a
line it left this cycle at that line's locked price, every other node from
the registry and the marketplace), stores the quote beside the open cycle
with `required` at the change's own figure (`joinCost`, as of the cycle then;
the change recomputes it on a settled clock) and an expiry an hour out, and
from then on the nodes are held from every other engine and never from this
one: its preview and its change price them off the reservation instead of
the registry, and a change that takes from it consumes it whole. One
reservation stands per engine: the same node set is answered with it
unchanged, another set is refused until it is cancelled (`cancelQuote`,
which simply releases an addition's) or consumed. The legacy
`changeSubnetMembership` on a managed row reserves the joiners itself first
(`reserveForChange`, as `reserveNodes` would; a reservation of another set
standing is refused the same way — it may be a managed change's between its
reserve and its join, and it is cancelled or lapses), so a change that comes
with no reservation of its own joins from one all the same. That is the compatibility path: a backend from before #4449 scaled an
engine it had not sold (one bought through a payment canister) through this
endpoint; the backends after it took `reserveNodes` +
`changeSubnetMembershipManaged` for any engine the canister bills, and today's
makes no node change, so the legacy route matters only while an older backend
runs against a newer canister. A lapsed one holds nothing
from the instant it lapses and the row's next step sweeps the record; a
teardown or a drain drops it with the cycle. An addition's quote is never the
engine's own: `getEngineQuote` answers only a pending engine's quote (and a
funded one's, until its build lands), which the backend's fulfilment reads
as "not funded yet". The change joins a node new to the cycle only from the
engine's reservation and refuses one that is not reserved ("is not reserved
for this engine; reserve it first"); the backend reserves right before every
change that adds nodes. A node back on a line it left needs no reservation:
its line holds it.

**An owner's node change** (`changeEngineNodes`, `NodeChanges.mo`). The
engine's `#Owner` adds one node, removes one, or swaps one for one on the
canister itself: the legacy path's reserve-then-join, behind the rules the
backend applied while only it changed nodes — the removed node is in the
subnet, a joining node is one `listAvailableNodes` offers the engine
(`RegistryMirror.freeNodeById`, its own holds counting as free) and the class
of the engine's slowest node (a swap:
the class of the node it replaces, or a more powerful one), and enough
replicas keep state (`2f + 1`). A refusal after the reservation releases it,
so the owner can pick another node at once; a `#ControllerError` keeps it,
since the registry change may have run. A change is read back into the
registry copy before the call answers, as the backend's `runRegistrySync`
does after its own, so the owner's next read has the new node set. What protects only the owner's own
engine stays with the console for now: waiting for a node that just joined
to catch up (read off the nodes' metrics), and the nodes an on-demand template claimed, which `quoteEngine` does not
know either. The backend makes no node change: `changeSubnetMembershipManaged`
stays for platform admins.

**A dense or plain type4 node is never rewarded.** At a cycle's close a dense
(`#type4_5`) node — rewarded by mainnet already — raises no `#Payout` at all:
its whole gross joins the cycle's `#Burn` with the standard lines' fee share,
so nothing is paid or burned twice and the cycle still debits the account
exactly its `total_gross`. A plain `#type4` node is settled the same way: the
engines adopted on it pay their whole price to the burn.

**The rollout switch** (`FeatureFlags`, `setFeatureFlags` /
`getFeatureFlags`, also `InitArgs.feature_flags`; minted **on**). A
platform-wide switch for the first production run of the machine, undoing
one consequence of it without changing a decision:

- `deferred_delete` — **a drain parks the engine instead of deleting it.**
  An unfunded check is still the machine's verdict, but with the switch on
  it closes the cycle at that check — the days served are settled from what
  the account holds, the billing hold on the nodes released (the engine
  record still holds them, as any live engine's does) — and halts the
  engine first if it runs: the row is `#Frozen`, alive, unmanaged, its
  subnet halted and its data kept, and stays so, since
  `reactivateSubscription` resumes only a row the canister bills. Engines a
  drain parked running before drains halted are halted by hand with
  `freezeParkedEngine` (platform admin). Every
  later pass leaves it alone, and so do `backfillEngine` and
  `hardDeleteEngine`, which refuse a parked row: its
  record is the only one naming the subnet it runs on. The drain is recorded
  (`DeferredDeletion`: subscription, engine, subnet, cause `#Drained`, and
  `deferred_at`, the instant of the check) and `listDeferredDeletions` is the
  admin's review list. Two decisions close it: a deposit and `adoptEngine`
  take the engine back under billing with a fresh cycle (the record goes),
  and its next tick runs it again once its balance is past its halt line, at
  once with none; or `executeDeferredDeletion` deletes the subnet, soft-deletes the engine
  and terminates the row `#Cancelled` with nothing left to pay. A deposit decides it
  too: a parked engine's tick, which reads its balance as the pass reads
  every parked one, revives it as `adoptEngine` would once the account's free
  balance covers `REVIVE_MIN_DAYS` (30) past the owner's halt line at today's
  prices, then holds the halt line, which runs it. The owner pays through a
  payment processor's add-funds, which already funds a parked engine and
  ticks it after delivery, so the engine runs within seconds of the payment.
  `getReviveQuote` says what a revival asks, off the registry copy and the
  account's last reading. A mistaken
  drain therefore costs the parked days of downtime and nothing else; while
  parked, the nodes are held unpaid but serve nothing. Explicit teardowns are made whatever the switch says:
  the owner's delete (`deleteEngine`, the console's or a platform admin's) and
  the admin's force delete the subnet, pay the lump sums and terminate the
  row as in production — and end a parked engine too: the admin's force
  deletes the subnet the record names and drops the record, and
  `deleteEngine`, the parked engine being unmanaged, goes through the plain
  delete, which drops it as well.
  The build fence's
  `delete_engine` — on a subnet built for an engine record that had gone —
  is made too: that record was deleted by someone; should the controller
  refuse it, the orphan is recorded beside the parked engines and retried by
  the next pass or `executeDeferredDeletion`. With the switch off a drain
  deletes as it always did; engines already parked stay parked either way.
  Backend-managed rows are untouched: their `deleteEngine` deletes as in
  production.

**Billing decides, the drain timer pays.** The billing pass only _records_
obligations. A second recurring timer (5 min, `runSettlementPass`) drains
`PaymentIntent`s: `icrc1_transfer` from the subscription's billing subaccount
to the provider, and — for the protocol share — `withdraw` to this canister
followed by `Cycles.burn`, so the engine-canister itself burns the fee. It
also settles a proxy's top-up whose answer never came back (see
[Proxies](#proxies)). Each
intent's `amount`, `fee`, `memo` and `created_at_time` are fixed at creation,
so a retry is the same transfer and deduplicates on the ledger (`Duplicate`
counts as settled — and a duplicate `withdraw` still burns, since the credit
of the earlier attempt is on this canister and its continuation never got to); a `TooOld` rejection refreshes the timestamp, and a
`BadFee` — a definite rejection naming the fee wanted, so nothing moved —
replaces the fee for the next attempt, the amount moving by the difference so
the account is debited what the cycle fixed (a fee that would take all of it
drops the intent; the money stays on the account). Nothing else ever changes
an intent. A burn's `withdraw` names no fee and takes the ledger's at the
time, so a burn is counted at the fee in force and its record keeps the fee
in force when it settled. A repeatedly failing intent stays a
recorded debt and surfaces via `listSettlementAlerts` /
`listUnobservedTransfers`. Neither pass ever performs the other's job.

**Ledger wiring.** `cyclesLedger` (`InitArgs.cycles_ledger` /
`setCyclesLedger`) and `ledgerFee` (`setLedgerFee`). While the ledger is
`null` the drain is a no-op and every balance read fails, so nothing is
charged — configure it before reserving. The ledger cannot change while a
payment waits or a proxy's creation is unresolved: they are sent again to
the ledger that holds their deduplication history; and once a payment is
recorded it cannot change at all, since the records name its blocks. Nor can
the fee while a
write is in flight (a proxy's top-up or reclaim counts with the fee it read
as it started), a proxy's creation is unresolved or a proxy's top-up waits:
neither call names its fee, so a repeat is counted at the fee in force, which
must be the one it was first sent with.

**Who pays the ledger fee.** Every transfer costs the billing account a
ledger fee on top of its amount, which is money the guarantee never
collected. Each payout carries its own: a provider owed `net` is sent
`net - ledgerFee`, so the account is debited exactly `net` and the provider
bears the cost of moving its own money. The `#Burn` likewise carries the one
fee its `withdraw` costs, leaving it `fee_share - ledgerFee`. A cycle whose
every node is payable therefore debits the account exactly its `total_gross`
— never more — so the guarantee arithmetic needs no fee threading through
`required` or the guarantee liability, and `FundingPosition.pending` (every
waiting intent plus the fee it costs) is exactly what will leave.

The protocol share therefore no longer scales with node count — it has to
cover one fee rather than one per node plus one, which is what makes a
wide engine on a thin margin safe. A node whose `net` does not exceed one
ledger fee raises no payout at all: the amount would not survive the
transfer, so it stays on the account as free balance rather than being spent
on its own delivery. That is the one case where a cycle debits _less_ than
its `total_gross`, which is the safe direction — the shortfall is money the
engine keeps, not money a provider is owed and does not get. A cycle whose
fee share cannot cover the burn's fee raises no burn.

**Safety.** The write claim (`Claims.mo`) is a transient per-subscription
single-writer lock, released in a `finally` so a trap mid-drive never wedges
an engine. A claim cannot be taken over: an expiry would let a second holder
start while a slow call's continuation is still live and interleave with it,
which is the very window the claim closes. The one way a claim outlives its holder is a call
that never returns, which also blocks the canister from stopping and is an
incident in its own right; the upgrade that resolves it clears the claims.
The periodic pass takes the same claim, so
`changeSubnetMembershipManaged`, `tickSubscription`, `cancelQuote` and both
teardowns can return `#BadRequest("another write is in flight for this
engine")` under ordinary contention — **a caller is expected to retry**, which
is safe because each is idempotent. The settlement pass takes it too, per
intent, for as long as a transfer is in flight: a transfer debits the ledger
before the canister sees its reply and drops the intent, so a balance read in
between would count the money twice — gone from the balance and still pending
— and a solvent engine would read as short and be torn down. With the claim,
a step and an in-flight payout on the same engine never interleave. The halt
for non-payment takes part in the same claim — the tick's halt line, and
`reactivateSubscription`, managed rows only, hold it
across their controller call — so a membership change or an adoption finds the row where its
pre-await check left it. Nodes are
guarded the same way across a call: a membership change holds
its additions until the cycle line is, and an addition's reserve holds them
until its quote is (under the row's claim, like the change), so two such
calls racing over a node cannot both come back holding it. A free engine's
`createEngine` holds its nodes, and its `changeSubnetMembership` its
additions, until the controller has answered, and the create takes its
row's claim across that call as the legacy deletes do.

**Migrating production from backend-managed to canister-managed billing.**
Three states. _Now_: `canister_managed_billing` off; the backend creates and
deletes engines through the lifecycle methods, and no row has a cycle, so the
machine is inert. _Mid_: with the flag still off, every engine is adopted —
its billing account funded from the treasury for the days to its
subscription's period end, then `adoptEngine`, which takes whatever the
account holds: the engine drains at the first check its balance cannot
prepay. The canister bills daily and settles
providers every 30 days from then on, and `drains_at` is the day the engine
goes if nothing funds it past what its balance pays for; the backend's
`deleteEngine` at a period end settles the cycle itself.
_Final_: the flag on; new engines take the managed path, the backend reads
runway (`refreshFundingPosition`) instead of deleting, a paid renewal funds the
next cycle and an unpaid one drains at the period end. There is no un-adopt:
once a cycle is open, the managed teardown is the way out.

**Reads** (§ observability): `getFundingPosition` and `listFundingPositions`
for anyone (queries, off the last balance reading — below);
`refreshFundingPosition` (an update — it reads the balance off the ledger now),
`getBillingCycle`, `listBillingCycles`, `getBilledNode`, `getEngineQuote`,
`listSubscriptionPayments` for the engine's owner/admins; and
`listProviderAccruals` / `listProviderPayments` for a provider's own rows.

**Every payment, for anyone** (`listPayments`, a query). Every engine's
payment records, by id from `start`, a page of at most 500 at a time, and the
oldest payments still waiting on the ledger, at most 500 of them too: what reconciles each billing account's
ledger history block by block, the proxies' movements included (see
[Proxies](#proxies)). Open like the funding positions and the billing
accounts they read: the ledger shows anyone the blocks, and the records say
what each paid for. A record takes its intent's id when it lands, which can be
below a reader's cursor: a reader that keeps one reads again from the oldest
payment still waiting.

**Every billed engine, for anyone** (`listBilledEngines`, a query). Every
engine the canister bills or has billed, ended ones included — a subscription
with a billing cycle, so a reservation not funded yet is not one — with its
subscription (the engine, its state, when it was created), every cycle it
ran, the oldest first, and every state it entered (`state_changes`: when and
why, from its transition log, without who moved it or their note), the oldest
first: how long each engine has run, what each of its nodes billed, and when it
froze, came back and was deleted, where `listBillingCycles` answers only the engine's owner/admins and
`getSubscription` only a platform admin. By subscription id from `start`, at
most 100 engines a page, ending early rather than carry more than 2000 node
lines over their cycles, each state change counting as a line (a line is some
130 bytes of candid and a state change less, so a page stays well inside a
query's reply limit); an engine is never split, so one with more
goes alone. Open like `listPayments`: the registry already shows a subnet's
nodes, and the payment records each payout's node, cycle and amount. An engine
whose subscription `hardDeleteEngine` dropped is left out.

**The funding position is a query, off a balance reading.** A query cannot
call the ledger, so the canister keeps each billing account's last reading —
the balance and `snapshot_at`, when it was read — and `getFundingPosition`
works the position out of it and the canister's own records, as they stand,
as `previewFunding` works out the position a change would leave. Three
things write a reading:

- **Every balance read.** The calls that change something read the true
  balance under the engine's write claim, as they always did — a day-check,
  activation, a membership change, an adoption — and record what they
  read; so does `refreshFundingPosition`, the read a money decision
  makes (the backend's funding and top-up paths).
- **The tick pass**, a recurring timer (5 min, `runBillingPass`), whose tick of
  each engine the canister bills or has parked reads its balance before it
  bills, 16 ticks in flight at a time. `runReadingPass` reads every balance
  at once with no tick, as at install and upgrade, the readings being
  transient.
- **Every payout.** A settlement takes what it took off the account — its
  amount and the fee — off the reading, which is exactly what `pending`
  counted for it, so the position reads the same before and after it. A
  payout the ledger answers as a duplicate left the account on an earlier
  attempt whose answer never came back, so a reading made since may already
  have it: the drain reads the balance again instead, under the claim it
  holds (and the account shows no reading if that read fails).

So the balance trails a deposit by one pass at most, and never trails the
canister's own payments. The pass reads **without** the write claim, so it
never refuses a day-check, a payout or a backend call: it skips an engine a
write holds (that write reads the balance itself if it needs it), and keeps an
answer only if no write holds the engine when it comes and nothing wrote a
reading since its read went out — a payout settled in between may be in that
answer or not. `getFundingPosition` answers `#NotFound` for a row that ended
(its reservation cancelled or lapsed, its engine deleted), as for one never
made — what a payment processor reads as gone, refunding a payment that lands
late — `#BadRequest` for a row the pass does not track (the canister neither
bills nor has parked it — a pending reservation, say — so a reading left from
before would only grow stale), and while nothing has read the account (just
after an upgrade, until the first pass lands); `listFundingPositions`
leaves such an engine out, names each engine (`engine_id`, and `engine_name`,
its display name read when answering, so a rename shows at once, for a caller
on the engine only: see [Reading an engine by id](#reading-an-engine-by-id)) so a list
needs no other lookup, and walks the tracked engines — the open cycles, the quotes, the
parked engines, as the pass does, not every row the canister ever had —
tallying the payments waiting once for every engine rather than per engine.
The pass forgets the readings of engines it no longer tracks, and the fence
itself lives in `Readings.mo`, pinned by `test/Readings.test.mo`. A
reservation never built is answered, and listed, only to a caller with a role
on it, as `getEngineViews` answers it: subscription ids are sequential. Both
are
open to anyone, like the billing account they read (`billingAccount`) and the
marketplace prices the engine pays (`listMarketplacePrices`). Each position
also counts the subnet's nodes by type (`node_types`: the nodes in the subnet,
a type with none left out), so a reader who may not read the billing cycle (a
payment processor) knows what the engine runs. `engine_id`, `snapshot_at` and
`node_types` are always set, and `opt` on the wire so a reader built for this
interface still decodes a position from a canister before them.

**`FundingPosition.drains_at` is the one drain date.** For an `#Active` engine
it is the check the balance stops covering, counted off `next_check_at` — the
day the engine is torn down, so it is the number a warning counts down to.
`Billing.drainDays` walks the check rule forward: a check reserves every
guaranteed check still to come, not just the day it charges, so inside a
guarantee window the engine is short earlier than `(engine_balance − owed −
pending) / daily_cost` says; the walk goes a check at a time while any
guarantee runs (at most 7 steps) and divides once the last has lapsed. Both
halves are the same predicate `bill` applies, so the projection cannot drift
from the behaviour. Prices are locked, so no cycle boundary changes the rate.
What it holds still is everything the canister cannot know yet: no deposit, no
join or removal — read it again rather than counting down from it. A far-off
date is capped at `MAX_DRAIN_DAYS` (a century of checks). `null` in every state
but `#Active` and the two states that bill like it, `#Frozen` and `#Canceling`.

**`left_at` is when a node left the subnet**, by removal or teardown, and
`null` again once it rejoins. A node removed inside its guarantee stays
reserved for its engine: held from every other engine and charged by the daily
checks until its counter reaches zero, the rollover carrying it when the
guarantee runs past the cycle's end; then it bills nothing and is free to be
quoted. A node removed past its guarantee is free at once, and a teardown pays
every guarantee still running at once, since no check follows it.
`guaranteed_until` is stamped when the line opens, at the join plus the
guarantee it opens with, a wall-clock marker for readers: the promise is the
counter, paid by checks that fall on the cycle's checkpoints, so for a join
between two the marker and the last guaranteed check do not coincide
(`guarantees_end_at` names that check). A removal restamps it to the start of
the last day the line pays for, which a rejoin reads to tell whether its day
is already paid, and keeps.

**Deliberate difference from the billing diagrams** (agreed, not a bug): they
present a mid-cycle join's guarantee as its own funding block _outside_ the
cycle totals. This implementation charges every day to the cycle it falls in,
a removed node's reserved days included, and a teardown's lump sum to the cycle
it ends, so a join on day 29 shows up
inside that cycle's total rather than beside it. Every provider is paid for
exactly the same node-days and the totals agree to the cycle; only the
attribution differs.

**Settlement is at-least-once, not exactly-once.** Every transfer carries the
intent's `memo` and `created_at_time`, so the cycles ledger deduplicates a
retry of a transfer whose reply we lost. That window is 24 hours. Past it the
ledger answers `TooOld`, and the drain re-stamps `created_at_time` and retries
— which is the one case that can pay a provider twice: the transfer landed,
its reply was lost, and nothing succeeded in re-sending it for a full day.
Parking such an intent instead was tried and is worse — it strands the
obligation permanently with no operator recovery path, and the drain runs
every 5 minutes, so reaching the window at all takes a 24-hour outage.
Closing this properly means confirming against the ledger's block log
(`icrc3_get_blocks`, matched on memo) before re-stamping, which is not
implemented. Until it is, an intent with `attempts > 0` on
`listUnobservedTransfers` is a transfer whose outcome the canister does not
know, and `listSettlementAlerts` escalates after three.

**Nothing is auto-refunded.** A deposit left on a billing account when the
subscription terminates — whether the quote lapsed short of its guarantee or a
paid-off engine wound down with money to spare — stays there. No payment kind
sends it back; recovering a stranded deposit is a manual, platform-admin job
for now.

### Proxies

A cloud-engine subnet refuses to send a call that carries cycles, so an
engine's canisters reach the exchange-rate canister, threshold signing or vetKD
through a proxy canister on an ordinary subnet (`src/canisters/proxy-canister`).
This canister creates that proxy out of the engine's billing account and tops
it up from there (`Proxies.mo`):

1. `createProxy` (the engine's owner — from the console, through the backend,
   or straight from the CLI — or a platform admin) has the cycles ledger's
   `create_canister` create the proxy from the billing account, on the subnet
   a platform admin named once per environment (`setProxySubnet`; `null` lets
   the CMC choose). The caller names only the engine and the proxy's id: every
   proxy is made with the same amounts (`Proxies.mo`), 3T to start with, a 2T
   top-up whenever it is below 1T, at most 6.0003T an hour, the ledger's fees
   included. This canister holds the account, and it is the proxy's only
   controller: no other identity can change the code that asks for the
   engine's cycles.
2. It installs the wasm a platform admin uploaded (`setProxyWasm`; the backend
   uploads its own as it starts), telling the proxy which canister to ask for a
   top-up when it runs low, and whose calls to relay: the canisters on the
   engine's subnet (`caller_subnet`), which the proxy checks each caller
   against with the NNS registry. An engine with no subnet yet gets no proxy.

The proxy holds no right to the account. While its balance is below its
`low_threshold`, it asks every few minutes (`requestProxyTopUp`, only the
proxy itself), and this canister decides: it sends `top_up_amount` with the
ledger's `withdraw` only while the engine serves, the proxy is really below its
threshold (read off its status), its top-ups within the hour leave room in its
`allowance`, and the engine's free cycles — what nothing else has a claim on —
cover it and the ledger's fee. What the engine owes its node providers is never
sent: a creation or a top-up that finds the engine's billing check (or its
cycle's end) due runs it first, the step the tick pass would take, under the
same write claim, rather than wait up to 5 minutes for that pass, and
spends only once it is decided and the engine still serves. Each top-up, fee
included, adds to the proxy's `drawn`, which
`listProxies` reports; one whose outcome is unknown counts against the hour it
was asked in, and as drawn once the settlement pass learns it landed. Such a
top-up may already show in the balance while its payment still waits, so a
billing check that finds the account short leaves its verdict until the
settlement pass has learned it (within the ledger's deduplication window); no
top-up goes out while the check is due.

**Who sees them.** `listProxies` answers an engine's proxy records with their
funding to its owner and admins, in every state (`Creating` and `Created` too),
and to a platform admin also those of an earlier engine under the id.
`listEngineProxyIds` answers only the ones its
canisters can call (installed and on the engine's current subscription,
`Proxies.callable`), each `proxy_id` and `canister_id`, to anyone on the engine:
its owner, a role on it, or a member its operator reported (`reportMembers`).
That is how a developer, whom `listProxies` refuses, gives an app its proxy.

**Every cycle a proxy moves is a payment record.** The proxy kinds of
`PaymentKind` sit beside the payouts and burns in `listSubscriptionPayments`,
each naming the ledger block that moved the cycles, so the billing account's
ledger history reads off the records block by block:

- `#ProxyCreation` — the `create_canister` that made the proxy, recorded as the
  ledger answers it, or as a repeat learns it. A creation that failed after the
  ledger took the cycles has no canister, and names the block the rest came
  back in (`refund_block`).
- `#ProxyTopUp` — each top-up. It opens as a payment intent carrying the time
  the ledger deduplicates the `withdraw` by, so one whose answer never came
  back waits like an unsettled payout — counted in `pending`, listed by
  `listUnobservedTransfers` — and the settlement pass sends the same withdrawal
  again: the ledger answers one that landed as its duplicate, naming its block,
  and sends one that never reached it — counted then against the hour under
  way, should the one it was asked in be over. A refusal of the first send
  moves nothing and drops the intent: the proxy asks again. A retry's
  refusal drops it only when it shows the first send never landed
  (`InsufficientFunds`, found after the ledger's duplicate check, or an
  invalid receiver); a temporary one keeps it for the next pass, as a
  burn's. A top-up the ledger took and could not deliver
  (`FailedToWithdraw`) comes back less two fees, the ledger naming only the
  refund; it waits marked `bounced`, with that `refund_block`, and no longer
  counted in `pending` — its refund is on the account — until the settlement pass
  asks for the block that took it, which moves nothing. One whose answer was
  lost cannot be told apart from one delivered — a duplicate names the same
  block either way — so it is recorded as sent, and only the refund's block,
  which no record names, shows it. One still unlearned past the ledger's
  deduplication day is neither dropped nor sent afresh: it stays waiting, its
  attempts counted and alerted on, for a person to settle against the
  ledger's history.
- `#ProxyReclaim` — what a deleted proxy sent home through the ledger's
  `deposit`: the one kind that adds to the account, `amount` what was credited.
  The deposit carries the memo of the record's own id (`engine-billing:<id>`),
  so a credit whose answer never came back still names it on the ledger.

`#Return` is not a proxy's: it is what an ended engine left, sent to the
return account (see [Canister-managed billing](#canister-managed-billing)).

### Engine operators

Once the engine-operator wasm is uploaded (`setOperatorWasm`, by a platform
admin or a controller) and new operators' platform admin is named
(`setOperatorPlatformAdmin`, the backend, which drives them), a one-minute pass installs an operator on every
`#Active` engine on a subnet that has none (`installEngineOperator`, which a
platform admin can also call for one engine), two minutes after the pass first
finds the engine due: until the network routes to a subnet created moments
before, a create there is rejected ("No route to canister"). Only an NNS canister may create
a canister on another subnet, so the NNS engine controller creates it on the
engine's subnet (its `create_canister`), with this canister as its only
controller: the platform admin drives it through its methods, not as a
controller (the subnet's admins can still install into any canister there). This canister then installs the wasm, with the owner as the
operator's `#EngineOwner`, the platform admin as its `#PlatformAdmin`, itself as
its `engine_canister`, the engine's id as its `engine_id` (so the member
report the operator sends as it starts lands at once: its fallback,
`getEngineBySubnet`, answers only the subnet admins it joins at the end of the
install), and the inference settings in place (`setOperatorInference`,
below); records it as `engine_operator_id`; and makes it a
subnet admin through the controller: the subnet's admins as the registry has
them, plus the owner and the operator, become both the subnet's and the ACL's
set. The canister is kept in `operatorCreations`, with the platform admin it
was created for, from its creation until that last step, so an attempt after a
failure carries on with it, with the same platform admin, rather than creating
another, and only installs onto it while it runs no module. Every call into
the engine's subnet is bounded-wait and carries no cycles. An operator
recorded some other way (`setEngineOperator`) wins: an engine that has one is
left alone, and an install under way stops at its next step. An install and
`updateSubnetAdmins` never run at once for the same engine: the install writes
the admins it read from the registry, so a change landing in between would be
lost. Whichever comes second is refused, and retried by the next pass or its
caller. A hard delete or a backfill of the engine waits for an install the
same way, and the canister an unfinished install created goes with the record
it was created for: a hard delete forgets it, and so does a backfill that
replaces the record with another subnet or creation time.
Who uploads the wasm does not change who drives the operators, so a release's
deploy can upload it as a controller. `getOperatorPlatformAdmin` names the
admin (`getOperatorWasmUploader` is its older name).
The controller's create is bounded-wait, so a create can fail after the subnet
made the canister, which nothing then tracks. So the pass waits before it
creates for that engine again: a minute after the first failure, doubling up to
a day.

**Inference.** `operatorInference` holds the IIG orchestrator canister and the
inference providers every new operator is installed with (its `iig_canister`
and `inference_providers`, each provider with the default model the operator
puts in a request that names none; see `../engine-operator/README.md`, "IIG
registration" and "Inference"). The backend sets it from its config
(`setOperatorInference`, platform-admin only), and this canister refuses
settings the operator would trap its install on. A provider's `default_model`
is optional. Operators already installed keep theirs until the roll-out below
upgrades them with the current settings.

**Roll-out.** An install never touches an operator again, so the canister
also upgrades the operators already installed to the wasm in place
(`OperatorUpgrades.mo`). It is off until a platform admin turns it on
(`setOperatorRollout`, which also names the canary engines). Then a pass,
every minute and as soon as a new wasm is uploaded, upgrades the operators
not known to run the wasm in place, one at a time: the canaries first, and
the others once every canary has run it for 30 minutes. With no canaries,
every operator goes in that first pass. Each upgrade reads the operator's status, stops it (Motoko refuses
an upgrade with callbacks pending), installs the wasm in upgrade mode with its
memory kept (`wasm_memory_persistence = keep`), and starts it again however
the install went. The arguments are what the operator re-applies on every
install: this canister, the engine's id and the inference settings. Its owner
and platform admin were seeded at its install and stay. The canister must be
one of the operator's controllers. It is for every operator it installed;
operators the backend installed before it have only the backend as
controller.

Only an operator running a wasm the canister held before the one in place is
upgraded: each upload adds the hash of the wasm it replaces to
`upgrade_from` (the last 20, the latest replaced last). An operator running anything else, built and
installed some other way, is left alone and reported. An operator whose
subnet does not answer, or that would not stop, is tried again an hour later,
and the others go on.

A failed install, or an operator that may be left stopped, may be the wasm's
fault or the operator's own: the engine's owner administers the subnet its
operator runs on. On a canary it halts the roll-out
(`log_lines_total{kind="operator_rollout"}`, an error) until a platform admin
turns it on again: the platform chose the canaries to vouch for the wasm. Any
other operator is set aside (`log_lines_total{kind="operator_upgrade"}`, a
warning) and tried again an hour later, then after a wait that doubles with
each failure in a row, a day at most, while the pass goes on to the others. A
failed upgrade keeps the operator's code, so one set aside keeps running.
Once the operators of three different engine owners are set aside on the
wasm in place, the wasm is the likelier cause, and the roll-out halts;
failures on a wasm an upload has since replaced do not count. Turning the
roll-out on tries every operator in an error or set aside at once, keeping
what each was last found running, and excuses those set aside so far: they no
longer count toward a halt, so an operator that keeps failing cannot hold the
others back. An operator a
failed try left stopped is started by the next try, which counts as its
upgrade, so a canary soaks again from then. The pass checks each engine is
still due before its upgrade, so a wasm uploaded while it runs goes to its
canaries first. `getOperatorRollout` reports the settings, the halt, the
wasm in place, the engines whose operator is not known to run it, what
each operator was last found running, and the operators set aside (`set_aside`:
the wasm each failed on, failures in a row, the last error, when it is tried
again, whether it counts toward a halt). `upgradeEngineOperator` upgrades one
engine's operator at once, whatever the roll-out's state, and also starts an
operator a failed try left stopped; its failure neither halts the roll-out nor
sets the operator aside, and its success drops it from those set aside.

### Who is on which engine

The engine's operator keeps its team (owner, admins, developers, the platform
admin); this canister keeps no roles. So that the console can list a user's
engines without asking every operator, each operator reports its whole member
list (`reportMembers`), and `listMyEngines` answers each caller its own engines
off those reports (`Members.mo`, the `memberCache` store):

- **Reports.** Only the engine's registered operator (`engine_operator_id`)
  may report, never its owner or a platform admin. A report replaces the
  engine's entry whole, so a lost or repeated one costs nothing the next one
  does not repair. The operator is to send one after each roster change,
  hourly and after an upgrade (stage 3 of
  [team roles on the canisters](../../../docs/ai/backend/team-roles-on-canisters.md));
  until it does, `listMyEngines` lists only owned engines. At most 77 members,
  the operator's own caps (1 owner, 25 admins, 50 developers, its platform
  admin); a longer report is refused before anything changes. Duplicates are
  kept once, the anonymous principal never. The entry keeps the operator that
  sent it.
- **Reads.** `listMyEngines` lists the engines the caller owns, off the
  records, so an owner is listed before its operator ever reports, and those
  whose last report names it; each with its operator, whom the console asks
  for the caller's role (`myRole`). There is no read of an engine's members,
  nor of another principal's engines.
- **Not reported yet.** Until an operator reports, `listMyEngines` lists its
  engine to the owner only. `listUnreportedEngines` (public, a query only)
  names every live engine with an operator and no report from it, with that
  operator, so the console asks those operators for the caller's role besides
  the ones `listMyEngines` names. Engine ids and operators are public already
  (`listEngineViews`); an engine with no operator, and a reservation never
  built, are left out. Once every operator reports, it is empty.
- **Bounded.** An entry goes with its engine and its operator: a soft delete,
  which every subscription that ends makes, a hard delete, and another
  operator recorded for the engine (`setEngineOperator`, a backfill) drop it
  (`Engines.Service`). So every entry is a live engine's current operator's,
  and the `member_reports` gauge counts the engines whose operator reports. A
  reverse index, member → engines, keeps `listMyEngines` off a walk over
  every report.

The subnet-admin ACL ([Auth model](#auth-model-v0)) is unchanged: it still answers `listVisibleEngines`,
`setHaltDays` and the role `getEngineFunding` hands a processor.

### Billing account history

The canister keeps no copy of its billing accounts' histories: whoever reads
one — the console, the protocol dashboard — reads it off the cycles ledger's
index (`ul4oc-4iaaa-aaaaq-qaabq-cai` on mainnet). Every cycle this canister
moves on a billing account leaves a payment record naming its block
(`listPayments`, `listSubscriptionPayments`), so a reader names each block it
reads by its record: a block in that no record names is a deposit — a funding,
a refund of a call the ledger could not complete, anything anyone sent — and a
block out that none names is one this canister did not make, or one whose
record has not landed yet. A reader reads the blocks before the records, so a
record landing in between names its block rather than leaving it unnamed.

A block is looked up among the records by its id: `Payments` keeps that index
(`paymentRecordBlocks`) in stable state as records land. The cycles ledger
cannot change once a payment is recorded: the records name its blocks.

A new proxy is refused unless the free cycles cover its 3T and the ledger's
fee. A creation the ledger refused leaves nothing
behind; one whose outcome is unknown keeps its ledger deduplication time, so a
repeat finds the canister it made instead of making a second. Each step is
recorded as it lands, so a `createProxy` that stopped half-way is finished by
repeating it with the same `proxy_id`. `deleteProxy` relays what the proxy can
spare back to the billing account through the proxy itself, and deletes it; a
proxy whose creation's outcome is unknown is deleted only once the ledger's
deduplication window has passed.

**What the proxy relays.** Whoever can make the proxy attach its cycles to a
call of their choosing can move the engine's billing balance out — coupon and
treasury deposits included, which are never refunded — and the proxy refills
from the account. So a proxy funded this way relays for a caller authorized only
by its subnet (the engine's canisters) nothing but the management
canister's `sign_with_ecdsa`, `ecdsa_public_key`, `sign_with_schnorr`,
`schnorr_public_key`, `vetkd_derive_key`, `vetkd_public_key`, `http_request` and
`bitcoin_*` methods, and any method of the exchange-rate (`uf6dk-…`), EVM RPC
(`7hfb6-…`), SOL RPC (`tghme-…`), Bitcoin mainnet (`ghsi2-…`) and testnet
(`g4xu7-…`) and Dogecoin (`gordg-…`) canisters
(`src/canisters/proxy-canister/src/allow_list.rs`); anything else — the cycles
ledger's `deposit`, `deposit_cycles`, `create_canister`, the `provisional_*`
methods, any other canister — comes back as `CallFailed`. The ids are fixed in
the proxy's code (PocketIC places a mock at them with
`create_canister_with_id`; the VM testnet installs its XRC mock at
`uf6dk-…`). Its controller, this canister, keeps the blind relay the delete
above sends the cycles home through. This canister cannot read a subnet's
canister-ID ranges, but it knows the engine's subnet, so that is what it tells
the proxy (`allowed_subnet` in its install argument, `allowed_ranges` left
empty); which canisters are on it is the NNS registry's to say.

**Upgrading the proxies already made.** A proxy has no other controller, and
`setProxyWasm` changes only what later creations install. `upgradeProxy`
(one) and `upgradeProxies` (every installed one, each reported) run the
uploaded wasm on them in place, platform-admin only: an `install_code` upgrade,
so the canister, its cycles and the keys derived through it stay; installed
again with its engine's subnet and its funding, since the proxy keeps no
configuration across an upgrade; stopped for the install and started again
after, under the subscription's write claim. A repeat lands the same code
again. A proxy recorded `Created` — an install whose reply never came — is not
known to be installed and may run older
code, which an upgrade would keep: it is not upgraded, but `upgradeProxies`
reports it too, with an `error` saying to repeat `createProxy` for it (which
reinstalls the uploaded wasm while its engine serves) or to `deleteProxy` it.
So every proxy with a canister gets a row, and a roll-out whose rows all read
`null` has left none on older code. Roll-out: upload the new wasm with
`setProxyWasm` (the backend uploads its own, by hash, as it starts), check
`getProxyWasmHash`, then `upgradeProxies`; repeat `upgradeProxy` for a refused
upgrade, `createProxy` (or `deleteProxy`) for a proxy not known to be
installed, and `upgradeProxies` again until every row reads `null`. A proxy
made before `caller_subnet` still relays for the ranges it was installed with
until this upgrade tells it its engine's subnet instead, so the wasm uploaded
must be one that reads `allowed_subnet` (#4335) before `upgradeProxies` runs.

### Registry client

`Registry.mo` + `Protobuf.mo` read node facts from the **NNS registry**, so
they come from the registry rather than from whatever a caller passes in.
`Engine.node_ids` remains only a creation-time snapshot. The one thing
persisted is the [registry copy](#registry-copy) behind `listAvailableNodes`;
a quote reads its records from there and reads the registry live only while
the copy catches up or lacks one.

Two records are readable, each one `get_value` call:
`fetchNodeRecord(nodeId)` and `fetchNodeOperatorRecord(operatorId)`. The
change log is readable too, a reply at a time:
`fetchChangesSince(version, keep)` (`get_changes_since`).

**Node → provider** is two reads, node → operator: the **provider
principal lives on the node-operator record**, beside the operator's
`dc_id`, so the datacenter is a sibling of the provider, not a step on the
way to it. A quote prices its nodes this way (`Lifecycle.priceNodes`) when the
copy cannot.
Nothing does the reverse direction: the registry has a candid
`get_node_operators_and_dcs_of_node_provider`, but that goes provider →
operators, so it can't answer node → provider.

**Internal only.** Nothing is on the candid interface — no method, no
types, and failures are `Registry.Error`, not a case on
`Types.EngineError` (which _is_ in the interface, so extending it would
widen the public surface and break the `.did` baseline for an error no
external caller could receive).

- **`get_value` is not a candid endpoint.** The registry exports it as
  `canister_query get_value` and speaks **protobuf** both ways, which is
  why it is absent from the registry's own `.did` and why the typed actor
  reference of `Controller.mo` can't be used: the call goes out as raw
  bytes. Being an inter-canister call, `fetchNodeRecord` is reachable only
  from an `update`, never a query. No candid endpoint anywhere returns a
  `NodeRecord` — the registry's seven candid queries cover subnets,
  operators/DCs by provider and rewards, none of them node records.
- **Fixed canister id.** Canister index 0 of the NNS subnet, so
  `rwlgt-iiaaa-aaaaa-aaaaa-cai` on mainnet, on every ic-prep testnet and
  under PocketIC alike — no init arg or setter, unlike the
  engine-controller, because there is nothing environment-specific to
  point at.
- **Why the codec is hand-rolled.** The mops [`protobuf`](https://mops.one/protobuf)
  package ([edjcase/motoko_protobuf](https://github.com/edjcase/motoko_protobuf),
  MIT) does decode — `fromRawBytes` for generic fields, `fromBytes` for
  schema-driven — and would replace `Protobuf.mo`. It was passed over, not
  missed: a `0.1.x` package with little adoption, pulling five transitive
  deps including a second copy of `core` (v1) alongside ours, in exchange
  for replacing ~145 lines of reader. The field-number mapping in
  `Registry.mo` — the part that actually has to track upstream — stays
  either way. Revisit if the canister ever needs more of protobuf than
  this: full messages, packed repeats, or an encoder.
- **Wire formats** are mirrored from dfinity/ic (`transport.proto` plus the
  `node`, `node_operator` and `dc` protos under
  `rs/protobuf/def/registry/`) as named field-number constants in
  `Registry.mo` — the one place to touch if any of them renumbers.
  Unrecognised fields are **skipped, not rejected**, so a registry that
  grows a field keeps decoding. Nothing traps on hostile bytes.
  Deliberately not decoded: the operator's `rewardable_nodes` /
  `max_rewardable_nodes` maps, and the datacenter's `gps` (proto `float`
  is fixed32, and Motoko has no f32, so it would mean hand-decoding
  IEEE-754). Both are noted in the types.
- **Errors.** A missing key is `#NotFound`, and so is a removed node —
  `get_value` filters tombstones out rather than reporting them
  separately. Everything else is `#Failed`: a reject, an undecodable
  reply, or a reply carrying neither an error nor a value (which is
  malformed, not absent — absence has its own code).
- **Chunked values.** The registry splits a value of 10,000 bytes or more
  into chunks when the mutation that wrote it is too big for one reply
  (`chunkify`). `get_value` refuses a chunked value: a node or operator
  record is far smaller, so it is never chunked. The change log can carry
  one under a kept key, a large subnet record or `subnet_list`, so
  `fetchChangesSince` reads each chunk back with `get_chunk`, checks it
  against its SHA-256 hash, and joins them before the reply is applied.
- **Testing.** `test/RegistryMirror.test.mo` pins the reading of a
  `get_changes_since` reply and what the copy makes of it, on bytes
  written from the protos. `engine_canister_available_nodes_tests` holds
  that reading to the real registry canister in PocketIC: once synced from
  a `RegistryInitializer`-seeded registry, `listAvailableNodes` must offer
  exactly what the backend's own registry offers less the holds, field for
  field, and the backend must serve it.

### Registry copy

`RegistryMirror.mo` keeps the part of the registry the platform reads: every
`node_record_`, `node_operator_record_`, `subnet_record_`,
`api_boundary_node_`, `data_center_record_`, `canister_ranges_` and
`replica_version_` key, plus `subnet_list`, `nns_subnet_id` and
`standard_engine_replica_version`, each at its latest value and still in the
registry's protobuf bytes (`registryCopy`, migration
`20261027_000000_RegistryCopy`; the routing table, the NNS subnet and the
replica versions since `20261027_000300_RegistryCopyFamilies`, which emptied
the copy to replay it). Values are decoded when read, so a field nobody reads
yet is already there the day someone does: a record family added later
means replaying the whole history again, and the shop answers nothing while
it does.

- **Quotes.** `quoteEngine` prices its nodes off the copy
  (`Lifecycle.priceRecords` over `registryNode`, as `previewFunding` does) and
  takes a replica version the copy holds (`holdsReplicaVersion`), or for a
  blank one on a network without the standard version the NNS subnet's
  (`nnsReplicaVersion`), without asking the registry. The registry sits on
  another subnet, and its reads in a row (version, nodes, operators) were
  most of a checkout's wait.
  While the copy catches up, or when it has no priceable record of a node or
  no record of the version, the quote reads the registry live as before, so
  a refusal is still the registry's. A record the registry changed since the
  last 1-minute sync prices as the copy has it.

- **Sync.** A 1-minute timer (or `runRegistrySync`, platform admin) asks
  `get_changes_since` from the copy's version and applies each reply until
  the copy reaches the registry's latest version. A reply covers a run of
  versions that fits the 2 MiB message limit (1000 at most), and only the
  newest change of each kept key in it is applied. A fresh copy starts at
  version 0, so its first sync replays the registry's whole history; every
  later one reads only what changed. A failed read stops the sync where it
  got to, and the next one starts from there. Its calls are bounded-wait
  (30 s), so one that never returns fails the sync rather than holding it,
  or the canister's next stop for an upgrade, open. `runRegistrySync` answers
  only once the copy holds every change the registry had when the call began
  (unless a read failed), so a caller that just changed the registry reads
  the change back next: while the timer's sync runs, the call runs its own
  beside it, and a reply one of them has overtaken is passed over. Not while
  the copy replays its history: it answers nothing until then, and a second
  replay would only double the reads.
- **`listAvailableNodes(rejoining)`** answers the copy's free nodes less
  every node held here (`Lifecycle.heldNodeIds`) and every node the backend
  keeps out (`getExcludedNodes`): in no subnet that
  `subnet_list` names, not an API boundary node, type4.1 to type4.5, with an
  `http` address, and with an operator that names a provider. These are the
  backend's own rules (`RegistryManager::extract_nodes`). `null` until the
  copy has caught up, and whenever it can't tell which nodes are in a subnet
  (a listed subnet's record missing or unreadable): offering a node that is
  in a subnet would be worse than offering none. With an engine id it
  answers as that engine's own membership change sees the nodes, as
  `listHeldNodeIds` does. The backend serves this list
  (`NodeService::get_available`) less the templates' node claims, which only
  it knows, and less any node its own registry doesn't know yet, as it prices
  nodes there. It serves its own registry's list while the copy is behind that
  one (`null`, or an older `registry_version`).
- **`listAvailableNodesPage({ rejoining; start; limit })`** answers the same
  list a page at a time, in the copy's key order: at most 100 nodes, about
  14 KB, and `next`, the node to start the following page at. The whole list
  is about 200 KB on mainnet (1,456 nodes on 10-26), more than some readers
  take in one reply: the ICP MCP connector cut it near 35 KB and could not
  decode the rest. A walk reads the node keys only from `start`, and decodes
  only the nodes it answers and the one after them.
- **`setExcludedNodes(nodes)`** (platform admin) replaces the free nodes
  kept out of the offers (`ExcludedNodes.mo`). Every minute the backend
  reports the ones its monitoring reads down (`#Down`) and the ones in a
  data center being withdrawn (`#Withdrawn`). `quoteEngine` and
  `changeEngineNodes` refuse them, so a caller of the API who never asked
  the backend cannot take one either; a quote made before a node was kept
  out stands. It fails open: a down node counts only while the report is
  under an hour old, and the report is transient, so an upgrade clears it
  until the next one. **`getExcludedNodes()`** answers the nodes kept out
  now, with their reasons, to anyone.
- **`listTakenNodes()`** answers the other side: the nodes of the offered
  types that are already part of an engine, i.e. the members of every live
  engine's subnet off the copy, in `listAvailableNodes`' shape. The console's
  node picker lists them after the free ones, greyed out. A reservation's
  nodes are not listed: it has no subnet, and nothing of a reservation never
  built is public. One read instead of `getEngineNodes` per engine: about
  125 nodes on mainnet (on 11-12). `null` until the copy has caught up; public.
- **The backend's view of the registry.** `getRegistrySubnets()` answers
  every subnet `subnet_list` names (members, admins, type, halt, replica
  version, and its ranges off the routing table's shards), every datacenter
  record (GPS as the registry's 32-bit floats, exactly), and `nns_subnet_id`.
  `getRegistryNodes({ start; limit })` answers every node with a usable
  `http` address, joined with its operator's provider and datacenter, whether
  it is an API boundary node, and the subnet it is in: 100 a page by default,
  1,000 at most, in key order. A listed subnet whose record is missing or
  unreadable is left out, as the backend's own registry leaves it out; a
  missing subnet list or an unreadable routing shard is an `Internal` error,
  since a view without them would call every node free. `registryCopyStatus()`
  answers the copy's `version`, `latest` and `caught_up`, cheap, for the
  backend to poll before it reads the copy again. All three are public.
- **The console's datacenters.** `listDataCenters()` answers the datacenters
  some node is in: the one each node's operator names, of the nodes
  `getRegistryNodes` lists, each record as `getRegistrySubnets` has it. These
  are the rules of the backend's `GET /v1/datacenters`, which it replaces:
  mainnet keeps records of datacenters with no node (40 of 150 on 10-29), and
  the console's globe lights only the ones an engine could run in. About
  6 KB of Candid on mainnet (110 datacenters), where `getRegistrySubnets` is
  about 40 KB. `null` until the copy has caught up; public.
- **Queries only.** `listAvailableNodes(Page)`, `listTakenNodes`,
  `getRegistrySubnets`, `getRegistryNodes`, `listDataCenters` and
  `getEngineNodes` walk the copy. Run
  as an update (an ingress update call, or a call from another canister) the
  canister pays for the walk, so anyone could spend its cycles: they answer
  `BadRequest` when
  `InternetComputer.isReplicated()`; `listEngineViews`, whose reply has no error
  case, traps. Ingress inspection (below) lets a query sent as an update
  through, since it cannot tell a walk from a cheap read.
- **Ingress inspection.** `system func inspect` (rules in `Ingress.mo`,
  pinned by `test/Ingress.test.mo`) drops ingress that could never succeed
  before its execution costs the canister anything: an argument past 64 KiB
  (`Ingress.MAX_ARG_BYTES`), whoever sends it; the anonymous principal on an
  update, unless it is a platform admin or a controller (as a local stack
  installs the canister); and a wasm upload (`setOperatorWasm`,
  `setProxyWasm`) from anyone but a platform admin or a controller, which
  alone may send one past 64 KiB. Queries sent as updates and
  `tickSubscription` stay open to anyone. It is not the access check:
  inspection runs on one replica and never for a call from another canister
  (operators, proxies, payment processors), so every method checks its
  caller again.

### The cycles/USD rate

One rate for every reader: the backend's prices, each payment processor's
quotes and top-ups, and the protocol dashboard's dollars. Every processor
sells at OpenCloud's peg and differs only by its fee, so the rate is the
platform's and lives here (`Rates.mo`, `Xrc.mo`).

- **Where it comes from.** The canister reads the exchange-rate canister
  (XRC) the way the cycles burner and the processors read it: USDC in CXDR,
  so the answer is the XDR a dollar buys, at 10^12 cycles an XDR, with 1 B
  cycles attached. An answer outside 0.4 to 1 XDR a dollar (the bounds the
  backend holds the canister's answer to, `canister_billing::is_plausible`)
  is refused, so an inverted or garbled rate never
  prices anything. The XRC is a setting, `null` when minted:
  `setExchangeRateCanister` names mainnet's (`uf6dk-hyaaa-aaaaq-qaaaq-cai`)
  on prod, and the mock on dev (`6mlog-cqaaa-aaaaa-qaajq-cai`) and the local
  stack (the seed names the burner's).
- **When.** Once an hour, at every install and upgrade, and at once when the
  XRC setting changes. That is 24 calls a day, 0.024 T of cycles at most.
  Each read is a bounded-wait call (120 s), so one that never comes back
  cannot hold up the canister's stop for an upgrade. The hourly read is not
  made while a read of the same XRC is still out; one left on an XRC named
  before does not count. Answers that come back out of order are not
  recorded over a newer one: a reading is recorded only if no later read's,
  and no set rate, was recorded while it was out.
- **What is kept.** Every reading is recorded in an append-only history,
  oldest first: `{ cycles_per_usd; read_at; source }`. The rate in force
  (`rate`) is the last one recorded. A failed or refused read records
  nothing, so the last rate stays in force and ages: a reader judges a
  reading by its `read_at`. `listRates` pages the history back, newest first
  (500 a page), so the dollars any amount of cycles was worth at a past
  moment are reproduced from the rate recorded last before it. An hourly
  reading is about 50 bytes, under half a megabyte a year.
- **By hand.** `setRate` puts a platform admin's own rate in force,
  `source = #set`, held to the same bounds. While a set rate is the last one
  recorded the hourly read is not made, and a reading that comes back after
  a rate was set is dropped. A set rate does not age: it holds until
  `clearRate` reads the XRC and records its rate, ending it. A clear whose
  read fails changes nothing.

## Metrics and logs

`http_request` (a query, open to anyone) serves the IC monitoring stack the way
the custom-domains and rate-limiting canisters do: uncertified, read off the raw
gateway (`<id>.raw.icp0.io`), so the stack's scrapers and DRE's log fetcher pick
the canister up and its alert rules live beside the other IC rules. The metrics
are aggregates: no principal, engine or subscription is ever a label. The log
lines are the canister's own, public as served: they name subscription ids,
payment ids and canister ids (a proxy's), as the on-chain log always did.

- **`GET /metrics`**: the Prometheus text format 0.0.4 (`Metrics.mo`), every
  family with its `# HELP` and `# TYPE` on every scrape, a labelled counter
  listing every value of its fixed label set, at 0 until something happens.
- **`GET /logs[?time=<ns>]`**: `{"entries":[{timestamp, counter, file, line,
message, priority}]}`, the schema DRE's `canister-log-fetcher` reads. The
  oldest 500 entries stamped at or after `time` (every entry without it),
  ascending by `(timestamp, counter)`. No two entries share a timestamp: a
  line logged in the same instant as the one before (the clock stands still
  within a round) is stamped a nanosecond after it, so a fetcher asking from
  the last stamp it has always moves on, however many lines one instant
  logged. `file` is `engine-canister/<kind>`, so Kibana filters on the kind;
  `line` is 0; `counter` counts from 0 since the install or upgrade. Each
  message is cut to 1,000 bytes. A `time` that is not a whole number of
  nanoseconds is a 400.
- Anything else, another method included, is a 404.

**Transient, all of it** (`Telemetry.mo`): the counters start at 0 with every
install and upgrade, which `increase()` reads as a reset, and every
`*_last_completed_timestamp_seconds` starts at the install or upgrade, so an
upgrade never reads as a stall. No stable state, no migration.

Every family is named `opencloud_engine_canister_<name>`; the IC alert rules are
written against these exact names.

| Name                                             | Type    | Labels                                                                                                                | What                                                                                                                                                          |
| ------------------------------------------------ | ------- | --------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `cycles_balance`                                 | gauge   |                                                                                                                       | `Cycles.balance()`                                                                                                                                            |
| `memory_bytes`, `heap_bytes`                     | gauge   |                                                                                                                       | `rts_memory_size`, `rts_heap_size`                                                                                                                            |
| `upgraded_at_timestamp_seconds`                  | gauge   |                                                                                                                       | the install or upgrade                                                                                                                                        |
| `tick_pass_last_completed_timestamp_seconds`     | gauge   |                                                                                                                       | the end of the last tick pass that ran through                                                                                                                |
| `tick_pass_duration_seconds`                     | gauge   |                                                                                                                       | that pass's duration                                                                                                                                          |
| `ticks_total`                                    | counter | `result="ok\|failed\|not_sent"`                                                                                       | the pass's ticks: answered `ok` (a reservation still short of its quote included), answered an error or rejected, or never sent                               |
| `drain_pass_last_completed_timestamp_seconds`    | gauge   |                                                                                                                       | the end of the last drain pass (one with no cycles ledger to drain from included)                                                                             |
| `balance_reads_failed_total`                     | counter |                                                                                                                       | billing-account balance reads that failed or were not sent, wherever made                                                                                     |
| `balance_reading_oldest_age_seconds`             | gauge   |                                                                                                                       | the oldest reading among the engines the canister bills or has parked, as `getFundingPosition` dates it; an account nothing has read is left out; 0 when none |
| `rate_read_at_timestamp_seconds`                 | gauge   |                                                                                                                       | the rate in force's `read_at`; 0 when there is none                                                                                                           |
| `rate_cycles_per_usd`                            | gauge   |                                                                                                                       | the rate in force; no series when there is none                                                                                                               |
| `rate_source`                                    | gauge   | `source="xrc\|set"`                                                                                                   | 1 for the source of the rate in force, 0 for the other (both 0 with no rate)                                                                                  |
| `rate_read_failures_total`                       | counter |                                                                                                                       | XRC reads with no answer, a refusal or an implausible rate                                                                                                    |
| `registry_copy_version`                          | gauge   |                                                                                                                       | `registryMirror.version()`                                                                                                                                    |
| `registry_sync_last_completed_timestamp_seconds` | gauge   |                                                                                                                       | the end of the last registry sync that stopped on no error                                                                                                    |
| `registry_sync_failures_total`                   | counter |                                                                                                                       | syncs that stopped on an error                                                                                                                                |
| `controller_calls_total`                         | counter | `method="create_engine\|delete_engine\|update_subnet\|change_subnet_membership\|create_canister"`, `result="ok\|err"` | every call to the engine controller, from `Lifecycle.mo` and `main.mo` alike (`Controller.mo` counts them); `err` is a refusal or a reject                    |
| `subscriptions`                                  | gauge   | `state="pending\|ready_to_create\|active\|canceling\|frozen\|deleting\|terminated"`                                   | rows per state                                                                                                                                                |
| `ready_to_create_oldest_age_seconds`             | gauge   |                                                                                                                       | how long the oldest `#ReadyToCreate` row has been there (`state_since`); 0 when none                                                                          |
| `deleting_oldest_age_seconds`                    | gauge   |                                                                                                                       | the same over `#Deleting` rows                                                                                                                                |
| `settlement_alerts`                              | gauge   |                                                                                                                       | the size of `listSettlementAlerts`                                                                                                                            |
| `unobserved_transfers`                           | gauge   |                                                                                                                       | the size of `listUnobservedTransfers`                                                                                                                         |
| `deferred_deletions`                             | gauge   |                                                                                                                       | the size of `listDeferredDeletions`                                                                                                                           |
| `proxy_topups_unresolved`                        | gauge   |                                                                                                                       | proxies with a top-up whose outcome is not known (waiting on the ledger, not known to have bounced)                                                           |
| `member_reports`                                 | gauge   |                                                                                                                       | engines whose current operator has reported its members (`reportMembers`)                                                                                     |
| `log_lines_total`                                | counter | `kind`, `priority="error\|warning\|info"`                                                                             | every line logged: one series per kind, at its priority                                                                                                       |
| `log_buffer_entries`                             | gauge   |                                                                                                                       | the entries held for `/logs`                                                                                                                                  |

`upgradeSubnet`'s `deploy_guestos_to_all_subnet_nodes` is not counted: it is an
operator's pass-through, not a call the lifecycle depends on.

**Logs.** Every line goes through `Telemetry.Service.log`, which keeps today's
`Debug.print` text (the on-chain log reads as before), adds 1 to
`log_lines_total{kind,priority}` and appends the line to a ring of the last
2,000 for `/logs`. Each logging site has one kind, and each kind one priority:

| Kind               | Priority | Sites                                                                                                                                               |
| ------------------ | -------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| `tick`             | error    | `tickAll`: a tick not sent, or failed (not a reservation still short of its quote)                                                                  |
| `balance_read`     | error    | `Lifecycle.refreshReadings`: a balance read not sent, or failed; `tickSubscription`: a balance not read                                             |
| `halt_line`        | error    | `holdHaltLine`: a halt line not held                                                                                                                |
| `payment_intent`   | warning  | `drainOnce`: an intent dropped, as the ledger fee would take all of it                                                                              |
| `registry_sync`    | warning  | `syncRegistry`: a sync stopped on an error                                                                                                          |
| `rate_read`        | warning  | `readRate`: the XRC did not answer, refused, or answered an implausible rate                                                                        |
| `proxy_reclaim`    | warning  | `Proxies.reclaim`: a deleted proxy's status unread, or its cycles not known to be sent home                                                         |
| `operator_install` | warning  | `installOperators`: an engine's operator not installed; the next pass carries on with it                                                            |
| `operator_upgrade` | warning  | `rollOutOperators`: an engine's operator not upgraded, tried again an hour later (once per reason), or set aside after a failed upgrade (each time) |
| `operator_rollout` | error    | `rollOutOperators`: the operator roll-out halted, until a platform admin turns it on again                                                          |
| `tick_pass`        | info     | `tickAll`, once per pass that ran through: ticked, failed, not sent, duration. `/logs` only                                                         |
| `drain_pass`       | info     | `drainOnce`, once per pass: settled, still waiting, duration. `/logs` only                                                                          |

The two heartbeats go to `/logs` only, not to `Debug.print`, so the 4 KiB
on-chain log keeps its room for failures; with them a healthy canister's log is
never silent, so a flatline means a dead one. A new logging site takes a kind
from this table, or a new one added to `Telemetry.Kind` and here.

## Auth model (v0)

- **Platform admins** (init list, mutable): the backend principal
  today; god-mode. Synthesized as `#Owner` on every engine so
  owner-only gates work uniformly.
- **Per-engine ACL**: `#Owner` (single) + `#Admin` (many).

Op gates:

| Op                                 | Required role                                                                                                        |
| ---------------------------------- | -------------------------------------------------------------------------------------------------------------------- |
| `createEngine`                     | platform admin (staged handover: backend calls in)                                                                   |
| `deleteEngine`                     | the engine's owner (the record's `owner`), or platform admin                                                         |
| `updateSubnetAdmins`               | `#Owner` or `#Admin`                                                                                                 |
| `renameEngine`                     | owner; owner or admin as the operator's `getRole` answers (owner only if it can't); platform admin                   |
| `upgradeSubnet`                    | platform admin (system-driven rollout)                                                                               |
| `listAllEngines`                   | platform admin                                                                                                       |
| `listVisibleEngines` / `getEngine` | any role on the engine                                                                                               |
| `listMyEngines`                    | any signed-in principal, for its own engines (owned, or reported by the engine's operator)                           |
| `reportMembers`                    | the engine's registered operator (`engine_operator_id`) only                                                         |
| `listUnreportedEngines`            | **public** (unauthenticated query only)                                                                              |
| `getEngineViews`                   | **public** (unauthenticated query); a reservation never built, any role on it                                        |
| `listEngineViews`                  | **public** (unauthenticated query only); a reservation never built, any role on it                                   |
| `getEngineNodes`                   | **public** (unauthenticated query only); a reservation never built, any role on it                                   |
| `getEngineOperatorBySubnet`        | **public** (unauthenticated query)                                                                                   |
| `getFundingPosition`               | **public** (unauthenticated query); a reservation never built, any role on it                                        |
| `listFundingPositions`             | **public** (unauthenticated query); a reservation never built, any role on it                                        |
| `canManagePayments`                | **public** (unauthenticated query)                                                                                   |
| `engineOfSubscription`             | **public** (unauthenticated query); a reservation never built, any role on it                                        |
| `getEngineFunding`                 | **public** (unauthenticated query)                                                                                   |
| `quoteEngine`                      | any signed-in principal, for themselves (within `reservationLimits`, a console-minted id); platform admin for anyone |
| `reserveEngine`                    | deprecated: `quoteEngine`'s former name, the same call, kept for one release                                         |
| `listPayments`                     | **public** (unauthenticated query)                                                                                   |
| `listBilledEngines`                | **public** (unauthenticated query)                                                                                   |
| `refreshFundingPosition`           | any role on the engine                                                                                               |
| `setHaltDays`                      | any role on the engine                                                                                               |
| `installEngineOperator`            | platform admin, or this canister (its one-minute pass)                                                               |
| `rate` / `listRates`               | **public** (unauthenticated query)                                                                                   |
| `setRate` / `clearRate`            | platform admin                                                                                                       |
| `setExchangeRateCanister`          | platform admin                                                                                                       |
| `listAvailableNodes`               | **public** (unauthenticated query); with an engine id, any role on the engine                                        |
| `listAvailableNodesPage`           | as `listAvailableNodes`                                                                                              |
| `listTakenNodes`                   | **public** (unauthenticated query only)                                                                              |
| `registryCopyStatus`               | **public** (unauthenticated query)                                                                                   |
| `getRegistrySubnets`               | **public** (unauthenticated query only)                                                                              |
| `getRegistryNodes`                 | **public** (unauthenticated query only)                                                                              |
| `listDataCenters`                  | **public** (unauthenticated query only)                                                                              |
| `runRegistrySync`                  | platform admin                                                                                                       |
| `http_request`                     | **public** (unauthenticated query: `/metrics` and `/logs`)                                                           |

`getEngineOperatorBySubnet` is a deliberately-open read: it maps a
subnet to its per-engine engine-operator canister id so the `icp-cli`
(and anything else provisioning on a cloud-engine subnet) can discover
which operator to delegate canister creation to. It exposes only the
operator canister id — no tenant data — and never errors: the result's
`engine_operator_id` is `null` for a `null`/unknown subnet or an engine
with no operator recorded yet. Args/result are single `opt`-field
wrapper records (`GetEngineOperatorBySubnetArgs` /
`GetEngineOperatorBySubnetResult`) so the query can grow fields on
either side without breaking the wire format.

`canManagePayments(subscription, principal)` is the read a payment
processor makes before it lets a signed-in user change an engine's top-ups
or card: `true` when the principal is the `#Owner` or an `#Admin` on the
engine's own ACL. It is open because its answer is one bit about a
(subscription, principal) pair — a principal is an unguessable hash, and
the engine's members already see each other — and because the processor
has no role here to ask it with. It never says yes for the anonymous
principal, and a platform admin is not synthesized in as `roleFor` does
elsewhere: the backend's principal runs OpenCloud, it does not pay for
engines.

**Buying an engine without the backend.** A signed-in user reserves an
engine themselves (`quoteEngine`: the owner is the caller whatever the
argument says, the id has to be the console's `engine-<uuid v4>`, and
`reservationLimits` bound their reservations, so quotes nobody pays cannot
hold the marketplace's nodes); a payment processor funds
the billing account before `expires_at`, and the canister starts the engine
itself once the account covers the quote: at its 5-minute tick, or sooner
when the buyer's console ticks it (`tickSubscription`, open to the
reservation's owner, one tick per subscription every ten seconds). Nobody
else activates an engine: who asks never changed anything, since the engine
is built only on the canister's own balance read. `engineOfSubscription` is the read a processor makes to check
the engine it was asked to fund against the subscription it delivers to.
`getEngineFunding({ engine_id; principal })` is the read a processor makes
when it knows only the engine: the subscription, its billing account (the one
`billingAccount` names, the only account a processor sends cycles to), its
state, and the position `getFundingPosition` would answer — `null` where that
one refuses, so a reservation no tick has read yet is answered
too, `#Pending`, with the end its quote stands until
(`reservation_expires_at`): the processor closes its page ahead of that end,
never ahead of one its buyer names. `#NotFound` for an engine id never seen and for a
subscription that ended, which the processor reads as gone and refunds.
With a principal named it also answers that principal's own role on the
engine (`role`, `null` for none): what a processor checks before it adds
funds to a running engine or sets its automatic top-up. It answers only
about a principal the caller names and never lists the members; a purchase
names none, since the buyer owns the reservation. It replaces
`canManagePayments`, which stays until the processor prod runs no longer
calls it.

**Reservation limits.** What a user's own reservations may hold is a
platform admin's setting, `reservationLimits` (`setReservationLimits`,
`getReservationLimits`, open to anyone): the nodes one reservation quotes
(13), how many of the owner's reservations wait on their funding at once
(2) and the nodes those hold together (26), and how many the owner may
cancel within a window (10 an hour) and still reserve again at once; past
that, the next reservation waits until the oldest of those cancels leaves
the window. An owner's `deleteEngine` of their own unpaid reservation is a
cancel too, and counts the same; so does moving their pending reservation
onto other nodes (`quoteEngine` again under its id), which ends the quote it
replaces as the console's cancel and reserve again do: an owner moving one
reservation back and forth is held back on their own account, and nobody
else's. A reservation whose account covers it — paid, and waiting only on
nodes another engine took — is moved without being counted or held back by
cancels, so its owner can always get it built. One nobody paid is moved
within a day of being made (`ReservationLimits.MOVABLE_FOR_NS`; `BadRequest`
"a reservation is moved onto other nodes within a day of being made; …");
past that, reserving again is a new reservation. The defaults refuse nothing the console
sells (engines of 4 nodes; it cancels the reservation it holds each time
the order changes). `quoteEngine` checks them before it holds anything, and
again in the message that persists the reservation, so calls in flight
together cannot all pass. The cancels are counted in a transient map, as
the tick cooldowns are: an upgrade forgets them. A platform admin reserving
for an owner is not bound, and its cancels and deletes count for nobody.

Those limits are per principal, and anyone may sign in under as many as
they like, so on top of them all users together make at most 120 new
reservations an hour, a platform admin's setting (`usersReservationCap`,
`setUsersReservationCap`, `getUsersReservationCap`, open to anyone; minted
at `ReservationLimits.USERS_PER_WINDOW`): every quote leaves records that
the tick pass removes a week after it ended unpaid, 100 a pass, 1,200 an
hour, so a tenth of that keeps the removal ahead whatever number of
principals reserve, and what the canister holds of quotes nobody paid under
about 23,000 (120 an hour, each kept a week once ended and standing at most
a day and an hour before, moved). Past it, `quoteEngine` refuses a new
reservation until the oldest of the hour's leaves the window (`BadRequest`
"too many engines are being reserved right now; reserve again in N
seconds"). An owner the canister built an engine for (`Engines.hasBuilt`:
the owner of a record with a subnet) is neither counted nor refused: they
paid, and each such owner is one an engine was built for, not a principal
minted for free; what they add to the records, about a dozen reservations
an hour each at the default limits, grows with how many paid, and
`setReservationLimits` lowers it. A move is not counted either: it adds no record, and how
long it keeps one alive is bounded per reservation, as above. A standing
quote answered again and a platform admin's reservation are not counted,
and are never refused by it. A platform admin may raise the cap, lower it
(0 is refused: `max_open_reservations = 0` stops users reserving) or lift it
with `null` during an incident; the bound above grows in proportion, a cap
past 1,200 an hour outruns the removal, and with none only the
per-principal limits stand. Counted in transient state too: an upgrade lets
at most one more window's worth through, and the owners exempt are read off
the engine records again. What any reservation names is bounded whoever
reserves, since its quote keeps it until the build: at most 10
`extra_subnet_admins` and a `replica_version` of at most 128 characters
(`ReservationLimits.argsRefusal`). `ReservationLimits.mo` holds the rules;
`test/ReservationLimits.test.mo` pins them.

**Quotes that ended unpaid.** A quote nobody paid — lapsed, cancelled, or its
engine deleted before anyone bought it — leaves a never-built record
(soft-deleted, out of every list), its metadata, ACL and labels, and its row
`#Terminated` with its log. Anyone signed in may make a quote, so the tick pass
removes them, as `hardDeleteEngine` does, a week after the quote ended
(`EndedQuotes.KEEP_NS`): what the canister holds follows the quotes of the
last week, not every quote ever made. Only a row that went from the
`#Pending` it was born in straight to `#Terminated`, with no billing cycle,
no subnet, no payment waiting or recorded, no `buyEngine` purchase kept, no
proxy and no write in flight, and whose account the ledger reads empty: cycles
that reached the account keep the row, for `returnUnspent`, and a failed read
keeps it for the next pass, as does having no cycles ledger to read; the row's write claim is held from before its read
to its removal, so no return or payout lands in between. At most 100 go a
pass, among 5,000 rows looked at from where the last pass stopped; the payment
records are read on from where the last pass stopped too, 20,000 a pass, and
nothing goes until they are read to the end; the name/slug index is scanned
once for the whole batch. The week is well past the two days a
purchase that bought nothing is kept and the ledger's deduplication window,
so a purchase asked again under a removed id is refused by its age before
anything is read, and a payment processor's order names its subscription,
which is never minted again: a read naming another, or none, is never funded
as the order's. Cycles sent to a removed row's account later still go back
with `returnUnspent`. `EndedQuotes.mo` holds the rules;
`test/EndedQuotes.test.mo` pins them.

**Buying a reserved engine.** An unpaid engine reservation holds no node:
its `#Pending` quote holds them only once its account covers the quote (its
last reading, `Billing.engineQuoteHolds`), so `listHeldNodeIds`,
`listAvailableNodes` and the free-node check of a reserve or a join leave
unpaid reservations' nodes free, and a reserve or a move of one holds no
node while it runs either (`Lifecycle.refuseToMove`, no in-flight hold); an
addition's reservation on a running engine holds its nodes until its join.
A quote fixes a price and an account, and the nodes go to the first buyer
to pay. Until migration 31 this was a platform admin's switch,
`reservationsHoldNodes`, on by default (every reservation held its nodes
from the moment it was made); dev and prod ran it off before the switch was
dropped.

`buyEngine(args)` is how a buyer pays and gets them in one call: it takes
`amount` cycles (at least the quote's `required`) from the caller's account
into the engine's billing account with `icrc2_transfer_from`, out of an
allowance the caller gave this canister (`spender_subaccount` names which of
its subaccounts), and starts the engine on them. The quote has to stand
(else `BadRequest` opening `quote_expired:`). Its nodes are checked
(`Lifecycle.takenToBuy`: another engine, a reservation its account covers,
an addition's quote, a line reserved — `nodes_taken`, nothing moved; another
purchase or a join claiming them this moment, `Lifecycle.claimedInFlight` —
`Claims.BUSY`, asked again). A transfer the ledger is sure to refuse — a
`fee` other than its own, a `memo` past its 32 bytes, a `created_at_time`
past its day-long window or more than two minutes ahead of now — is
answered as the ledger would answer it (`transfer_failed` with `BadFee`,
`TooOld` or `CreatedInFuture`; `BadRequest` for the memo) before anything
is read (`Purchases.foreseenRefusal`). A caller whose purchases read the
ledger and moved nothing `Purchases.MAX_REFUSALS` (10) times within the hour
is `Claims.BUSY`, with how long to wait, until the oldest of them is an
hour old, before anything is read (a platform admin apart; a transient
map, so an upgrade forgets it, and the tick pass forgets a caller with
nothing in the hour; past `Purchases.MAX_CALLERS_KEPT` callers, a new one
refused off its reads is not kept, one refused while it held the
reservation always is). A caller that never bought an engine with
`buyEngine` is also `Claims.BUSY` for a quote any of whose nodes such
callers' purchases held and then moved nothing `Purchases.MAX_NODE_REFUSALS`
(5) times within the hour, until the node is below that again, before
anything is read: counted per node, since a principal costs nothing to make
and the nodes are what such a purchase keeps from others. A caller that
bought an engine before (read off the purchases kept for good), and the
payment processor (the owner of the account `setReturnAccount` names), are
held to their own count alone, and a plain
transfer to the reservation's account is never refused this way. The
free-node checks gather what keeps a pending
reservation from being built once per lookup, not once per covered quote. A purchase holds its reservation and its
nodes while its transfer is asked, so these keep anyone from holding them
with transfers that cannot land. Then the caller's allowance and balance are
read on the ledger: short of `amount` and its fee is `transfer_failed` and
nothing is held, so no one claims a node without the cycles to pay for it.
Checked again after those reads, the row and the nodes are claimed for this
call alone (`Lifecycle.holdToBuy`), so a second purchase of any of them in
these seconds is `Claims.BUSY` before it takes anything; the cycles are
taken, and the message the transfer's answer lands in moves the row to
`#ReadyToCreate` (`Lifecycle.startBought`); the claim ends with the call.
Two buyers never both pay for a node. Should the nodes be found taken once
the cycles landed all the same, they go straight back to the caller, the
ledger's fee less, and the answer is `nodes_taken` with the block that sent
them; a return the ledger refuses stays owed (`Purchases`), sent again
on a repeat of the call and by the tick pass first thing; until it lands
the reservation is not built on them, holds no node with them (the owed
cycles and their fees come off its balance in `engineQuoteHolds`), and a
fresh purchase of it is `Claims.BUSY`. A refused transfer is
`transfer_failed`, nothing moved. A bought engine is built at once (a
zero-delay timer drives the row) rather than at the next pass. Anyone may
pay for a reservation; the engine is its owner's. With `created_at_time`, a
call repeated with the same caller, engine and time answers what the first
did (one made while the first is still running is `Claims.BUSY`, asked
again), and the ledger deduplicates the transfer on it. A purchase that bought
its engine is kept for good, so a repeat however late (a processor asking
again after an outage) is answered bought; the other outcomes are kept two
days (`Purchases.KEEP_NS`), past the ledger's window. The payment
processor buys a card purchase's engine this way before it charges the
card.

A covered quote some of whose nodes are taken — by an engine, a bought one
included, or an addition's reservation (`Lifecycle.takenFrom`) — is not
built: possible only for a reservation paid by a plain transfer, which held
nothing until its money landed. Its tick answers `#BadRequest` opening
`nodes_taken: ` with those nodes, and the tick pass counts the answer as
gone through. Another
reservation still `#Pending` never stands in the way of a build, so of two
paid for on one node the first whose tick sees its money, or whose
`buyEngine` lands first, is built, never neither. Such a reservation holds
none of its other nodes (`Lifecycle.unbuildable`, in
`engineReservationHolds`), so they go back on the market rather than wait on
its owner. Its owner cancels it (`cancelQuote`, its account covering
it or not), or calls `quoteEngine` again
under the same id on other nodes, which moves the reservation onto them —
priced now, standing an hour from now, on the same subscription and so the
same billing account, the record's name and the quote's replica version and
subnet admins unchanged. A re-request on another node set moves a
`#Pending` reservation; on the same node set a live quote is answered
unchanged. The purchases are stable state (migration 30).

The registry client has no row: it is internal (see
[Registry client](#registry-client)), so each endpoint that calls it sets
the gate — remembering that a registry read is an outbound call spending
this canister's cycles, not a local lookup. The registry sync is reachable
only from its timer and `runRegistrySync`; `listAvailableNodes` and the
registry reads read the copy and call nothing.

## Reading an engine by id

The console reads engine records here rather than from the backend, which
only answers a user's engines still being templated and the engines' domains'
status. These reads are public: almost all of an engine is public
already. `listFundingPositions` lists every billed engine, `listBilledEngines`
has every cycle's nodes with their `joined_at` and `left_at`, the registry has
the subnet with its admins (the owner among them) and members, and
`getEngineOperatorBySubnet` the operator. The canister ACL has no developer
role, so a gate here would keep an engine's developers from reading it. The
engine's operator holds its team: the console pages `listEngineViews` and shows
a user only the engines whose operator answers `myRole` with a role.

The name is the exception: an engine's `name`, `slug` and `platform_domain`
are only for a caller on the engine (`onEngine`): its record owner, a role on
its ACL (platform admins included), or a member its operator reported
(`reportMembers`). Anyone else reads `""`, `""` and `null`, and `null` for
`engine_name` on the funding positions (`getFundingPosition`,
`listFundingPositions`, `getEngineFunding`, `previewFunding`). The console
reads the views anonymously, so it reads the names of the engines it shows
with a second, signed `getEngineViews`.

- **`getEngineViews(ids)`** answers each engine as `listVisibleEngines` has
  it, with its `name`, `slug`, `subscription_state`, and `subnet` off the
  registry copy (members, replica version, halt; `null` before the engine has
  a subnet and while the copy can't say). Unknown ids are dropped. At most 100
  ids (`MAX_ENGINE_VIEWS`); more traps, as the reply has no error case.
- **`listEngineViews({ start; limit })`** answers every engine not deleted
  (`deleted_at` unset) the same way, in id order, a page at a time: from the
  engine `start` names (the first when `null`), at most `limit` engines (100,
  `MAX_ENGINE_VIEWS`, when `null`, and never more), and `next`, the id the
  following page starts at, `null` once the list is done. A hidden or deleted
  engine is skipped without counting toward the page. Each page is read
  afresh, so an engine can be created or deleted between two pages. A query
  only: a page walks past every deleted or hidden engine, so run as an update it
  traps (the reply has no error case) rather than let anyone spend the
  canister's cycles on the walk.
- **`getEngineNodes(id)`** answers the engine's subnet members off the
  registry copy (its creation-time `node_ids` before the copy has the subnet,
  as the backend read them), in the `AvailableNode` shape, and the canister's
  clock (`now`). Off its billing cycles, the open one and those closed in the
  last day (`NodeJoins.mo`, the backend's `joins_from_cycles` and
  `recent_membership_changes`, tests and all):
  - a member's `joined_at` is set for a join in the last day that did not open
    its cycle (`joined_at != started_at`); only a node's latest join counts;
  - `replaced` lists a node that left at the instant a current member joined
    (`left_at == joined_at`), in the last day, that is no member and in no
    subnet now, with `replaced_by`.

  A node the copy can't describe (no priced type, no address, no provider) is
  left out, and each list stops at 100 (`NodeJoins.MAX_LISTED`). `null` until
  the copy has caught up; a query only (`QUERY_ONLY`), since a replaced node
  is checked against every subnet. Only an engine the canister bills has
  cycles, so an engine nothing bills lists no joins.

- **A reservation never built** — `#Pending`, or `#Terminated` with no
  subnet (lapsed, cancelled, or torn down before its build) — is answered
  only to a caller with a role on it (owner, admin, platform admin):
  `getEngineViews` and `listEngineViews` drop it and `getEngineNodes` answers
  `NotFound`, as for an unknown id. Nothing of an unpaid reservation is public anywhere else.

## Renaming an engine

`renameEngine(id, name)` changes `Metadata.name` and leaves
`Metadata.slug` alone. Three things make it more than a field write.

**Who may rename.** The console renames on this canister, signed by
the user. `renameEngine` accepts the engine's owner (the record's
`owner`) and a platform admin (the backend, for support), and asks
anyone else's role of the engine's operator, which keeps the team the
console means (`EngineOwner` / `EngineAdmin` / `EngineDeveloper`):
`getRole`, an owner or an admin renames (`Operator.mayRename`). The
operator is on the engine's CloudEngine subnet, so the call is
bounded-wait (`Operator.CALL_TIMEOUT_SECONDS`) and carries no cycles. An
engine with no operator, or one that fails or does not answer in time,
leaves the owner alone, with the platform admins. An answer counts only
while the engine still names the operator that gave it.

Gating on this canister's ACL instead would be wrong, and the reason
is worth recording. That ACL doubles as the engine's **subnet-admin
set** — owner plus the engine's operator and whoever a platform admin
adds with `updateSubnetAdmins` — which is a different and more
privileged population than the console's team admins. Nothing syncs
the two. So an ACL gate would grant renaming to subnet admins who are
not team members and withhold it from team admins who are not subnet
admins: both wrong.

**The canister owns what a valid name is** — non-empty once trimmed of
surrounding whitespace (the trimmed name is stored), and a DNS-safe
form that fits the label budget (`Slug.mo`: 63-char label, minus `--`,
minus the 3-char slur, so 58) and, with `--` and the slug the engine
keeps, one 63-char label — because it owns the label the name
produces. It is the only place these are checked for the console's
renames, so each refusal is a `#BadRequest` that names the rule: `name
must not be empty`, the DNS-safe form's length against the budget, or
the label's.

**`Slug.mo` mirrors the backend.** `slugifyName` must agree byte for
byte with `slugify_name` in `src/backend/src/custom_domains/slug.rs`
(itself duplicated in the `m20260622_000039_backfill_custom_domains`
migration, deliberately, to keep that crate dependency-free). The
canister accepts or refuses a name on the strength of its copy while
the backend builds the actual label from its own; a disagreement means
either a name the canister takes and the backend cannot use, or the
reverse. `test/Rename.test.mo` asserts the same cases the Rust unit
tests do.

**The canister owns the label, so it owns the slur.** `NameSlugIndex` is
keyed on `(slugify(name), slur)` — the two halves of the label
`<slugify(name)>--<slur>` — so "this key is free" means "this label is
free". Keying on the slugified name is what makes that true: `"My
Engine"` and `"my engine"` are different names producing one label, and
a raw-name key would report a taken label as free. Migration
`20260924_000000_LabelIndex` re-keys the index off raw names.

**A caller's slur is a hint, not a command.** Two engines are allowed to
share a name — that is the entire reason a slur exists — so
`persistNew`, `backfill` and `rename` all treat a taken label as a cue
to walk onto a free slur (`Slug.deriveSlur`, a SHA-256 of
`engineId ‖ name ‖ attempt`, deterministic because the canister has no
synchronous randomness) rather than to refuse. A refusal would be
unactionable: a slur is not the caller's to choose. Because the canister
owns the index it can walk until it finds a gap, so success is
guaranteed rather than probabilistic. Both operations return the
**effective** metadata, which is how the backend learns the slur it
actually got.

**A hint must still be one piece of one label.** The slur reaches DNS
verbatim, so `persistNew` and `backfill` — every reserve, create and
backfill — refuse one that is not lowercase letters, digits and single
hyphens, neither first nor last (`Slug.isWellFormedSlur`), a name past
the budget, and a pair whose label `<slugify(name)>--<slur>` is past 63
characters (`Slug.labelFits`). DNS ignores case, so an uppercase slur
would answer on a lowercase engine's domain; a dot would put the label
under another engine's; a `--` would move the split the console makes on
the label's last `--`. A slur the canister derives always passes.

**The old label is kept, not released.** Releasing it on rename would let
the next engine claim the domain this one used to answer on and inherit
its stale links. `NameSlugIndex` therefore holds every label an engine
has ever had; only `hardDelete` (via `releaseAll`) frees them. The
backend pairs this with a tombstone check against `custom_domains`,
which covers history the canister cannot see.

**The domain follows asynchronously.** The rename endpoint returns as
soon as the canister has the new name; the custom-domain worker
re-issues the engine's platform domain when the canister's label stops
matching the one it previously built — which also covers the case where
only the slur moved. Reconciliation rather than a direct call, so it
also repairs a label changed by any other route (`icp-cli`, an
operational fix-up, the index re-key migration). A rename therefore shows up in the console
within a cache refresh, and the new domain follows once registered.
`renameEngine` returns the updated metadata so a caller can refresh its
own view immediately rather than waiting for that. See
`docs/ai/backend/custom-domains.md`.

## Persistence & migration

State lives in `mo:core/Map` values held by stable `var`s. `Map` is a
stable-safe type, so upgrades **do not** snapshot the maps into arrays
— no `preupgrade`/`postupgrade` O(n) serialization on every deploy.
`mo:core/Map` is **mutable**: the store helpers (`Acl`, `Auth`,
`Engines`, `Metadata`, `NameSlugIndex`) mutate the passed map in place
rather than returning a new one, so `main.mo` never reassigns the
stable vars (the ACL controller-first pattern uses `setAdmins` to build
a fresh proposed ACL, then `commit`s it only after the downstream
controller call succeeds).

Schema evolution uses moc's **enhanced multi-migration** (built with
`--default-persistent-actors --enhanced-migration src/migrations`, see
`icp.yaml`). The model mirrors the backend's SQL migration directory:

- Stable `var`s are declared **without initializers**; their initial
  values come from the migration chain. Install-arg-derived seeding
  (platform admins, engine controller) runs afterwards in the actor
  body (plain, non-async assignment — allowed under enhanced
  migration).
- Each schema change is a **new, immutable, timestamp-prefixed file**
  under `src/migrations/` exporting `public func migration(old) : new`.
  Files apply in lexicographic order; the runtime skips
  already-applied ones and **fast-forwards** a lagging canister through
  every unapplied step. This is what makes multi-environment upgrades
  safe: a prod canister several versions behind is migrated straight to
  the head, so migrations must **never be deleted** while any
  environment might still be behind them. A step is immutable from the
  moment it has reached an environment that is kept — production above
  all. Until then it may still be amended (a field renamed, a store
  folded in or out) rather than followed by a step that would only undo
  it: the step's header records what was folded, and any environment
  that had applied the earlier shape (dev, typically) is **reinstalled**
  rather than upgraded, since moc refuses the changed shape at the
  compatibility check. Current chain:
  `20260101_000000_Init` (empty stores) →
  `20260714_000000_Subscriptions` (adds the Phase 3 subscription +
  transition-log stores; the additive `Engine.subscription_id` optional
  field needs no explicit transform under EOP) →
  `20260901_000000_Marketplace` (purely additive: adds the flat `prices`
  table + `vettedProviders`, both empty, and `networkFee` seeded to the
  default) →
  `20260908_000000_EngineOperator` (rewrites each engine row adding the
  optional `engine_operator_id`, seeded `null`; the backend backfills the
  real per-engine operator canister id via `setEngineOperator` afterwards) →
  `20260909_000000_AllInOne` (rewrites each engine row adding the optional
  `all_in_one` flag, seeded `null`; the platform opts an engine in via
  `setAllInOne`, which is what tells the backend to populate that engine's
  operator node config) →
  `20260909_000000_AddDnsLbPrincipal` (adds `dnsLbPrincipal`, minted `null`) →
  `20260918_000000_ManagedLifecycle` (rewrites every subscription row and
  transition entry at the widened `SubscriptionState` — adding a variant case
  to a value held in a mutable `Map` is not stable-compatible on its own — and
  mints the billing stores: quotes, billing cycles + the open-cycle index,
  payment intents/records + their id counter, and the cycles-ledger pointer +
  fee, all empty, so every existing subscription stays backend-managed; also
  the rollout switch, on, and the deferred deletions, empty — folded in
  while the step had reached no environment that was kept). The MVP money
  rule this step first minted (`featureFlags.mvp`, its `treasury`, and the
  `subaccount` its payouts carried) is folded back out of it the same way:
  production's baseline is still the pre-`ManagedLifecycle` chain, with no
  payment store to lose, and an environment that applied the wider shape
  (dev) is **reinstalled**, not upgraded — moc refuses the drop (M0170 on
  the payment maps, M0169 on `treasury`, M0216 on `featureFlags`), so such
  a deploy fails at the compatibility check rather than rerouting a payout
  already opened to the treasury. →
  `20260924_000000_LabelIndex` (re-keys the name/slug index on the engine's
  domain label, walking a colliding entry onto a free slur) →
  `20261005_000000_Proxies` (adds the `proxies` store, empty, and the
  `proxyWasm` `createProxy` installs, `null` until uploaded; freezes the proxy
  shape it writes as `V1EngineProxy`, changed in place once — the approval
  fields gave way to the hourly top-up count — while the step had reached no
  environment that was kept) →
  `20261006_000000_ProxyPayments` (re-emits every payment intent and record,
  unchanged, at the `PaymentKind` that gains the proxy kinds and `#Deposit` —
  the widening is not stable-compatible on its own, as for `ManagedLifecycle`;
  reads `ManagedLifecycle`'s `V1Payment*` shapes, pinned there once this step
  widened the live `Types` ones, and freezes `V2Payment*`) →
  `20261006_000100_BillingHistory` (adds the history pass's
  `cyclesLedgerIndex`, `null` until set, its `historyCursors` and its
  `unexplainedBlocks`, both empty, and the payments' indexes
  `paymentRecordBlocks` and `waitingPaymentTimes`, built from the payment maps
  it reads at `ProxyPayments.V2Payment*` and carries through unchanged; freezes
  the kept block as `V1UnexplainedBlock`) →
  `20261007_000000_CycleLength` (ends every open billing cycle 30 days after
  it started, or at its next check when its clock is already past that, so the
  adopted cycles that ran to a subscription's period end, 18 to 172 days, run
  30 like every other; a cycle's end moves nothing out of the billing
  account, only when its accrual settles, at the cost of one ledger fee per
  payout and burn for each extra close, 0.004 T over prod's cycles; freezes
  the cycle as `V1BillingCycle`) →
  `20261008_000000_ProxyCallerSubnet` (each proxy's `allowed_ranges` gives way
  to `caller_subnet`: its engine's subnet when it draws from that engine's
  current subscription, the rule `listProxies` keeps an engine's users to,
  `null` otherwise; adds `proxySubnet`, `null`; reads the engines at the shape
  frozen there as `V4Engine` and the subscription index, carried through
  unchanged, and freezes the proxy as `V2EngineProxy`) →
  `20261009_000000_NodeTypeType4` (re-emits every price row, quote and billing
  cycle, unchanged, at the `NodeType` that gains plain `#type4` — the widening
  is not stable-compatible on its own, as for `ManagedLifecycle`; reads the
  `Marketplace.V1PriceEntry` and `ManagedLifecycle.V1Quote` /
  `V1BillingCycle` shapes, pinned there once this step widened the live
  `Types` ones, and freezes `V2*`) →
  `20261022_000000_HaltDays` (adds the engines' halt lines, `haltDays`, empty:
  no engine is halted by the canister until a line is drawn for it) →
  `20261023_000000_DropBillingHistory` (drops what the history pass kept —
  `cyclesLedgerIndex`, `historyCursors`, `historySweeps`, `unexplainedBlocks`
  and `waitingPaymentTimes` — and its `#Deposit` records, with their blocks
  off `paymentRecordBlocks`: the ledger's index has those blocks itself, and
  each reader reads them there. Re-emits every other intent and record,
  unchanged, at the `PaymentKind` that loses `#Deposit` and `#Refund`, which
  nothing opens, and traps on one it cannot hold rather than lose it; reads
  the `ProxyPayments.V2Payment*` and `BillingHistory.V1*` shapes and freezes
  `V3Payment*`) →
  `20261026_000000_Rates` (adds the cycles/USD rate history, `rates`, empty,
  and the `exchangeRateCanister` it is read off, `null` until a platform admin
  names one; freezes the rate as `V1Rate`) →
  `20261027_000000_RegistryCopy` (adds the registry copy, `registryCopy`,
  empty at version 0: the registry sync fills it) →
  `20261027_000100_OperatorInstall` (adds `operatorWasm`, `null`, and
  `operatorCreations`, empty: no operator is installed until a wasm is
  uploaded) →
  `20261027_000200_PlatformBaseDomain` (adds `platformBaseDomain`, minted
  `null`: `listVisibleEngines` reports no `platform_domain` until the
  backend sets it) →
  `20261027_000300_RegistryCopyFamilies` (empties `registryCopy` back to
  version 0, at the same shape, so the sync replays the history with the
  routing table, the NNS subnet and the replica versions it now keeps) →
  `20261030_000100_ReservationLimits` (adds `reservationLimits`, minted at
  13 nodes a reservation, two reservations and 26 nodes waiting on their
  funding at once, and ten cancels an hour) →
  `20261030_000200_MemberCache` (adds `memberCache`, empty: the members each
  engine's operator last reported and the member → engines index
  `listMyEngines` reads) →
  `20261103_000000_OperatorInference` (adds `operatorInference`, empty) →
  `20261103_000100_CustomerPrices` (adds `customerPrices`, empty) →
  `20261109_000000_OperatorRollout` (adds `operatorRollout`, off with no
  canary and nothing to upgrade from, and `operatorChecks`, empty) →
  `20261109_000100_PaymentHolds` (adds `reservationsHoldNodes`, minted on,
  `paymentProcessors`, empty, and `paymentHolds`, empty) →
  `20261110_000000_NoPaymentHolds` (drops those three when the flow was
  withdrawn in v0.29.9; dev ran the step before, prod ran both in one
  upgrade) →
  `20261110_000100_OperatorInferenceDefaultModel` (gives each stored
  provider a `default_model`, `null` until the backend's config has one) →
  `20261111_000000_OperatorPlatformAdmin` (splits new operators' platform
  admin, `operatorPlatformAdmin`, off the uploaded `operatorWasm`) →
  `20261111_000100_EnginePurchases` (adds `reservationsHoldNodes`, minted
  on, and `purchases`, empty, for `buyEngine`; folded while it had reached
  no environment that was kept from a first shape, `20261110_000200_PaymentHoldsAgain`,
  that re-added the three payment-hold fields, so a stack that applied that
  shape is reinstalled) →
  `20261112_000000_ReservationsNeverHoldNodes` (drops `reservationsHoldNodes`
  once dev and prod ran it off: an unpaid reservation never holds its
  nodes) →
  `20261113_000000_UnspentReturns` (adds `returnAccount`, minted `null`, and
  re-emits every payment intent and record, unchanged, at the `PaymentKind`
  that gains `#Return` — the widening is not stable-compatible on its own, as
  for `ProxyPayments`; reads `DropBillingHistory`'s `V3Payment*` shapes and
  freezes `V4Payment*`) →
  `20261113_153348_OperatorSetAside` (adds `operatorSetAsides`, empty: the
  operators the roll-out set aside after a failed upgrade) →
  `20261117_082429_UsersReservationCap` (adds `usersReservationCap`, minted
  at 120: what all users reserve together in an hour, until then a
  constant).
  Each step that a later migration consumes freezes the shape it wrote
  (`Init.V1Engine`, `Subscriptions.V2Engine` / `V1Subscription` /
  `V1Transition`, `EngineOperator.V3Engine`, `Marketplace.V1PriceEntry`,
  `ManagedLifecycle.V1Payment*` / `V1Quote` / `V1BillingCycle`)
  so the chain keeps type-checking against what was really stored.
- There is no `schemaVersion` / `postupgrade` data hook.

> **Build/tooling gotcha:** moc resolves the migration chain's module
> paths relative to the `main.mo` path string, and a leading `./` on
> that path breaks discovery (`M0251: no valid migration modules`).
> `icp.yaml` therefore writes `main:` **without** `./`, and the
> compat-test harness / baseline-refresh script pass **absolute**
> paths. See the note in `icp.yaml`.

What each kind of change costs:

| Change                                                         | Effort                                                                                                                                                                                                                                                                |
| -------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Add a case to `Role` / `EngineError`                           | Free — the compiler forces every consumer to handle it.                                                                                                                                                                                                               |
| Add / drop / rename / retype a stable field or add a new store | Add a new dated file under `src/migrations/` with a `migration` function (input = fields it reads, output = fields it produces). See below. If the field or store was minted by a step that has reached no kept environment yet, amend that step instead (see above). |

Then refresh the stable-type baseline once it lands:
`./local-env/manage.sh refresh-engine-canister-most-baseline`.

Migration field semantics (input record = old fields read, output
record = new fields produced): a field in **both** is transformed; in
**output only** is added; in **input only** is dropped; in **neither**
is carried through unchanged. See the `migrating-motoko-actors`
skill.

## Development

Fast type-check while iterating (no wasm build):

```
./local-env/manage.sh tool mops check engine-canister
```

This runs `mops check` in the builder container against the canister
defined in the repo-root `mops.toml`. Because that entry has a
`[canisters.engine-canister.migrations]` section, `mops check`
auto-injects `--enhanced-migration <chain>` — matching how the
production wasm is built by the `@dfinity/motoko` recipe in `icp.yaml`
(keep the moc `args` in the two files in sync). Run without an argument
(`tool mops check`) to check every canister in `mops.toml`.

Formatting and linting go through mops too (prettier no longer touches
`.mo` — it's excluded in `.prettierignore`). Both are enforced by the
lint gate (`./local-env/manage.sh tool lint`):

```
./local-env/manage.sh tool mops format        # apply formatting
./local-env/manage.sh tool mops format --check # verify (CI gate)
./local-env/manage.sh tool mops lint           # lintoko rules (CI gate)
```

## Open questions

Deferred to a follow-up so this PR stays reviewable:

1. **ACL management surface** — `addEngineAdmin` / `removeEngineAdmin`
   / `transferOwnership`. Owner-only. Trivial once we agree on the
   shape.
2. **Org membership** — do we mirror org → member → role here, or
   keep it in the backend and pass a resolved principal set on each
   call? Answer decides whether `listByOrg` lives here.
3. **Engine-controller wiring** — inter-canister call shape,
   `NewSubnet` decoding, resume semantics when the reply is dropped.
4. **`icp.yaml` recipe** — pick the right Motoko recipe (e.g.
   `@dfinity/motoko@vX`) and register the canister with
   `local-env/manage.sh`.
5. **Backend adapter** — replace the SQL + `EngineControllerClient`
   path in `src/backend/src/services/engine.rs` with a delegating
   client for this canister, behind a feature flag while both stacks
   coexist.

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
