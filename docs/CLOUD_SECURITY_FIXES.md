# Cloud security and data-integrity remediation

Prepared 2026-12-11 against audited commit `098d73e`. These are source changes,
not evidence of a deployed migration. No production data, model artifacts, keys,
recovery kits, credentials, IAM, logs or private records were inspected or changed.
This document supersedes the dataset/image-overlay instructions in older handoffs.

## Findings and implemented controls

| Audit issue | Source correction | Regression evidence |
| --- | --- | --- |
| H1: shared dataset fallback | Authenticated model readers use owned Firestore features only; absent/unavailable history cannot select a global CSV. | Owned-dataset trap and HTTP tests; runtime emulator isolation. |
| H2: overwrite/resurrection | Journal/audio compare-and-set versions, immutable tombstones, encrypted local deletion queue, pending-edit protection and explicit journal conflict review. Audio conflicts retain local copies. | Synthetic Hive sync regressions; actual client rules tests reject stale writes and resurrection. |
| H3: ephemeral state/false acknowledgement | Features, prediction history and insight cache are shared Firestore state. Feature writes serialize against account lifecycle and merge concurrent provider fields. Both server/client require committed counts. No online CSV cache fallback. | Durable-write failure tests, provider merge tests, cache isolation, Firestore integration. |
| H4: arbitrary destinations | Release requests and token acquisition require one of the two exact approved Navi Cloud Run hosts. Old custom overrides are reset. Debug custom hosts require an explicit build flag. | Host policy/client transport tests, Chromium contracts. |
| H5: limiter/memory/cost | Bounded pre-auth peer buckets ignore bearer/XFF rotation; transactional verified-UID quotas work across replicas. Unknown paths collapse to one metric key. Existing shared LLM attempt cap remains. | Header-rotation/unknown-path regressions; concurrent emulator quotas. |
| H6: deletion/export | Server-owned deleting/deleted marker blocks new writes and cached reads. Backend cleanup precedes blobs; profile/key metadata is last. Final reconciliation checks cloud collections/blob inventory before local clearing. Failed operations retain retryable local data. Recursive export listing failures remain visible. | Deletion failure tests, export tests, lifecycle emulator/rules tests. Live IAM and secondary retention remain operator prerequisites below. |
| Revoked tokens | Firebase verifies revocation/disabled-account state; authentication infrastructure failures are redacted/retryable. | Authentication boundary tests. |
| Lost keys versus empty cloud | Decryption/load issues are explicit; recovery import checks incomplete loads. No prefix/text heuristic automatically deletes journals. | Unreadable-cloud and historical-looking-record tests. |
| Upload/CPU pressure | Request/parser and streamed upload caps, one audio analysis per process, thread-pool processing, one worker/concurrency eight; decoded audio analysis is limited to five minutes without silent trimming. | Body/chunked/upload regressions and decoded-size boundary test. |
| Telemetry/global privacy | Crash reporting defaults off natively and in settings; opt-in handlers send error categories without raw exception messages/stacks. Optional analytics require current consent and sharing preference, with reviewed event/property allowlists. Global numeric AI inference requires separate current consent. | Consent/default and transport tests; source/analyzer checks. |
| Predictable pseudonyms | Production analytics/research require Secret Manager salt access; no service-name or plaintext production fallback. | Isolated ingestion tests; production failure checks. |
| Old image provenance | Clean Python 3.12 base and source-only upload/build allowlists exclude data, models and runtime files. Forecast weights require a reviewed, SHA256-pinned GCS bundle with bounded safe extraction. | Packaging and malicious synthetic archive tests. |

Ordinary offline journaling remains local. Conflict review and privacy toggles are
intentional UI changes required to prevent silent loss and undisclosed processing.
An audio conflict is preserved and surfaced; automatic merging of two recordings
is deliberately unsupported. Back up the desired local recording before choosing
an account-wide cleanup. Keyboard/feedback loads preserve pending local edits;
failed remote deletions are surfaced rather than reported as success.

For a simple ordered owner checklist, use [OWNER_FINISH_CHECKLIST.md](OWNER_FINISH_CHECKLIST.md).
The deployment examples default optional BigQuery and server product analytics off
until retention/withdrawal is verified; existing live settings are unchanged.

## Release prerequisites: do not replace a live service blindly

1. Preserve the original phone and its device keys. Make recovery backups privately
   and verify a synthetic recovery round-trip on a second device. Neither these
   tests nor server operators can reconstruct missing encryption keys or prove that
   historical records were never lost. See `verification/DEVICE_CHECKS.md`.
2. Use a dedicated `navi-cloud-run@PROJECT_ID.iam.gserviceaccount.com` runtime
   identity, created and reviewed by an authorized administrator. The old default
   Compute identity and its effective permissions were not inspected. Do not use
   static service-account JSON: the source uses Application Default Credentials.
   The obsolete `FIREBASE_ADMIN_SDK_KEY` mount was removed from the template.
3. Grant only the necessary operations on the intended resources:
   - Firestore database: `datastore.databases.get`, `datastore.entities.get`,
     `datastore.entities.list`, `datastore.entities.create`,
     `datastore.entities.update`, `datastore.entities.delete`.
   - Firebase revocation checks: `firebaseauth.users.get`.
   - Vertex inference: `aiplatform.endpoints.predict` (review the exact model/API
     permission with the synthetic smoke job).
   - Firebase audio bucket: `storage.objects.list` for reconciliation; client
     deletion remains governed by Storage rules. If server research upload is
     enabled, grant object create/get only on its separate approved bucket and
     approve its deletion/retention workflow first.
   - Approved model object: `storage.objects.get`, scoped to the exact approved
     bundle. Set `MODEL_BUNDLE_GCS_URI` and `MODEL_BUNDLE_SHA256`. Joblib/pickle is
     executable code; a digest does not certify trustworthy training provenance.
   - Secret Manager access only on named provider/pseudonymization secrets.
     Optional BigQuery ingestion needs dataset-scoped insertion permissions.
   The old counter-only `naviLlmBudgetTxn` grant is insufficient for full app
   operation. Do not grant Owner/Editor as a workaround.
4. Confirm `FIREBASE_STORAGE_BUCKET` matches the Firebase client configuration;
   this repo uses `project-bc878e6c-6f53-4f24-88a.firebasestorage.app`. Verify Storage
   rules' cross-service Firestore permission/service-agent setup in the project.
   Emulator success alone does not prove that live permission is present.
5. Inventory old revision-local feature CSVs and prediction/insight files under a
   separate explicitly authorized data migration. This release does not read them
   automatically. Stop old writers during migration and do not retire their
   revisions until approved recovery/migration is reconciled. Already-lost
   ephemeral files cannot be recovered by a code change.
6. Supply the actual operator contact with `--dart-define=PRIVACY_CONTACT=...` and
   review global processing/consent language. Do not ship a build without a real
   contact. Source defaults optional crash reporting, cloud AI and sharing off.
7. Set backup/PITR/retention policies and verify a synthetic restore. Configure
   Cloud Logging/Crashlytics retention, BigQuery partition expiration, GCS research
   object lifecycle/soft-delete/version retention, legal holds and research
   withdrawal procedures. **Account deletion currently reconciles primary app
   Firestore/Storage and backend state; historical BigQuery/GCS research packets,
   diagnostic logs and backups require that separate operator workflow. Do not
   advertise universal erasure or enable research collection without it.** Prior
   salt versions and historical coded identifiers need a reviewed mapping to
   perform participant-specific withdrawal; do not inspect them in routine tests.
8. Confirm historical WHOOP grant revocation with its owner/provider. Removal from
   source or a clean new image is not revocation. Old image layers and Git history
   were not inspected, scrubbed or force-pushed. See `DEPLOYMENT_HANDOFF.md`.
9. Configure trusted ingress/edge abuse controls and billing alerts. The local
   pre-auth bound is per instance and may see a proxy peer; verified quotas are
   shared. Public health endpoints still need ingress protection. Cloud Armor
   requires an actually configured Google load balancer; this repo's template is
   not proof it is attached. Budget alerts and 200/month +20/day model-attempt caps
   do not guarantee a $3 total GCP bill. Firestore authorization reads/writes,
   Cloud Run, build/storage and other callers are outside the LLM attempt meter.

## Coordinated rollout and rollback

Run the full gate from a clean reviewed checkout. Build **from `backend/` using
its new `.gcloudignore`**, not the old fixed-file overlay or a container copied
from production. Inspect only the upload filename manifest before submitting:

```bash
gcloud meta list-files-for-upload backend
```

It must contain source, requirements, Dockerfile and the two static schemas only;
no datasets, trained weights, credentials, recovery exports or runtime logs. Build
with Cloud Build/Artifact Registry under a new immutable image tag, then stage a
Cloud Run revision with **zero traffic** while retaining existing environment,
secret references and network policy. Do not apply the entire example YAML to an
existing service; it contains alternative resource formats and operator-specific
configuration. Keep the shared LLM counter namespace unchanged.

Before traffic, use synthetic accounts only to verify revoked tokens, UID quota,
owned features, prediction/cache persistence across two instances, audio upload,
complete export, deletion failure/retry/reconciliation, global inference opt-in,
and approved model loading. Missing approved models must not silently select old
image assets. The current v2 contract also evaluates a v1 comparator, so its approved weights
are a prerequisite for both forecast routes; verify them before promotion.

Deploy the client, Firestore rules and Storage rules as one coordinated release.
The new rules intentionally reject old unversioned journal/audio writes and
non-tombstoned deletes; active old clients must be updated or made read-only during
cutover. Exercise two-device offline edit/delete conflicts before promotion. Do
not roll rules back to allow stale writes to resurrect deleted records. Backend
rollback must retain the lifecycle checks and durable readers; an old revision can
otherwise reintroduce the vulnerabilities. Preserve local device keys throughout.

Google owns the configured first-party runtime/hosting services. This is not a
verified live network perimeter: domain/DNS/traffic/routes and deployed resources
still require an operator inventory. WHOOP remains an intentional external data
provider, GitHub hosts source/CI, and device storage/inference remains on-device.
No OpenAI fallback was added. A global Vertex endpoint changes inference location,
not the Cloud Run/Firestore region or every app network dependency.
