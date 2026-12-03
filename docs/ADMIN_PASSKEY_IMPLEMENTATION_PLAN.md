# ForeSeeMe administrator passkey implementation plan

## Status and architecture

Design reviewed against the checkout at `df706b3c393e1f391ae544e0591f3240f1501363`. This document is a readiness plan. The new API, Android integration and cutover remain to be implemented and tested.

Keep Firebase Auth, Google and password sign-in, existing administrator claims, and the default Firestore database in `foreseeme-83587` on Spark. Host a dedicated HTTPS FastAPI admin service on Cloud Run in a separate approved billing-enabled project. Use Android Credential Manager and WebAuthn as an additional factor after Firebase sign-in. Provision no new Firebase users and make no Identity Platform changes. Keep the existing native MFA enforcement until the coordinated cutover.

## Android identity and signing

| Item | Observed | Required before production |
| --- | --- | --- |
| Application identity | Gradle namespace and application ID, Kotlin activities, and the Android Firebase client match `com.example.fyp_foreseeme`. No application ID suffix or product flavor is declared. | Owner confirms the intended production package and distribution channel. Verify the merged manifest and actual distributed APK. If the package changes, plan Android app continuity and Firebase registration changes separately. |
| Release certificate | `android/app/build.gradle.kts` explicitly uses the debug signing configuration for release. The source does not establish which certificate the installed production artifact uses. | Confirm the certificate on the distributed APK with `apksigner verify --print-certs`, or use the Play App Signing certificate for a Play-distributed build. Confirm release signing ownership, secure CI access and rotation. Allow only the approved distribution certificate. Exclude debug certificates and Play upload-only certificates. |
| Firebase and Google sign-in | The checked-in Google services configuration has one Android OAuth client and one web OAuth client. Flutter selects the same Firebase project. | Compare the final distributed package and certificate with the existing Firebase Android app and Android OAuth configuration. Rehearse Google and password sign-in with that exact build. Any needed fingerprint registration or generated configuration update requires separate approval. Preserve provider and plan settings. |
| SDK and integration | SDK levels inherit Flutter defaults. The audited local SDK sets minSdk 24 and targetSdk 36. No Credential Manager passkey integration or Digital Asset Links is declared. | Use a maintained AndroidX Credential Manager dependency and a narrow Kotlin platform channel for create/get. Availability-gate admin passkeys on Android 9/API 28 and an available provider. Keep ordinary sign-in available on existing supported devices. Validate package, SDK and signing for all build variants used in tests. |

Keep the launcher and notification entry contracts intact. Do not put assertion data, credentials or session headers in Android intents, shared storage, logs, analytics or crash reports. Map cancellation, provider unavailable and no credential to distinct recoverable UI states. Recheck Firebase identity before sending a result from a suspended Android activity. Clear admin state on app restart, Firebase user or sign-in change, and lost authorization. Use a masked enrollment input and limit passkey UI to authorized admins.

[Android Credential Manager prerequisites](https://developer.android.com/identity/credential-manager/prerequisites) · [Flutter platform channels](https://docs.flutter.dev/platform-integration/platform-channels)

## Relying-party domain and Digital Asset Links

Use distinct production and development relying-party hosts, different relying-party IDs and isolated API state. Confirm the actual hostnames before configuring a client. Examples below use reserved example domains and placeholders.

| Environment | Public URL | App identity in the association |
| --- | --- | --- |
| Development | `https://admin-dev.example.org/.well-known/assetlinks.json` | Use the actual development APK ID. For the current unflavored checkout this is `com.example.fyp_foreseeme`. Use only a dedicated development signer. |
| Production | `https://admin.example.org/.well-known/assetlinks.json` | Use the approved distribution package and SHA-256 fingerprint from the approved distribution certificate. |

Both public files return HTTP 200 with `Content-Type: application/json` over HTTPS without redirects or authentication. Render the relevant values into this template. The RP ID is the exact hostname, with no scheme, port, path, trailing dot, wildcard or parent-domain fallback.

```json
[
  {
    "relation": ["delegate_permission/common.get_login_creds"],
    "target": {
      "namespace": "android_app",
      "package_name": "<environment APK package>",
      "sha256_cert_fingerprints": ["<colon-delimited SHA-256 certificate fingerprint>"]
    }
  }
]
```

**Origin policy.** For each environment, derive the exact allowed origin from the raw SHA-256 bytes of the approved signing certificate. Encode the bytes with unpadded Base64URL and prepend `android:apk-key-hash:`. Use the signed `clientDataJSON.origin`, compare the entire string exactly against the environment’s allowlist, and verify the authenticator RP ID hash against SHA-256 of that environment’s RP ID. Deny browser HTTPS origins, WebView origins, localhost, development origins in production, and cross-origin ceremonies. Do not trust the HTTP Origin header, caller-supplied RP ID, package name, or certificate. The Android origin identifies the signer. Digital Asset Links additionally binds the signer to the package, so use a signer under controlled release ownership and review any shared-signing risk. During an approved signing transition, list only the independently verified distribution certificates still needed. Treat a domain change as a passkey re-enrollment migration.

[Android passkey architecture](https://developer.android.com/identity/passkeys/architecture) · [Android passkey creation and origin verification](https://developer.android.com/identity/passkeys/create-passkeys) · [WebAuthn specification](https://www.w3.org/TR/webauthn-2/)

## Backend library and ceremony design

Select Duo Labs’ `webauthn` package (`py_webauthn`) for a dependency spike. The published v3.0.1 release includes a malformed-attestation handling fix. Evaluate that version or a subsequently reviewed security release on the repository's Python 3.12 container. Pin the dependency and verify the lock, supported algorithms, transitive cryptography dependencies and scanner results before integration. It provides option creation, JSON serialization, and registration and authentication verification, including expected challenge, origin, RP ID and required user verification. Keep authorization, persistence, replay prevention and recovery in ForeSeeMe. No dependency was installed during this audit.

Require `userVerification=required` during option generation and require both UP and UV during server verification. Enforce an explicit supported COSE algorithm allowlist (initial candidate ES256), reject malformed inputs, verify ceremony type and attested credential data at registration, and verify the assertion signature with the stored public key. Use a random, stable, non-identifying user handle. Match userHandle when present and require the credential ID to be active and owned by the Firebase UID regardless. Start with attestation conveyance `none` unless there is a separately approved hardware policy. This does not certify device provenance. Support zero signature counters for authenticators that report zero. Reject or quarantine unexpected nonzero counter regressions under a documented recovery policy. Test synced passkeys and backup flags explicitly.

Generate at least 32 random bytes per challenge. The server stores raw challenge bytes required for verification, plus expiry, purpose, RP configuration identifier, UID, Firebase `auth_time`, and relevant enrollment grant/session/action bindings. Default lifetime is two minutes. Verify the response outside a transaction, then transactionally re-read and compare state, expiry, credential status and version, owner, counter and bindings. Consume the challenge once in the same commit as credential registration, counter update, session creation or step-up grant. Recheck the live account and cutoff at finish and at privileged access. Never perform external Auth operations inside a retried Firestore transaction. Concurrent finishes must yield at most one successful credential/session/grant. Apply transactional rate limits to starts and finishes by Firebase UID and add bounded ingress controls. Reject invalid ceremonies uniformly and log only safe metadata. If the client loses a successful response, start a fresh ceremony.

[py_webauthn releases](https://github.com/duo-labs/py_webauthn/releases) · [Registration verification](https://duo-labs.github.io/py_webauthn/registration.html) · [Authentication verification source](https://github.com/duo-labs/py_webauthn/blob/master/webauthn/authentication/verify_authentication_response.py)

## API contracts

All calls use HTTPS, `Authorization: Bearer <Firebase ID token>`, strict JSON schemas and bounded body sizes. Privileged calls also require `X-Admin-Session`. Return `Cache-Control: no-store` on all admin responses. Use server-generated request IDs and sanitized errors. No URLs with tokens, raw request logging or HTTP redirects.

| Method and route | Authorization and response |
| --- | --- |
| `GET /v2/admin/status` | Revocation-aware Firebase identity and live admin checks. Returns own enrollment/session state only. Never treat it as authorization for a subsequent request. |
| `POST /v2/admin/passkeys/register/start` and `/finish` | Verified recent Firebase login and authorized enrollment grant. Start receives bootstrap token and returns ceremony ID, expiry and WebAuthn creation options. Finish receives ceremony ID and credential response. Successful commit consumes grant and stores credential. It does not grant a session. |
| `POST /v2/admin/passkeys/assert/start` and `/finish` | Valid admin Firebase identity. Login assertion returns a newly issued admin token once with session expiry. Step-up assertion requires an active admin session and returns a short-lived, single-use grant bound to route, normalized action payload, target, and session. |
| `DELETE /v2/admin/session` | Revoke the presenting admin session and clear local state. Existing account-wide logout and session cutoff remain authoritative. |
| `GET /v2/admin/dashboard` | Authorized session. Allowlisted account/alert aggregates, model status, fixed job IDs and timestamps, with explicit missing/error states. |
| `GET /v2/admin/articles`, `GET /v2/admin/overrides/{city}` | Authorized session. Editing metadata or allowed override fields only. Retain article IDs, override attribution and public projections. |
| `GET /v2/admin/users`, `GET /v2/admin/users/{uid}` | Authorized session. Bounded server-side paging, search and filters. Return only required identity and lifecycle fields. Never read health profiles for this DTO. |
| `GET /v2/admin/activity` | Authorized session. Bounded newest-first cursor, allowlisted audit fields, no raw request bodies or stack traces. |
| `POST /v2/admin/articles/{id}`, `/overrides/{city}`, `/overrides/{city}/clear`, `/users/{uid}`, `/invitations` | Authorized session and fresh action-bound step-up grant. Reuse current validators, target protections, idempotency, audit and cleanup behavior. Reserve/consume the grant transactionally with a durable operation record before external Auth changes. |

Common errors are `401 invalid_session`, `403 admin_required`, `403 enrollment_required`, `403 step_up_required`, `409 ceremony_used` or stale state, `422 invalid_request`, `429 rate_limited` with retry hint, and `503 unavailable`. An invalid credential response must not disclose another account or whether its credential exists.

## Firestore schema and sessions

Store MFA state in backend-only Firestore collections. Deny client access through the default-deny rules. Separate state and audit storage if the owner requires IAM-enforced protection from the business-data writer. Ordinary users never query MFA records. Pick a backend-only storage location during IAM review. If it is ForeSeeMe’s default Spark database, maintain bounded server-side expiration cleanup and budget Firestore operations. Never depend on eventual document deletion to enforce expiry.

| Collection and document key | Fields and invariants |
| --- | --- |
| `adminPasskeyAccounts/{uid}` | Opaque unique handle, credential generation, status, and server timestamps. Generation increments on recovery or full revocation. |
| `adminPasskeyCredentials/{sha256(credentialId)}` | Unique credential ID, owner UID, RP ID, COSE public key, algorithm, sign count, backup metadata, created/last-used/revoked timestamps. Store no private key. Never overwrite ownership. |
| `adminPasskeyEnrollments/{sha256(bootstrapToken)}` | Intended UID, operator audit reference, enrollment purpose, issued/expiry/consumed times, state and scoped recovery generation. Token is returned to the operator once over a protected delivery path. |
| `adminPasskeyChallenges/{randomId}` | Challenge, purpose, UID, original `auth_time`, setup version, grant/session/action digest where applicable, expiry and consumed state. |
| `adminPasskeySessions/{sha256(sessionToken)}` | UID, Firebase project, original `auth_time`, credential ID/generation, created and idle/absolute deadlines, last verified time, revocation state. |
| `adminPasskeyStepUp/{sha256(grant)}` | Session hash, UID, action digest, issue/expiry and consumed state. |
| `adminRateLimits`, `adminActivityLog` | Bounded transactional limits. Append safe audit records for enrollment, recovery, authorization denials and privileged operations with actor, target, time, result and correlation ID. Never log tokens, raw proof material or credentials. |

Verify Firebase signature, issuer, audience, expiry and revocation. Require both token and live server-side admin claims, enabled account, verified email and valid cutoff. Bind the session to UID, Firebase project, credential generation and originating Firebase `auth_time`. Refreshing the Firebase ID token for that original sign-in can continue the session. A new sign-in requires a new session. Use random 256-bit opaque session tokens, store only the hashes server-side, and keep the raw token in Flutter memory. Enforce eight-hour absolute and 15-minute idle expiry and at most five minutes after the most recent assertion for step-up grants. Invalidate on logout, account disablement, cutoff, role or credential revocation, recovery, and expiry. Existing Firebase sign-out and notification behavior remain intact. Check generations transactionally for writes where possible and preserve durable operation reservations for external Auth effects.

Hashing protects the database copy of an opaque bearer. A stolen live bearer pair can still be replayed during its lifetime. Test stolen session tokens with missing or mismatched Firebase identities, revoked sessions and used grants. Use transaction-bound step-up for sensitive actions and treat sender-constrained session tokens as a separate design decision if full bearer replay resistance is required.

## Enrollment and recovery

An independently authorized operator resolves an existing account by supplied UID or email, verifies the live claim, enabled and verified email state, and uses an IAM-authenticated CLI to issue a 256-bit enrollment token valid for ten minutes. Store only the token hash. The operator verifies the recipient through a separate channel, delivers the token securely, and records the issuance without logging the token. Require a Firebase sign-in within five minutes for redemption. Bind start and finish to that sign-in. Successful registration permanently consumes the token. Possession of a Firebase password alone cannot register a credential. There is no public role assignment or self-reset route.

Enroll an independently retained backup authenticator through the same controlled workflow. Recovery requires operator identity verification and a ticket or independent approval record. Invalidate the credential and session generation, revoke compromised credentials and unspent grants, and issue one short-lived replacement grant. Preserve audit history and leave the existing role untouched. Rehearse backup credential use, lost-all-credentials recovery, and Firebase role removal before cutover. Keep `backend/scripts/set_admin_claim.py` as the role management entry point.

## Native MFA dependency inventory and admin data migration

| Current location | Cutover responsibility |
| --- | --- |
| `backend/app/admin_api.py` (`verify_admin`, `authorize`) | Native `firebase.sign_in_second_factor` and recent sign-in gate. Keep it on legacy endpoints until equivalent v2 controls are tested and cutover is approved. Keep Firebase-only self-logout and notification authorization contracts separate. |
| `firestore.rules` (`isAdmin()`) | Native phone/TOTP claim currently governs directory, metrics, heartbeats and audit reads. Close those direct client reads at cutover. App-level sessions cannot be authenticated by Firestore. |
| `firebase_admin_repository.dart`, `admin_providers.dart`, `admin_shell.dart` and individual admin screens | Replace the native-token gate with session presentation and API status only when v2 is ready. Server authorization remains authoritative. |
| `profile_screen.dart`, `widgets/admin_mfa_enrollment.dart`, `admin_read.dart`, `admin_api_client.dart` | Replace native enrollment entry and error handling with the passkey flows, app session headers, and explicit recovery UI. Clear Riverpod state on session/account change. |
| `firebase_auth_repository.dart`, auth notifier/state, login and native second-factor presentation | Existing native Firebase TOTP/SMS resolver handles Firebase first-factor sign-in challenges for any legacy native enrollee. Keep this separate from the application passkey flow and preserve it until account compatibility is proven. |

| Section | Current data path | Migration |
| --- | --- | --- |
| Dashboard | `FirestoreSystemStatusRepository` via `system_status_providers.dart` reads `jobHeartbeats/{job}`, `operationalMetrics/{accounts,alerts,deployedModel}`, and queries `riskEstimates` ordered by `generatedAt` descending, limit 1. | Move all admin reads behind dashboard API. Preserve per-job missing/failure states, freshness and authoritative deployed-model evidence separately from the latest observed estimate. Keep ordinary risk queries. |
| Risk Management | Admin screen uses shared `activeOverrideForCityProvider` for `overrides/{city}`. Set and clear already use the API. | Use the admin read DTO and step-up-protected writes. Preserve the verified-user projection, original prediction and override attribution. |
| Content Management | Admin content uses the shared article library and saves through the API. The separate `FirestoreResourceContentRepository` and provider still contain a direct article write, with no production caller found. | Move the admin list to its API, retire the unused client write path, preserve Resource Center reads, article IDs and deep links. Firestore already denies direct client article writes. |
| User Management | `admin_users_providers.dart` calls the shared `FirestoreUserDirectoryRepository.list(limit: 0)` and pages through the full directory. Details use the same data. Suspend/reactivate/delete and invitations already use backend APIs. | Use bounded list and single-user API endpoints. Keep the separate owner-only `register` and `markProfileActive` writes used during ordinary onboarding. Retain backend-only `adminAccountOperations` coordination. |
| Activity Logs | `FirestoreAdminActivityLogRepository` orders `adminActivityLog` by `createdAt` descending with a limit. Backend creates records. | Read only through API. Backend provides append operations only. Deny any direct client read, create, update or delete after cutover. |

Keep owner-only profile, medication, adherence, bookmark, consent and associated privacy gates intact. Preserve ordinary verified-user risk/override reads, existing authenticated article reads, and owner-scoped inbox behavior. Notification registrations, delivery ledger and worker leases remain backend-only. Never use an Admin SDK query to return private health or medication data to an administrator.

## Cross-project IAM

| Principal | Scope and minimum candidate permissions |
| --- | --- |
| Cloud Run deployer | Deploy approved images in the hosting project and `iam.serviceAccounts.actAs` on the exact runtime identity. Separate build/publish permissions and runtime permissions. |
| Authorization and read runtime | Hosting-project attached identity with no downloaded key. In ForeSeeMe grant `firebaseauth.users.get` for live account/revocation checks, and `datastore.entities.get/list` for required reads. Restrict Firestore to the default database where supported. Include SDK transaction permissions only where required by method tests. |
| MFA state writer | Create/update only as needed for sessions, challenges, rate limits and credentials. Prefer scoped access to an isolated backend-only database if the approved hosting design supports it. Garbage collection, if used, gets separate narrowly scoped delete access. |
| Privileged mutation workers | Narrow Firestore entity permissions for existing writes and audit creation. Use separate Auth identities or services for account updates and deletion where practicable. Grant `firebaseauth.users.update` for suspension/reactivation and revocation, `firebaseauth.users.delete` for deletion, and separate create/email permissions for invitations only if used and approved. Preserve existing account mutation protections. |
| Enrollment/recovery operator and audit ingestion | Independently authenticated operator service or trusted IAM CLI with ability to issue/revoke grants only. Keep role assignment separate. Prefer a protected append-only sink with its own ingestion identity if audit immutability must survive compromise of the business-data writer. |

Firestore IAM does not provide per-document/collection isolation for broad default-database grants. Do not represent an application check as an IAM boundary. Enforce UID, target and field scope at each endpoint. Document residual service-account access, verify exact method permissions in a nonproduction environment, and avoid project-wide Editor/Owner. Use the explicit Firebase app project ID `foreseeme-83587` and hosting runtime ADC. Adapt the existing conflicting-project guard so it distinguishes the resource project from the hosting identity without silently falling back to the hosting project's Firebase resources. If ingress is public so Android can present Firebase tokens, every admin path must require application authorization. Validate trusted proxy/TLS settings and constrain request sizes and rates.

[Firestore IAM](https://firebase.google.com/docs/firestore/security/iam) · [Firebase Authentication IAM](https://docs.cloud.google.com/iam/docs/roles-permissions/firebaseauth) · [Cloud Run service identity](https://docs.cloud.google.com/run/docs/securing/service-identity)

## Estimated costs

Use `asia-south1` (Mumbai) as the proposed Cloud Run region, co-located with the existing Firestore default database. The repository's `us-central1` setting is for existing deployment templates and does not establish an admin hosting region. Approval is pending. Assume five administrators, 20 working days/month, 100 API requests per administrator per working day, 0.5 billed seconds per request at 1 vCPU and 512 MiB, request-based billing, minimum instances zero, and add 20% compute time for startup and overhead. That yields 10,000 requests, 6,000 vCPU-seconds and 3,000 GiB-seconds/month. At conservative planning rates of USD 0.000040/vCPU-second, 0.000005/GiB-second and 0.40/million requests, the modeled Cloud Run service is about **USD 0.26/month before free credits**. These are budgeting assumptions, not a Mumbai SKU quote. Expected service charge is **USD 0/month if the billing account has sufficient free credits remaining**. Recalculate with actual Mumbai SKUs and the approved volume before release.

Cloud Run lists free allowances based on `us-central1` active pricing, including 180,000 vCPU-seconds, 360,000 GiB-seconds and two million requests for request-based billing. Region pricing and shared account usage affect credits. Budget separately for domain/HTTPS edge, registry, logging, egress, any isolated database and audit sink. A load balancer or minimum instance can dominate this small workload. ForeSeeMe’s Spark quotas still apply for main-database work. For illustration, ten Firestore reads and two writes per admin API request average about 5,000 reads and 1,000 writes per working day before user traffic, queries, retries and cleanup. Measure actuals and set budget alerts, bounded scaling and request limits. Budget alerts do not cap spending.

[Cloud Run pricing](https://cloud.google.com/run/pricing) · [Firebase pricing](https://firebase.google.com/pricing) · [Google Cloud budgets](https://docs.cloud.google.com/billing/docs/how-to/budgets)

## Migration and testing

1. Approve package/signer, RP domain, and separate hosting authorization. Keep production enforcement in place.
2. Build the v2 backend authorization and API migration in an isolated test environment. Test default-deny MFA state, independent bootstrap and recovery, rate limits, concurrent challenge consumption, session/step-up expiry, logout, and role removal.
3. Integrate the Android channel and Riverpod session state. Test an actual signed development APK on supported Android and provider combinations. Test incorrect RP hash/origin, invalid signature, missing UP/UV, cross-origin, swapped UID or action, duplicate credentials, unexpected counters, cancellation, and replay. Test unsupported devices and verify ordinary Google and password sign-in.
4. Run `flutter analyze`, `flutter test`, `npm --prefix test_rules test`, `python -m pytest backend/tests -q`, and Android debug and approved signed release verification. Test denied normal users, omitted and revoked claims, disabled users, invalid/expired/revoked Firebase tokens, stolen session with a different UID or auth time, expired/reused enrollment grants and audit tampering.
5. Exercise all five sections using isolated test accounts and real operations. Verify dashboard aggregates, model and job freshness, override set/clear and user-facing attribution, actual article create/edit and Resource Center display, user search and suspend/reactivate/delete, and successful and failed audit records. Verify owner-only Firestore data across users and every protected client collection.
6. Rehearse the coordinated cutover and rollback. Roll out passkey UI and v2 only after end-to-end authorization, IAM, recovery and client read migration pass. Keep legacy native checks while the old paths remain active. Retire legacy admin reads and routes with the restrictive rules release and an explicit cutover decision. A rollback may restore previously reviewed native enforcement or keep the admin panel closed. Never re-enable password-only access.
7. Execute production changes only after separate authorization, verify deployed policies and perform approved smoke tests. Preserve current claims and all existing user data.

## Outstanding owner approvals

1. Confirm the final production application ID, release distribution channel, protected signing ownership, and public signing certificate fingerprints of the distributed artifact. Confirm any required OAuth fingerprint maintenance separately.
2. Supply the production and development RP hostnames and authorize DNS, TLS and public assetlinks ownership. Confirm the native-only origin policy and signer rotation process.
3. Identify and authorize the separate Cloud Run project, approved billing owner and spend envelope, Mumbai region, HTTPS ingress, state and audit storage, and least-privilege IAM grants in both projects.
4. Name authorized enrollment and recovery operators, approve independent identity verification and backup-authenticator policy, and confirm who can authorize production enrollment and audit retention.
5. Approve the cutover and rollback window, old-client support policy, and test accounts and data handling for all five sections.

The checkout establishes a candidate package only. The approved production signing identity, RP domain and hosting project authorization were not established in this audit. Production implementation and enrollment stop at those prerequisites.
