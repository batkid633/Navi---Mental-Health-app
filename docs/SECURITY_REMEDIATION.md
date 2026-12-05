# Security remediation and rollout

Prepared 2026-12-05. These are source changes, not a production deployment or
proof that previously exposed credentials have been revoked. No real user records,
credential values, or historical token payloads were accessed during implementation.

For current deployment/access status and the original-phone recovery procedure,
follow [Deployment handoff](DEPLOYMENT_HANDOFF.md).

## Behavior preserved and intentional security changes

The existing screens, journal editing, model calculations, audio consent dialog,
and local-first storage remain. Native/web daily feature calculations now share
one implementation; file output uses the application's documents directory rather
than a developer's hardcoded repository path.

- Wearable tokens are stored per Firebase UID and provider in the server-only
  `users/{uid}/wearable_connections` subcollection. Signed OAuth state includes its
  owner and provider, expires after ten minutes, and is consumed transactionally
  once. No shared token-file or global token-secret fallback is used by the app.
  Starting another connection invalidates that user's earlier pending link.
- Existing wearable users must reconnect. Shared historical credentials cannot
  safely be assigned to individual users automatically. Backend service-account
  Firestore permissions are required; no new credentials are embedded in source.
- Cloud sync publishes fingerprints, never raw encryption keys. Use the existing
  Settings recovery-kit controls on each new device. Keep the kit and passphrase
  separately; the service cannot recover a lost device-held key for the user.
- A device already holding a legacy cloud key upgrades its manifest and stages a
  fresh key durably for new writes. Old keys stay on that device for decryption and
  are included in its newly exported recovery kit. Interrupted upgrades can resume.
  Existing cloud rewrite paths re-encrypt locally available records on sync; this
  is not a completed bulk re-encryption of every historical record or backup.
- Devices without the matching key stop sync instead of replacing the manifest or
  overwriting ciphertext. Recovery is verified before changing working local keys.
- End-to-end encryption here concerns synced journal/audio payloads and key custody.
  Server sentiment analysis receives journal text; explicitly consented audio
  analysis receives audio. Those processing operations are not end-to-end encrypted.
  Numeric backend features and operational metadata are also not encrypted with
  the client journal key. Do not market all app processing as end-to-end encrypted.
- Automatic plaintext-Hive migration accepts only matching account-owned boxes,
  preserves newer encrypted records, flushes before removing the old source, and
  cannot repeat after successful migration. Ambiguous shared/test-user boxes stay
  untouched and require an explicitly authorized ownership/recovery decision.
- Native recordings are encrypted after capture and when known local account
  recordings are opened. Interrupted sealing remains readable. Local file reads
  and deletes are restricted to application audio directories, including symlink
  checks. Live capture can temporarily contain plaintext before sealing.
- Cloud audio is fetched through the authenticated Firebase Storage SDK, restricted
  to the app's bucket, and decrypted before analysis/re-upload. Storage rules allow
  the client's encrypted octet-stream format with the expected metadata. Upload
  failures are no longer hidden behind apparently synced metadata.
- Account deletion propagates cloud/backend failures and checks HTTP status before
  removing local journals/metadata. Known recording files are removed too. Backend
  feature export/hydration/deletion handles both the canonical raw UID path and the
  historical hashed path. Wearable connection records are deleted server-side.
  Single-record cloud deletion errors are also shown; audio metadata remains until
  its cloud blob is deleted so a failed attempt can be retried. With cloud sync off,
  single-record deletion retains the existing local-only behavior.
- Authenticated backend requests require HTTPS and guard against account changes.
  This intentionally prevents sending Firebase bearer tokens to a plain HTTP host.
- Personal data exports remain explicit plaintext exports, but are no longer
  copied automatically to the clipboard. Previously exported/copied files and
  orphaned recordings are not swept by this patch.
- A location-only source credential check runs in CI. It rejects tracked credential
  paths and recognized private-key/token patterns without printing matched values.
  It does not establish that history, arbitrary opaque secrets, or deployments are
  free of credentials. Firebase client API identifiers remain expected public config.

## Actions requiring separate authorization and operational access

1. Revoke the historically committed WHOOP OAuth grant/tokens through the provider.
   Do not test or paste the old tokens. Removing files or changing `.gitignore` does
   not revoke them. Reconnect each intended user after backend rollout.
2. If authorized, plan a coordinated Git history cleanup after revocation. Account
   for existing clones, forks, archives and backups; never force-push unannounced.
3. Back up and test upgrade/recovery with synthetic accounts first. Publish the new
   app and Firestore/Storage rules together: old clients writing raw key manifests
   will be rejected by the tightened rules. Use an existing device holding the old
   key to upgrade and export a fresh recovery kit before moving to another device.
   A recovery kit made before rotation may lack the new key.
4. Deploy the backend with production authentication and required Firebase Admin
   permissions. Remove obsolete shared token bindings from the deployed config
   after confirming they are no longer used by any explicitly retained standalone
   personal scripts. Do not import shared tokens into arbitrary user accounts.
5. Decide and validate retention/deletion policies for BigQuery analytics, research
   packets, Cloud Logging, cloud snapshots/backups, old Git clones, exported files,
   and other devices. Runtime-account deletion is not a guarantee of erasure from
   those independent systems. Prior exposure of raw cloud keys cannot be undone;
   re-encryption/rotation and backup retention require a deliberate migration plan.

Do not run real-data migrations, revocation, cloud configuration changes, history
rewrites, or deployment without the user's explicit instruction for that action.

## Reproducible local checks

Use synthetic fixtures only. In the prepared cloud environment:

```bash
source /workspace/.navi-tools/activate.sh
flutter analyze --no-pub
flutter test --no-pub --reporter expanded
flutter build web --no-pub
PYTHON_DOTENV_DISABLED=1 python -m pytest -q \
  test/security_boundaries_test.py test/whoop_oauth_test.py \
  test/fitbit_oauth_test.py test/biometric_normalization_test.py \
  test/secret_retention_test.py
python tools/check_sensitive_files.py
```

The full Python application suite is not claimed here: some existing tests import
saved model artifacts or use persistent backend paths. Inspect/isolate those inputs
before running them under the repository's data-access restrictions.

For Firebase rules, use an isolated package outside the checkout with
`firebase-tools`, `@firebase/rules-unit-testing`, and `firebase`. The validation used
versions 14.27.0, 5.0.0, and 12.6.0 respectively, with Java 21. Use a temporary Firebase
config pointing at this checkout's rules, Firestore on `127.0.0.1:8086`, Storage on
`127.0.0.1:9199`, and UI disabled. Set `NAVI_FIREBASE_TEST_MODULES` to that package's
`package.json`. Set `FIREBASE_EMULATORS_PATH` and `XDG_CONFIG_HOME` to writable tool
directories. Run:

```bash
firebase emulators:exec --only firestore,storage --project demo-navi-security \
  --config /path/to/temporary-emulator-config.json \
  'node test/security_rules.cjs && node test/beta_feedback_rules.cjs'
```

Use demo projects only. The security rules test exercises 14 allowed/denied
Firestore/Storage operations; the existing beta rules test also checks journal
isolation and feedback permissions. Expected permission-denied logs are assertions,
not failed tests. Never substitute production Firebase for the emulators.

Under the same demo Firestore emulator, run
`PYTHON_DOTENV_DISABLED=1 python -m pytest -q test/security_emulator_test.py`
inside `firebase emulators:exec`. These three server-store integration tests use
anonymous emulator credentials, enforce the loopback host, and verify persisted
account/provider isolation and atomic single-use OAuth state under concurrent
callbacks. They skip outside that emulator.

Implementation validation: 71 Flutter tests, 27 targeted Python tests, the three
Python emulator tests, both Node rules scripts, and the web build passed. Analyzer
reported only the four pre-existing info-level brace-style notices (exit status 1);
there were no analyzer warnings or errors. Physical-device and production rollout
checks have not been performed.
