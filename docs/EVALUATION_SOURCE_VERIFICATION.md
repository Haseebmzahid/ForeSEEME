# ForeSeeMe commenting and verification report

[Evaluation walkthrough](EVALUATION_SOURCE_WALKTHROUGH.md) · [File responsibility index](EVALUATION_FILE_INDEX.md)

## F. Safety and verification

### 1. Git diff

The application diff adds 61 ordinary comments across 47 existing source files. Git reports zero deletions and zero replacements. `git diff --check` passed. The three new files under `docs/` are the evaluation deliverables.

### 2. Executable source

Removing the inserted comment lines reproduces the Git baseline for all 47 edited files after line-ending normalization. The 27 edited Python files also passed AST and comment-token comparisons against the baseline, with source positions excluded. The 20 edited Dart files passed parser token comparison for token types and lexemes.

### 3. Application scope

Executable code and functionality changed? **No.** Dependencies, configuration, schemas, API contracts, Firebase rules, data, model artifacts and tests changed? **No.** The production changes consist exclusively of source comments.

### 4. Static checks and tests

| Check | Result |
| --- | --- |
| `flutter analyze --no-pub` | Passed with no issues. |
| `flutter test --no-pub --reporter expanded` | 1,059 passed, 4 skipped. |
| `python -m ruff check app ml scripts tests --select E9,F63,F7,F82` from `backend/` | Passed. |
| `python -m pytest -q -p no:cacheprovider tests ml/tests` from `backend/` | 841 passed, 18 skipped, one Starlette test-client deprecation warning. |
| Firestore rules, delivery rules and Module 1 journey on the local `demo-foreseeme` Auth/Firestore emulators | All three Node test files passed. |
| Backend admin and dispatch-delivery integration on the local emulators | 16 passed, one failed. `test_admin_workflow` received HTTP 503 from `GET /v1/admin/dashboard` after a projection validation error. [Test assertion](../backend/tests/test_admin_emulator.py#L297) |

The mixed run shared emulator state with the rules suite, which seeds a simplified `jobHeartbeats/compute_risk` document without the timestamps the dashboard projection requires. The admin test passed on a fresh emulator and also passed against the original commit. A separate backend run on a fresh emulator had 16 passes and one failure in `test_worker_lease_recovery_and_fence` after a Firestore transaction lock timeout. That lease test had passed in the mixed run. The lease test failed again on an isolated retry. [Rules fixture](../test_rules/firestore_rules.test.mjs#L83) · [Dashboard projection](../backend/app/admin_reads.py#L111) · [Lease test](../backend/tests/test_dispatch_delivery_emulator.py#L40)

After the three final comment lines were added, `dart analyze lib/core/routes/app_router.dart` passed and the targeted acquisition-cache and training suites passed all 24 tests. The diff reconstruction and AST/token comparisons cover all final edits.

### 5. Checks outside the local run

Native device instrumentation, live Open-Meteo acquisition, model retraining, production Firebase/FCM and Cloud Run/Cloud Scheduler operations were outside the local verification run. Deployment descriptions in the walkthrough refer to repository code and configuration.

### 6. Shared module responsibilities

The walkthrough records the preprocessing and inference handoff, combined inbox, weekly report paths, override and model consumers, and shared API authorization responsibilities. [Shared or ambiguous responsibilities](EVALUATION_SOURCE_WALKTHROUGH.md#shared-or-ambiguous-responsibilities)

## E. Commenting change log

Each row identifies the added comment and its navigation point. Existing comments and docstrings are preserved.

| File | Level and location | Added explanation |
| --- | --- | --- |
| [`backend/app/admin_api.py`](../backend/app/admin_api.py#L244) | Function · line 244 | Resolve the authenticated actor, verify current admin eligibility and require the bound elevated session for protected operations. |
| [`backend/app/admin_api.py`](../backend/app/admin_api.py#L519) | Function · line 519 | Commit the operational document change and its audit entry in one Firestore transaction. |
| [`backend/app/admin_passkeys.py`](../backend/app/admin_passkeys.py#L70) | Class · line 70 | Keep WebAuthn challenge and credential state in Firestore so admin elevation can verify a fresh, session-bound ceremony. |
| [`backend/app/disease_estimates.py`](../backend/app/disease_estimates.py#L18) | Function · line 18 | Preserve one result per disease for the explorer alongside the dominant estimate consumed by the dashboard and dispatch job. |
| [`backend/app/explain.py`](../backend/app/explain.py#L200) | Function · line 200 | Explain a selected class using the fitted forest's decision paths and return the evidence used in scheduled Firestore estimates. |
| [`backend/app/feature_builder.py`](../backend/app/feature_builder.py#L68) | Function · line 68 | Use offline feature engineering for both single observations and trailing windows, then retain the stored model columns. |
| [`backend/app/jobs/compute_risk.py`](../backend/app/jobs/compute_risk.py#L123) | Function · line 123 | Turn a city history into recent-week predictions with the frozen bundle, then collect the additional detail written to Firestore. |
| [`backend/app/jobs/compute_risk.py`](../backend/app/jobs/compute_risk.py#L451) | Class · line 451 | The scheduled serving path reuses acquisition and cleaning with a recent window and the configured data root. |
| [`backend/app/jobs/compute_risk.py`](../backend/app/jobs/compute_risk.py#L371) | Function · line 371 | Record run status and per-city outcomes so operations can detect incomplete publications even when some cities succeed. |
| [`backend/app/jobs/compute_risk.py`](../backend/app/jobs/compute_risk.py#L1) | File · line 1 | Scheduled inference publishes city risk, independent disease estimates and supporting evidence to Firestore. |
| [`backend/app/jobs/dispatch_alerts.py`](../backend/app/jobs/dispatch_alerts.py#L150) | Function · line 150 | Read published risk history, select recipients and stage their inbox entries and per-device deliveries before the delivery worker sends them. |
| [`backend/app/jobs/dispatch_alerts.py`](../backend/app/jobs/dispatch_alerts.py#L560) | Function · line 560 | Recheck whether a queued delivery is still valid against the user's current state and the latest city risk. |
| [`backend/app/main.py`](../backend/app/main.py#L28) | Function · line 28 | Resolve the model when the ASGI app is built. Request handlers reuse that instance for inference. |
| [`backend/app/models/risk_model.py`](../backend/app/models/risk_model.py#L36) | Class · line 36 | The HTTP app depends on this interface so it can serve the promoted bundle or expose its deterministic fallback. |
| [`backend/app/predict.py`](../backend/app/predict.py#L107) | Function · line 107 | Compare each disease's top-probability class by severity first, then by the winning class probability. |
| [`backend/ml/pipelines/acquire_aqi.py`](../backend/ml/pipelines/acquire_aqi.py#L247) | Function · line 247 | Clip historical AQI requests to source coverage when enabled. Sidecars record actual coverage so missing observations stay visible. |
| [`backend/ml/pipelines/acquire_disease_reference.py`](../backend/ml/pipelines/acquire_disease_reference.py#L284) | Function · line 284 | The evaluation stage uses these literature seasonality windows as a qualitative reference for timing. |
| [`backend/ml/pipelines/acquire_weather.py`](../backend/ml/pipelines/acquire_weather.py#L196) | Function · line 196 | Fetch one city's archive weather for the requested window and record the provider metadata needed by cleaning. |
| [`backend/ml/pipelines/acquisition_base.py`](../backend/ml/pipelines/acquisition_base.py#L241) | Class · line 241 | Historical acquisition and scheduled inference share this HTTP and cache layer. The caller supplies the request window and cache namespace. |
| [`backend/ml/pipelines/acquisition_base.py`](../backend/ml/pipelines/acquisition_base.py#L307) | Section · line 307 | The cache check includes the requested window because adapter filenames can be reused across windows. |
| [`backend/ml/pipelines/acquisition_common.py`](../backend/ml/pipelines/acquisition_common.py#L135) | Function · line 135 | Check the provider's timestamp and variable arrays before downstream stages align measurements to dates. |
| [`backend/ml/pipelines/clean.py`](../backend/ml/pipelines/clean.py#L281) | Function · line 281 | Produce one city/source daily frame. Range checks precede bounded gap interpolation so rejected observations count as missing. |
| [`backend/ml/pipelines/discover_sources.py`](../backend/ml/pipelines/discover_sources.py#L456) | Function · line 456 | Run availability probes over the configured training sources and cities to document usable coverage before collection. |
| [`backend/ml/pipelines/features.py`](../backend/ml/pipelines/features.py#L170) | Function · line 170 | Keep this transformation shared by offline preparation, single-request inference and scheduled inference so they use the same feature definitions. |
| [`backend/ml/pipelines/features.py`](../backend/ml/pipelines/features.py#L1) | File · line 1 | Shared feature transforms convert weekly city observations into columns used by training and inference. |
| [`backend/ml/pipelines/labels.py`](../backend/ml/pipelines/labels.py#L200) | Function · line 200 | Build environmental suitability targets for each disease from weekly features. The score, hard band and sampled class support separate QA and training uses. |
| [`backend/ml/pipelines/lineage.py`](../backend/ml/pipelines/lineage.py#L82) | Function · line 82 | Describe an already-written dataset using its input references, checksum, dimensions and downstream consumer. |
| [`backend/ml/pipelines/merge.py`](../backend/ml/pipelines/merge.py#L129) | Function · line 129 | Join the weekly weather and AQI aggregates on canonical city and ISO week. This table is the Module 5 handoff to the modeling stages. |
| [`backend/ml/pipelines/paths.py`](../backend/ml/pipelines/paths.py#L154) | Function · line 154 | Inference and publishing use this resolver to choose among promoted bundles; candidate_model.joblib has a separate path. |
| [`backend/ml/pipelines/quality_report.py`](../backend/ml/pipelines/quality_report.py#L120) | Class · line 120 | Collect stage measurements for operational review. The reports accompany the data products and preserve the latest record for each stage. |
| [`backend/ml/pipelines/validate.py`](../backend/ml/pipelines/validate.py#L372) | Function · line 372 | Freeze the chronological partitions and record the hashes that later training and evaluation reports use for traceability. |
| [`backend/ml/pipelines/validate.py`](../backend/ml/pipelines/validate.py#L1) | File · line 1 | Validate the labeled modeling table before writing the chronological train and test partitions. |
| [`backend/ml/training/evaluate.py`](../backend/ml/training/evaluate.py#L495) | Function · line 495 | Open the separate held-out split here, after model selection, and reuse the candidate's feature order for each disease. |
| [`backend/ml/training/persist.py`](../backend/ml/training/persist.py#L374) | Function · line 374 | Package the evaluated candidate and its provenance as a versioned bundle for the inference service and scheduled job. |
| [`backend/ml/training/train.py`](../backend/ml/training/train.py#L478) | Function · line 478 | Fit and tune one disease pipeline on the training partition. Time-ordered out-of-fold predictions provide diagnostics before held-out evaluation. |
| [`backend/ml/training/train.py`](../backend/ml/training/train.py#L618) | Function · line 618 | Store the fitted pipelines with the ordered input columns and metadata the serving loader needs. |
| [`backend/ml/training/train.py`](../backend/ml/training/train.py#L496) | Section · line 496 | Keep the search winner for serialization. Fold-specific fits below supply diagnostic predictions. |
| [`lib/core/network/https_api_url.dart`](../lib/core/network/https_api_url.dart#L1) | File · line 1 | Centralize HTTPS endpoint validation used by API clients before sending requests with session credentials. |
| [`lib/core/routes/app_router.dart`](../lib/core/routes/app_router.dart#L98) | Section · line 98 | Read the current onboarding and access state when resolving routes. The refresh notifier prompts GoRouter to reevaluate as that state changes. |
| [`lib/core/routes/app_router.dart`](../lib/core/routes/app_router.dart#L1) | File · line 1 | Central route table and redirects for authentication, onboarding and the signed-in feature shells. |
| [`lib/core/routes/app_router.dart`](../lib/core/routes/app_router.dart#L129) | Section · line 129 | Emergency routes are resolved above before the signed-in onboarding checks begin. |
| [`lib/features/admin/data/repositories/admin_api_client.dart`](../lib/features/admin/data/repositories/admin_api_client.dart#L82) | Class · line 82 | Send admin requests with the session information expected by the backend. The backend owns authorization and the audit trail. |
| [`lib/features/alerts/presentation/notification_inbox_providers.dart`](../lib/features/alerts/presentation/notification_inbox_providers.dart#L71) | Section · line 71 | Combine published alerts and device-side medication reminders for the signed-in user's inbox. |
| [`lib/features/alerts/presentation/notification_inbox_providers.dart`](../lib/features/alerts/presentation/notification_inbox_providers.dart#L1) | File · line 1 | Riverpod assembles the inbox from remote alerts, local reminders and dose history. |
| [`lib/features/alerts/presentation/services/fcm_message_handler.dart`](../lib/features/alerts/presentation/services/fcm_message_handler.dart#L18) | Class · line 18 | Connect incoming FCM events with foreground presentation, inbox read state and user-initiated navigation. |
| [`lib/features/auth/data/repositories/firebase_auth_repository.dart`](../lib/features/auth/data/repositories/firebase_auth_repository.dart#L14) | Class · line 14 | Adapt Firebase Auth and Google Sign-In to app user and error types. The repository also coordinates session setup and sign-out cleanup. |
| [`lib/features/auth/presentation/auth_notifier.dart`](../lib/features/auth/presentation/auth_notifier.dart#L8) | Class · line 8 | Translate repository results into UI states for sign-in, verification, second factor and sign-out. |
| [`lib/features/dashboard/presentation/dashboard_screen.dart`](../lib/features/dashboard/presentation/dashboard_screen.dart#L114) | Class · line 114 | Compose the home view from published risk and other feature providers so their data-fetching and state policies remain in those providers. |
| [`lib/features/disease_explorer/domain/services/disease_explorer_service.dart`](../lib/features/disease_explorer/domain/services/disease_explorer_service.dart#L1) | File · line 1 | Adapt published risk documents into the independent disease rows and history consumed by the explorer. |
| [`lib/features/health_profile/data/repositories/firestore_disclaimer_repository.dart`](../lib/features/health_profile/data/repositories/firestore_disclaimer_repository.dart#L6) | Class · line 6 | Persist the signed-in user's acceptance and expose the evidence consumed by the onboarding route guard. |
| [`lib/features/health_profile/data/repositories/firestore_health_profile_repository.dart`](../lib/features/health_profile/data/repositories/firestore_health_profile_repository.dart#L11) | Class · line 11 | Read and write health profile data through Firestore under the signed-in user's account. |
| [`lib/features/medication/data/repositories/firestore_adherence_log_repository.dart`](../lib/features/medication/data/repositories/firestore_adherence_log_repository.dart#L19) | Class · line 19 | Persist dose outcomes and expose history to the check-in and analytics providers. Notification actions use the reminder-specific write path. |
| [`lib/features/medication/data/services/medication_schedule_ledger.dart`](../lib/features/medication/data/services/medication_schedule_ledger.dart#L102) | Class · line 102 | Keep device-side scheduling records so medication changes and refreshes can reconcile planned notifications with existing ones. |
| [`lib/features/medication/domain/services/dose_state_engine.dart`](../lib/features/medication/domain/services/dose_state_engine.dart#L33) | Class · line 33 | Work out which dose actions the UI can offer from scheduled time, existing log and current time. |
| [`lib/features/medication/domain/services/medication_notification_orchestrator.dart`](../lib/features/medication/domain/services/medication_notification_orchestrator.dart#L26) | Class · line 26 | Turn medication and adherence state into reminder or coaching notification requests for the scheduler. |
| [`lib/features/medication/presentation/medication_notifier.dart`](../lib/features/medication/presentation/medication_notifier.dart#L31) | Function · line 31 | Medication mutations coordinate the persisted plan with the local notification schedule for that plan. |
| [`lib/features/resources/data/repositories/google_places_repository.dart`](../lib/features/resources/data/repositories/google_places_repository.dart#L19) | Class · line 19 | Look up nearby care from coordinates and translate Google Places results into the app's hospital model. |
| [`lib/features/resources/presentation/resources_providers.dart`](../lib/features/resources/presentation/resources_providers.dart#L21) | Section · line 21 | Compose the article and emergency resources, then use the city's risk estimate to decide which topics to surface first. |
| [`lib/features/risk/data/repositories/firestore_risk_repository.dart`](../lib/features/risk/data/repositories/firestore_risk_repository.dart#L10) | Class · line 10 | Read the batch job's published city estimates for the dashboard, map and historical views. |
| [`lib/main.dart`](../lib/main.dart#L28) | Function · line 28 | Initialize the platform services before creating the Riverpod scope. The application state then wires notification entry points to routing. |
| [`lib/main.dart`](../lib/main.dart#L1) | File · line 1 | Flutter bootstrap and application-wide wiring for Firebase, Riverpod, routing and notification entry points. |
