# Health disclaimer rules release

The default Firestore database in `foreseeme-83587` was serving ruleset
`27021852-c857-4980-9d88-c32849f33b01` during read-only inspection on
December 1, 2026. It permits the owner’s profile read. The disclaimer path
matches only a catch-all that expired June 1, 2026. A verified user therefore
cannot read or create the acceptance. This release has no per-account session
cutoff. The repository implements the intended inclusive cutoff in
`sessionRevocations/{uid}.throughAuthTime`.

## Release procedure

1. Use the reviewed commit and the complete `firestore.rules` selected by
   `firebase.json`. Run the Firestore emulator regression suite. Review Module 1
   profile ownership and verification, Module 4 articles and private bookmarks,
   Module 7 notification registrations, inbox and dispatch isolation, Module 8
   admin claim and MFA restrictions, and Module 9 revocation and immutable consent.
2. Deploy the rules to an authorized staging Firebase project using
   `firebase deploy --only firestore:rules --project STAGING_PROJECT_ID`.
   Point the staging client and both auth methods at that same project. Exercise
   first acceptance, repeat sign-in, offline retry, a cutoff-denied session and a
   malformed fixture. Confirm dashboard navigation and server-committed timestamps.
   A verified account whose previous record is malformed can explicitly accept
   again. This creates the immutable child `reacceptances/confirmation` and
   preserves the original record. If both records are malformed, retain them and
   escalate for operator review.
3. Obtain an explicit production rules deployment decision. Immediately before
   deployment, read the default database’s active ruleset again and compare it
   with the inspected release. Reconcile intervening changes before proceeding.
   From the reviewed checkout, the production command is
   `firebase deploy --only firestore:rules --project foreseeme-83587`.
4. Read back `projects/foreseeme-83587/releases/cloud.firestore` through the
   Firebase Rules API and compare its referenced ruleset source to the reviewed
   file. Coordinate a separately authorized device smoke test before declaring
   production onboarding restored. If verification fails, pause client rollout
   and review the active release with the Firebase operator.
