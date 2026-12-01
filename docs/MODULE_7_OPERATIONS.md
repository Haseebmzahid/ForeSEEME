# Module 7 operations

## Deploy the retry job in an approved environment

From `backend`, load a reviewed deployment environment based on [config.env.example](../backend/deploy/config.env.example). Supply an explicit project, Cloud Run and Scheduler region, digest-pinned image, distinct retry job and schedule names, dedicated retry runtime identity, project custom role ID and separate Scheduler invocation identity. The single task uses one CPU, 512 MiB and a 150-second timeout in the example. The worker polls for 70 seconds and Scheduler invokes it once per minute in UTC. Cloud Run task and Scheduler HTTP retries are both disabled. Scheduler sends an OAuth-authenticated POST to the Cloud Run Jobs API.

```sh
python -m deploy.dispatch_alerts_control retry-plan
```

The plan is offline and prints the exact job and scheduler arguments plus the required runtime permissions. Use the same reviewed fenced image for both risk jobs. Pause and drain legacy regular and retry executions before switching image versions. Preflight checks the regular job's image, command and Firebase project. Jobs that predate the fence cannot share the sending budget safely with upgraded jobs.

In an approved staging environment, use the IAM permissions in [dispatch_retry_role.yaml](../backend/deploy/dispatch_retry_role.yaml). The runtime uses attached credentials. Its Firestore permissions cover transactions, queries, outbox and heartbeat writes, suppression cleanup and generation-checked registration pruning. Its FCM permission is `cloudmessaging.messages.create`. Cloud Run captures JSON stdout and stderr. Review inherited effective grants as well. Firestore server IAM applies at database scope and provides no per-collection boundary for this Admin SDK runtime. Client Firestore rules independently deny delivery rows, sending leases and publisher audits to ordinary and administrative app sessions.

For a new job, create the untriggered job using the plan's job command. Have the IAM operator bind `roles/run.invoker` on that job to the Scheduler identity. Preserve the managed Scheduler agent's service-agent role and grant the deployment operator the required `iam.serviceAccounts.actAs` on the two selected identities. Keep the runtime role off the Scheduler account and publishing privileges off both. The controller reads existing IAM and does not create policy bindings.

```sh
python -m deploy.dispatch_alerts_control retry-preflight
python -m deploy.dispatch_alerts_control retry-provision
```

`retry-preflight` performs cloud reads only. It validates the runtime role and invocation grant, reviewed image, active identities, service enablement, Firestore reads and throttle query. `retry-provision` can execute the job and send FCM for due work in the selected project. Use a dedicated staging project with controlled registrations and a clean or explicitly understood outbox. It pauses an existing retry schedule, applies the job, verifies one specific execution and its fresh heartbeat, and enables the schedule after verification. Use `retry-verify` in a maintenance window with the same precautions. It executes one run and leaves the existing schedule paused.

Before staging, check the `alertDispatchLog` composite for equality on `uid`, `category` and `status`, then descending `createdAt`. Both the regular throttle and retry throttle use this ordering. Verify the `riskEstimates` composite for city and descending `generatedAt` and ascending single-field indexes for `alertDeliveries.dueAt` and `pendingRetryAt`. Check index status and execute the exact queries in staging. Emulator success does not establish deployed index readiness.

Official configuration references include [scheduled jobs](https://docs.cloud.google.com/run/docs/execute/jobs-on-schedule), [job creation](https://docs.cloud.google.com/run/docs/create-jobs), [task timeout](https://docs.cloud.google.com/run/docs/configuring/task-timeout), [task retry settings](https://docs.cloud.google.com/run/docs/configuring/max-retries), [Firestore IAM](https://docs.cloud.google.com/firestore/native/docs/security/iam) and [FCM IAM](https://docs.cloud.google.com/iam/docs/roles-permissions/firebasecloudmessaging).

## Coordination and recovery

The singleton `alertWorkerLeases/risk-dispatch` uses transaction-based ownership and an increasing generation. Firestore read time anchors its 60-second expiry. The owner checks and renews during work on a 10-second interval. Local send permission closes at least 25 seconds before stored expiry. The claim and retry-start transactions check the generation, and the FCM transport checks it locally after credential preparation and pacing. The 25-second margin covers the configured 3-second connect and 10-second read timeouts for ordinary requests. Client timeouts cannot establish whether the provider processed a request. A network stall or process suspension can delay completion, and FCM does not consume the Firestore fencing token.

The worker drains submitted page work before release and leaves a one-second gap between clean sending ownerships. A crashed or failed-renewal worker leaves the lease to expire. Per-delivery abandonment handling preserves the two-attempt ceiling. The retry job stops starting new pages when the watch interval ends. An active page can finish after that interval. With a minute schedule, overlap is expected. A retry overlap exits with code 2 and logs `skipped_overlap` without replacing the running worker's heartbeat. Regular dispatch waits up to 90 seconds for the shared lease before it reports overlap. Account for both scheduler latency and this wait in throughput measurements.

| Signal | Operator response |
| --- | --- |
| Missing retry heartbeat and no new execution | Check that Scheduler is enabled and has the expected UTC cadence. Check scheduler history and the configured job URI. |
| Scheduler invocation failure | Check HTTP status, Scheduler OAuth service account, job-scoped Invoker grant and Scheduler service-agent role. Confirm Cloud Run execution history separately from Scheduler's HTTP acknowledgement. |
| Job startup failure | Check revision image digest, entry-point arguments, service identity, project environment, timeout and task logs before resuming. |
| Overlap | Inspect `risk_dispatch_overlap`, current execution and generation. A retry skip during a healthy window is expected. Persistent skips or a regular skip warrant investigation. |
| Lease held unusually long or lease lost | Check the current owner generation, expiry, acquisition logs and Firestore latency. Pause triggers if needed, observe completion or wait for expiry, then use one fenced execution. |
| Queue read or claim failure | Check `queue_read_failed`, `lease_lost`, `storage_error`, IAM, Firestore availability and index readiness. Resume through the same outbox after the cause is resolved. |
| Overdue retries or backlog grows | Graph `oldest_overdue_retry_seconds`, due/claimed counters and terminal outcomes. Compare with invocation delay, request latency and provider retry delays. Use read-only queue inspection and retain existing attempt records. |
| Terminal undelivered | Inspect `initialResult` and `retryResult` by event and reason. A terminal item remains an audit record. When still relevant, the associated inbox item is retained. |
| Invalid registrations | Compare `token_invalid` and prune failures. Check registration lifecycle and expected generation before remediation. |
| FCM rate limiting | Check FCM quota and latency metrics and other senders in the Firebase project. Respect provider `Retry-After`. Lower the risk rate or pause triggers while investigating a sustained quota event. |
| Aggregate pacing anomaly | Compare `risk_dispatch_sending_window` generation, request starts and peak starts per second across both job logs. Check concurrent older images and project-wide producers. Pause the schedules and drain active executions before changing runtime configuration. |

Use read-only status commands before taking recovery actions, with the variables set to the selected approved environment.

```sh
gcloud scheduler jobs describe "$DISPATCH_RETRY_SCHEDULER_NAME" --project="$PROJECT_ID" --location="$REGION"
gcloud run jobs executions list --job="$DISPATCH_RETRY_JOB_NAME" --project="$PROJECT_ID" --region="$REGION"
gcloud logging read 'jsonPayload.job="dispatch_alert_retries" OR jsonPayload.message="risk_dispatch_sending_window"' --project="$PROJECT_ID" --limit=30
```

If an operator is authorized to suspend recovery, `gcloud scheduler jobs pause` takes the same Scheduler name, project and location. Check active executions before retrying, and let the current owner finish or expire. Resume the existing schedule after recovery and confirm a fresh worker heartbeat. Preserve lease and outbox records. Avoid manually resetting attempt counts, deleting queue rows, or opening the lease while an owner is active.

## Publish an approved system update

The operator command takes explicit recipient UIDs, capped at 200 per publication, and a JSON file containing `title`, `body`, `route`, `uids` and `approval`. The allowed routes are `/home`, `/resources` and `/risk-map`. Use a unique lowercase publication ID and the approved target list. Keep recipient files out of Git. Enable Firestore Data Access audit logging under the organization's retention policy to attribute administrative writes to the operator credential. The publication ledger records the approval reference, content, recipients, publication time and withdrawal time.

```sh
python -m app.jobs.publish_system_update --project "$PROJECT_ID" publish "$PUBLICATION_ID" --announcement "$APPROVED_JSON"
python -m app.jobs.publish_system_update --project "$PROJECT_ID" withdraw "$PUBLICATION_ID"
```

Publishing creates the owner-scoped inbox items atomically with the audit record. Withdrawal removes the active items and retains the audit. The client omits invalid and cache-only announcements. The publisher does not invoke FCM.

## Staging measurement for NFR-P3

The in-memory 10,000-recipient benchmark measures the dispatch path with synthetic recipients and a fake sender. In staging, record the actual risk trigger or estimate publication timestamp, then correlate dispatch invocation, targeting start/end, all outbox commits, transport starts, FCM acceptances, scheduled retry and terminal outcomes. Collect the last recipient outcome and provider error counts, Firestore latency, FCM latency, scheduler delay and fencing delays. Use one unique event and one authorized registration per recipient, or report the exact registration fanout. Distinguish recipient outcomes, per-registration outcomes and physical delivery. Repeat with controlled transient failures to report retries and terminal outcomes. Measure from the trigger and compare the last expected outcome with the five-minute limit. Explicitly report any outcome window extended by `Retry-After`.

The default 120 starts per second is the aggregate budget for the two risk workers sharing the Firestore lease. Each owner paces the transport through one request gate. It is not the Firebase project quota. Weekly reports and other FCM producers consume the same project quota independently. Record their traffic and compare with the staging project's FCM quota before authorizing a load run. See [FCM scaling and quota guidance](https://firebase.google.com/docs/cloud-messaging/scale-fcm).

## Physical-device acceptance

On approved Android and iOS hardware connected to staging, cover foreground, background and terminated launch. Post one primary alarm and one snooze, confirm neutral lock-screen copy and a body tap to the correct authenticated screen, exercise Taken and all snooze durations, and verify recurring alarms, idempotent adherence and cancellation after completion, archive and deletion. Check upgrade reconciliation, account switch, revoked session, expired action provenance, and network loss during the Firestore transaction. Confirm that notification permission and Android exact-alarm fallback behave as expected. Post a targeted staging push per OS and check recipient isolation, safe routing, and denial after account change. Record screenshots and server audit outcomes using test accounts.
