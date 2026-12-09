# Vertex AI insight migration

Prepared source migration; not a claim of deployment or live provider validation.
The Flutter API and UI stay unchanged. The existing optional insight path uses
Google-hosted Gemini on Vertex AI, billed to the GCP project rather than an OpenAI
account. This is managed inference, not a self-hosted model or a model training job.
The v2 forecast's existing deterministic insight remains unchanged.

## Runtime configuration

Set `LLM_PROVIDER=vertex`, `VERTEX_PROJECT_ID`, `VERTEX_LOCATION=global`, and
`VERTEX_MODEL=gemini-3.1-flash-lite`. The global URL is
`https://aiplatform.googleapis.com/v1/projects/PROJECT/locations/global/publishers/google/models/gemini-3.1-flash-lite:generateContent`.
The Cloud Run service may stay in `us-central1`; the inference location is separate.
Global routing is explicit and does not guarantee US-only processing or residency.
Review consent/privacy disclosures before routing any real health summaries globally.
No implicit regional-to-global fallback exists. The source retains the prior
Gemini 2.5 Flash-Lite regional request shape for compatibility; this does not prove
that older model is still accessible. Gemini 3.1 Flash-Lite requires explicit
`global` selection in this integration, and uses `thinkingConfig.thinkingLevel=MINIMAL`
instead of the older `thinkingBudget` setting. Other models and arbitrary hosts
remain rejected before allowance reservation. Live schema/model validation remains
required; mocked tests are not proof of provider acceptance.

Unset provider (or `LLM_PROVIDER=local`) uses the local supportive fallback.
No automatic OpenAI fallback exists, even if old keys remain configured.
Production templates contain the global 3.1 configuration. Existing OpenAI secret
resources are not deleted by this change; remove obsolete bindings separately.
Non-success provider errors expose only HTTP status and a validated error enum;
provider messages, bodies, headers and prompt contents are not included.

The backend uses Application Default Credentials from Cloud Run's attached service
account. Do not create/download service-account keys or add credentials to Flutter.
No user IDs, journal prose, audio, tokens or recovery material enter prompts.
Numeric health summaries are still sensitive and leave the backend for Google;
review user consent/privacy disclosure and Google processing/retention terms before
turning on production inference. This is not end-to-end encrypted inference.

## Owner rollout checklist

1. Select the billing project and model/location; enable `aiplatform.googleapis.com`.
   These actions incur GCP charges and require an authorized cloud operator.
2. Grant only the backend runtime service account Vertex inference access in that
   project (standard starting role: `roles/aiplatform.user`; assess a custom role
   limited to required prediction permissions). Preserve existing Firebase and
   other required permissions; never grant Owner/Editor for this migration.
3. Build/deploy a staging revision using the normal backend deployment pipeline,
   the runtime identity, and the four variables above. No OpenAI key is needed.
   Do not apply the entire legacy multi-resource `cloud-run-config.yaml` blindly;
   it includes unrelated resources. Use the env file with the reviewed pipeline.
4. With synthetic accounts, exercise authenticated `/predict/tomorrow` on the v1
   path; v2 deliberately uses its existing deterministic insight. Verify both a
   successful global generation and local fallback under denied access/quota/
   timeout. Confirm unauthenticated requests remain rejected. Do not log prompts,
   model responses or auth headers. Mocked tests do not prove live model quality.
5. Review supportive language and prediction alignment, then gradually move traffic.
   Roll back with `LLM_PROVIDER=local` or the prior tested revision. Remove obsolete
   OpenAI bindings and revoke the old key through its owner as a separate action.

## Scaling and cost limits

Vertex managed inference scales independently of Cloud Run. Each call has an
explicit timeout, a 512-token output cap, no generation retries, no redirects, and
falls back locally on provider errors, blocked responses or truncated generation.
The owner's target is **no more than $3 USD/month additional spend**. This is a
cost-control target, not a guaranteed GCP invoice cap. The selected
`gemini-3.1-flash-lite` request permits at most 8,000 UTF-8 bytes of prompt,
512 output tokens and minimal thinking. The legacy regional 2.5 model remains
allowlisted for existing configurations, with thinking disabled. UTF-8 bytes are
not a measured token count; output-token handling and thinking must also be
confirmed with the current provider contract.

The owner supplied a Google search summary quoting standard pricing of $0.25 per
million input tokens and $1.50 per million output tokens for 3.1 Flash-Lite.
These rates have NOT been independently verified against Google's official price
sheet. As an illustration at those rates, 200 calls with 8,000 input tokens and
512 billed output tokens each would cost approximately $0.55 in inference charges.
This is an estimate using assumed token counts, not a dollar spending cap. Verify
current official rates and billable thinking/output limits before production;
leave room within the $3 target for infrastructure, storage, logging and taxes.
Do not treat the search summary's billing/error statements as a verified contract.

A Firestore transaction reserves a slot **before** provider authentication/call.
All replicas, workers, revisions and models share `_navi_llm_budget/YYYY-MM` in the
Vertex project. The hard ceilings are 200 attempts/month and 20/day (UTC), reducible
with `LLM_MONTHLY_CALL_LIMIT` and `LLM_DAILY_CALL_LIMIT`; zero disables paid calls.
Bad configuration, corrupt counters or unavailable Firestore fail closed to local
text. Reservations are never refunded on timeouts/provider errors. Never delete or
reset the current month's document on redeploy. This ledger contains counters and
a date only, no UID, journal or health data. Client rules deny all access.

Use the project's existing Firestore database; do not provision another database or
VM/GPU. The runtime identity needs transactional read/write access to this counter
(the existing backend already uses server Firestore; verify its permissions). No
new persistent service is required. Firestore operations, Cloud Run, logs, builds,
network, tax/currency and other project workloads have their own charges. Excess
requests still incur infrastructure costs: apply an upstream/shared request limit
before opening access broadly. This application allowance cannot enforce a $3
whole-project hard spending cap or stop other clients using the same Vertex project.

Do not raise Cloud Run instance limits/min instances for this migration. Preserve
scale-to-zero when already configured. Configure a $3 **Vertex-scoped** billing
alert after confirming the billing account/service filter; it is an alert, not a
stop switch and does not include all backend overhead. Do not accidentally apply a
$3 whole-project budget to existing unrelated services. Monitor metadata-only usage
and lower limits if overhead approaches the target. `LLM_PROVIDER=local` is the
immediate zero-inference-cost option.

**Durable storage is a scale-out prerequisite for the whole backend.** User features,
logs and insight caches currently use container-local files. They are neither shared
between replicas nor durable across restarts. The LLM transport is stateless, but
this patch does not migrate user data or make the entire backend horizontally safe.
Do not increase replicas or claim durable cross-device backend operation until an
explicitly authorized storage migration preserves account isolation, deletion and
consent. The current cache key now includes provider/model/region/project/prompt version,
so old OpenAI responses are not reused. A durable cache must also enforce TTL and
user ownership and avoid storing raw prompts. Cache misses currently may cause
repeat paid inference; fallback results may remain cached under existing behavior.

## Validation

Run `python verification/run.py` after activating the prepared tools. The suite
mocks Google authentication and HTTP, validates prompt privacy, explicit global and legacy regional routing,
timeouts, output/error handling and existing client contracts. No Google identity,
real records or paid inference is needed. Real GCP deployment/load checks remain
separate operator steps. No IAM changes, API activation or deployment are performed
by the test runner.

## gcloud handoff (deployment currently blocked by missing identity)

The CLI is installed at
`/workspace/.navi-tools/gcloud-install/google-cloud-sdk/bin/gcloud`.
The environment identity configuration is empty/read-only. A separate empty,
writable CLI config was used to verify that no active account is available; it
contains no login credentials. Prefer connecting an authorized environment GCP
identity. Alternatively, the owner can run `gcloud auth login` interactively in a
private terminal with a writable `CLOUDSDK_CONFIG`; never paste codes/tokens into
chat. Connecting an identity does not require downloading a service-account key.

After authentication, these commands select only non-secret deployment metadata:

```bash
NAVI_PROJECT=project-bc878e6c-6f53-4f24-88a
NAVI_REGION=us-central1
NAVI_SERVICE=navi-backend
gcloud projects describe "$NAVI_PROJECT" --format='value(projectId)'
gcloud run services describe "$NAVI_SERVICE" --project="$NAVI_PROJECT" \
  --region="$NAVI_REGION" --format='value(spec.template.spec.serviceAccountName)'
```

Verify the returned runtime identity before the authorized operator executes:

```bash
gcloud services enable aiplatform.googleapis.com --project="$NAVI_PROJECT"
# NAVI_RUNTIME_SA must be the verified existing runtime service-account email.
gcloud projects add-iam-policy-binding "$NAVI_PROJECT" \
  --member="serviceAccount:$NAVI_RUNTIME_SA" --role=roles/aiplatform.user --condition=None
```

Verify existing Firestore access separately; do not grant broad new storage roles
without reviewing the current IAM binding. Then build the tested code through the
reviewed backend pipeline. Do not run `gcloud run deploy --source .` on this checkout:
the legacy Docker build copies `backend/data` and model artifacts, which may contain
sensitive inputs. Use an approved image artifact with a curated build context; data
access or copying is not authorized by the LLM migration.

With `NAVI_APPROVED_IMAGE` set to that image's immutable digest, stage a revision:

```bash
gcloud run deploy "$NAVI_SERVICE" --project="$NAVI_PROJECT" --region="$NAVI_REGION" \
  --image="$NAVI_APPROVED_IMAGE" --no-traffic \
  --update-env-vars="LLM_PROVIDER=vertex,VERTEX_PROJECT_ID=$NAVI_PROJECT,VERTEX_LOCATION=global,VERTEX_MODEL=gemini-3.1-flash-lite,LLM_MONTHLY_CALL_LIMIT=200,LLM_DAILY_CALL_LIMIT=20"
```

This preserves unrelated environment variables, authentication and existing
instance settings. It does not make the staged code live. Inspect/test the staged
revision with synthetic inputs, verify live pricing, then shift traffic through the
normal release process. Keep a prior revision for rollback; avoid copying secrets
from service descriptions. Do not call the actual forecast against real user data
as a smoke test. Live CLI configuration/deployment, pricing and model quality remain
**unrun/unverified** until an identity and an approved build artifact are available.

## Owner-reported staging checks and remaining work

The owner reported that source commit `6f159b7` built successfully and staged as
`navi-backend-00018-kuw` with zero production traffic, while
`navi-backend-v2exp-20261117` retained 100%. Health/readiness returned 200 and an
unauthenticated prediction returned 401. A synthetic job first revealed missing
Firestore transaction permissions for the attached runtime account. After the
owner's IAM correction, it reached Vertex and received 404 for the 2.5 model at
`us-central1`. Catalog listing succeeded after explicitly selecting the CLI quota
project; catalog `CAN_PREDICT` alone does not certify regional/project access.

This correction needs a fresh source-only image and zero-traffic revision with
`VERTEX_MODEL=gemini-3.1-flash-lite` and `VERTEX_LOCATION=global`. Changing only
environment variables on the old image will fail its old allowlist/location checks.
Retain the existing Firestore counter namespace so rebuilds do not reset usage.
Use fabricated inputs and the actual runtime identity for the next synthetic smoke
test; do not read real journal/user records. Verify live model/payload acceptance,
current pricing and global-routing suitability before moving production traffic.
The Google API to enable remains `aiplatform.googleapis.com`.
