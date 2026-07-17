# Implementation Plan: EKS KubeAI Demos

Convert the feature design into a series of prompts for a code-generation LLM that will implement each step with incremental progress. Make sure that each prompt builds on the previous prompts, and ends with wiring things together. There should be no hanging or orphaned code that isn't integrated into a previous step. Focus ONLY on tasks that involve writing, modifying, or testing code.

## Overview

Phase 1 is script-driven only — no CI/CD. The plan starts by establishing the repo layout, shared configuration, and shared script library that every subsequent script depends on. Demo 1 (nginx + FastAPI + Postgres) is built first because it exercises the cluster and script harness end-to-end without any inference dependencies, proving the foundation before the more complex Demo 2 (llama-server on CPU + chat SPA + CloudWatch Container Insights + in-app stats panel + Karpenter) is layered on. Property tests for the 8 active correctness properties are placed as sub-tasks next to the code they cover so regressions surface immediately. Manifest static-analysis tests validate the many acceptance criteria that reduce to "the rendered YAML has property X". A cross-cutting bats-based integration harness ties it all together against a real EKS cluster. The presenter runbook is the final artifact so it references everything the earlier tasks actually built.

Languages, per design: bash for scripts (tested with bats-core), Python 3.12 for the Demo 1 FastAPI service and for property tests P1–P4/P6/P7 (`pytest` + `hypothesis`), Go for the `ttft-observer` sidecar (standard `go test`), vanilla JS in a `jsdom` environment with `fast-check` for P9, `kind` for P8, YAML/Kustomize for manifests.

## Tasks

- [ ] 1. Bootstrap repo scaffolding and shared config
  - [ ] 1.1 Create the top-level directory layout
    - Create `scripts/`, `scripts/lib/`, `manifests/base/`, `manifests/addons/`, `manifests/demo1/`, `manifests/demo2/`, `tests/bats/`, `tests/property/`, `tests/manifest/`, `tests/integration/`, `tests/example/`, `tests/smoke/`, `demo1-api/src/`, `demo1-api/tests/`, `ttft-observer/`, and the spec-relative `.kiro/specs/eks-kubeai-demos/fallback/demo1/` and `.kiro/specs/eks-kubeai-demos/fallback/demo2/` directories
    - Add a top-level `.gitignore` covering `.env.local`, tempdirs used by `models.sh`, and `__pycache__/`, `.pytest_cache/`, `node_modules/`, `dist/`
    - _Requirements: 16.1_
  - [ ] 1.2 Author `scripts/config.sh` as the single-source-of-truth environment contract
    - Set every default variable defined in the design's Config schema table (`AWS_REGION`, `CLUSTER_NAME`, `ENV_NAME`, `DEMO_TAG_KEY`, `DEMO_TAG_VALUE`, `MODEL_NAME`, `MODEL_HF_ID`, `MODEL_GGUF_FILE`, `MODEL_BUCKET` derivation, `CW_DASHBOARD_NAME`, `CONSOLIDATION_AFTER`, `WEIGHT_LOAD_TIMEOUT`, `KEEP_S3`) using `: "${VAR:=default}"` idempotent-assign syntax
    - Source `./.env.local` when present, before applying defaults, so operators can override without editing tracked files
    - Invoke `require::env` and `require::tools` (defined in task 2.4) so every script that sources `config.sh` fails fast on missing dependencies
    - _Requirements: 16.3, 16.4_

- [ ] 2. Shared script library (`scripts/lib/`)
  - [ ] 2.1 Implement `scripts/lib/log.sh`
    - Provide `log_info`, `log_warn`, `log_error` that write timestamped, step-labelled messages to stderr and reserve stdout for machine-parseable output
    - Provide the `with_step "<label>" <command...>` wrapper that runs the command, appends the label to a `failed_steps` array on non-zero exit, and returns 0 to the caller so subsequent steps still run
    - Provide `finalize_or_exit` that prints an error summary listing every element of `failed_steps` and exits 1 if the array is non-empty, or exits 0 otherwise
    - _Requirements: 1.5, 12.5_
  - [ ] 2.2 Implement `scripts/lib/aws.sh`
    - Provide `retry <max_attempts> <sleep_seconds> -- <command...>` for eventually-consistent AWS calls
    - Provide `tag_merge` that takes an input tag map and unconditionally adds `kubeai-demo=<DEMO_TAG_VALUE>`, `env=<ENV_NAME>`, `demo=<demo1|demo2|shared>`, `managed-by=scripts`
    - Provide `alb_wait_healthy <target-group-arn> <deadline-seconds>` that polls `aws elbv2 describe-target-health`, returns 0 the first time any target reports `Healthy`, and on timeout returns non-zero and emits a message that includes the most recent target-state string observed
    - Provide `rgt_query_by_tag` (Resource Groups Tagging API wrapper) used by teardown for tag-scoped discovery
    - _Requirements: 6.2, 6.3, 15.2_
  - [ ] 2.3 Implement `scripts/lib/kube.sh`
    - Provide `kube_wait_ready <namespace> <selector> <timeout>` wrapping `kubectl wait --for=condition=Ready`
    - Provide `readiness_aggregate` that accepts a map from component name to readiness boolean (via CLI args or stdin), returns 0 iff every value is true, otherwise returns non-zero and emits a message naming exactly the components whose value is false
    - Provide JSONPath helpers used by health checks and scale-to-zero waits
    - _Requirements: 13.2, 13.3, 13.4_
  - [ ] 2.4 Implement `scripts/lib/require.sh`
    - Provide `require::env <var1> <var2> ...` that collects every unset variable and exits 2 with a single message listing all of them (never one-at-a-time)
    - Provide `require::tools <tool1> <tool2> ...` for `aws`, `eksctl`, `kubectl`, `helm`, `jq`, `s5cmd`, `huggingface-cli`, `go`, `docker`
    - _Requirements: 16.4_
  - [ ]* 2.5 Bats unit tests for library helpers
    - Cover `retry` (success on first attempt, success on second attempt after a transient failure, exit non-zero after `max_attempts`), `tag_merge` (empty input, non-empty input, overrides preserved for non-identifying keys), `kube_wait_ready` argument construction, `require::env` and `require::tools` accumulating multiple missing items
    - _Requirements: 16.4_
  - [ ]* 2.6 Property test for step-failure summary correctness
    - **Property 1: Step-failure summary is correct for any subset of failing steps**
    - **Validates: Requirements 1.5, 12.5, 16.4**
    - Implemented in Python with `hypothesis`; the property drives a subprocess that sources `lib/log.sh` and invokes `with_step` for each generated step with a generated success/failure outcome, then asserts (a) exit code sign matches whether the failing subset was empty, and (b) the emitted summary lists exactly the failing subset
    - Include the tagging comment: `# Feature: eks-kubeai-demos, Property 1: Step-failure summary is correct for any subset of failing steps`
    - Minimum 200 hypothesis iterations
  - [ ]* 2.7 Property test for tag-merger identity invariant
    - **Property 7: Every AWS create call carries the identifying tag**
    - **Validates: Requirements 15.2**
    - Implemented in Python with `hypothesis`; generate arbitrary input tag maps (including empty, single-key, many-key, and maps that already include a different value for `kubeai-demo`) and assert `tag_merge` output always contains `kubeai-demo=<DEMO_TAG_VALUE>`
    - Include the tagging comment: `# Feature: eks-kubeai-demos, Property 7: Every AWS create call carries the identifying tag`
    - Minimum 200 hypothesis iterations

- [ ] 3. Cluster provisioning
  - [ ] 3.1 Author `cluster.yaml` (eksctl ClusterConfig)
    - Encode the control plane, region, Kubernetes version, `iam.withOIDC: true`, the `system` managed node group (2×`m6i.large`, on-demand, `role=system` label, tagged), and the add-ons list (`vpc-cni`, `coredns`, `kube-proxy`, `aws-ebs-csi-driver`, `metrics-server`, `amazon-cloudwatch-observability`)
    - Apply `kubeai-demo: "true"` and `env: kubeai-demo` tags at the ClusterConfig level so downstream CFN stacks inherit them
    - _Requirements: 1.1, 1.4, 15.2_
  - [ ] 3.2 Implement `scripts/cluster.sh` with `up | down | status | --help` sub-commands
    - `up` sources `config.sh`, wraps each provisioning step (`eksctl create cluster -f cluster.yaml`, `aws eks update-kubeconfig`, IAM OIDC verification) in `with_step`, and calls `finalize_or_exit`
    - Detect an already-existing cluster via `eksctl get cluster` and complete without recreating it (idempotency); `aws eks update-kubeconfig` runs unconditionally to keep the local context fresh
    - `down` invokes `eksctl delete cluster --disable-nodegroup-eviction --wait` and uses `--ignore-not-found` semantics
    - `status` is read-only
    - _Requirements: 1.1, 1.2, 1.3, 1.5, 16.1, 16.2, 16.3_

- [ ] 4. Cluster add-ons install (strict serial ordering)
  - [ ] 4.1 Author add-on values files under `manifests/addons/`
    - `aws-lb-controller-values.yaml` (IRSA service-account annotation, cluster name)
    - `karpenter-values.yaml` (IRSA, interruption queue, discovery tags `karpenter.sh/discovery=kubeai-demo`)
    - _Requirements: 1.4_
  - [ ] 4.2 Implement `scripts/addons.sh` with `up | status | reinstall <name> | --help`
    - Install in the exact serial order specified in the design: EBS CSI (already an add-on, verify Ready) → metrics-server (verify Ready) → IAM OIDC provider (via `eksctl utils associate-iam-oidc-provider`) → IRSA service accounts for AWS LB Controller, Karpenter, and `model-server` S3 reader (via `eksctl create iamserviceaccount`, upsert semantics) → AWS LB Controller Helm chart (`helm upgrade --install --wait`) → Karpenter Helm chart (`helm upgrade --install --wait`)
    - Each step wrapped in `with_step`; block on `helm --wait` and on `kubectl wait --for=condition=Available` for controller Deployments before moving to the next step
    - `reinstall <name>` uninstalls and reinstalls a single add-on without touching the others
    - _Requirements: 1.4, 1.5, 15.2, 16.1, 16.2_

- [ ] 5. Karpenter inference NodePool and EC2NodeClass manifests
  - [ ] 5.1 Author `manifests/demo2/autoscaler/ec2nodeclass.yaml`
    - `amiFamily: Bottlerocket` (the standard, non-NVIDIA variant), subnet + security-group selectors keyed on `karpenter.sh/discovery=kubeai-demo`, 40 GiB `gp3` root EBS, `karpenter.sh/discovery` and `kubeai-demo` tags on provisioned nodes
    - _Requirements: 8.1, 9.3, 15.2_
  - [ ] 5.2 Author `manifests/demo2/autoscaler/nodepool.yaml`
    - `role: inference-worker` node label, taint `demo/inference=true:NoSchedule`, instance-type requirement `In [c7i.xlarge, c7i.2xlarge, c6i.2xlarge, m7i.2xlarge]`, capacity-type `In [spot, on-demand]`, arch `amd64`
    - `disruption.consolidationPolicy: WhenEmptyOrUnderutilized`, `consolidateAfter: 60s` (sourced from `CONSOLIDATION_AFTER`), `expireAfter: 24h`
    - Cluster-wide `limits.cpu: 32` safety cap
    - _Requirements: 8.1, 8.2, 8.3, 8.4, 8.5, 15.1_

- [ ] 6. Model upload workflow (`scripts/models.sh`)
  - [ ] 6.1 Implement `scripts/models.sh` with `upload <name> | verify <name> | list | --help`
    - `upload` downloads the GGUF file via `huggingface-cli download $MODEL_HF_ID $MODEL_GGUF_FILE` to a tempdir, computes SHA-256 locally, uses `s5cmd cp` to upload the GGUF, and writes `MANIFEST.json` (schema per design §Data Models) last so its presence implies the transfer completed
    - Before uploading, read the remote `MANIFEST.json` if present and delegate the `skip | upload` decision to a pure function (`upload_decision`) implemented in the same script so it is directly testable; on any ambiguity (missing manifest, malformed manifest, describe-call failure) return `upload`
    - `verify` re-checksums the remote file and diffs against the remote manifest
    - `list` prints the current `MANIFEST.json` if any
    - Bucket creation (if `MODEL_BUCKET` does not exist) is done here with SSE-S3, all four public-access-block flags on, and identifying tags via `tag_merge`
    - _Requirements: 4.1, 4.2, 4.3, 4.4, 4.5, 15.2, 16.1, 16.2, 16.3_
  - [ ]* 6.2 Property test for the model-upload decision function
    - **Property 6: Model-upload decision function makes the correct decision from any manifest state**
    - **Validates: Requirements 4.3, 4.4**
    - Extract `upload_decision` behind a Python wrapper or reimplement it as a Python function that mirrors the bash logic exactly; `hypothesis` generates pairs of (local intended, remote observed) manifests spanning matching, differing-bytes, differing-sha, malformed JSON, absent (None), and error-returning states; assert `skip` iff every file entry matches and `upload` otherwise
    - Include the tagging comment: `# Feature: eks-kubeai-demos, Property 6: Model-upload decision function makes the correct decision from any manifest state`
    - Minimum 200 hypothesis iterations

- [ ] 7. Demo 1 FastAPI service (source + image)
  - [ ] 7.1 Author the FastAPI service under `demo1-api/`
    - `src/main.py` implementing `GET /api/messages`, `POST /api/messages`, and `GET /api/healthz` (with a `SELECT 1;` roundtrip to Postgres via `asyncpg`), plus a background `asyncio` task that pings Postgres every 15 s and logs the result (AC 2.6)
    - `Dockerfile` based on `python:3.12-slim`, single stage, non-root user, pinned dependencies (`fastapi`, `uvicorn[standard]`, `asyncpg`)
    - _Requirements: 2.2, 2.3, 2.6, 13.1_
  - [ ]* 7.2 Pytest unit tests for FastAPI handlers
    - Use `httpx.AsyncClient` and a mocked `asyncpg` pool to cover `/api/messages` GET/POST happy paths, `/api/healthz` (both success and DB-down error path), and the background health-task's periodic log line
    - _Requirements: 2.3, 2.6, 13.1_

- [ ] 8. Demo 1 Kubernetes manifests
  - [ ] 8.1 Author `manifests/demo1/frontend/`
    - `configmap-index-html.yaml` containing the single-page SPA (vanilla HTML + inline JS calling same-origin `/api/*`), `deployment.yaml` (2 replicas of `nginx:1.27-alpine` mounting the ConfigMap at `/usr/share/nginx/html`), `service.yaml` (ClusterIP :80), readiness probe `httpGet /`
    - Apply labels `kubeai-demo=true`, `demo=demo1`, `app=frontend`
    - _Requirements: 2.1, 2.2, 3.1, 3.4, 13.1_
  - [ ] 8.2 Author `manifests/demo1/api/`
    - `deployment.yaml` (2 replicas of the image built in task 7.1, readiness on `/api/healthz`, looser liveness on the same path)
    - `service.yaml` (ClusterIP :80 → container :8000)
    - A Secret template `secret-db.yaml` (name only, empty `stringData`) — the password is generated by `scripts/demo1.sh up` at deploy time and never committed
    - `DATABASE_URL` sourced from the Secret
    - _Requirements: 2.1, 2.3, 2.6, 13.1_
  - [ ] 8.3 Author `manifests/demo1/postgres/`
    - `statefulset.yaml` (1 replica of `postgres:16-alpine`, `volumeClaimTemplates` for a 5 GiB `gp3` PVC with `WaitForFirstConsumer`), `service.yaml` (headless, name `postgres`), `configmap-init.yaml` with an idempotent `CREATE TABLE IF NOT EXISTS messages …` script, readiness `exec pg_isready -U postgres`
    - _Requirements: 2.1, 2.4, 13.1_
  - [ ] 8.4 Author `manifests/demo1/ingress.yaml` and `manifests/demo1/kustomization.yaml`
    - Single ALB Ingress with two path rules (`/` → frontend Service, `/api` prefix → api Service), annotations `alb.ingress.kubernetes.io/scheme=internet-facing`, `target-type=ip`, `healthcheck-path=/api/healthz` on the API target group, `tags=kubeai-demo=true,demo=demo1`
    - `kustomization.yaml` referencing all four sub-directories and applying common labels/annotations
    - _Requirements: 2.1, 3.1, 3.4, 15.2_

- [ ] 9. Demo 1 deploy/teardown script (`scripts/demo1.sh`)
  - [ ] 9.1 Implement `scripts/demo1.sh` with `up | down | health | logs | build | --help`
    - `build` builds the image from task 7.1 (`docker build`), pushes to the registry declared in `config.sh` (either a public registry or ECR — script supports both)
    - `up` generates a random Postgres password, materializes the Secret (`kubectl create secret --dry-run=client -o yaml | kubectl apply -f -` upsert), applies `manifests/demo1/` with `kubectl apply -k`, then waits indefinitely (subject to SIGINT) for every Deployment/StatefulSet to report Ready via `readiness_aggregate`; on success prints the Frontend URL to stdout
    - `health` performs the read-only checks described in design §4.4 (never modifies state)
    - `down` runs `kubectl delete -k manifests/demo1/ --ignore-not-found`, waits for the demo1 Ingress ALB to disappear, then `kubectl delete pvc -n demo1 --all --ignore-not-found` and waits for the underlying gp3 volumes (tag-filtered) to be gone
    - `logs` tails the three components in a merged stream
    - _Requirements: 3.1, 3.2, 3.3, 3.4, 3.5, 13.1, 13.2, 13.3, 13.4, 13.5, 15.2, 16.1, 16.2, 16.3_
  - [ ]* 9.2 Property test for message persistence across pod restart
    - **Property 8: Message persistence survives datastore pod restart**
    - **Validates: Requirements 2.4, 2.5**
    - Runs against a local `kind` cluster (via `pytest-kubernetes` or a fixture that spins up `kind` on demand) with a `hostPath` StorageClass substituted for EBS to keep iteration cost bounded; `hypothesis` generates lists of message strings (non-empty UTF-8, length ≤ 4096 bytes) that are POSTed via the API's ClusterIP, then the Postgres pod is deleted and awaited-Ready, then GET returns the same set byte-identically
    - Include the tagging comment: `# Feature: eks-kubeai-demos, Property 8: Message persistence survives datastore pod restart`
    - Minimum 20 hypothesis iterations (documented in the test file; slower iteration cost than pure-function properties)

- [ ] 10. Checkpoint — Demo 1 running end-to-end
  - Ensure all tests pass, ask the user if questions arise.

- [ ] 11. TTFT observer sidecar (Go)
  - [ ] 11.1 Implement `ttft-observer/main.go` (~200 LOC)
    - Listens on `:8080`, proxies `/v1/*` requests to `http://127.0.0.1:8000/v1/*`
    - For `POST /v1/chat/completions` with `stream: true`: parses the SSE stream from upstream, records `t_start` when the request body is read and `t_first_token` on the first `data:` frame whose `choices[0].delta.content` is a non-empty string (not merely any `data:` frame), counts content frames until end of stream to derive tokens/sec, and streams every frame through unmodified
    - Appends each completed request to a fixed-size in-memory ring buffer (last 50 requests); observations with a zero TTFT are stored with an `"artifact": true` marker (design §3.4)
    - `GET /stats` on `:8080` returns JSON with `last` (`ttft_seconds`, `tokens_per_second`, `completed_at`), `totals` (`requests`, `tokens`), and `recent` (the ring buffer entries, each carrying the `artifact` flag)
    - `/healthz` on `:8080` returns 200 iff a background goroutine has confirmed upstream `/health` in the last 5 s
    - _Requirements: 10.2, 10.3, 10.5, 10.6_
  - [ ] 11.2 Author `ttft-observer/Dockerfile`
    - Multi-stage build (`golang:1.22-alpine` builder + `gcr.io/distroless/static-debian12:nonroot` runtime), CGO disabled, static binary, resulting image ≤ ~40 MiB compressed
    - _Requirements: 9.3, 10.2_
  - [ ]* 11.3 Go unit tests for the SSE parser and TTFT observation
    - Standard `go test` covering: SSE frames without content are not counted as the first token, SSE frames with content are, `[DONE]` sentinel does not increment token count, malformed JSON frames are logged and skipped without crashing the stream, the recorded `ttft_seconds` matches the elapsed time within a tolerance, and a zero-TTFT observation is stored in the ring buffer with `"artifact": true`
    - _Requirements: 10.3, 10.5_

- [ ] 12. Chat UI SPA source
  - [ ] 12.1 Author the Chat UI SPA
    - A single `index.html` embedding vanilla JS that POSTs to same-origin `/v1/chat/completions` with `stream: true`, reads the response body via `fetch` + `ReadableStream` + a `TextDecoder`, parses SSE frames incrementally, and after each frame appends the frame's `choices[0].delta.content` to a `<div id="response">` such that the rendered text equals the concatenation of all deltas received so far
    - On non-2xx, render the response body into an error banner element without breaking the page
    - Polls same-origin `GET /stats` every 2 s and renders a live stats panel: latest TTFT, tokens/sec, total requests, and a small sparkline of recent TTFT values; entries flagged `"artifact": true` (zero TTFT) are excluded from the sparkline and shown only as a warning count; when `/stats` is unreachable (model scaled to zero) the panel shows "model offline" instead of erroring
    - The file is authored as a standalone HTML file under `chat-ui/index.html` (the ConfigMap that ships it is authored in task 13.3)
    - _Requirements: 7.1, 7.2, 7.3, 7.4, 10.3, 10.5, 10.6_
  - [ ]* 12.2 Property test for the SPA stream-consumer render invariant
    - **Property 9: Chat SPA renders the concatenation of streamed tokens after each frame**
    - **Validates: Requirements 7.3**
    - Vitest + `fast-check` + `jsdom`; extract the SPA's stream-consumer function so it can be exercised from a test harness that feeds it a `hypothesis`-style sequence of SSE frame strings and asserts, after processing each frame k of n, that `document.getElementById('response').textContent === t₁ + t₂ + … + tₖ`
    - Include the tagging comment: `// Feature: eks-kubeai-demos, Property 9: Chat SPA renders the concatenation of streamed tokens after each frame`
    - Minimum 200 fast-check iterations

- [ ] 13. Demo 2 Kubernetes manifests
  - [ ] 13.1 Author the Model_Server pod spec at `manifests/demo2/model-server/deployment.yaml`
    - Init container `weight-streamer` (`peakcom/s5cmd:v2.2.2`, `s5cmd cp --concurrency 32 s3://$MODEL_BUCKET/models/$MODEL_NAME/$MODEL_GGUF_FILE /models/`, memory-backed `emptyDir` mount at `/models`, resource requests `cpu: 2, memory: 512Mi`, IRSA via pod service account)
    - Main container `llama-server` (`ghcr.io/ggerganov/llama.cpp:server` pinned to a specific tag) with the args block from design §3.3 (`--model /models/... --ctx-size 4096 --n-threads 8 --n-threads-batch 8 --batch-size 512 --parallel 1 --chat-template chatml`), `requests: {cpu: 6, memory: 4Gi}`, `limits: {cpu: 8, memory: 6Gi}`
    - Sidecar container `ttft-observer` (image built in task 11.2), `requests: {cpu: 100m, memory: 64Mi}`
    - `nodeSelector: {role: inference-worker}`, toleration for `demo/inference=true:NoSchedule`
    - `startupProbe` on port 8000 `/health` (`failureThreshold: 24, periodSeconds: 5`), `readinessProbe` (`periodSeconds: 5, failureThreshold: 3`), `livenessProbe` with `initialDelaySeconds: $WEIGHT_LOAD_TIMEOUT`
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 8.1, 9.1, 9.2, 9.3, 13.1_
  - [ ] 13.2 Author Service + IRSA ServiceAccount
    - `service.yaml` targeting the sidecar on port 8080 (the client-facing entrypoint) — the main container's 8000 is deliberately not exposed at Service level, only in-pod
    - `serviceaccount-irsa.yaml` with an `eks.amazonaws.com/role-arn` annotation placeholder that `scripts/demo2.sh up` patches with the actual role ARN (matched to the read-only S3 policy created by task 4.2)
    - _Requirements: 4.5, 5.3, 6.1, 10.2, 15.2_
  - [ ] 13.3 Author Chat_UI manifests under `manifests/demo2/chat-ui/`
    - `configmap-spa.yaml` embedding the HTML/JS from task 12.1
    - `deployment.yaml` (1 replica of `nginx:1.27-alpine` mounting the ConfigMap), `service.yaml` (ClusterIP :80), readiness `httpGet /`
    - _Requirements: 7.1, 13.1_
  - [ ] 13.4 Author `manifests/demo2/cloudwatch-dashboard.json` template
    - A CloudWatch dashboard JSON template with `${AWS_REGION}` / `${CLUSTER_NAME}` placeholders containing the three widgets enumerated in design §3.8: cluster node count (Container Insights `cluster_node_count`), Model_Server pod CPU (Container Insights `pod_cpu_utilization` filtered to namespace `demo2`), and ALB request count (`RequestCount` for the demo2 load balancer)
    - Rendered and published by `scripts/demo2.sh up` via `aws cloudwatch put-dashboard --dashboard-name $CW_DASHBOARD_NAME` (idempotent — put overwrites)
    - _Requirements: 10.1, 10.4_
  - [ ] 13.5 Author `manifests/demo2/ingress.yaml` and `manifests/demo2/kustomization.yaml`
    - Ingress with `group.name: demo2` co-locating chat UI and inference on one ALB, path rules `/v1`, `/healthz`, and `/stats` → model-server Service :8080, `/` → chat-ui Service :80; annotations for `target-type=ip`, `idle_timeout.timeout_seconds=900`, health check on `/healthz` with 10s interval and threshold-2, tags `kubeai-demo=true,demo=demo2`
    - `kustomization.yaml` referencing all demo2 sub-directories (model-server, chat-ui, autoscaler, ingress) and applying common labels
    - _Requirements: 6.1, 6.4, 11.1, 11.4, 15.2_

- [x] 14. ~~Envoy inference-gate (feature-flagged)~~ (removed)
  - [x] 14.1 ~~Author `manifests/demo2/inference-gate/`~~ (removed)
    - Removed — inference-gate descoped 2026-07-16; revised AC 6.5 (immediate 503) is ALB-native, verified in integration tests.
  - [x]* 14.2 ~~Property test for the inference-gate wait/timeout state machine~~ (removed)
    - Removed — inference-gate descoped 2026-07-16; revised AC 6.5 (immediate 503) is ALB-native, verified in integration tests.

- [ ] 15. Demo 2 deploy/teardown script (`scripts/demo2.sh`)
  - [ ] 15.1 Implement `scripts/demo2.sh` with `up | down | health | scale-zero | scale-up | warm | wait-ingress | logs | --help`
    - `up` applies `manifests/demo2/` with `kubectl apply -k`, patches the IRSA ServiceAccount annotation with the model-server role ARN, renders `manifests/demo2/cloudwatch-dashboard.json` and publishes it via `aws cloudwatch put-dashboard --dashboard-name $CW_DASHBOARD_NAME`, waits (via `readiness_aggregate`) for chat-ui and (once Karpenter has provisioned a node) the model-server Deployment to be Ready, then calls `wait-ingress` and on success prints the Chat_UI URL, CloudWatch dashboard URL, and Inference_Endpoint URL to stdout
    - `wait-ingress` calls `alb_wait_healthy` from `lib/aws.sh` with a 10-minute deadline
    - `scale-zero` scales the Model_Server Deployment to zero, then blocks until `readyReplicas==0` and no nodes remain that carry the `karpenter.sh/nodepool=inference` label, timing out at `2 * consolidateAfter + 60s`
    - `scale-up` sets replicas to a configurable N (default 1); `warm` scales to 1, waits for Ready via the cold-start timeout, then sends a "hello" chat completion via `curl` to seed the KV cache and populate the TTFT panel
    - `health` is read-only and additionally exercises a synthetic `GET /healthz` against the ALB
    - `down` deletes the Kustomize root, waits for the ALB, and lets Karpenter consolidate
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 6.1, 6.2, 6.3, 6.4, 8.2, 8.5, 9.1, 9.3, 10.4, 11.1, 11.2, 11.3, 11.4, 13.1, 13.2, 13.3, 13.4, 13.5, 15.1, 15.3, 15.4, 16.1, 16.2, 16.3_
  - [ ]* 15.2 Property test for readiness aggregation
    - **Property 2: Readiness aggregation returns success iff every component is Ready**
    - **Validates: Requirements 13.2, 13.3, 13.4**
    - Python `hypothesis` drives a subprocess that sources `lib/kube.sh` and invokes `readiness_aggregate` with a generated component→bool map (empty map is a corner case documented in the test), asserting exit-code sign and the exact set of components named in the error message
    - Include the tagging comment: `# Feature: eks-kubeai-demos, Property 2: Readiness aggregation returns success iff every component is Ready`
    - Minimum 200 hypothesis iterations
  - [ ]* 15.3 Property test for the ALB wait polling function
    - **Property 4: ALB wait polling function is correct**
    - **Validates: Requirements 6.2, 6.3**
    - Python `hypothesis` generates a sequence of target-health observations (mixing `Healthy`, `Unhealthy`, `Draining`, `Initial`, `Unused`) delivered through a stub for `aws elbv2 describe-target-health` and asserts `alb_wait_healthy` returns 0 iff at least one `Healthy` observation arrives before the deadline, otherwise non-zero with the most recent target-state string in the error message
    - Include the tagging comment: `# Feature: eks-kubeai-demos, Property 4: ALB wait polling function is correct`
    - Minimum 200 hypothesis iterations

- [ ] 16. Teardown script (`scripts/teardown.sh`)
  - [ ] 16.1 Implement `scripts/teardown.sh` with `--workloads | --all | --dry-run | --help`
    - `--workloads` performs the ordered deletion from design §5.1 (kubectl delete demo2 root plus `aws cloudwatch delete-dashboards --dashboard-names $CW_DASHBOARD_NAME` → wait for ALB gone → kubectl delete demo1 root → wait for demo1 ALB → delete demo1 PVCs → wait for tag-filtered EBS volumes to disappear); every step uses `with_step` so failures accumulate rather than short-circuit, and every delete carries `--ignore-not-found` or its AWS equivalent for full re-run idempotency
    - `--all` runs `--workloads` first, then uninstalls Helm charts (karpenter, aws-load-balancer-controller), deletes the Container Insights log groups (`aws logs delete-log-group` for `/aws/containerinsights/$CLUSTER_NAME/*`), deletes IRSA service accounts + IAM roles via `eksctl delete iamserviceaccount --all`, runs `eksctl delete cluster --disable-nodegroup-eviction --wait`, empties + deletes the S3 bucket unless `KEEP_S3=true`, and performs a final Resource Groups Tagging API sweep for anything still tagged `kubeai-demo=true` in region (emits WARN and lists ARNs)
    - The resource-selection function that decides which AWS resources any given step is allowed to touch is factored out as a pure function (`teardown_select_resources`) so it can be property-tested — it takes as input the RGT response plus the scope flag and returns a filtered ARN list
    - `--dry-run` prints the resource list that `teardown_select_resources` returns without performing any delete
    - _Requirements: 12.1, 12.2, 12.3, 12.4, 12.5, 12.6, 15.2, 16.1, 16.2, 16.3_
  - [ ]* 16.2 Property test for the teardown resource-selection function
    - **Property 3: Teardown resource-selection is correct for a given scope**
    - **Validates: Requirements 12.1, 12.2**
    - Python `hypothesis` generates sets of AWS-resource-shaped dicts each carrying a `(tag, kubernetes-scope | aws-scope, demo)` triple (including untagged distractors, resources tagged for other environments, and resources with malformed tags) and both scope values (`--workloads`, `--all`); asserts the returned ARN set is exactly the resources with `kubeai-demo=true` and — for `--workloads` — a `demo` tag in `{demo1, demo2}`
    - Include the tagging comment: `# Feature: eks-kubeai-demos, Property 3: Teardown resource-selection is correct for a given scope`
    - Minimum 200 hypothesis iterations

- [ ] 17. Fallback assets workflow
  - [ ] 17.1 Author `.kiro/specs/eks-kubeai-demos/fallback/FALLBACK.md` and placeholder screenshot files
    - `FALLBACK.md` is a numbered table mapping each presenter step (per demo) to a screenshot filename and a one-sentence caption, exactly following the layout in design §6, plus a "last captured" timestamp line the capture script updates
    - Create zero-byte placeholder `.png` files at each referenced path (`fallback/demo1/01-cluster-nodes.png`, ..., `fallback/demo2/04-scale-to-zero.png`) so `verify` has a non-empty existence check to pass immediately after scaffolding; capture will overwrite them with real PNGs
    - _Requirements: 14.1, 14.2, 14.3_
  - [ ] 17.2 Implement `scripts/fallback.sh` with `capture | verify | --help`
    - `capture` orchestrates a full dry-run: `cluster.sh up` (idempotent), `demo1.sh up`, capture demo1 screenshots via `chromium --headless --screenshot` for the browser panels and `termshot`/`carbon-now` for terminal outputs, `demo1.sh down`, `demo2.sh up`, `demo2.sh warm`, screenshot the Chat UI mid-stream, wait for the stats panel and CloudWatch dashboard metrics to populate then screenshot (`03-stats-panel-cloudwatch.png`), `demo2.sh scale-zero` and screenshot the before/after node list, write all files into the spec's `fallback/` tree, update `FALLBACK.md`'s "last captured" timestamp
    - `verify` walks `FALLBACK.md` and confirms every referenced file exists and is a syntactically valid PNG (first-8-bytes signature check is enough)
    - _Requirements: 14.4_

- [ ] 18. Cross-cutting automated test suites
  - [ ] 18.1 Manifest static-analysis tests
    - `tests/manifest/test_demo1.py`: shells out to `kubectl kustomize manifests/demo1/`, parses the YAML with `PyYAML`, asserts (a) every Deployment/StatefulSet has both readiness and liveness probes, (b) the Ingress carries `target-type=ip` and `kubeai-demo=true` tags, (c) common label `kubeai-demo=true` is applied to every object, (d) the PVC is `gp3`
    - `tests/manifest/test_demo2.py`: same shell-out to `manifests/demo2/`, asserts (a) `nodeSelector: role=inference-worker` and the `demo/inference=true:NoSchedule` toleration on the Model_Server pod, (b) `target-type=ip` and `idle_timeout.timeout_seconds=900` on the Ingress, (c) IRSA annotation shape on the model-server ServiceAccount, (d) the SPA `index.html` contains the stats panel markup and the zero-TTFT artifact exclusion, and `manifests/demo2/cloudwatch-dashboard.json` parses as JSON and contains a node-count widget and a pod-CPU widget, (e) llama-server args include `--n-threads 8`, (f) the `weight-streamer` init container mounts a `medium: Memory` emptyDir at `/models`, (g) the IAM policy attached to the model-server role grants `s3:GetObject` + `s3:ListBucket` and denies `s3:PutObject`/`s3:DeleteObject` (deny is proven by absence in an Allow-only policy)
    - _Requirements: 2.1, 2.2, 4.5, 5.1, 5.6, 6.1, 8.1, 9.2, 9.3, 10.2, 10.3, 10.6, 13.1, 14.1, 14.2, 14.3, 15.2, 16.1_
  - [ ] 18.2 Integration smoke test harness (bats, real EKS)
    - `tests/integration/cluster.bats`: `cluster.sh up` on a clean env asserts Ready node count ≥ 2; second run asserts idempotency (exit 0, no CFN changes); addons all Available
    - `tests/integration/demo1.bats`: `demo1.sh up` on a prepared cluster asserts total wall-clock ≤ 4 minutes (AC 3.5), then a scripted POST/GET roundtrip via the ALB URL asserts submitted value visible within 3 s (AC 2.5), then `demo1.sh down` asserts cluster returns to demo1-empty state
    - `tests/integration/demo2.bats`: `demo2.sh up` with `MODEL_BUCKET` already populated asserts total scripted rehearsal path (up + warm + observe TTFT metric present + scale-zero) fits within 5 minutes (AC 11.3), asserts cold-start TTFT ≤ 120 s (AC 9.1) sampled 3 times, asserts inference node count drops to 0 within `2 * consolidateAfter + 60s` after `scale-zero` (AC 8.5, 15.4)
    - Mark every long-running assertion (>60 s wall-clock) in the bats file with a comment header `# LONG-RUNNING: requires real EKS`; the harness supports a `SKIP_LONG=1` env var so contributors can run only the fast subset locally
    - _Requirements: 1.1, 1.2, 2.5, 3.5, 8.2, 8.3, 8.4, 8.5, 9.1, 10.5, 11.3, 12.6, 15.1, 15.4_

- [ ] 19. Presenter runbook (top-level `README.md`)
  - Author the top-level `README.md` capturing: exact order of scripts for a cold provisioning (`cluster.sh up` → `addons.sh up` → `models.sh upload` → `demo1.sh up` → `demo2.sh up` → `demo2.sh warm`); pre-talk checklist (kubeconfig context, `.env.local` override, S3 model upload verified via `models.sh verify`, ALB pre-warmed by leaving `demo2.sh up` running with `scale-zero` applied); live-demo commands (Demo 1 `kubectl apply -k manifests/demo1/`, Demo 2 `demo2.sh warm` and the chat URL); cost expectations (single-digit dollars for rehearsal + live, per design's Risk Register); teardown reminders (`teardown.sh --workloads` between rehearsals, `teardown.sh --all` after the talk); pointers to `FALLBACK.md` and the `scripts/*.sh --help` outputs
  - _Requirements: 14.3, 16.1, 16.2_

- [ ] 20. Final checkpoint — full test suite green
  - Ensure all tests pass, ask the user if questions arise.

## Notes

- Tasks marked with `*` are optional test tasks and can be skipped for a faster MVP; core implementation tasks are never marked optional.
- The 8 active correctness properties from the design (P5 removed — inference-gate descoped 2026-07-16; P6–P9 numbering retained) are attached to the code they cover: P1 and P7 to `scripts/lib/` (task 2); P6 to `models.sh` (task 6); P8 to `demo1.sh` (task 9); P9 to the Chat UI SPA (task 12); P2 and P4 to `demo2.sh` (task 15); P3 to `teardown.sh` (task 16).
- Every property test includes the required `# Feature: eks-kubeai-demos, Property N: <title>` tagging comment (or `//` in JS).
- Demo 1 is fully finished (task 10 checkpoint) before Demo 2 begins so the script harness, cluster provisioning, and lib helpers are proven against a simpler workload first.
- Manifest static-analysis and integration tests are cross-cutting rather than per-component so a single test module keeps assertions for a given demo in one place.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["2.1", "2.2", "2.3", "2.4", "3.1", "4.1", "5.1", "5.2", "7.1", "8.1", "8.2", "8.3", "8.4", "11.1", "11.2", "12.1", "13.1", "13.2", "13.3", "13.4", "13.5", "17.1"] },
    { "id": 3, "tasks": ["2.5", "2.6", "2.7", "3.2", "4.2", "6.1", "7.2", "9.1", "11.3", "12.2", "15.1", "16.1", "17.2", "18.1"] },
    { "id": 4, "tasks": ["6.2", "9.2", "15.2", "15.3", "16.2", "18.2"] }
  ]
}
```
