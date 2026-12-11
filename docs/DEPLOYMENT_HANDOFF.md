# Security release deployment handoff

> For the current cloud/data-integrity fixes, follow [CLOUD_SECURITY_FIXES.md](CLOUD_SECURITY_FIXES.md).
> Its clean build and model provisioning requirements supersede the older asset/overlay steps below.

Prepared 2026-12-05 for `batkid633/Navi---Mental-Health-app`, branch `master`.
The security implementation was pushed as `8a1fadf`. This follow-up also fixes the
container packaging of `wearable_store.py` and excludes private runtime files from
Cloud Build uploads before Docker runs.

## Actual status

| Item | Status |
| --- | --- |
| Security source and tests | Pushed to GitHub |
| Google/Firebase deployment | Not performed; operator handoff requested |
| Cloud authentication | No configured cloud identity; Google ADC initialization failed |
| Historical WHOOP token revocation | Not performed or verified |
| Existing phone recovery backup | Must be created privately by the phone owner |
| Post-upgrade recovery kit | Must be created privately on the upgraded original phone |
| Git history rewrite | Not performed; separate coordinated operation |

Publishing a Codex environment or pushing Git commits does not deploy Navi or revoke
credentials. The prior tests used synthetic fixtures/demo emulators, not production.

## 1. Protect the original phone's keys

The owner reports that the phone can open existing journals. Keep that installation
and its local storage; do not uninstall, clear app data, or reset secure storage.

1. On the phone, use **Settings → Copy encryption recovery kit** in the existing app
   to create a pre-upgrade backup. Use a strong private passphrase and store it
   separately from the encrypted kit. Label this backup as pre-upgrade.
2. Store the kit privately outside the repository. Do not send the kit, passphrase,
   decrypted journals, or encryption keys to this chat, GitHub, or deployment logs.
   The clipboard operation is explicit here; clear sensitive clipboard history when
   finished. The server cannot reconstruct a lost device-held key.
3. After installing the updated app on the **same phone**, allow the authenticated
   key-manifest upgrade/sync to complete. Keep its storage intact during the update.
4. Export a **new** recovery kit on that phone. The upgrade stages a fresh primary
   cloud key and retains older keys for existing records. A pre-upgrade kit alone
   may not contain the new primary key.
5. On a second device signed into the same account, use **Restore recovery kit**
   with the fresh kit/passphrase. Verify locally that the expected records open;
   do not include their content in test reports. Keep the original phone until this
   succeeds. A second device's fresh random key is not a valid recovery replacement.

## 2. Revoke the exposed WHOOP grant

The historical file was removed from the current tree but tokens remain in old
commits. Do not retrieve those values, test them, or attempt to refresh them.

- Through WHOOP's account/connected-app permission controls, revoke Navi's OAuth
  grant for the affected account. Use the account owner or provider administrator
  if the integration is not visible. Record only the grant/application name, time,
  and provider confirmation, never token values.
- Removing a Git file, deleting a Secret Manager version, or rotating a client
  secret is not proof that access/refresh tokens were revoked. If revocation cannot
  be confirmed, treat the credential exposure as unresolved and contact WHOOP.
- Reconnect the intended users after the per-user backend is live. Do not assign
  historical shared tokens to an arbitrary user or copy them into new user records.
- Git history cleanup, if desired after revocation, needs a separate plan for all
  collaborators and clones. This handoff does not authorize a force-push.

## 3. Operator preflight

Use an authenticated operator workstation or CI identity with the necessary scoped
Cloud Build, Artifact Registry, Cloud Run, Firebase deployment and service-account
impersonation permissions. Never grant project Owner merely to make deployment work.
The runtime identity needs Firestore access for per-user server token records and
access to existing provider-client secrets. Client rules intentionally deny token
document access, even to the owning client.

Repository targets to verify against actual service metadata before proceeding:

```bash
PROJECT_ID=project-bc878e6c-6f53-4f24-88a
REGION=us-central1
SERVICE=navi-backend
BACKEND_URL=https://navi-backend-zcp5ib6peq-uc.a.run.app
git status --short
git pull --ff-only origin master
gcloud auth list --filter=status:ACTIVE --format='value(account)'
gcloud run services describe "$SERVICE" --project="$PROJECT_ID" --region="$REGION"
firebase login:list
```

Review configuration metadata privately; do not paste secret values. Preserve the
existing runtime identity, networking, IAM and environment settings. Older quickstart
instructions replacing all environment variables or granting writes to a shared
WHOOP token secret are superseded by this handoff for this release.
Stop before pulling or deploying if the working tree has unrelated local changes.

**Before any upload:** the owner must confirm that `backend/data/` and model artifacts
are approved production assets. This task did not inspect their records or certify
them synthetic. If they contain personal training data, stop and arrange a separate
authorized migration/deployment plan. Check the Cloud Build upload manifest locally
with `gcloud meta list-files-for-upload backend` and ensure private files are absent.
Do not upload the whole repository, Git history, recovery kits, or phone storage.

## 4. Validate and stage the backend

Run the synthetic checks in `SECURITY_REMEDIATION.md`. Then, on the authorized
operator machine, after approving the upload contents:

```bash
RELEASE_SHA=$(git rev-parse HEAD)
IMAGE="us-central1-docker.pkg.dev/$PROJECT_ID/navi-backend/navi-backend:security-$RELEASE_SHA"
gcloud builds submit backend --project="$PROJECT_ID" --tag="$IMAGE"
gcloud run deploy "$SERVICE" --project="$PROJECT_ID" --region="$REGION" \
  --image="$IMAGE" --no-traffic --tag=security-candidate \
  --update-env-vars=ENVIRONMENT=production,AUTH_REQUIRED=true
```

This preserves unspecified environment settings rather than blindly replacing them.
Verify the candidate revision's runtime identity and existing OpenAI/WHOOP/Google
Health client-secret references. The app backend no longer reads shared wearable
token secrets. Remove obsolete bindings only after reviewing other retained scripts.
Do not change public-invoker IAM as a shortcut; Firebase authentication must remain
enabled on sensitive API routes.

Read the candidate URL/revision from Cloud Run service metadata. Check candidate
`/health` and `/ready`, and confirm an unauthenticated sensitive request returns 401.
Use synthetic accounts for account-separation/OAuth testing. Do not infer readiness
from a running container or a healthy root endpoint alone. The container build and
candidate checks have not been executed by this handoff.

## 5. Coordinate phone, web and rules

Use a short coordinated release window; stop writes from older clients. Publishing
tightened rules rejects old clients that still try to write raw key manifests.
Back up the original phone first. Ship an update preserving its storage:

- Android: use the existing authorized signing/release process. An Android SDK is
  required; a web build does not update the installed Android app.
- iPhone: use the existing macOS signing/TestFlight/App Store process. This Linux
  environment cannot produce a signed iOS update.

Build the web app against the verified backend:

```bash
flutter pub get --enforce-lockfile
flutter build web --release --no-pub --dart-define=BACKEND_URL="$BACKEND_URL"
```

Preserve the marketing site. The checked-in `firebase.json` includes it, so do not
use a broad `firebase deploy --only hosting`. Create a temporary deployment config
containing only the app's hosting entry plus these Firestore/Storage rules, with
absolute paths for its `public` and rule files. Review it before running:

```bash
firebase deploy --project="$PROJECT_ID" --config=/path/to/reviewed-app-only-config.json \
  --only hosting,firestore:rules,storage
```

Promote the tested backend revision in the same coordinated window:

```bash
gcloud run services update-traffic "$SERVICE" --project="$PROJECT_ID" --region="$REGION" \
  --to-revisions=VERIFIED_CANDIDATE_REVISION=100
```

Replace the revision placeholder with the actual tested revision. Record its digest,
the previous revision, Firebase release identifiers, and the deployed Git SHA in a
private operational record. Do not roll back just the encryption rules or restore
raw cloud-key publishing to accommodate an old client. If recovery fails, stop
writes and investigate while retaining original devices and backups.

## 6. Completion evidence

- Provider confirmation of WHOOP grant revocation (without credential values).
- Candidate and promoted backend revisions/digests and authentication checks.
- App-only web and Firebase rules releases; marketing unchanged.
- Updated phone version, fresh kit creation, and successful second-device recovery
  confirmed by the owner without sharing personal data or keys.
- Per-user wearable reconnection and account-isolation checks with synthetic users.

Until those results are recorded, deployment, revocation and recovery remain pending.
Keep independent BigQuery/research/log/backup retention actions separate; see the
remediation guide's limitations. Neither source pushes nor these instructions prove
those external actions happened.
