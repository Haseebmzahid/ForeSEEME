# Alert Dispatch — Design & Contract (Sprint 4, Prompt 1)

The targeting predicate, event IDs, and client inbox contract are frozen.
Task 10 extends the server-side delivery lifecycle.

The engine is a **backend scheduled Cloud Run job** (`backend/app/jobs/dispatch_alerts.py`,
sibling of `compute_risk`) using the firebase-admin service account. **Flutter never
runs dispatch logic.** Risk comes only from Firestore `riskEstimates` (ADR-001).

---

## 1. Inputs (all read via Admin SDK)

| Source | Path | Used for |
|---|---|---|
| Latest + previous risk | `riskEstimates/{city}_{YYYY-MM-DD}` (two most recent per city) | transition detection, disease/driver |
| Health profile | `users/{uid}/profile/{uid}` → `city`, `chronicConditions` | city match + vulnerability (playbook's "healthProfiles") |
| Preferences | `users/{uid}` → `notificationPreferences` | consent |
| Registrations and cutoff | `notificationRegistrations/{sha256(token)}` and `sessionRevocations/{uid}` | current owner, generation and session cutoff |
| Throttle/idempotency ledger | `alertDispatchLog/{logId}` | dedupe + 24h throttle |

> The risk **driver** is taken from the estimate's `disease` (see the
> disease→category map in §5), not re-derived, so targeting is deterministic.

---

## 2. Targeting predicate

A user `u` (in city `c`) is alerted for the latest estimate `e` (new level
`L_new`, disease `D`) **iff all four hold**:

1. **Transition into an enabled band.** A previous estimate `e_prev` exists with
   level `L_prev`, and `band(L_new) > band(L_prev)` **and** the severity of
   `L_new` is enabled in the user's preferences:
   - `band`: `Low=1 < Medium=2 < High=3`.
   - severity enabled: `High → highRiskAlerts`, `Medium → mediumRiskAlerts`,
     `Low → lowRiskUpdates`.
   - i.e. risk **rose** this cycle to a level the user opted into. Steady risk
     (`band(L_new) == band(L_prev)`) or a drop never triggers. *(No daily spam.)*
2. **Vulnerability.** `D` maps to a **risk-driver category** `cat` (§5) and `u`
   has a chronic condition in `cat` (condition→category map, §5). The matched
   `cat` is the alert's `category`.
3. **Category consent.** `notificationPreferences.conditions[cat] == true`.
4. **Deliverable.** The account has at least one current server registration.

If any fails → **skip** (audited with the reason). A user with no matching
condition, a disabled category, a disabled severity, or steady/falling risk
receives nothing.

---

## 3. Throttle & idempotency

Two independent gates, checked **before** sending:

- **Idempotency (per estimate).** The dispatch is keyed to the *specific* risk
  estimate so a job re-run for the same estimate never re-sends:

  ```
  logId = "{uid}__{riskEstimateId}__{category}"
        = "{uid}__{city}_{YYYY-MM-DD}__{category}"
  ```

  where `riskEstimateId` is the estimate's document id (`{city}_{date}`). If an
  `alertDispatchLog/{logId}` already exists → **skip (idempotent)**. The log is
  written for every attempt (sent *or* skipped), so re-runs short-circuit.

- **Throttle (per user × category).** Even across different estimates, at most
  **one delivered alert per `(uid, category)` per rolling 24h**. Before sending,
  query `alertDispatchLog` for a `status == "sent"` entry with the same `uid` +
  `category` and `createdAt >= now − 24h`; if found → **skip (throttled)**.

`throttleWindowEnd = createdAt + 24h` is stored to make the window query simple.

Ordering is transition → vulnerability → consent → idempotency → throttle →
atomic event, inbox, and delivery creation → FCM. The throttle still looks for
successful events by creation time. A retry also checks for a different sent
event in the window. Success on one registration of the same event still lets
other registrations receive their own retry.

---

## 4. Schemas (every field)

### 4.1 `alertDispatchLog/{logId}` — ops audit + throttle ledger (service-only)

`logId` = the idempotency key from §3.

| Field | Type | Notes |
|---|---|---|
| `uid` | string | recipient |
| `city` | string | estimate city |
| `category` | string | matched condition category (`respiratory` \| `cardiovascular`) |
| `riskEstimateId` | string | `{city}_{YYYY-MM-DD}` (the specific estimate) |
| `generatedAt` | string (ISO-8601 UTC) | estimate's `generatedAt` |
| `previousRiskLevel` | string | `Low`\|`Medium`\|`High` (`L_prev`) |
| `riskLevel` | string | `L_new` |
| `disease` | string | from the estimate |
| `driver` | string | risk-driver category label (e.g. `Air quality`, `Heat`) |
| `modelVersion` | string | estimate's `modelVersion` |
| `status` | string | `sent` \| `skipped_no_transition` \| `skipped_no_match` \| `skipped_disabled` \| `skipped_idempotent` \| `skipped_throttled` \| `queued` \| `retry_scheduled` \| `failed` \| `token_invalid` |
| `reason` | string | short human explanation |
| `recommendationId` | string \| null | cited advisory id used (see `recommendation_rules.md`) |
| `fcmMessageId` | string \| null | First FCM acceptance ID for the event |
| `deliveryStates`, `deliveryCounts` | maps | Per-registration outcomes, outstanding retries, and pruning failures |
| `createdAt` | timestamp (server) | attempt time |
| `throttleWindowEnd` | timestamp | `createdAt + 24h` |

### 4.2 `userAlerts/{uid}/items/{alertId}` — in-app inbox (service write, owner read)

`alertId` is the same idempotency key (`{uid}__{riskEstimateId}__{category}`).
For risk alerts, Firestore creates the inbox entry atomically before FCM.
All attempts carry the same opaque `pushId` and preserve inbox content and read state.

| Field | Type | Notes |
|---|---|---|
| `title` | string | calm, e.g. "Air quality rising in Lahore" |
| `body` | string | one-line summary |
| `category` | string | `respiratory` \| `cardiovascular` |
| `city` | string | |
| `riskLevel` | string | `L_new` |
| `disease` | string | |
| `recommendation` | map | `{ id, text, source, sourceUrl }` — a **cited** lookup (`recommendation_rules.md`), never generated |
| `deepLink` | string | in-app route, e.g. `/risk-map`, `/resources`, `/nearby-hospitals` |
| `riskEstimateId` | string | `{city}_{date}` |
| `createdAt` | timestamp (server) | |
| `read` | bool | default `false` |
| `readAt` | timestamp \| null | set when marked read |
| `pushId` | string | Opaque notification reference reused across attempts |

Only the engine creates these (Admin SDK). The owner may **read** and **mark read**
(update `read`/`readAt` only); never create, delete, or edit content.

---

## 5. Condition → risk-driver mapping (targeting)

Maps the estimate's `disease` to a **risk-driver category**, and the user's
chronic conditions to the same categories. Categories align with the Sprint 3
`notificationPreferences.conditions` keys (`respiratory`, `cardiovascular`).
Citations: see `docs/recommendation_rules.md`.

**Disease → category**

| `disease` (riskEstimates) | Driver | Category |
|---|---|---|
| `Smog` | Air quality (PM2.5/PM10) | `respiratory`, `cardiovascular` |
| `Respiratory Illness` | Air quality | `respiratory` |
| `Influenza` | Respiratory (seasonal) | `respiratory` |
| `Heat-Related Illness` | Heat | `cardiovascular` |
| `Dengue` | Vector-borne | *(no chronic-condition driver in scope — not condition-targeted)* |

**Chronic condition → category** (`kChronicConditions`)

| Condition | Category | Basis |
|---|---|---|
| `Asthma` | `respiratory` | air-pollution trigger (WHO/CDC) |
| `Heart Disease` | `cardiovascular` | PM2.5 + heat cardiovascular risk (EPA/WHO) |
| `Hypertension` | `cardiovascular` | heat + air-pollution cardiovascular risk (WHO) |
| `Diabetes` | `cardiovascular` | impaired heat tolerance (CDC extreme heat) |
| `None` | — | no vulnerability mapping |

A user is **vulnerable** to estimate `e` when the disease's category set
intersects the user's conditions' category set. `Dengue` maps to no in-scope
chronic condition, so it is not condition-targeted in Sprint 4 (documented gap).

---

## 6. Firestore rules (additive — both new collections)

```
// alertDispatchLog — service-only (Admin SDK bypasses rules). No client access:
match /alertDispatchLog/{logId} {
  allow read, write: if false;
}

// userAlerts — engine writes (Admin); owner reads; owner may only mark-read:
match /userAlerts/{userId}/{document=**} {
  allow read:   if request.auth != null && request.auth.uid == userId;
  allow create, delete: if false;
  allow update: if request.auth != null
                && request.auth.uid == userId
                && request.resource.data.diff(resource.data)
                     .affectedKeys().hasOnly(['read', 'readAt']);
}
```

Existing rules (`riskEstimates` read, `users/{uid}` owner subtree) are untouched.
Rule tests: `test_rules/firestore_rules.test.mjs` (run on the Firestore emulator).

---

## 7. Sprint 1–3 invariants preserved

- No `riskEstimates` / ML / `compute_risk` / prediction-contract changes.
- No client-side dispatch; engine is backend + service account.
- No new client collections beyond `userAlerts` reads; `alertDispatchLog` is
  never client-visible.
- Additive rules only; deployed file is root `firestore.rules`.


## Task 10 delivery lifecycle

Each risk registration gets one Admin-only `alertDeliveries/{id}` document.
Its ID is the SHA-256 of the event ID and existing registration ID. The
document stores the event ID, UID, opaque push reference, registration ID,
generation, and authentication time. The raw token stays in the existing
registration store. The worker rechecks ownership, generation, and revocation
before each send. Invalid registrations are pruned using the existing
generation-checked operation.

| State | Recorded outcome |
|---|---|
| `queued` | Initial work is due. The event, inbox, and registration records were created in one atomic commit. |
| `in_flight` | A transaction reserved an attempt. A two-minute lease makes abandoned work discoverable. |
| `retry_scheduled` | A retryable initial result was recorded. `retryAt` is at least 60 seconds after the result. |
| `retry_claimed` | A worker holds a fenced lease for the retry. An expired preparation lease can be reclaimed. |
| `sent` | FCM returned an acceptance ID. |
| `undelivered`, `token_invalid`, `stale` | Terminal failure with the classification and the result of each reserved attempt. |

The worker records the initial and retry results, reservation count, scheduled
retry time, claim/start timestamps, and terminal outcome. Network and connection
errors, timeouts, rate limiting, and temporary HTTP server failures can schedule
one retry. Permanent request errors, explicit invalid tokens, unregistered
devices, and stale registrations finish without another send. `Retry-After`
accepts delta seconds and HTTP dates and extends the 60-second minimum when
required by FCM. Final failures stay in the delivery and event audit, and the
inbox entry survives.

An abandoned initial attempt is treated as uncertain and schedules the one
retry after lease recovery. A worker that dies after reserving the retry leaves
an uncertain terminal outcome once that lease expires. Resending at that point
could exceed the retry limit. The short gap between persisting the retry's
send reservation and making the network call can therefore leave a retry
unconfirmed. A timed-out initial request may have been accepted by FCM, in
which case the retry can produce a second OS notification. Both attempts carry
the same event and push reference.

### Transport and pacing

The repository pins Firebase Admin Python 7.4.0. Its `send_each` supports
different messages but starts a thread per message and uses an internal
retrying transport. Risk dispatch uses the supported FCM HTTP v1 endpoint
with the Firebase Admin app's credentials and one bounded, non-retrying HTTP
request per reserved attempt. Each request keeps its recipient UID and opaque
alert reference. Weekly reports keep the existing Admin SDK sender.

The risk job queries due records in pages of 64 by default and uses at most
24 concurrent workers with an aggregate limit of 120 risk request starts per
second across regular and retry executions. Each result is recorded independently with a 3-second connect timeout
and 10-second read timeout. Targeting I/O and per-user enqueue operations also
use bounded windows. Operators can set `ALERT_DELIVERY_BATCH_SIZE`,
`ALERT_DELIVERY_CONCURRENCY`, and `ALERT_DELIVERY_REQUESTS_PER_SECOND`.
Concurrency and page size apply per active lease owner. The atomic enqueue supports up to 498
registrations on one user event. Larger single-user fanouts fail visibly
during enqueue. The scalability fixture uses 10,000 eligible users with one
registration each.

### Worker execution

The regular risk job drains due deliveries at the end of dispatch. A separate
Cloud Run Job uses the same image and a dedicated runtime identity with
`python -m app.jobs.dispatch_alerts --deliveries-only --watch-seconds 70`.
The retry deployment controller configures a one-minute Cloud Scheduler cadence.
It checks due work about every two seconds during the polling window and picks
up durable records after a restart. Configure the job timeout to allow both the
polling window and allowed page drain. The shared Firestore lease prevents
overlapping risk executions from sending together. Scheduler start latency,
outages, lease contention and provider delay can push execution beyond the
scheduled retry time. See the [Module 7 operations runbook](MODULE_7_OPERATIONS.md).

The retry worker uses a dedicated Firestore and FCM runtime role. The
`dueAt` query uses the standard ascending field index. The retry throttle
uses the existing dispatch composite index. Default-deny Firestore rules cover
the delivery collection, and emulator tests exercise denial for authenticated,
cross-account, admin-claim, and anonymous clients.

### Benchmark

The benchmark starts before the targeting predicate runs and ends after all
initial FCM outcomes are recorded or placed in durable retry state. An
in-memory repository exercises the state transitions and a synthetic sender
returns deterministic mixed outcomes. The controlled run adds 25 ms to every
send response and uses the production-default 64-record page size, 24 workers,
and 120 request starts per second. A zero-latency functional run bypasses the
pacer. Each run verifies recipient mapping, page sizes, concurrency, prior
targeting, and the final retry results using an injected clock. Retry completion
is checked after the initial timing window.

| Simulation | Targeting | Enqueue | Delivery and audit | Total | Peak sends |
|---|---:|---:|---:|---:|---:|
| Zero latency | 0.033 s | 6.881 s | 1.375 s | 8.292 s | 1 |
| 25 ms per response | 0.032 s | 5.863 s | 95.183 s | 101.080 s | 4 |

Each run stored 9,850 initial acceptances, 50 pending retries, 50 invalid
registrations, and 50 permanent request failures. Advancing the clock resolved
the 50 retries into 25 acceptances and 25 final failures.

These measurements exclude production Firestore and real FCM network latency.
A controlled cloud load test is still required to establish production NFR-P3.

## Task 12 pre-freeze hardening

The Android notification plugin pinned at 21.0.0 creates explicit, immutable
activity PendingIntents for foreground actions with no text input. Its package
launch lookup prefers the private `CATEGORY_INFO` activity. This activity
hands a canonical response to the existing exported launcher using a short-lived,
one-use, process-local reference. Direct foreground-action intents at the
launcher are discarded. Native delivery time and the Dart UID, current
sign-in time, ledger, and Firestore checks still apply. Previously posted
buttons targeting the old launcher are rejected until the notification is
reposted. Ordinary taps, including Firebase launch extras, keep their routes.
Verify the package launch lookup and action lifecycle on supported Android
devices before release.

Every initial send and retry reads the original targeting decision and the
current city risk history, account profile, and preferences. The delivery
worker also checks registration ownership, generation and active session.
The original targeting predicate decides whether the same event and category
are still eligible. A rejected delivery becomes terminal `suppressed`, with
its reason in the attempt audit. A temporary read failure fails closed and
uses at most the existing delivery retry budget. An FCM call and the reads
that precede it cannot share an atomic commit, so eligibility can still change
between the final check and FCM acceptance.

Inbox entries are still created with the admin enqueue transaction. Once all
registrations for the event finish as suppressed, the outbox transaction
removes the inbox entry and keeps the original admin audit. If some paths
previously accepted or otherwise attempted the alert and retain a different
terminal result, the existing inbox history remains. A client may briefly
see a queued item before suppression is established. For an uncertain initial
FCM result followed by suppression of the retry, a previously delivered push
can fall back to the alerts inbox after the item is withdrawn.

The regular dispatch heartbeat counts completed and failed targeting reads,
eligible recipients, and events queued. A targeting read failure marks the run
failed or degraded, even with no recipients. The separate retry heartbeat
`jobHeartbeats/dispatch_alert_retries` records due rows observed, claims,
send results, retries scheduled, terminal failures, suppressed rows, and the
oldest overdue retry age seen in the run. A queue read failure marks the
heartbeat failed. The overdue metric covers scheduled retries that carry
`pendingRetryAt`. Previously queued rows acquire that field when next
transitioned. Regular and retry proofs have distinct job names and expected
metrics. The deployment verifier still rejects degraded and failed proofs.

The one-minute scheduler and 70-second watch window can overlap. A drain can
also outlast the watch deadline. Transactional leases coordinate each delivery,
while 120 request starts per second remains a per-process default. Production
needs either job-wide admission that also covers the regular dispatch worker,
or an aggregate rate budget enforced across the configured executions. Configure
queue-age and worker-heartbeat alerts when provisioning. The repository does
not provision that worker. Both throttle queries explicitly use descending
`createdAt` order to match the declared composite index. Confirm the index and
query in staging. The emulator cannot establish deployed index compatibility.
The 498-registration cap still reserves two writes for the parent and inbox
within the 500-write enqueue batch.

Check-In and notification dose logging still use Firestore transactions.
Offline logging reports failure and relies on the user retrying after
reconnection. A supervisor or product decision is needed before changing this
behavior. Medication names on the lock screen, complete reminder history,
system updates, and real FCM throughput remain separate release decisions.
