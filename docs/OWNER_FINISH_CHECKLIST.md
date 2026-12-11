# Finish the security release

Use this checklist in order. The code fixes are committed as `95afdfd`.
Checking a box means the action was actually completed, not merely prepared.
This checklist starts unchecked because live deployment, IAM, data retention,
credential revocation and phone recovery have not been verified here.

The environment has no connected GCP identity. Do not paste credentials, journal
content, recordings, model training records, recovery kits or passphrases into chat.
You can perform the cloud steps in GCP Cloud Shell under your own admin account.
The detailed technical reference is [CLOUD_SECURITY_FIXES.md](CLOUD_SECURITY_FIXES.md).

## 1. Protect your phone and revoke the old exposed grant

- [ ] Keep the original phone installed and signed in. Do not clear its app data.
- [ ] On that phone, privately save an encryption recovery kit with a strong
  passphrase. Keep the kit and passphrase separately, outside Git and this chat.
- [ ] In WHOOP's connected-app controls, revoke the old Navi authorization. If
  you cannot find it, ask WHOOP support to confirm revocation. Reconnect only
  after the new backend is deployed. Save a confirmation date, never token values.

**Why you:** only your working phone has the keys, and only the grant owner/provider
can confirm revocation. New source code cannot recover lost keys or revoke a grant.
For upgrade and second-device recovery details, use
[DEPLOYMENT_HANDOFF.md](DEPLOYMENT_HANDOFF.md#1-protect-the-original-phones-keys).

## 2. Give the release its required configuration

- [ ] Choose the real privacy/support email address used by the app operator.
  Supply it when building the app as `--dart-define=PRIVACY_CONTACT=YOUR_ADDRESS`.
- [ ] In Google Cloud Shell, select project `project-bc878e6c-6f53-4f24-88a`.
- [ ] Have your GCP admin create/review the dedicated runtime service account
  `navi-cloud-run@project-bc878e6c-6f53-4f24-88a.iam.gserviceaccount.com`.
  Do not create/download a JSON service-account key.
- [ ] Have the admin grant only the permissions listed in the technical reference:
  Firestore get/list/create/update/delete/transactions, Firebase account-revocation
  checks, Vertex prediction, approved model-object reading, audio inventory
  listing, and access to the specific required secrets. Do not grant Owner/Editor
  to the runtime account. The earlier LLM-counter role alone is insufficient.
- [ ] Confirm the audio bucket is
  `project-bc878e6c-6f53-4f24-88a.firebasestorage.app` and set
  `FIREBASE_STORAGE_BUCKET` accordingly. Verify Storage rules can perform their
  required Firestore account/tombstone checks.

**Why you/admin:** the actual contact and live effective permissions cannot be
inferred from source files, and this environment has no GCP deployment identity.
If an agent is to apply these changes later, connect a scoped deployment identity
through the environment settings; do not send keys or passwords in chat.

## 3. Approve models and preserve old backend data before replacing revisions

- [ ] Ask the model maintainer to review the provenance and safety of the forecast
  weights. Put an approved bundle in a private GCS object, and record its SHA256.
  The bundle must contain `metadata.json` selecting a bundled `.pkl`/`.joblib`
  filename; see `backend/model_artifacts.py` for allowed files and size limits.
- [ ] Set `MODEL_BUNDLE_GCS_URI` and `MODEL_BUNDLE_SHA256` on the staged revision,
  and grant its runtime identity read access to that exact object.
- [ ] Ask an authorized maintainer to inventory any feature/history files stored
  in old running revisions before retiring them. Decide whether they need migration.
  Do not copy their contents into Git, chat or build uploads. If migration is needed,
  authorize its exact source and destination as a separate operation.

**Why you/maintainer:** the forecast files and old revision-local records may
contain sensitive data. They were not inspected here. Both forecast routes need
approved weights because v2 currently also evaluates a v1 comparator. Already-lost
ephemeral records cannot be restored by changing the code.

## 4. Decide retention and recovery policy

- [ ] Choose how long logs, crash reports, research packets, analytics, object
  versions/soft-deleted objects and backups should remain. Record any legal holds
  and how a research participant can withdraw their identifiable/coded records.
- [ ] Have the cloud admin apply those decisions to Cloud Logging, Crashlytics,
  BigQuery expiration, GCS lifecycle/soft-delete/version settings and Firestore
  backups/PITR. Review storage costs before enabling new paid backups.
- [ ] Restore fabricated records into an isolated test destination and verify the
  backup procedure works. Do not restore real records for routine testing.
- [ ] Keep research uploads and optional analytics collection off until the
  withdrawal/deletion process is implemented and tested. For the backend, review
  existing environment settings: `ANALYTICS_BIGQUERY_ENABLED=false`,
  `PRODUCT_ANALYTICS_ENABLED=false`, and no configured `RESEARCH_PACKET_BUCKET`.
  The example YAML now defaults both analytics flags off. Existing live settings
  are unchanged; do not apply the entire example YAML to an existing service.

**Why you first:** retention/legal requirements are owner decisions; silently
choosing expiration could destroy records or violate a hold. Account deletion
currently covers primary app Firestore/Storage and backend state. It does **not**
automatically erase historical research BigQuery/GCS records, logs or backups.

**Agent follow-up after your policy is chosen:** implement and synthetically test
the participant-specific research withdrawal/deletion workflow, including historical
salt/identifier mappings, retries and verification. This remains software work;
configuring expiration alone does not implement it. Access to any historical
mapping or real records requires separate explicit authorization.

## 5. Stage, test and release together

- [ ] On a clean reviewed checkout of the pushed code, run
  `python verification/run.py`; require `FULL GATE PASSED` and `complete: true`.
- [ ] Build a new source-only backend image from `backend/`. Review the filenames
  from `gcloud meta list-files-for-upload backend` first. Exclude datasets,
  trained models, credentials, recovery exports and runtime files. Do not reuse
  the old image-overlay workflow or replace all service environment settings.
- [ ] Deploy a staged Cloud Run revision in `us-central1` with **zero production
  traffic**, the dedicated runtime identity and the approved model configuration.
- [ ] With fabricated accounts, test sign-in/revoked tokens, forecasts, global AI
  consent, durable features across instances, encrypted audio, full export, and
  deletion failure/retry/final verification. A successful Vertex smoke job alone
  does not cover the app or its IAM requirements.
- [ ] Coordinate updated clients and Firestore/Storage rules. Old clients' writes
  are deliberately rejected by the new version/tombstone rules. Test offline
  edits/deletes on two devices, then promote the tested revision and app release.
- [ ] On the original upgraded phone, privately make a fresh recovery kit. On a
  second device, verify recovery using a fabricated test entry before relying on
  it. Preserve the original phone until recovery succeeds.

**Why owner support:** cloud deployment and phone access are unavailable here.
Rules, backend and client versions must be coordinated to avoid failed old-client
writes. Do not roll back to code/rules that can resurrect deleted records.

## 6. Verify routing, spending and historical cleanup

- [ ] Have your admin verify live DNS/frontend hosting, Cloud Run traffic and
  runtime identity, deployed rules, and Vertex `global` routing. Keep an inventory
  of resource names and locations without copying private payloads.
- [ ] Configure billing alerts for your $3 monthly target and review actual usage.
  Keep the shared LLM allowance at or below 200 attempts/month and 20/day.
  Alerts do not stop charges; the allowance does not cap Cloud Run, Firestore,
  build, storage, backup or other project spending.
- [ ] Review ingress abuse protection. If using Cloud Armor, verify it is attached
  to an actual supported Google load balancer. A YAML policy alone is not active.
- [ ] After revocation, have an authorized maintainer review old images and Git
  history for historical credentials/data. Agree separately before deleting old
  artifacts or rewriting history; do not force-push as routine cleanup.

Google hosts the configured first-party app services. WHOOP remains an intentional
external provider, GitHub hosts source/CI, and device storage stays on-device.
A global Vertex endpoint does not prove every network route or data location.

## Safe completion notes to share

Share only completed checkbox numbers, commit/image/revision identifiers,
synthetic test results, your chosen retention durations and non-secret blockers.
Do not share health data, tokens, secret values, passphrases or recovery kits.
