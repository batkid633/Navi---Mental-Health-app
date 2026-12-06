# Navi regression gate

Run from the repository root after every completed code change:

```bash
python verification/run.py
```

In the prepared cloud environment, first run
`source /workspace/.navi-tools/activate.sh`. This selects the installed Flutter,
Python environment, Chromium and public NLTK test corpus.

The default command runs every stage, preserves failing exit codes, and writes a
timestamped `verification/.results/<run>/summary.json`, individual logs, backend
JUnit XML, emulator JUnit XML, and Flutter `lcov.info`. Outputs and dependencies are
ignored by Git. Only `FULL GATE PASSED` with `complete: true` satisfies the gate.
`--only python`, `--only flutter`, etc. are partial diagnostics, not a replacement.
Missing tools, failed commands and skipped required emulator tests fail the gate.

## One-time setup on a fresh machine

Requirements: Python 3.12, Flutter 3.44.2/Dart 3.12, Node 22+, Java 21, Chrome or
Chromium, and the backend's system audio prerequisites (FFmpeg and libsndfile).
Use a virtual environment; do not install into system Python.

```bash
python -m pip install -r backend/requirements.txt -r verification/requirements.txt
flutter pub get --enforce-lockfile
npm ci --prefix verification --ignore-scripts --no-audit --no-fund
python verification/bootstrap.py
```

If bootstrapping the corpus at its default location, set
`NLTK_DATA` to the absolute path of `verification/.results/nltk_data` before running
the gate. If Chrome isn't discovered, set `CHROME_EXECUTABLE` to its executable.
The first emulator run downloads the public emulator binaries with the Firebase
CLI's normal integrity checks; later runs reuse their ignored cache.

No Firebase login, Google credentials, app secrets or live wearable connection is
needed. Do not substitute production credentials or projects to get a test passing.
The local emulator ports are `127.0.0.1:8086` and `127.0.0.1:9199`. Free those ports
by stopping only test processes you started; do not attach to an unknown listener.

## What runs

| Stage | Validation |
| --- | --- |
| Source/analyzer | Location-only credential check of tracked/nonignored source and Flutter analyzer; warnings/errors fail, existing informational style notices are reported |
| Backend | Existing Python suite plus real FastAPI routing/middleware, authentication on all protected routes, admin access, CORS, rate limits/timeouts, sentiment, prediction contracts, feature writes, audio cleanup, errors and redaction |
| Flutter VM | Entire Flutter test directory, including existing security, storage, flow, consent, notification, model and research tests, plus new API-client, utility and responsive-input tests |
| Browser | Real headless Chromium runs of portable encryption/recovery, tampering, feature/calendar, export, nullable-data and web capability contracts |
| Web build | Compilation of the application against an invalid test backend URL; never a production deployment |
| Firebase | Demo-only Firestore and Storage rules, account separation, encrypted-audio permissions, private token documents, beta rules, and actual server-store transaction/replay/concurrency checks |

The client API tests use a synthetic Firebase platform and `MockClient`, exercise
the actual app service methods, and check routes, authorization, parameters, error
responses and offline fallbacks. They do not call WHOOP, Google Health or OpenAI.

UI tests exercise real widgets and journal drafts on iOS/Android themes at phone,
tablet and desktop widths. Existing calendar, keyboard, audio-consent, daily signal
and refresh-flow tests run too. These tests do not use an actual phone or grant
device permissions.

## Data safety and meaningful backend isolation

`python_suite.py` copies only approved source/schema files into a temporary tree.
It never copies repository datasets, `.env`, user-runtime files, recordings, tokens
or trained model artifacts. It generates an explicitly synthetic sklearn estimator
and numeric dataset before importing the real backend. All writes and runtime logs
remain in that disposable tree; the tree is removed afterward.

The pytest guard denies network connections, access to the original checkout or
credential files, and writes outside the sandbox. A blocked operation fails the
stage even if application code catches the exception. Tests validate those guards
and the runner's handling of failed/missing subprocesses. This is an accidental
data-access guard, not a security sandbox for executing hostile third-party code.

The regular backend run intentionally skips the three server emulator tests; the
required Firebase stage then executes them and verifies that none were skipped.
Flutter VM tests use the framework's fake HTTP client. Browser cases are selected
memory-only contracts; the browser harness may load its public engine/test assets.

## Extending coverage

- Add focused behavior/regression cases under `test/` for Dart and
  `verification/python_tests/` for backend/API tests. Reuse synthetic fixtures.
- Add API routes with their intended access control: the anonymous-access matrix
  automatically discovers authenticated routes from FastAPI's real dependencies.
- Keep fixtures aligned with documented semantics. For example, verified Apple
  Health records use normalization version `2.0.0`, and SDNN must not masquerade as
  RMSSD. Do not loosen assertions to accept a bug.
- Do not remove failing tests, disable assertions, broaden credentials or read real
  datasets to produce a passing report. Explain confirmed repository defects.
- Keep tests deterministic, account-scoped and independent. Test error paths and
  missing values, not only successful responses or zero-filled defaults.

## Boundaries of the gate

Passing tests reduce regression risk; they cannot prove that no future change can
break anything. The synthetic estimator validates technical interfaces, not clinical
accuracy, real-data model quality or training provenance. No arbitrary coverage
percentage is presented as proof that every line or possible flow is tested.

Physical BLE/HealthKit/microphone behavior, OS secure storage, Android/iOS signing,
push delivery, live provider OAuth, deployed cloud IAM/rules, production migrations
and real multi-device synchronization require separate authorized integration or
device testing. Follow [device/release checks](DEVICE_CHECKS.md) when affected.
Never report those checks as passed based on mocks or a web build.

The GitHub workflow `Platform regression` runs the same full command on pushes and
pull requests. Repository administrators can make that job a required branch check;
writing this workflow does not change branch-protection settings or publish changes.
