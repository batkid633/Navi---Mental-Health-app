# Navi Personal: agent instructions

Applies throughout this repository. Read this file before working; follow any
additional instructions in the directory you change. User instructions define
the task's scope. Access to a tool, account, or file is not permission to use data.

## Project and goals

Navi is a Flutter + FastAPI mental health journaling and self-insight app, currently
an advanced MVP/beta candidate. It supports local-first journals, audio reflections,
Firebase sync, wearable metrics, exploratory mood predictions, and optional LLM
insights. It is not a diagnosis, treatment, or emergency service.

Priorities, in order:

1. Protect sensitive data, consent, account separation, and reliable deletion.
2. Preserve local-first/offline behavior and dependable sync across devices.
3. Make small, reviewable improvements with meaningful, synthetic-data validation.
4. Keep model limitations visible and avoid unsupported clinical claims.
5. Reduce duplicated logic without broad rewrites or changing unrelated behavior.

Respect `LICENSE.txt`: this is a custom personal/noncommercial license, not MIT.

## Repository map

- `lib/`: Flutter UI, models, services, local Hive storage, cloud sync, encryption.
- `backend/`: FastAPI, Firebase authentication, user data, wearable OAuth, analytics.
- `backend/ml/`: prediction, feature processing, audio analysis, optional LLM calls.
- `test/`: Flutter and Python tests; inspect fixtures and external calls before use.
- `firestore.rules`, `storage.rules`: client access controls; Admin SDK bypasses them.
- `docs/`: security, privacy, monitoring, research, and operational documentation.
- `navi_ml/`: standalone data/wearable scripts; do not run them as routine setup.
- Platform folders: native build configuration. iOS requires macOS.

## Strict data and credential boundaries

- Without explicit user instruction covering the data source and operation, DO NOT
  read, query, download, decrypt, export, copy, upload, alter, or delete real user,
  health, journal, audio, biometric, research, analytics, or production data.
- Treat datasets and model-training inputs as potentially real, even when committed
  to Git. Never assume CSVs, logs, backups, exports, or recordings are synthetic.
  Use code/schema definitions and clearly synthetic fixtures instead.
- Do not open credential files, `.env` values, token stores, secure storage, private
  keys, recovery kits, or Secret Manager values without explicit authorization.
  Never dump the environment. Check only necessary variable names/presence.
- A code/security audit permits source review and redacted detection of suspected
  secrets, not disclosure or use of credentials or browsing private data. Secret
  scans must output locations/types only, never matched values. If a sensitive file
  is detected, stop content inspection and report its location without its payload.
- Never test discovered tokens against a service. Do not rotate/revoke credentials,
  rewrite Git history, change IAM, deploy rules, or access cloud consoles on your own.
- Do not send sensitive content to external APIs, LLMs, telemetry, clipboard, tickets,
  screenshots, chat, or Git. Use fabricated examples and redact incident evidence.
- Running the app may connect to the production backend or Firebase. Inspect and
  explicitly isolate destinations before running it, migrations, sync, or integration
  tests. Use emulators/mocks and temporary synthetic storage; never production data.
- Never weaken authentication, account scoping, encryption, TLS verification, rules,
  or consent checks to make a build/test pass. If blocked, report the exact prerequisite.
- Explicit authorization is limited to its stated task. If additional sensitive
  access is necessary, explain the source, operation, and purpose and ask first;
  continue independent work that does not require it. Never ask for secret values in chat.

## Audit before every edit

1. Establish the requested behavior and acceptance criteria. A review-only request
   authorizes no edits. Do not silently turn audit findings into fixes.
2. Check Git status and applicable instructions; preserve existing user changes.
3. Read the relevant implementation, callers, tests, and configuration. Trace account
   ownership, inputs/outputs, persistence, network destinations, logging, and deletion
   when affected. Do not read real records to understand the implementation.
4. State the finding and intended scope briefly before editing. Distinguish confirmed
   code defects from hypotheses and unverified deployment settings. A scoped code-fix
   request needs no additional approval unless it crosses a data/access boundary.
5. Implement the smallest coherent change. Avoid unrelated formatting, dependency
   upgrades, lockfile churn, generated-file edits, or speculative refactors.
6. Run focused checks with synthetic data. Add regression tests for substantive
   behavioral/security fixes. Review the final diff and report what changed, what
   ran, and remaining limitations. Do not label skipped/failed checks as passed.

## Keep context and token usage small

- Start with `rg --files` and scoped `rg -n` searches, then read bounded relevant
  sections. Read `README.md` and specific docs as needed, not the whole repository.
- Exclude build outputs, SDKs, caches, generated code, lockfiles, binary/model files,
  datasets, and logs from broad content searches unless specifically needed/authorized.
- Batch independent lookups, reuse findings, and keep command output bounded. Inspect
  relevant failure excerpts instead of repeatedly dumping entire logs or files.
- Keep updates and final reports concise; cite files/lines rather than pasting source.
  Do not sacrifice necessary security analysis or validation to save tokens.
- Use subagents only when the user explicitly requests delegation/parallel agents;
  provide narrowly scoped tasks and minimal context, never sensitive records/secrets.

## Development and validation

Use the existing checkout. Cloud tasks are isolated; do not create a worktree unless
requested. In the prepared cloud environment, if present:

```bash
source /workspace/.navi-tools/activate.sh
```

Flutter 3.44.2 was verified with the current lockfile. Prefer locked dependency
restoration (`flutter pub get --enforce-lockfile`); do not upgrade Flutter implicitly.
Choose checks appropriate to the change, e.g. `flutter analyze --no-pub`, targeted
`flutter test --no-pub test/<file>.dart`, or relevant Python tests using the prepared
virtual environment. Inspect test setup for live services and persistent writes first.
Use `flutter build web --no-pub` when web compatibility is affected. Keep unauthenticated
development backends bound to loopback; never deploy local auth-disabled settings.

## Security audit follow-up (2026-12-05)

These are source-review findings to revalidate before fixing, not claims about the
deployed service or authorization to inspect data. Prioritize:
- Historical WHOOP credential exposure: owner-led revocation and history remediation.
- Global wearable token storage and OAuth state lacking per-user binding.
- Raw cloud encryption keys stored alongside ciphertext in Firestore.
- Shared legacy-box migration crossing accounts and reimporting deleted entries.
- Silent/unchecked deletion failures, inconsistent Firestore user document paths,
  and local recordings left behind after bulk metadata deletion.
- Encrypted audio MIME type conflicting with Storage rules; swallowed upload errors.
- Plaintext exports automatically copied to clipboard.
- Duplicated native/web ML export calculations and a hardcoded Windows export path.

See `docs/SECURITY_REMEDIATION.md` for prepared fixes, validation commands, migration
constraints, and owner actions still required. Source changes do not prove deployment.

Do not bundle these into unrelated UI changes. Validate account isolation, failure
paths, and device behavior with synthetic users before claiming a fix complete.

## Git and publication

Keep source edits separate from deployment and environment publication. Do not
commit, push, merge, deploy, publish, or rewrite history unless the user requests it.
Before an authorized push, review the exact staged diff for secrets, personal data,
generated files, and unrelated work. Never force-push or include unrelated user edits
without explicit authorization. Report the branch, commit, and push result accurately.

## Required regression gate after every code change

After every completed code change, and before reporting completion, committing or
pushing, run from the repository root:

```bash
python verification/run.py
```

In the prepared cloud environment, source `/workspace/.navi-tools/activate.sh`
first. Follow `verification/README.md` to install missing prerequisites. The full
gate includes source/analyzer checks, isolated synthetic backend tests, the entire
Flutter suite, Chromium contracts, a web build, and Firebase emulator checks.

Require `FULL GATE PASSED` and `complete: true` in the current run's summary. Partial
`--only` runs, missing tools, skipped required emulator checks and old reports do
not satisfy this requirement. Fix regressions and rerun the affected checks, then
the full gate; never disable assertions or use production data/credentials to pass.
Add meaningful regression tests for changed behavior and failure paths.

Report actual passed/failed/skipped/unrun results and the report location. Passing
unit/mocked tests does not certify physical devices, live OAuth, cloud deployment,
clinical accuracy or every possible flow. When changes affect those boundaries,
also follow `verification/DEVICE_CHECKS.md`; disclose unavailable device/integration
checks explicitly. Continue to honor all data-access and deployment restrictions.
