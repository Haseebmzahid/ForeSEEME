# ForeSeeMe Module 7 final acceptance

Module 7 connects the regional risk estimates, verified recipient profiles, risk-alert delivery, medication actions and the unified inbox. This closeout records the source behavior and the evidence required before a device or production release.

## Architecture and lifecycle

1. Module 6 writes regional estimates to `riskEstimates`. The scheduled risk dispatch reads the two latest estimates per city and looks for an upward transition into an enabled severity band. The model and risk-estimation pipelines are unchanged.
2. The context engine matches the city, supported disease and vulnerability categories, user notification preferences and current registrations. It uses an estimate-specific idempotency key and a rolling 24-hour throttle per recipient and category.
3. A Firestore batch creates the server-owned dispatch decision, the recipient's inbox item and one durable outbox row per registration. A failed batch leaves the entire recipient event available for a later dispatch. Each row carries registration generation and identity. The registration token is resolved at send time.
4. The regular and retry jobs share a Firestore sending lease. A worker claims due rows, checks the current account, registration ownership, generation, session cutoff, city, vulnerability, severity and category consent, and verifies that the original risk transition is still current. Ineligible paths become `suppressed` with a reason. If every path was suppressed, the stale inbox item is withdrawn while the administrative decision remains.
5. The worker starts one FCM HTTP v1 request per valid attempt. The push uses neutral copy and an opaque alert reference. FCM acceptance, invalid registration, terminal failure and suppression are recorded separately. A transient failure schedules one durable retry at the later of 60 seconds and a valid provider `Retry-After`. Permanent failures have no retry. Generation-checked pruning removes invalid registrations. An abandoned initial claim follows the uncertainty recovery path. An abandoned second claim becomes undelivered without a third attempt.
6. The Flutter push resolver confirms an active verified user, checks the recipient, and resolves the referenced item against the server-owned inbox before navigation. The inbox keeps risk details and the allowlisted destination behind session checks.
7. The medication schedule ledger tracks recurring alarms and persistent snoozes by account and dose. Primary reminders and snoozes retain their action identity while the OS receives neutral copy. Android validates the private entry point and a single-use handoff. iOS registers foreground actions and supplies the native delivery timestamp. Native action handling checks the current verified session, UID, ledger ownership, active medication, scheduled slot and occurrence before calling the dose state engine.
8. A Firestore transaction writes the deterministic adherence record. Taken is idempotent and competing final states follow the existing first-commit behavior. A completed, archived, removed or out-of-session medication cancels its snooze as applicable. Reconciliation restores future valid snoozes and recurring alarms.
9. The inbox merges the latest 50 server-managed items with up to 100 observed local reminder entries per account and device. It exposes All, Alerts and Reminders with distinct labels for risk alerts, weekly reports, system updates, medication reminders and coaching insights. Items use real timestamps and sort newest first. Owner-scoped receipts support individual and bulk read. The app drops the previous account's displayed state on session change.

## Module boundaries

| Module | Integration |
| --- | --- |
| 1 Authentication and profile | Supplies the verified UID, city and health profile. Notification settings and registrations remain account-scoped. |
| 2 Medication and adherence | Owns active schedules, the dose state engine, ledger reconciliation and adherence. Module 7 notification actions call those services. |
| 3 Health Summary | Owns FR3.4, risk-map and weekly-report destinations. The inbox routes to existing screens. |
| 4 Health Resource Center | Supplies allowlisted destinations and existing cited recommendations. |
| 5 ML pipeline | Produces the established model outputs. Module 7 makes no model or training changes. |
| 6 Regional risk estimation | Publishes city-level estimates consumed by the context engine. Module 7 makes no risk-estimation changes. |
| 9 Security and account verification | Supplies session revocation and registration ownership. Client security rules protect risk, adherence and notification records. |

## SRS and SDS traceability

The original SDS DOCX was checked against its extracted text and the Module 7 architecture. The exact SRS DOCX filename in the task was unavailable locally. The two available updated SRS DOCX copies, the named SRS Markdown extraction and the checked-in SRS extract agree on the Module 7 requirement text used below. The source requirements and design documents were left intact.

| Requirement | Source and evidence | Acceptance |
| --- | --- | --- |
| Module 7 FE-1 and Table 2.2 risk event | `targeting.py`, risk history and directory, transition and throttle tests | Fully implemented for the supported region, disease and vulnerability mappings. |
| Module 7 FE-2 and ER1.3 | `dispatch_alerts.py`, durable outbox, send-time eligibility, ownership and throttle tests | Source implemented. Requires staging evidence for deployed targeting and FCM acceptance. |
| FR7.1 and Table 2.18 | Risk context, severity indicators, server-managed advisories, weekly report and medication insights. Widget, targeting and routing tests. | Implemented within the existing supported disease categories and insights. |
| FR7.2 and Table 2.18 inbox | Unified inbox, real timestamps, filters, ordering, navigation, read state, session isolation and system-update publication. Flutter and Firestore evidence. | Implemented with a bounded server window and per-device observed reminder history. |
| FR7.2 and Table 2.18 reminder history | `LocalReminderInbox`, native delivery capture and account-switch tests | Partial historical coverage. Requires a supervisor decision on whether OS-observed history is sufficient. |
| FR7.2 and Table 2.18 system updates | Trusted publisher, approved route allowlist, atomic publish and withdrawal, per-user rule tests | Implemented for explicitly approved recipients. A broadcast audience and publication governance require product approval. |
| FR7.3 and Table 2.18 | Verified medication actions, transactional Taken, 10/20/30 minute snoozes, persistent reconciliation | Source implemented, with an Android overflow choice for longer snoozes. Physical Android and iOS acceptance required. |
| NFR-U3 | Neutral operating-system copy and allowlisted routes for risk pushes, inbox destinations and medication notifications | Source implemented. Verify OS presentation and direct navigation on physical devices. |
| Table 2.2 FCM exception handling | One scheduled retry after at least 60 seconds, provider delay handling, terminal audit and outbox recovery | Implemented with network uncertainty and scheduling limitations. Real client delivery and retry cadence require staging evidence. |
| NFR-P3 | `test_10000_recipient_dispatch` and staging procedure | Synthetic throughput only. Five-minute production acceptance remains unverified. |
| Table 2.18 FR3.4 | Retains the existing Module 3 Health Summary contract. | Out of Module 7 scope. |

## Reminder history, privacy and product decisions

The client observes notifications that are still visible to the OS or captured during app interaction. A dismissed, replaced or suppressed alert can be unavailable when capture runs. Future schedules are excluded from delivered history. Synchronizing observed events would propagate incomplete data while adding account-scoped writes and more sensitive retention. Complete per-user history needs a product definition of a delivery event and a capture contract that the native platforms can satisfy.

The first launch after upgrade clears eligible legacy medication alarms and posted medication notifications. Reconciliation restores current account schedules and future snoozes from the ledger. Devices may still show legacy content before that first launch. Android alarm settings, iOS permissions and notification settings can suppress delivery. Neutral OS title and body are separate from the dose identity in the payload. Detailed content remains in the authenticated app.

Check-In and notification actions require Firestore connectivity to commit final adherence state. An offline final-status queue needs an explicit decision about conflicts and user feedback. The publisher supports approved targeted announcements in the existing inbox. Review whether a global audience, multiple publishers or content moderation are required.

## Release gates

- Source and test evidence is recorded below. Some golden suites are opt-in and excluded from default completion counts as passes.
- Device acceptance requires release-signed Android and iOS builds on authorized devices and a staging Firebase project.
- Production deployment depends on verified attached identities, ready Firestore indexes, the reviewed image in both jobs, the minute schedule and monitored worker health.
- NFR-P3 remains unverified until production-like Firestore and FCM measurements include the complete trigger-to-final-outcome interval. The example deployment schedules risk computation at 00:00 UTC and dispatch at 00:10 UTC. An early risk publication can exhaust the five-minute budget before dispatch begins. Staging must establish a trigger-to-dispatch interval compatible with the requirement.
- Module 7 acceptance is conditional on the external gates and open product decisions above.

See the [Module 7 operations runbook](MODULE_7_OPERATIONS.md) for deployment, recovery and staging measurement.

## Verification evidence

| Check | Passed | Failed | Skipped or pending |
| --- | ---: | ---: | --- |
| Flutter full default suite | 1,018 | 0 | 4 opt-in golden suites |
| Flutter focused medication, ledger, orchestration, routing, inbox, accessibility and alert pipeline suites | 111 | 0 | 0 |
| Latest user-alert repository and screen rerun | 32 | 0 | 0 |
| Backend full suite without emulators | 794 | 0 | 16 emulator-only cases |
| Backend focused targeting, dispatch, delivery, messaging, weekly report, deployment and observability | 188 | 0 | 0 |
| Firestore and Auth emulator backend cases | 16 | 0 | 0 |
| Firestore rule suites | 124 general assertions and 85 delivery, lease and publisher assertions | 0 | 0 |
| Android debug app and test Kotlin compilation and APK assembly | Passed | 0 | 0 |
| Android API 36 native provenance instrumentation | 1 suite | 0 | Physical-device behavior pending |
| iOS build and native device tests | 0 | 0 | Windows host has no Xcode or authorized physical iOS device |

The focused and rerun counts overlap the full suites. The 16 tests skipped in the default backend run passed with fresh local emulators. Ruff passed with the repository's `E9,F63,F7,F82` selection. Scoped Flutter analysis of `lib` and `test` reported no issues. Repository-wide analysis reports one unchanged archived fixture error at `evaluation_60/output/evidence/forgot_password_screen_test.dart:15`. Its fake lacks two email verification methods on the current authentication interface.

Both 10,000-recipient synthetic benchmark cases passed. The deterministic case took 77.692 seconds and the 25-ms simulated-network case took 174.454 seconds for the measured initial dispatch. Each verified 9,850 initial acceptances, 50 scheduled retries, 50 invalid registrations and 50 terminal initial failures. The subsequent synthetic retry check produced 25 acceptances and 25 terminal failures. Real FCM, production retry cadence and the risk-trigger-to-final-outcome interval remain unmeasured.

## Source inventory

The release modifies 35 existing files and adds 21 files.

### Modified

```text
android/app/build.gradle.kts
android/app/src/main/AndroidManifest.xml
android/app/src/main/kotlin/com/example/fyp_foreseeme/MainActivity.kt
backend/app/jobs/alerting/messaging.py
backend/app/jobs/dispatch_alerts.py
backend/app/jobs/observability.py
backend/deploy/README.md
backend/deploy/config.env.example
backend/deploy/dispatch_alerts_control.py
backend/scripts/verify_dispatch_pipeline.py
backend/tests/test_dispatch_alerts.py
backend/tests/test_dispatch_deployment.py
backend/tests/test_e2e_dispatch.py
backend/tests/test_e2e_pipeline.py
backend/tests/test_observability.py
docs/alert_dispatch_design.md
firestore.rules
ios/Runner/AppDelegate.swift
lib/core/services/local_notification_service.dart
lib/features/alerts/data/repositories/firestore_user_alerts_repository.dart
lib/features/alerts/domain/models/alert_filter.dart
lib/features/alerts/presentation/alert_inbox_screen.dart
lib/features/alerts/presentation/services/alert_grouping.dart
lib/features/medication/data/repositories/firestore_adherence_log_repository.dart
lib/features/medication/data/services/local_notification_scheduler_adapter.dart
lib/features/medication/data/services/medication_schedule_ledger.dart
lib/features/medication/domain/models/adherence_log_model.dart
lib/features/medication/presentation/adherence_notifier.dart
lib/features/medication/presentation/notification_refresh_provider.dart
lib/main.dart
test/accessibility/sprint4_accessibility_test.dart
test/features/alerts/user_alerts_test.dart
test/integration/alert_pipeline_e2e_test.dart
test_rules/firestore_rules.test.mjs
test_rules/package.json
```

### Added

```text
android/app/src/androidTest/kotlin/com/example/fyp_foreseeme/NotificationProvenanceTest.kt
android/app/src/main/kotlin/com/example/fyp_foreseeme/NotificationEntryActivity.kt
backend/app/jobs/alerting/delivery.py
backend/app/jobs/alerting/firestore_deliveries.py
backend/app/jobs/alerting/worker_lease.py
backend/app/jobs/publish_system_update.py
backend/deploy/dispatch_retry_role.yaml
backend/tests/delivery_fakes.py
backend/tests/test_dispatch_delivery.py
backend/tests/test_dispatch_delivery_emulator.py
docs/MODULE_7_FINAL_ACCEPTANCE.md
docs/MODULE_7_OPERATIONS.md
lib/features/alerts/data/repositories/local_reminder_inbox.dart
lib/features/alerts/domain/models/inbox_notification.dart
lib/features/alerts/presentation/notification_inbox_providers.dart
lib/features/medication/domain/services/medication_notification_action.dart
lib/features/medication/presentation/notification_action_provider.dart
lib/features/medication/presentation/services/medication_notification_action_handler.dart
test/features/alerts/notification_inbox_test.dart
test/features/medication/medication_notification_action_test.dart
test_rules/alert_delivery_rules.test.mjs
```
