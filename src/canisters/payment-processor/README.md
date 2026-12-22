# payment-processor

> This folder is published as is, with every OpenCloud release, to
> [dfinity/opencloud-canisters](https://github.com/dfinity/opencloud-canisters),
> which is public: write the code, its comments and this
> README for its readers. Changes are made in OpenCloud's own repository.

The canister a payment processor runs. Every processor (DFINITY first, others
later) runs this same code with its own Stripe account, fee and cycles
account. **The processor owns the money** (slim payments,
[`docs/ai/backend/slim-payments.md`](../../../docs/ai/backend/slim-payments.md)):
the console calls it as the signed-in user; it prices cycles at OpenCloud's
rate (the engine canister's) plus its own fee,
takes payments on Stripe's hosted pages, runs automatic top-ups, keeps the
payment methods and invoices, and sends cycles to the engine's billing account.
The engine canister says where an engine's cycles go and who may manage it
(`getEngineFunding`, with the caller's role), and starts a reserved engine
itself once its account covers the quote; the processor only delivers the
cycles before the reservation ends, and asks it to tick the subscription once
they land. The backend warns before an engine drains. The contract is
[`payment_processor.did`](./payment_processor.did) and the spec's §4.

Cut from the payment canister this repository carried in `v0.16.11` to
`v0.16.20` (`src/canisters/treasury` there), then the backend's thin
processor (`v0.18.x`): the Stripe client, the webhook and its signature check,
the consensus transform, the transfer journal, the job queue, refunds,
disputes and reviews are theirs. The thin calls the backend made (`openPage`,
`charge`, `orderStatus`, `cancelOrder`, `cards`, `portal`, the old `quote`
and `status`) are gone, and so, since 2026-10-20, are the calls the backend
decided top-ups with (`charge`, `fundingOf`, `paymentsOf`,
`savedMethodOf`): the backend takes no payments and calls the processor for
nothing.

## The money rule

Cycles leave the processor's account only for a funding opened here — a page
`fund` opened for an engine's manager, or an automatic top-up — after a Stripe
payment the processor confirmed with its own read — Stripe's answer to the
charge, which asks for the invoice expanded as a read of it does; else the
webhook, or the confirmation pass that reads open fundings every minute — to
the billing account **the engine canister names for the engine at delivery**
(`getEngineFunding`), never one anyone passes in, under memo
`sha256(reference)`. Every one of those reads is a **replicated** outcall:
every node calls Stripe and the answers go through consensus, so no single
node can say a payment happened. Nothing is offered that the account cannot
fund now: `not_accepting` comes before Stripe is asked, against the balance
less journaled transfers and promised fundings — paid and not yet
delivered, a charge under way, and an open Checkout page. A payment for an
engine gone, being deleted, or whose reservation is still pending past its
`expires_at` is refunded instead (`failed { not_delivered; refunded }`).

Once a delivery lands (any funding: a purchase, funds added, a top-up, an
open invoice paid later), the processor calls the engine canister's
`tickSubscription` for its subscription, once, so the engine starts or shows
the deposit at once: the backend reads the engine canister by query only.
Best effort: a bounded-wait call (`EngineCanister.TICK_TIMEOUT_SECONDS`),
whose refusal or failure is only logged; the engine canister's own pass,
every five minutes, picks the deposit up anyway. An engine canister that
does not take ticks from the processor refuses it, harmlessly.

### Authorizing first

Opening a page costs its payer nothing, so pages left open could keep the
float from every paying buyer, and a reservation that held its nodes would
hold them while nobody has paid. So nothing scarce is held until a card is
authorized. (Until migration 16 this was a controller's setting,
`authorize_payments`, off by default; dev and prod ran it on from v0.29.16
before it was dropped.)

- Every page is made with `payment_intent_data[capture_method]=manual`, so
  Stripe only **authorizes** the card, and an open or authorized page holds
  nothing of the float (it is still kept from a withdrawal). A page a code
  makes free has no card to authorize. One that saves the card (a purchase or
  added funds that turn automatic top-up on) is a
  Checkout page in **setup mode** instead: Stripe collects no card on a
  payment-mode page with nothing to pay. It shows no line and takes no code,
  which setup mode does not apply; `custom_text` tells the buyer nothing is
  charged today and when the card is used. Read back, its setup intent's
  card is the order's, saved on the payer's customer, and its amounts are
  the order's (the whole subtotal off). Its record invoice (below) applies
  the code itself (`discounts[0][promotion_code]`, no discount line), so
  Stripe counts the redemption and the invoice comes to $0. Since Stripe
  never sees the code on such a page, `fund` checks what it would for any
  page a code makes free: a code restricted to another customer is refused,
  and so is a first-payment code once the payer has a payment here (funded
  or imported from the backend), and a coupon for some products only (the
  processor's lines name none). The page closes when the code does: one
  that lapses before Stripe's shortest page (31 minutes) is refused.
- Such a page asks Stripe for no invoice: Stripe refuses
  `invoice_creation` on a payment it does not take at once. The processor
  makes the invoice itself once it took the payment, as a record (see _The
  invoice after a charge_), with a page's discount on a line of its own, so
  `payments` links an invoice as for any page; Stripe's receipt meanwhile.
- Once the processor's own read of the session finds its payment intent
  `requires_capture`, the order is `#authorized` and the processor secures
  what the payment buys before it takes it (`captureClaimed`): the engine is
  still there (a purchase's reservation not ended), the account can send the
  cycles past the journaled transfers and the fundings promised
  (`Status.canCover`). For a purchase it then **buys the engine** with its
  cycles before it takes the money (`buyFor`): it lets the engine canister
  take the order's cycles and the ledger's fee (`icrc2_approve`, spender the
  engine canister with the order's memo as subaccount, an hour), and calls
  `buyEngine`, which takes them into the engine's billing account and starts
  the engine only if its nodes are free, holding none meanwhile. The
  transfer carries the order's memo and its opening as its deduplication
  time, so a retry after a lost answer is answered what the first did; the
  funding is journaled settled at its block, and nothing is sent again after
  the capture. The order is written in doubt before the call
  (`buysInDoubt`, migration `20261111_000000_PurchasesInDoubt`): a call
  whose answer never comes may have bought the engine, so until the same
  request answers again the order is neither refused for the float nor
  released, and a capture that gives up meanwhile leaves it for a person.
  The capture and the delivery of a paid purchase ask that request again
  first, before they read the engine or the payment intent: an engine since
  deleted or gone, or a card Stripe since released, never cancels, refunds
  or pays again an order whose cycles landed. Bought, a paid one is funded
  at the purchase's block, its billing account derived from the
  subscription the answer names when the engine is gone
  (`EngineCanister.billingAccount`); an authorized one is captured, or left
  for a person when its engine is gone or its card released. Then it **captures** the payment intent
  (`POST /v1/payment_intents/{id}/capture`, a key per attempt): the
  capture's answer is the confirmation, and the order is `#paid` and funded.
  Funds added to a running engine are captured first and their cycles sent
  after, as any payment's. A free purchase page is bought the same way, with
  nothing to capture, and waits for a refill when the account is short.
- Bought and then not taken — Stripe refused or released the capture, the
  capture gave up after its retries, the payment was refunded before the
  processor knew it took it — the engine is built on the processor's cycles:
  the order stays `#authorized` with its `review_reason`, nothing captures
  or releases it, and a person decides with `reviewOrder`: `fund` once the
  payment was taken another way (the order is paid and funded by the
  purchase's journaled transfer, nothing sent again), `cancel` to write it
  off (the card released, the engine kept). A fresh authorization's capture
  is not refused in practice.
- Refused before the buy, the order is `#cancelled` and its card released
  (`POST /v1/payment_intents/{id}/cancel`, a `#releaseAuthorization` job):
  the funding reads `failed { nodes_taken; refunded = false }` when another
  buyer got the nodes first (`buyEngine` answered `nodes_taken`; cycles it
  had taken in that race it sent back), `failed { not_accepting; refunded =
false }` when the account cannot pay the cycles, `failed { canceled }` when the
  reservation or the engine ended. Nothing is charged, and nothing is
  captured after a refusal.
- An order that applied a promotion code and delivered nothing (refused
  here, or refunded after it was paid) used the code up if it was
  single-use: Stripe redeems a code when the page completes. A setup page
  redeems its code only on the record its delivery makes, so one that
  delivered nothing never comes here. A pass on the
  worker tick (`replacementsPass`) reads the code
  (`GET /v1/promotion_codes/{id}`); still `active`, nothing is done; used
  up, it issues the payer a code of their own for the same coupon
  (`POST /v1/promotion_codes`, `customer` theirs, `max_redemptions = 1`,
  key `<order>:replace-code`), with the used code's minimum spend and expiry
  (one expired since is not replaced). The code they typed stands for it from then
  on: `quote` and `fund` apply the newest one issued to them for it, and
  `fund` issues one still due before it prices. One Stripe will not issue is
  left in the log (`needs_review`) for a person to issue by hand.
- What could not be asked (Stripe, the engine canister) is asked again by a
  `#capture` job, each time from the top; after its retries, about four
  hours, the card is released, days before Stripe lets an authorization
  lapse (7 days for most online card payments). The order stays
  `#authorized` (its funding `pending`, its cycles still promised) until
  Stripe confirms the release, and only then ends `not_accepting`: a capture
  whose every answer was lost may have taken the payment, which a refused
  release reads, and the order goes on as any payment (delivered, or
  refunded when its reservation lapsed meanwhile). The release job is
  never given up (`Jobs.isDurable`), and while the order is `#authorized` a
  refused cancel whose intent reads anything else is read again, hourly at
  most: Stripe cancels an uncaptured intent itself once its authorization
  lapses, so the order always ends.
- A payment that lands when the account no longer covers it (funds added,
  one taken while another drew on the float) waits for a refill
  (`float_short` in the log, the funding `pending`): its job sends it once
  the account can, and leaves it for a person (`needsReview`, `reviewOrder`
  `fund` once refilled) after its retries, about five hours. A purchase paid
  on a page that took the money at once (opened before pages only
  authorized) is bought the same way when its cycles go, and refunded when
  its nodes were taken or its reservation lapsed first.

There is no switch to turn it off: the engine canister's unpaid
reservations hold no node, so a page that took the payment at once would
charge for nodes nothing holds. Nor can the release before be installed
over this one: the deploy script refuses it (`moc --stable-compatible`), and a
reinstall wipes the processor. The way back is the snapshot the deploy took,
which loses every order and payment since
([runbook §8](../../../docs/ai/backend/payments-operations-runbook.md#8-switch-and-roll-back)).

## Reads every replica agrees on

A replicated outcall is only delivered when **every** node's answer is
identical after the transform. Stripe answers each node on its own
connection, a moment apart, possibly from another replica of its own, so the
answers are never identical as they arrive: the request id in the headers,
`created`, `livemode`, a session's `url`, an invoice's `status_transitions`
and `webhooks_delivered_at`, a coupon's `times_redeemed`, an expanded object
that was still being written, a related object that came expanded on one node
and as a bare id on another.

So `transformStripe` (`Http.canonical`) **projects**: it parses the body and
re-emits only the fields that answer is read for, each sub-object reduced the
same way, keys sorted, headers gone, Stripe's status kept. Which fields those
are is named by the request (`Http.Shape`, carried in the transform's
context): a session, an invoice, a customer, a card listing, a promotion-code
listing (one code, or a catalogue page with `has_more`), a charge, a dispute,
a refund, a portal session, or an answer nothing is read from. A lock refusal (`409`/`429`) becomes one marker, an
error keeps what `Declines.mo` classifies it by, and a body that is not
Stripe's JSON becomes one marker that reads as `#malformed`, never as an
object. `test/Http.test.mo` is the proof: pairs of answers that differ only
in what is not read come out byte-identical, and the readers still find
everything on them.

`max_response_bytes` is checked twice — against the raw bytes as they arrive
**and** against the transform's output — so the budgets in `Stripe.mo` are
sized for what Stripe sends (a few tens of kilobytes for a read with its
expansions); the projection leaves a couple of kilobytes, and cannot rescue a
raw answer past the budget.

## Prices: the rate and the codes

`quote` is a **query** (every processor is quoted on every pay step), so it
can ask nothing of anyone; it answers off what the canister keeps:

- **The rate.** Every processor sells at OpenCloud's peg and differs only by
  its fee, so the rate is the platform's: the engine canister reads it off
  the exchange-rate canister hourly (or an admin sets it) and answers it to
  anyone (`rate`: `cycles_per_usd`, `read_at`, `source`; see the engine
  canister's README, "The cycles/USD rate"). The processor reads no XRC
  itself. It fetches the engine canister's rate into `rateReading` with when
  it fetched it (`Rate.mo`): at once after an install or an upgrade, every 15
  minutes, at once when a controller names another engine canister, and in
  `fund` and a top-up when the last fetch is older than 15 minutes. A failed
  fetch, or none answered, keeps the reading there is. It prices with it
  while it was **fetched within three hours and**, unless an admin set it
  (`source = set`, which does not age while the engine canister answers it),
  **read within three hours** too; one read further ahead of the processor's
  clock than a minute (another subnet's clock) is not trusted. Cycles cost
  `ceil(cycles × 100 / cycles_per_usd)` cents,
  as the backend's `cents_for_cycles` rounds. The fee is `fee_bps` of that,
  rounded down, plus `fee_fixed_cents`. `status` says the rate held to anyone
  (`cycles_per_usd`, and `rate_read_at`: when the engine canister read it),
  as `processorStatus` does, usable or not: `accepting` says whether it is
  priced with.
- **The codes.** Every active promotion code of the account, read on the same
  timer (`refreshCatalogue`, up to 2,000) and by `runWorker`; `fund` looks its
  code up fresh and writes what it finds back. A code minted a moment ago may
  quote as not applied until the next read. `allows_nano` is the coupon's
  `metadata.allow_nano`. A code looked up within the last minute is answered
  from a cache; each other lookup counts against the minute's 60 for the whole
  processor and against 5 for the payer and 5 for the engine
  (`LookupBudget.mo`, transient), and past any of them `fund` answers
  `unavailable` and asks Stripe nothing. `quote` looks nothing up.
- **The cover.** `quote` refuses (`not_accepting`) cycles the balance reading,
  less what is spoken for (an unpaid page speaks for nothing: it only
  authorizes its card), does not cover; `fund` reads the
  balance itself.
  The reading is taken again on every minute's confirmation pass, so a float
  refilled shows within a minute.
- **The most a charge may be.** $10,000, the fee in, before a discount
  (`Pricing.MAX_CHARGE_CENTS`, `status().features.max_charge`): `quote`,
  `fund` and a top-up past it are `invalid "over the maximum per charge"`,
  before Stripe is asked anything. Before the discount because a top-up's
  coupon is Stripe's to apply.

Without a usable rate the processor quotes and funds nothing
(`status.accepting` is false, `quote` and `fund` answer `unavailable`, a
top-up skips with "no exchange rate"). The engine canister answers none until
its own exchange-rate canister is named (`setExchangeRateCanister`) and read.

## The way back out

Funding a processor is not a one-way door. `withdraw` (admins and
controllers) sends cycles to `withdraw_account` — the **only** destination,
nominated by a controller through `setSettings` — so a stolen admin key can
reach no account of its own, and a cutover that is rolled back strands
nothing. `null` sends everything it may: the balance less the journaled
transfers, the fundings promised and the pages still open or authorized,
less the ledger fee each of those still owes and the one the withdrawal
itself owes.
**Cycles promised to a funding can never be withdrawn**, so a funding
admitted is still delivered afterwards, and neither can what an open page
would need once paid;
asking for more is `InsufficientFunds`, asking with nothing to send is
`BadRequest`, and asking with no account nominated is `NotConfigured`. Pausing
does not stop it — a processor being wound down is paused first.

The transfer goes through the journal like a funding: written before it is
sent, replayed as written, retried on a transient refusal and counted as
pending while it is in flight. So an answer of `Ledger` means the transfer is
journaled and the worker keeps sending it, and its cycles stay reserved
meanwhile — asking again cannot send them twice.

## Calls

| Who                     | Calls                                                                                                                                    |
| ----------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| anyone                  | `status`, `quote`, `http_request` (`GET /status`, `POST /stripe/webhook`, `GET /metrics`, `GET /logs`)                                   |
| the engine's manager    | `fund` for a running engine, `setTopup` (the caller's role in `getEngineFunding`, read on every call)                                    |
| the reservation's Owner | `fund` for a reserved engine: the buyer the engine canister recorded (its role in `getEngineFunding`), so nobody else ends their page    |
| the principal, for self | `fundingStatus` (their funding), `getTopup` (their settings), `savedMethod`, `refreshSavedMethod`, `payments`, `manage`                  |
| `roles.backends`        | `fundingStatus`, `getTopup` of any engine (the backend reads both to know which processor an engine is at)                               |
| `roles.admins`          | `setTopupMode`, `runTopup`, `importTopups`, `importPayers`, `importPayments`, `forgetPayerEmail`, `reviewOrder`, `runWorker`, `withdraw` |
| `roles.auditors`        | `listTopups`, `listPayers`, `forecast`, `listTopupDecisions`, `refreshBalance`, `getOrder`, `listOrders`, `processorStatus`              |
| controllers             | `setPaused`, `setRoles`, `getRoles`, `setSettings`, `setStripeSecrets`                                                                   |

A controller is an admin and an auditor, and an admin is an auditor, so a row
is the least a caller needs.

- **Fundings** are orders at the order store's first shape, under a reference
  the processor mints (`order-<uuid v4>` off its own id, a counter and the
  time), so idempotency keys, metadata and memos are the ones orders always
  had. `metadata.kind` is `purchase` (a reserved engine), `deposit` (funds
  added by hand) or `auto_topup`, beside `order_id`, `processor`, `engine_id`,
  `memo` (hex), `cycles_per_usd` and `cycles`: what the reconciliation
  dashboard reads.
- **`fund`** opens one Checkout session: the payer's customer by principal,
  `setup_future_usage = off_session` with `save_method` or `topup`, the code
  as a promotion code. The `topup` settings, checked as `setTopup` checks
  them, wait with the order (`fundTopups`) and are set for the payer when the
  payment is delivered; a page that ends unpaid or goes back drops them.
  With `use_saved_method` there is no page: the payer's default card, read
  off Stripe beside the engine's and the balance's reads, is charged in one
  call, as a top-up is (a `#charge` order, `kind` `deposit`; one whose answer
  was lost is sent again under the same key by a `#collectInvoice` job). With
  no card there, or a bank that wants the cardholder
  (`authentication_required`), it answers a page for the same amount, which
  saves the card it takes. Refused with a code, or for a reserved engine,
  whose purchase pays on its page. A reserved engine's page closes five minutes before the
  reservation (at most a day; a reservation too close to its end for Stripe's
  30 minutes is refused), and sooner if the reservation is cancelled or
  lapses: the confirmation pass ends the page, which no longer holds its
  cycles from the float (or, authorized, the card is released). One funding
  per engine: an unpaid page is ended on
  Stripe and replaced; a paid one is
  answered as is. A running engine the canister does not bill
  (`position = null`) and one being deleted are refused.
- **Saved methods** are the customer's default as last read
  (`savedMethods`), for display only: every charge reads the card again, in
  one call (the customer, its default expanded). Read by `setTopup`, by add
  funds on the saved method, after a page that saved a card, and by every
  live top-up right before it charges. `savedMethod` is a query and reads no
  Stripe: a payer an import made, whose card nothing has read yet, is shown
  a stand-in (`Saved payment method`), so add funds tries the card; a card
  changed in the portal shows once the payer's own `refreshSavedMethod`
  reads it again: the console calls it when they come back from `manage`. That read
  is the caller's own, signed, at most once a minute each (`unavailable`
  sooner), and makes no Stripe call for a principal with nothing here.
  `manage` opens the Customer Portal for a payer who has paid here, and makes
  no Stripe call for anyone else.
- **The customer's coupon** comes on that same read, no call of its own:
  the customer's `discount` with its coupon expanded
  (`discount.source.coupon`), kept by payer (`customerDiscounts`) with its
  id, the coupon's id and name, its percent or amount off (and currency),
  its duration (`once`, `repeating`, `forever`, `duration_in_months`) and
  the discount's `end`. Stripe takes it off a top-up's invoice, which names
  no discount of its own (funds added name none: `discounts=""`), so the
  forecast prices each top-up after it. A `once` coupon is used up by the
  first invoice that names the discount, finalized or paid (`used_by`, that
  order), on every payer of the customer invoiced (an import can give
  several payers one customer, or move the payer to another before the
  invoice is finalized); the ids invoices took off are kept apart as well
  (`usedDiscounts`, until the next upgrade), so the read of the customer out
  while the invoice took the coupon, coming back with it still on, keeps it
  used up (`Discounts.mo`). Each payer's reads of their customer are counted
  as they start (`customerReads`, by payer and customer, until the next
  upgrade), and only their latest started writes what it found when it comes
  back — a discount, none, or the customer unreadable — so one that comes
  back after a newer read of theirs found a coupon gone, of any duration,
  does not put it back, and another payer's read of a shared customer never
  makes theirs late. A read finding no
  discount, or one whose terms did not come, forgets it; a customer that
  cannot be read forgets its own discount only, not one read since on a
  customer an import moved the payer to. A payer whose customer nothing has
  read since this release has none known.

## Automatic top-ups

**Payment history.** `payments` answers the caller their own payments, each
with its `kind` (`purchase`, `deposit`, `auto_topup`, and, imported,
`proxy_deploy`, `proxy_topup`, `subscription`) and the cycles it bought. The
payments the backend's own Stripe path took before the processor are imported
by an admin (`importPayments`, migration 7 `ImportedPayments`): read-only
history kept by the backend's order id, so a run again replaces. Nothing is
charged or sent for one. The export is `tools/payment-processor-export`'s
`payments` command (slim payments §9).

**The processor decides them** (2026-10-20, after the backend decided them
from 2026-10-19). Settings per engine: `setTopup` by the engine's manager,
which needs a saved card to turn one on (`invalid "no_payment_method"`), or
`importTopups` by an admin, which needs none and maps the owner to their
customer: how a platform-paid engine (a customer whose coupon takes it all)
is set. A pass every five minutes (`Topups.PASS_SECONDS`) reads the engine
canister's `listFundingPositions` once and walks the engines whose top-up is
on. An engine is **due** when its subscription is `Active`, its daily cost
is above 0 and its runway (`drains_at`) has fallen to `trigger_days`. A due
engine is charged when nothing of its is in progress, **nothing was tried
for it this UTC day**, the last delivery is older than the position's
`snapshot_at`, its owner has a customer here (else `skip "no customer"`, no
Stripe call), the month's cap leaves room (else the problem `cap_reached`),
the top-up is within the most one charge may be (else the problem `other`,
`over the maximum per charge`), and the processor's free cycles cover it
(else `skip "float short"`: the operator's to refill, no problem for the
owner). It buys `amount_days` of the daily cost; below Stripe's minimum, the
minimum.

The charge is the one add funds on the saved card makes (`fund` with
`use_saved_method`), as an automatic top-up, under the **reference
`topup-<engine_id>-<YYYY-MM-DD>`** (the UTC day), which is the funding's id:
a reference answers the one funding it made, checked again under the
engine's claim, so the pass and `runTopup` deciding on the same day charge
once (the backend named its charges the same while it decided, until
2026-10-20). The engine and the owner are checked on the engine
canister first; settings whose engine is gone or being deleted, or whose
owner no longer manages it, are dropped (§3.6). The owner's card is read off
Stripe, the invoice made (a draft, its line, finalized) with the customer's
coupon, and paid off-session on that card; a $0 invoice is settled by
finalizing, with no card; more than $0 with no card is declined
`no_payment_method`. The cycles go on Stripe's signed `invoice.paid`, or the
confirmation pass's read of the invoice.

**A declined top-up's invoice stays open** (2026-10-20): the `pay`'s error,
`invoice.payment_failed` or a read that finds the attempt failed leaves the
funding waiting on its owner (`requiresAction`), and the invoice is not
voided. The owner's `problem` carries its Stripe hosted page in `url`
(`hosted_invoice_url`, recorded when the invoice is finalized): "Pay now"
there takes any card or wallet and runs a bank's challenge
(`authentication_required` is `needs_confirmation`). While it is open no new
invoice is made: the next UTC day's attempt (the pass, or `runTopup`) pays
**the same invoice** again, on the owner's default method read then, under
the key `<reference>:pay:<YYYY-MM-DD>`, after the same checks as a new
top-up (the engine and the owner on the engine canister, the engine's claim,
the cap, nothing else in progress); one attempt a UTC day either way. It
keeps the cycles and the price of its first attempt; the cap counts it once,
in the month it paid. Every pass reads an open invoice first, so a payment on
its page is funded within minutes even with no event (a local stack whose
clock runs ahead, which Stripe's webhooks refuse), and its problem and
`failed_days` clear. The open invoice is voided — the funding `cancelled`,
nothing failing after it — once nothing wants it: the engine no longer due
(funds added lifted it past the trigger), gone or being deleted, the
settings turned off or dropped, or another owner. A void Stripe refuses
because it was paid meanwhile is read, and the payment funded. Funds added
and purchases are unchanged: a decline ends the funding and voids its
invoice.

Each record keeps how its attempts go, whoever decided them: `last_attempt_at`
(a new invoice, or the open one paid again); `failed_days`, the days in a row
whose attempt ended unpaid (one attempt a day); `next_attempt_at`, the next
UTC day's first pass while the last attempt failed and the engine is still
due; and `problem`, the latest failure or what blocked the last due pass. Any
funding of the engine that pays (a top-up, or funds the owner adds) clears
them, unless an attempt is still open (a charge under way, or an invoice
waiting on its owner): that one keeps showing until it is paid or voided.
`runTopup` (admins) decides one engine now, as the pass would in `live`,
whatever the mode, and answers the day's funding (the open invoice when that
was paid again).

**The invoice after a charge.** For a charge paid by a payment intent
alone, made between 2026-10-19 and the invoice charge, once its cycles are
sent, and for a page whose card was only authorized, once its payment is
captured (unless it is refunded in full first), a pass on the worker tick
makes its invoice as a record (migration 8 `RecordInvoices`): a
draft stamped `metadata.record`, its line (and a page's discount below it), paid out of band straight from the
draft, so it is never open and never payable. `payments` links its page; the
webhook ignores its `invoice.paid`. A failure only leaves the document late:
the pass resumes where it stopped, and leaves a record after ten failed tries,
in the log (`processorStatus.record_invoices_due` counts what is left).

`setTopupMode`: `off` (the default: the pass does nothing at all, and
nothing else tops an engine up), `shadow` (each decision recorded in
`listTopupDecisions`, a would-be charge once a day an engine, nothing
charged) and `live` (`status().features.automatic_topup` is true, and the
console sets top-ups here). A skip is recorded when its reason changes.
`forecast` answers off the positions the last shadow or live pass read: each
engine's top-ups due within 30 days at today's rate, covered by the free
cycles in due order, and when they stop covering (`runs_short_at`). Each
item's `charge` is the invoice's line, before the coupon, and its `discount`
what the payer's coupon as last read takes off it when due
(`Pricing.customerDiscountCents`): a percent to the nearest cent or an amount
in USD, never past the total, so a 100% coupon is a $0 charge, settled by
finalizing as today; none once a `repeating` discount has ended, a `once`
coupon was used up, or an earlier item of the same payer takes the `once`
one; none for a blocked item, or one the free cycles do not cover: the pass
skips it with no invoice, so a `once` coupon goes to the payer's next one
covered. The cap counts the charge before the coupon,
as the pass does, and the cover the cycles, which leave the float whatever
the coupon. There is
no way back to the backend deciding: since 2026-10-20 it has no `charge` to
call. `off` stops every top-up; `runTopup` still decides one engine.

## The log

Each Stripe call prints one line, `payment-processor stripe <METHOD> <path>
<status> in <ms> ms`: the path without its query string, Stripe's status (or
`rejected`), and the block time it took. What sets a flow's time is how many
calls run one after another, and this says which.

Every line goes through one helper (`log` in `main.mo`; the Stripe line
through `Stripe.Config.called`), which does three things: prints it whole to
the on-chain log (controllers only, `icp canister logs`), counts it in
`log_lines_total{kind,priority}`, and keeps a **redacted** copy in a ring
buffer of 2,000 lines (`Log.mo`) that `GET /logs` serves to anyone. The copy
keeps nothing that ties a line to one payer, engine or order. It turns a URL
into `<url>` (a page's URL carries the payer's own tokens), an email address
(the whole run around its `@`) into `<email>` and a principal into
`<principal>`. It cuts a Stripe id (`cus_`, `in_`, `pi_`, `ch_`, `evt_`,
`dp_`, `re_`, `pm_`, `promo_`, `sub_`, `ii_`, `cs_`) to its prefix and `…`,
and an engine id or order id (`engine-<uuid>`, `order-<uuid>`, wherever it
sits, a top-up's reference included) to `engine-…` or `order-…`. The coupon
in `once coupon <coupon> of` goes whole, and so does a value Stripe quotes in
its message (`No such coupon: '…'`). Every figure becomes `…` (`1_000` as
`debug_show` writes it included), but a Stripe call's status and time
(`<status> in <ms> ms`, `stripe <status>`): amounts, blocks and subscriptions
reach a line through `reason` texts and `debug_show` payloads in shapes of
their own, so a figure goes by default. Each of these joins a line to public
records, even in part: an order id hashes to its funding transfer's memo on
the cycles ledger, a block or an exact cycles figure names that transfer, the
engine canister lists every engine with its subscription, and the last four
characters of an id match it against that list or link one payer's lines over
time. Kinds, Stripe's own words (a decline code, an event type) and dates
stay; `icp canister logs` has every line whole. Each print site has one kind, and each kind one priority:

| Kind                     | Priority | Lines                                                                                                                                                       |
| ------------------------ | -------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `charge_failed`          | error    | a charge that failed for good (`charge failed`)                                                                                                             |
| `dispute`                | error    | a dispute recorded on an order                                                                                                                              |
| `engine_canister_failed` | error    | the engine canister not answering: its rate not read, the funding positions not read, a tick failed                                                         |
| `job_failed`             | error    | `job … failed`                                                                                                                                              |
| `job_given_up`           | error    | `job … given up`                                                                                                                                            |
| `ledger_read_failed`     | error    | the ledger's fee or the balance not read                                                                                                                    |
| `needs_review`           | error    | a payment that does not match its order, a withdrawal the journal left for a person                                                                         |
| `stripe_refused`         | error    | Stripe refused for good: the page, an event's object, a customer, an invoice after a refused void                                                           |
| `decline`                | warning  | a charge declined, with the next step                                                                                                                       |
| `discount_unread`        | warning  | a customer's discount whose coupon terms did not come                                                                                                       |
| `float_short`            | warning  | the account cannot cover what is asked                                                                                                                      |
| `funding_deferred`       | warning  | a paid order's funding waits on the engine canister                                                                                                         |
| `mismatch`               | warning  | a session, payment intent or invoice that is not the order's                                                                                                |
| `rate_unusable`          | warning  | the engine canister has no rate, or a rate of zero                                                                                                          |
| `record_invoice_failed`  | warning  | a charge's or an authorized page's record invoice left after its tries                                                                                      |
| `stripe_failed`          | warning  | a Stripe call a flow tries again or works around: no page yet, a charge or a payment again not answered, a read of the confirmation pass, the codes, a void |
| `tick_refused`           | warning  | the engine canister refused a tick                                                                                                                          |
| `transfer_held`          | warning  | a transfer held until the account covers it                                                                                                                 |
| `undeliverable`          | warning  | a paid order whose cycles cannot be delivered, refunded                                                                                                     |
| `admin`                  | info     | paused, top-up mode, imports, an email forgotten                                                                                                            |
| `foreign`                | info     | an event or object of no order of this processor's                                                                                                          |
| `order`                  | info     | an order's way: opened, paid, funded, expired, cancelled, its record invoice made                                                                           |
| `refund`                 | info     | a refund recorded                                                                                                                                           |
| `stripe`                 | info     | every Stripe call                                                                                                                                           |
| `topup`                  | info     | top-up settings set or dropped, an automatic top-up made or paid again, an open invoice voided                                                              |
| `webhook`                | info     | a webhook applied or queued for confirmation                                                                                                                |
| `withdrawal`             | info     | a withdrawal sent and settled                                                                                                                               |

## Metrics and logs for the monitoring stack

The query `http_request` answers `GET /metrics` and `GET /logs` itself
(`upgrade = false`), uncertified: the IC's scrapers and DRE's
canister-log-fetcher read `<id>.raw.icp0.io`. The names are the contract the
OpenCloud alert rules in `dfinity-ops/k8s` are written against: renaming one
breaks an alert.

- `/metrics`: Prometheus text 0.0.4, prefix `opencloud_payment_processor_`,
  every family on every scrape, a counter's every label value at 0 before it
  moves, a gauge with nothing to say (`rate_cycles_per_usd`,
  `float_balance_cycles`, `forecast_runs_short_at_timestamp_seconds`) with
  its header and no sample. Aggregates only: no principal, engine id or
  Stripe id is a label. Stripe calls are counted where `Stripe.send` makes
  them (`stripe_calls_total{method,status_class}`,
  `stripe_call_duration_seconds_sum/_count{method}`), webhooks where they are
  answered (`webhooks_total{result}`).
- `/logs[?time=<ns>]`: `{"entries":[…]}`, ascending by `(timestamp, counter)`,
  only entries at or after `time`, at most 500 (the oldest that match). Each
  entry has `timestamp` (ns; a nanosecond after the entry before when both
  share a block time, so paging by `time` gets past any burst), `counter`
  (since the install or upgrade), `file`
  (`payment-processor/<kind>`), `line` (0), `message` (cut to 1,000 bytes) and
  `priority`. A `time` that is not a number is a 400.
- Every counter, `last` time and the buffer is **transient**: an upgrade
  starts the counters at 0 (`increase()` reads a reset), the worker, the
  confirmation pass and the top-up pass at the upgrade time, so an upgrade
  never looks like a stall. The top-up pass counts as completed whatever the
  mode (off included), but not when its read of the funding positions fails.

## Privacy

`payer_email` is personal data, and a canister is not a database you can
quietly delete from: these records are **replicated across every node of the
subnet** and kept in whatever **snapshots** were taken. `forgetPayerEmail`
(admins) clears the payer's stored email and the `payer_email` of every order
of theirs in the live state — it cannot reach a snapshot taken before it, nor
anything exported from one. Prod's processor runs on a confidential subnet,
and the records are role-gated to `roles.auditors`. The card fields are the
brand, the last four digits and the issuing country: what a receipt shows,
never a number, and they are not cleared.

## A shared Stripe account

Several processors, and the backend, may use one Stripe account, whose every
webhook endpoint receives every event. Every object made here carries
`metadata.processor` (the `processor_id` setting, set once) and `metadata.order_id`.
An event, or a read, of an object not stamped as this processor's and naming an
funding it holds is acknowledged with 200 and left alone; refunds and disputes
are matched by the payment intents this processor learnt. Idempotency keys are
the funding references (minted off the processor's own id, so unique across
processors), or name the processor.

## Tests

- `test/*.test.mo`: the pure rules, run by `payment_processor_tests::payment_processor_rules_*`
  through `moc -r`. On a seat worktree whose tool container finds no `moc`
  they skip silently; run them on the host with the pinned compiler:
  `~/.cache/mops/moc/1.14.0/moc -r $(mops sources) src/canisters/payment-processor/test/<X>.test.mo`.
- `src/backend/tests/integration/payment_processor_tests.rs` (harness
  `common/payment_processor.rs`): PocketIC without auto progress, the real
  cycles ledger, an engine-canister stand-in compiled from
  `test/stub/EngineCanisterStub.mo` (its `rate` set by the test with
  `setRate`), Stripe mocked at the outcall. The tests
  play the console, calling as the signed-in user. It also holds
  `payment_processor.did` to what `moc --idl` derives, in both directions.
- The wasm is `.icp/cache/artifacts/payment-processor` (`ensure_canister_artifacts`),
  `$PAYMENT_PROCESSOR_WASM` in the tool containers.

## Upgrades and the migration chain

The chain starts at `20261014_000000_Init`, which mints every store at the
shapes the first release stored. `20261015_000000_WithdrawAccount` adds the
settings' `withdraw_account`, null until a controller names it,
`20261015_000100_WithdrawalIntents` re-emits every journal entry at the
`Intent.kind` that also has `#withdrawal`, and `20261016_000000_ProcessorApi`
adds the settings' `exchange_rate_canister` (null) and `emails` (false) and
mints the API's stores empty (the rate, each engine's latest funding, the
top-ups and their decisions, the saved methods, the counters).
`20261020_000000_TopupAttempts` gives every top-up record `failed_days` (0),
`last_attempt_at` and `next_attempt_at` (null); the mode stays what is
stored, `off` on prod and dev. `20261023_000000_CustomerDiscounts` mints
`customerDiscounts` empty: a payer's coupon is known once their customer is
next read. `20261026_000000_RateFromEngineCanister` drops the settings'
`exchange_rate_canister` and carries the processor's own last XRC reading as
the engine canister's rate held (read and fetched when it was read, source
`xrc`), so it prices on until the first fetch replaces it.
`20261109_000000_AuthorizePayments` adds the settings' `authorize_payments`
(off) and re-emits every order and job at states and kinds that also have
`#authorized`, `#capture` and `#releaseAuthorization`;
`20261110_000000_NoAuthorizePayments` withdrew that flow in v0.29.9 (drops
the setting, reads an authorized order as `#cancelled`, drops capture and
release jobs); `20261110_000100_AuthorizePaymentsAgain` brings it back, off,
the same way the first did, and mints `codeReplacements` empty;
`20261111_000000_PurchasesInDoubt` mints `buysInDoubt` empty;
`20261112_000000_AlwaysAuthorizePayments` drops the setting again, every
page authorizing first for good. Orders,
payers, card handles, the journal and the Stripe secrets are carried as they
are: prod's processor is upgraded into it, not reinstalled.

**A step's input and output types are written out in full and frozen**, as in
the engine canister's chain — never the evolving `Types.*`. That is not
style: v0.18.1 could not be installed on any processor because `Init` declared
`intents` as the live `Journal.Store`, so widening `Intent.kind` silently
rewrote what `Init` claimed to have written, and a `Map`'s element type is
invariant (M0170, "expected case `#withdrawal` is missing"). Frozen types turn
that into a build error here instead of a refusal at the canister.

**Check an upgrade against the wasm the canister is actually running**, not
against your branch point — those two agreed with each other and neither
agreed with dev. `scripts/deploy/payment-processor.sh` does it in CI off the
live canister's metadata (and checks afterwards, off `processorStatus`, that
the processor is still configured and holds as many payers and webhook
secrets as before); by hand, off the released wasm (or download the release's
`payment-processor.wasm`, whose sha256 `icp canister status` shows):

```bash
# what the canister runs: rebuild that release's wasm (hashes must match
# `icp canister status`), or download it from the GitHub release
git checkout <released tag> -- src/canisters/payment-processor   # after rm -rf of it
./local-env/manage.sh tool icp build payment-processor
cp .icp/cache/artifacts/payment-processor /tmp/live.wasm         # then restore your branch
./local-env/manage.sh tool icp build payment-processor           # your build
python3 scripts/deploy/wasm-metadata.py /tmp/live.wasm 'icp:private motoko:stable-types' >/tmp/live.most
python3 scripts/deploy/wasm-metadata.py .icp/cache/artifacts/payment-processor 'icp:private motoko:stable-types' >/tmp/new.most
~/.cache/mops/moc/1.14.0/moc --stable-compatible /tmp/live.most /tmp/new.most
```

`diff /tmp/live.most /tmp/new.most` is the review: every stable variable whose
type moved shows up there, and each one needs a step in the chain.

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
