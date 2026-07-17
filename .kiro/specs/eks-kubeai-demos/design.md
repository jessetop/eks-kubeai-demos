# Design Document

## Overview

This design specifies a single-EKS-cluster environment that hosts two independently-deployable demos for a KubeAI tech talk. Phase 1 is **script-driven only**: no CI/CD, no GitOps, no operator patterns. The presenter runs shell scripts under a top-level `scripts/` directory to bring the cluster up, deploy each demo, run rehearsals, scale to zero, and tear down.

The two demos share one EKS cluster, one config file, and one script harness, but are deployed into separate Kubernetes namespaces and are lifecycled independently.

- **Demo 1 – "Deploy an App on EKS"** (4-minute live budget): a real three-tier application (static frontend + Python API + Postgres datastore backed by a PVC). Deployed with `kubectl apply -k` in front of the audience. Shows the declarative Kubernetes loop, health-gated rollouts, and stateful storage. Unchanged from previous design revisions.
- **Demo 2 – "Serve a Model on EKS"** (5-minute live budget, 120s cold-start budget inside it): a **CPU-only** inference stack. `llama.cpp` server ([`llama-server`](https://github.com/ggerganov/llama.cpp)) hosts a **Qwen2.5-1.5B-Instruct** model quantized to **Q4_K_M** GGUF, running on Karpenter-provisioned x86 compute nodes (c7i/c6i/m7i family). Weights are streamed from S3 into the pod's memory-backed ephemeral volume at startup. The Model_Server sits behind an ALB Ingress and speaks the OpenAI chat completions API with SSE streaming. A minimal chat SPA with a built-in live stats panel (time-to-first-token, tokens/sec) is also deployed, and CloudWatch Container Insights provides the cluster-level dashboard. Karpenter scales the inference node group to zero when the Model_Server Deployment goes to zero replicas.

### Accelerator and observability choices (deliberate, cost-driven)

The requirements were originally drafted assuming a GPU implementation (vLLM on a `g5`-family node) with a Prometheus/Grafana metrics stack. Both have been revised (2026-07-16, presenter-approved): the requirements are now accelerator-neutral ("inference nodes"), and observability is CloudWatch Container Insights plus an in-app stats panel — Grafana was removed from the talk, and the CPU/GPU distinction is not audience-visible or explicitly demoed. CPU inference of a small quantized model keeps the demo runnable for single-digit dollars.

The **audience-visible** story is unchanged: pods pending → Karpenter provisions node → streamed responses → live time-to-first-token in the chat UI → node count visible in CloudWatch → scale to zero within one consolidation window. The talking track calls out "CPU inference of a small quantized model" once at the start of Demo 2.

Non-negotiable properties baked into this design:

1. **Idempotency** — every `up` script converges to the same steady state whether the resources already exist or not; every `down` script converges to "gone" whether resources are present or not.
2. **Tag-scoped teardown safety** — every AWS resource created by these scripts is tagged with `kubeai-demo=<env-name>`; teardown only touches resources bearing that tag.
3. **Health-gated success** — a deploy script never exits 0 unless every component under its scope reports Ready.
4. **Fallback resilience** — every audience-visible step has a pre-captured screenshot in `spec/fallback/` mapped in `FALLBACK.md`.

Research findings that informed the design:

- **eksctl vs Terraform vs CDK for Phase 1**: eksctl's `ClusterConfig` YAML declaratively models control plane, node groups, IAM, and add-ons; `eksctl create cluster` is natively idempotent (skips existing clusters) and `eksctl delete cluster` handles ordered deletion. Terraform and CDK are stronger for team-wide production IaC but add state management overhead that fights the "just run scripts" Phase-1 goal. eksctl selected.
- **CPU serving stack choice**: two viable options — Ollama and `llama-server` from llama.cpp. Both expose OpenAI-compatible `/v1/chat/completions` with SSE streaming. `llama-server` is selected because (a) it is a single small statically-linked binary (~80 MB image compressed) so image pull cost is minimal for cold start, (b) it does not embed a model manager the way Ollama does — models are simply GGUF files on disk, cleanly separating the "streamed from S3" story from the runtime, (c) its `/health` endpoint gives a clean readiness signal once weights are loaded.
- **Model choice**: **Qwen2.5-1.5B-Instruct-Q4_K_M** (Apache 2.0, ~986 MiB GGUF). See §Components §3.1 for the head-to-head against `qwen2.5:0.5b`, `tinyllama:1.1b`, and `phi3:mini` and the reasoning that fixed this choice.
- **Karpenter v1** (GA October 2024): `NodePool` + `EC2NodeClass` CRDs. Consolidation policy `WhenEmptyOrUnderutilized` with `consolidateAfter: 60s` gives a scale-to-zero window short enough to demonstrate live. The Karpenter NodePool is CPU-only in this design — no GPU NodePool exists.
- **AWS Load Balancer Controller** (v2.8+): supports `target-type: ip` (required for pod-mode routing) and streaming responses when `idle_timeout.timeout_seconds` is raised (default 60s is too short for streaming chat completions).
- **TTFT observability**: a tiny sidecar (`ttft-observer`) sits between the ALB and `llama-server`, watches the SSE stream, and records per-request TTFT and tokens/sec in an in-memory ring buffer exposed as a JSON `/stats` endpoint. The Chat_UI polls `/stats` and renders a live stats panel — this is the source of record for AC 10.2/10.3/10.5. Cluster-level metrics (node count, pod CPU) come from CloudWatch Container Insights (`amazon-cloudwatch-observability` EKS add-on), which is the first observability item the talk's slide 31 names. No Prometheus, Grafana, or exporters are deployed.

## Architecture

### Shared Infrastructure

```mermaid
graph TB
  subgraph AWS["AWS Account (tag: kubeai-demo=<env>)"]
    subgraph VPC["VPC (eksctl-managed, 2 AZs)"]
      subgraph EKS["EKS Cluster: kubeai-demo"]
        subgraph SysNG["System NodeGroup (m6i.large x2, on-demand)"]
          CoreDNS[CoreDNS]
          LBC[AWS LB Controller]
          Karpenter[Karpenter Controller]
          CWAgent[CloudWatch agent DS  Container Insights ]
        end
        subgraph InfNodes["Karpenter-provisioned inference nodes (c7i.2xlarge, spot+on-demand)"]
          LlamaSrv[llama-server Model_Server]
          TTFT[ttft-observer sidecar]
        end
        subgraph Demo1NS["Namespace: demo1"]
          FE[nginx frontend]
          API[FastAPI]
          PG[Postgres + PVC]
        end
        subgraph Demo2NS["Namespace: demo2"]
          ChatUI[Chat SPA]
        end
      end
    end
    ALB1[ALB: demo1-frontend]
    ALB2[ALB: demo2-chat + demo2-inference]
    S3[(S3: model-weights bucket)]
    ECR[(ECR: private images  optional )]
    IAMRoles[IAM Roles + IRSA]
  end
  Operator[Presenter Browser] -->|HTTPS| ALB1
  Operator -->|HTTPS| ALB2
  LlamaSrv -.->|s3:GetObject via IRSA| S3
  ALB1 -->|target-type=ip| FE
  ALB2 -->|target-type=ip| ChatUI
  ALB2 -->|target-type=ip| TTFT
  TTFT --> LlamaSrv
  Karpenter -->|CreateFleet| InfNodes
  CWAgent -->|node + pod metrics| CW[(CloudWatch  Container Insights )]
  Operator -->|CloudWatch dashboard| CW
```

Design decisions:

- **One cluster, two namespaces** (`demo1`, `demo2`). Simpler than two clusters, and the tech talk narrative is "same cluster, two workloads."
- **Two-AZ VPC via eksctl** (default). Enough for ALB (which requires ≥2 subnets in ≥2 AZs). Public + private subnets; workloads run on private, ALBs on public.
- **System NodeGroup** is a managed node group of 2× `m6i.large` on-demand instances. Sized to host: coredns, kube-proxy (as add-ons), AWS LB Controller, Karpenter controller, the CloudWatch agent (Container Insights add-on), the Demo 1 workloads, and the Chat_UI Deployment. `m6i.large` gives 2 vCPU / 8 GiB — generous headroom now that no Prometheus/Grafana stack runs on-cluster.
- **Inference capacity is Karpenter-managed only** — there is no static inference node group. The system NodeGroup is tainted-free but has a `role=system` label so the Model_Server NodePool's `nodeSelector` never lands there. This is what makes scale-to-zero visible: when the Model_Server has 0 replicas, the inference node terminates.
- **Add-on install order** (strictly serial; each script blocks until Ready):
  1. Cluster + system nodegroup (`eksctl create cluster -f cluster.yaml`)
  2. `aws-ebs-csi-driver` (add-on, needed by Postgres PVC)
  3. `metrics-server` (add-on, for `kubectl top` and HPA if used)
  4. `amazon-cloudwatch-observability` (add-on — Container Insights; its agent DaemonSet must tolerate the `demo/inference` taint so inference nodes report metrics)
  5. IAM OIDC provider (eksctl)
  6. IRSA service accounts (AWS LB Controller, Karpenter, `llama-server` S3-reader)
  7. AWS Load Balancer Controller (Helm)
  8. Karpenter (Helm) + default `EC2NodeClass` + inference `NodePool`

Notably absent versus the prior GPU design: no DCGM Exporter DaemonSet, no NVIDIA device plugin, no Mountpoint-for-S3 CSI fallback — and no kube-prometheus-stack: Grafana was dropped from the talk, so on-cluster Prometheus/Grafana is replaced by CloudWatch Container Insights plus the in-app stats panel. This removes the heaviest Helm release from the install path entirely.

### Demo 1 Architecture

```mermaid
graph LR
  Browser[Operator Browser] -->|HTTPS| ALB[ALB Ingress]
  ALB -->|/| FE["nginx Deployment<br/>static HTML+JS SPA"]
  FE -.->|JS fetch same-origin /api| ALB
  ALB -->|/api| API["FastAPI Deployment<br/>Python 3.12"]
  API -->|TCP 5432| PG["Postgres 16 StatefulSet<br/>1 replica"]
  PG --> PVC[(PVC: 5Gi gp3)]
  API -.->|/healthz every 15s| PG
```

Design decisions:

- **Frontend**: nginx serving a static HTML/JS SPA. No build step. The page loads a message board that lists rows from Postgres and lets the operator submit a new one. Chosen because it renders instantly, has zero dependencies, and is trivial to fallback-screenshot.
- **API**: FastAPI (Python 3.12, uvicorn). Two endpoints: `GET /api/messages` (returns all rows) and `POST /api/messages` (inserts a row). Health probe at `/api/healthz` performs a `SELECT 1` against Postgres (satisfies AC 2.6 — the API health-checks the datastore independently of user requests, via a background asyncio task and via the readiness probe every 15s).
- **Datastore**: Postgres 16 (official `postgres:16-alpine` image) as a StatefulSet with a single replica. A single-replica StatefulSet backed by a PVC gives us stable network identity, ordered restart, and volume reuse — exactly what AC 2.4 requires.
- **Storage**: A 5 GiB `gp3` PersistentVolumeClaim via the default `gp3` StorageClass created by `aws-ebs-csi-driver`. WaitForFirstConsumer binding mode so the volume is created in the same AZ as the pod.
- **Ingress**: One ALB, path-routed. `/` → nginx, `/api/*` → FastAPI. Same origin avoids CORS entirely.
- **Kustomize** as the manifest tool (no Helm for Demo 1) — deliberate: `kubectl apply -k demo1/` is the exact command the audience sees, matching the "declarative loop" narrative.

Why Postgres over Redis: the requirements' AC 2.4 talks about "records" surviving pod restart. Postgres makes the persistence narrative unambiguous (a table, rows, ACID) and takes essentially the same time to schedule as Redis on this size. The alpine image is ~85 MiB.

Demo 1 is unchanged from the previous design revision; no GPU/CPU trade-off applies here.

### Demo 2 Architecture

```mermaid
graph TB
  subgraph Browser["Operator Browser"]
    ChatSPA[Chat SPA served by nginx]
  end
  Browser -->|HTTPS /| ALB2[ALB: demo2]
  Browser -->|HTTPS /v1/*  streamed | ALB2

  subgraph SystemNodes["System NodeGroup"]
    ChatUINginx[Chat_UI nginx Deployment]
    CWAgent1[CloudWatch agent DS]
  end

  subgraph InfNode["Karpenter inference node (c7i.2xlarge, 8 vCPU, 16 GiB)"]
    subgraph InfPod["Model_Server Pod (two containers)"]
      TTFT[ttft-observer sidecar<br/>:8080 proxy + /stats JSON]
      LlamaSrv[llama-server<br/>--model qwen2.5-1.5b-Q4_K_M.gguf<br/>:8000 OpenAI API]
    end
    InitCtr[Init container<br/>s5cmd<br/>S3 → /models emptyDir]
    CWAgent2[CloudWatch agent DS]
  end

  ALB2 -->|path: /| ChatUINginx
  ALB2 -->|path: /v1/*| SvcMS[Service: model-server:8080]
  SvcMS --> TTFT
  TTFT -->|proxy /v1/*| LlamaSrv

  InitCtr <-.->|s3:GetObject<br/>parallel range GETs via IRSA| S3["S3: model-weights/qwen2.5-1.5b/*"]

  Karpenter[Karpenter Controller] -->|watches unschedulable pods| InfPod
  Karpenter -->|EC2 CreateFleet| InfNode

  Browser -->|poll /stats every 2s| ALB2
  ALB2 -->|path: /stats| SvcMS
  CWAgent1 --> CW[(CloudWatch<br/>Container Insights)]
  CWAgent2 --> CW
```

Request flow, cold start:

1. Presenter sends a chat completion request from the SPA.
2. ALB forwards `/v1/chat/completions` to the `model-server` Service. No endpoints exist (0 pods).
3. ALB returns 503 immediately (AC 6.5). The presenter has already run `scripts/demo2.sh scale-up` in a side terminal, or a helper `scripts/demo2.sh warm` that scales the Deployment to 1 and then re-sends.
4. Karpenter sees the pending Model_Server pod, provisions a `c7i.2xlarge` node (~30–50 s).
5. Node bootstraps: kubelet starts, image pulls in parallel (~8–15 s with a ~80 MiB compressed `llama.cpp:server` image and a ~40 MiB `ttft-observer` image).
6. Init container `weight-streamer` uses `s5cmd cp --concurrency 32` (or `runai-model-streamer` when configured) to stream the ~986 MiB GGUF file from S3 into a memory-backed `emptyDir` at `/models` (~3–8 s over an S3 gateway VPC endpoint on the c7i's 12.5 Gbps NIC).
7. `llama-server` container starts, `mmap`s the GGUF file, warms the tokenizer and computes a small dummy prompt to warm KV cache (~2–4 s).
8. Readiness probe passes. Endpoint becomes healthy in ALB target group. Next request streams the first token.

Cold-start budget (CPU inference of a small Q4 quantized model — the rebuilt table):

| Stage | Typical | Worst-case | Mitigation |
|---|---|---|---|
| Karpenter decision → EC2 launch | 5–10 s | 20 s | `consolidateAfter: 60s` (no batching penalty) |
| EC2 boot + kubelet ready | 20–30 s | 45 s | Bottlerocket AMI (Karpenter default), no NVIDIA driver init on CPU nodes (saves ~10 s vs GPU AMI) |
| Image pull (llama-server + ttft-observer) | 8–15 s | 25 s | Small images (~80 MiB + ~40 MiB compressed); parallel layer pulls; Amazon ECR pull-through cache configurable but not required |
| Init container: weight stream from S3 (986 MiB) | 3–8 s | 15 s | `s5cmd` with concurrency=32; S3 gateway VPC endpoint (no NAT); same region; memory-backed `emptyDir` avoids EBS IOPS |
| llama-server engine init + mmap + tokenizer + KV warm | 2–4 s | 8 s | Q4_K_M mmap is nearly instant; `--n-threads 8` fixed to match c7i.2xlarge vCPU count; no CUDA graph capture (obviously) |
| ALB target health first-pass | 10–15 s | 30 s | Health check every 10 s, healthy threshold 2 |
| **Total (typical)** | **48–82 s** | 143 s | — |

The typical case lands ~40 s under the 120 s budget. Even the worst case fits inside 150 s and is comfortably under the 5-minute Demo 2 wall-clock envelope.

**Token throughput on stage**: on a `c7i.2xlarge` (Sapphire Rapids, AVX-512 VNNI, 8 vCPU), Qwen2.5-1.5B-Instruct Q4_K_M sustains approximately **30–45 tokens/second** during generation with `--n-threads 8` and `--batch-size 512`. At 30 tok/s the audience sees text streaming faster than a human reads — the "live token streaming" impression is preserved. Prompt processing (prefill) for a typical 30-token chat prompt completes in ~200–400 ms; this **is** the TTFT that the stats panel reports and is well below what the audience perceives as "instant."

To reliably beat 120 s on stage, the design uses these techniques together:

- Model size capped at ~1 GiB (Q4_K_M of a 1.5B model) so weight transfer < 10 s and mmap is instant.
- llama.cpp image kept minimal — just the `server` binary and its runtime deps; no Python, no model-management CLI.
- No CUDA graph capture (CPU-only). No accelerator driver init.
- `--n-threads 8` and `--n-threads-batch 8` fixed to match the c7i.2xlarge vCPU count; no auto-detection variance.
- Karpenter `NodePool` includes `c7i.2xlarge`, `c7i.xlarge`, `c6i.2xlarge`, `m7i.2xlarge` for wider spot availability at a similar price/performance profile.

If the typical path lands at ~65 s we have ~55 s of budget slack for stage jitter. If image pull cache-misses we still land under 150 s and rely on `Fallback_Assets` if we exceed the audience's patience.

## Components and Interfaces

### 1. Cluster_Provisioner

**Tool**: eksctl (v0.190+).

**Justification**: Phase 1 explicitly excludes CI/CD and prefers direct scripting. eksctl's `ClusterConfig` YAML is:
- Declarative (matches the "config in a file, not in arguments" spirit of AC 16.3).
- Natively idempotent — `eksctl create cluster -f cluster.yaml` no-ops on existing clusters and reports what would change; `eksctl create iamserviceaccount` upserts.
- Handles ordered teardown via `eksctl delete cluster --disable-nodegroup-eviction --wait`, which correctly deletes CloudFormation stacks in reverse dependency order.
- Zero external state (no Terraform state bucket to manage).

Terraform and CDK are stronger for shared team ownership but add setup burden that isn't paid back in Phase 1. If Phase 2 introduces GitOps, migrating from eksctl to Terraform is a well-trodden path (the eksctl output is fully expressible in `terraform-aws-modules/eks`).

**cluster.yaml sketch** (values that will appear):

```yaml
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata:
  name: kubeai-demo
  region: us-west-2
  version: "1.34"
  tags:
    kubeai-demo: "true"
    env: "kubeai-demo"
iam:
  withOIDC: true
managedNodeGroups:
  - name: system
    instanceType: m6i.large
    desiredCapacity: 2
    minSize: 2
    maxSize: 4
    volumeSize: 40
    labels: { role: system }
    tags:
      kubeai-demo: "true"
addons:
  - name: vpc-cni
  - name: coredns
  - name: kube-proxy
  - name: aws-ebs-csi-driver
  - name: metrics-server
  - name: amazon-cloudwatch-observability
```

Karpenter and AWS LB Controller are installed via Helm after cluster creation (they require IRSA that's easier to bind post-cluster).

**Add-on install order and blocking behavior**: as listed in §Shared Infrastructure. Each add-on install waits (`kubectl rollout status` or `helm --wait`) before the next begins. This deliberate serialization keeps failure modes debuggable at the cost of ~30 s vs a parallel install — acceptable because provisioning is a one-time operation.

**Continue-on-failure behavior** (AC 1.5): the cluster script tracks a `failed_steps=()` bash array. Every step runs inside a wrapper that appends its name to the array on failure but does not exit. At the end, if the array is non-empty, the script prints a summary and exits 1.

### 2. Demo 1 Multi-Tier App

**Frontend (`nginx-frontend`)**
- Image: `nginx:1.27-alpine`
- ConfigMap with the SPA (single `index.html` + inline JS). Mounted at `/usr/share/nginx/html`.
- Deployment: 2 replicas for HA visual.
- Readiness: `httpGet /` at port 80.
- Service: ClusterIP, port 80.

**API (`fastapi-api`)**
- Image: a small custom image `demo1-api:v1` built from `python:3.12-slim` with `fastapi`, `uvicorn`, `asyncpg`. Image is built and pushed by `scripts/demo1.sh build` (or pre-pushed to a public registry that the presenter can rely on — decision deferred to script-writing task, but the design supports both).
- Endpoints: `GET /api/messages`, `POST /api/messages`, `GET /api/healthz`.
- Environment: `DATABASE_URL` sourced from a Secret (`demo1-db-creds`).
- Deployment: 2 replicas.
- Readiness: `httpGet /api/healthz` — this endpoint performs a `SELECT 1;` against Postgres, so a Ready API implies the datastore is reachable (AC 2.6).
- Liveness: same path but with a looser `failureThreshold: 5`.
- Background health task: an `asyncio` task pings Postgres every 15 s and logs the result (satisfies AC 2.6's request-independent health check).

**Datastore (`postgres`)**
- Image: `postgres:16-alpine`
- StatefulSet, 1 replica, `serviceName: postgres`.
- `volumeClaimTemplates`: 5Gi `gp3`.
- Init: a ConfigMap script creates the `messages` table on first boot (idempotent `CREATE TABLE IF NOT EXISTS`).
- Password: generated by `scripts/demo1.sh up` and stored in a Kubernetes Secret — never in git.
- Readiness: `exec pg_isready -U postgres`.

**Ingress**: one ALB Ingress `demo1` with two rules (`/` and `/api/*`). Annotations:

```
alb.ingress.kubernetes.io/scheme: internet-facing
alb.ingress.kubernetes.io/target-type: ip
alb.ingress.kubernetes.io/healthcheck-path: /api/healthz  # for the API TG; default / for frontend TG
alb.ingress.kubernetes.io/tags: kubeai-demo=true,demo=demo1
```

**Request flow** (AC 2.5):
1. Browser POSTs `/api/messages` with a message body.
2. ALB routes to FastAPI Service, which selects a Ready pod.
3. FastAPI inserts a row via `asyncpg` (`INSERT ... RETURNING id, created_at`).
4. On commit, the API responds 201 with the persisted row.
5. Browser re-fetches `GET /api/messages` and renders the list.
6. End-to-end target: under 3 seconds on the system nodegroup.

### 3. Demo 2 Inference Stack

#### 3.1 Model choice

**Selected: Qwen2.5-1.5B-Instruct, Q4_K_M GGUF quantization** (Apache 2.0, ~986 MiB on disk, 32K context, published as [`Qwen/Qwen2.5-1.5B-Instruct-GGUF`](https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF) on Hugging Face).

Compared to alternatives on `c7i.2xlarge` (8 vCPU Sapphire Rapids, AVX-512 VNNI):

| Model (GGUF, Q4_K_M) | Size on disk | Load + warm | Gen throughput (tok/s) | On-stage intelligibility |
|---|---|---|---|---|
| `qwen2.5:0.5b` (Qwen2.5-0.5B-Instruct) | ~380 MiB | ~2 s | 60–90 | Coherent but noticeably terse; can drift on multi-turn |
| `tinyllama:1.1b` (TinyLlama-1.1B-Chat) | ~670 MiB | ~3 s | 45–70 | Chatty but weaker instruction-following than Qwen2.5 |
| **`qwen2.5:1.5b`** (Qwen2.5-1.5B-Instruct) — **selected** | **~986 MiB** | **~4 s** | **30–45** | **Reads well; clear responses to "explain X in one paragraph"** |
| `phi3:mini` (Phi-3-mini-4k, 3.8B) | ~2.3 GiB | ~10 s | 12–20 | Best output quality but under 20 tok/s **feels slow** on stage — audience perceives "typing" not "streaming" |

Qwen2.5-1.5B-Instruct-Q4_K_M wins because (a) Apache 2.0 removes access friction, (b) sub-1 GiB weight streams from S3 in seconds, (c) 30–45 tok/s crosses the perceptual threshold where token streaming looks live rather than slow, (d) Qwen2.5's instruction-following is strong enough for the polished chat responses the audience expects to see. `phi3:mini` would produce better answers but its 12–20 tok/s generation feels sluggish, and the "look at this streaming" narrative depends on tokens arriving faster than the audience reads them.

Model swap is a one-line change (`MODEL_NAME`, `MODEL_HF_ID`, and the GGUF filename in the llama-server args). The design is not coupled to a specific model — any GGUF that fits under ~4 GiB and runs above 20 tok/s on c7i.2xlarge is a drop-in replacement.

#### 3.2 Model_Weights_Store (S3)

**Bucket layout**:

```
s3://kubeai-demo-<account-id>-<region>/
  models/
    qwen2.5-1.5b-instruct-Q4_K_M/
      qwen2.5-1.5b-instruct-q4_k_m.gguf       # the single weight file
      tokenizer.json                          # optional; llama.cpp reads tokenizer from GGUF metadata
      MANIFEST.json                           # our sha256 + total-bytes, written by upload script
```

Unlike the multi-shard safetensors layout for a 7B fp16 model, a Q4 GGUF is a **single** file of just under 1 GiB. That drastically simplifies the streaming story.

**Bucket properties**:
- Regional to match the cluster region (avoids cross-region egress).
- **S3 Gateway VPC Endpoint** created by eksctl in the cluster VPC — puts S3 traffic on the AWS backbone, no NAT egress cost, higher achievable throughput.
- Versioning: off (weights are immutable per-model-version; use a distinct prefix per version).
- Server-side encryption: SSE-S3 (AES-256) default. No customer keys needed.
- Public access: all four public-access-block flags on.
- Tags: `kubeai-demo=true`.

**Upload script (`scripts/models.sh upload qwen2.5-1.5b-instruct-Q4_K_M`)**:
1. Uses `huggingface-cli download Qwen/Qwen2.5-1.5B-Instruct-GGUF qwen2.5-1.5b-instruct-q4_k_m.gguf` to a local temp dir.
2. Uses `s5cmd cp` to upload with parallelism.
3. Computes SHA-256 of the file locally, writes `MANIFEST.json` with `{ file, sha256, bytes }`, uploads it **last**.
4. On second run: reads the remote `MANIFEST.json`, compares to a locally-recomputed one for the same source. If identical, exits 0 without uploading (AC 4.3). If it cannot fetch or parse the remote manifest, proceeds to upload (AC 4.4).

#### 3.3 Model_Server (llama-server Deployment)

**Image**: `ghcr.io/ggerganov/llama.cpp:server` (or a specific tag such as `server-b3894` pinned in the manifest).

**Args** (`llama-server` shape):

```
--model /models/qwen2.5-1.5b-instruct-q4_k_m.gguf
--alias qwen2.5-1.5b-instruct
--host 0.0.0.0
--port 8000
--ctx-size 4096
--n-threads 8
--n-threads-batch 8
--batch-size 512
--parallel 1
--api-key-file /etc/llama/api-key    # optional; empty by default in the demo
--chat-template chatml               # matches Qwen2.5's expected template
```

Per-request metrics (TTFT, tokens/sec) are measured by the `ttft-observer` sidecar (§3.4) rather than scraped from llama-server — there is no Prometheus in this design.

**Init container `weight-streamer`**:
- Image: `peakcom/s5cmd:v2.2.2` (small, statically linked).
- Command: `s5cmd cp --concurrency 32 s3://$MODEL_BUCKET/models/$MODEL_NAME/qwen2.5-1.5b-instruct-q4_k_m.gguf /models/`.
- Mounts an `emptyDir` with `medium: Memory` at `/models`. Memory-backed volume gives ~15 GB/s effective throughput to the mmap on load, and avoids EBS IOPS charges during cold start.
- IRSA-authenticated via the pod's service account (no static credentials). AC 9.2 says weights are "streamed ... rather than downloaded to local disk before load" — the memory-backed volume satisfies "rather than local disk" (no EBS write), and the init-container streams as it goes rather than staging a copy.

An alternative single-container variant using `runai-model-streamer` was considered (which mmaps directly from S3 with parallel range GETs, no local file). It works but adds a Python dependency to the llama-server image; the init-container-plus-emptyDir path is cleaner and adds only ~3–8 s to cold start.

**Environment (main container)**:
- `LLAMA_CACHE=/models` (unused for llama.cpp server, present for future Ollama fallback).
- No AWS credentials in the main container — only the init container needs S3, via IRSA.

**IRSA**: a service account `model-server` in `demo2` namespace, bound to an IAM role whose policy is:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["s3:GetObject", "s3:ListBucket"],
    "Resource": [
      "arn:aws:s3:::kubeai-demo-<id>-<region>",
      "arn:aws:s3:::kubeai-demo-<id>-<region>/models/*"
    ]
  }]
}
```

No `s3:PutObject`, no `s3:DeleteObject` — read-only, satisfying AC 4.5.

**Resources**:
- Init container `weight-streamer`: `cpu: 2`, `memory: 512Mi`, `emptyDir.sizeLimit: 2Gi`.
- Main container `llama-server`: `requests: { cpu: 6, memory: 4Gi }`, `limits: { cpu: 8, memory: 6Gi }`. On `c7i.2xlarge` (8 vCPU, 16 GiB) this reserves the whole node's compute for inference without approaching the memory limit — the mmap'd model shares OS page cache with the memfs `emptyDir`.
- Ephemeral-storage requests kept tiny (2 GiB) because the weight file is in a memory-backed volume, not on disk.
- Sidecar `ttft-observer`: `requests: { cpu: 100m, memory: 64Mi }`.

**Node selection**:
- `nodeSelector: { role: inference-worker }`.
- Toleration for taint `demo/inference=true:NoSchedule` set by the NodePool.

**Probes**:
- `startupProbe` on `/health` — `llama-server` exposes `/health` returning `{"status":"ok"}` once the model is loaded. `failureThreshold: 24`, `periodSeconds: 5` → 120 s max startup, generous versus the 4-8 s typical.
- `readinessProbe` on `/health`, `periodSeconds: 5`, `failureThreshold: 3`.
- `livenessProbe` on `/health`, `periodSeconds: 30`, `failureThreshold: 3`, with `initialDelaySeconds: 120` so the liveness probe never fires during initial weight load (AC 5.6 says liveness fails after a configured weight-load timeout — 120 s is that timeout for CPU inference; the config variable is `WEIGHT_LOAD_TIMEOUT`).

**Failure surface** (AC 5.5): if the init container's `s5cmd cp` fails, the pod stays in `Init:Error` and `kubectl describe pod` names the S3 error (`AccessDenied`, `NoSuchKey`, etc.). Readiness stays false because the main container never starts. If the model file is present but corrupt, `llama-server` exits with a log line naming the GGUF parse failure and the main container CrashLoops, keeping readiness false.

#### 3.4 TTFT Observer sidecar

**Purpose**: measure per-request Time-To-First-Token by observing the SSE stream, and expose live per-request stats as JSON for the Chat_UI's stats panel (AC 10.2).

**Rationale**: TTFT is defined as `time_between(request_arrival, first_data_frame_with_content)`. A tiny reverse-proxy sidecar that watches the SSE stream is the simplest way to measure it accurately per request, and serving the results as same-origin JSON lets the SPA render them live with no metrics pipeline in between.

**Implementation**: a ~200-line Go binary. Container image size ~15 MiB compressed.
- Listens on `:8080`, proxies `/v1/*` requests to `http://127.0.0.1:8000/v1/*` (co-located main container).
- For `POST /v1/chat/completions` with `stream: true`:
  - Records `t_start` when the request body is read.
  - Records `t_first_token` when the first SSE `data:` frame whose `choices[0].delta.content` is a non-empty string arrives from upstream (not merely the first `data:` frame — role-delimiter frames carry no content).
  - Counts content frames until end of stream to derive tokens/sec.
  - Continues streaming the response unchanged to the client.
- Appends each completed request to a fixed-size in-memory ring buffer (last 50 requests). Observations with a zero TTFT are stored with an `"artifact": true` marker (AC 10.6).
- `GET /stats` returns JSON:
  ```json
  {
    "last":   { "ttft_seconds": 0.31, "tokens_per_second": 38.2, "completed_at": "…" },
    "totals": { "requests": 12, "tokens": 4810 },
    "recent": [ { "ttft_seconds": 0.31, "tokens_per_second": 38.2, "artifact": false, "completed_at": "…" } ]
  }
  ```
- Health endpoint `/healthz` returns 200 iff the upstream `/health` returned 200 in the last 5 s (checked in a background goroutine).

**Deployment**: sidecar container in the `model-server` pod. Service `model-server` targets the sidecar on port 8080; `/v1/*`, `/stats`, and `/healthz` are all served there. The main container (`llama-server`) listens on port 8000 but is only reachable within the pod. Stats are per-pod and reset on pod restart — acceptable for a demo; durable cluster metrics belong to CloudWatch Container Insights (§3.8).

This measurement layer is the answer to the requirement "TTFT visible to the audience" with zero metrics infrastructure: the number the audience sees comes from the same process that proxied the tokens they just watched stream.

#### 3.5 Inference_Endpoint (ALB Ingress)

**Ingress `demo2-inference`** in namespace `demo2`:

```yaml
metadata:
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/healthcheck-path: /healthz          # ttft-observer's health, backed by llama-server /health
    alb.ingress.kubernetes.io/healthcheck-interval-seconds: "10"
    alb.ingress.kubernetes.io/healthcheck-timeout-seconds: "5"
    alb.ingress.kubernetes.io/healthy-threshold-count: "2"
    alb.ingress.kubernetes.io/unhealthy-threshold-count: "3"
    alb.ingress.kubernetes.io/load-balancer-attributes: idle_timeout.timeout_seconds=900
    alb.ingress.kubernetes.io/tags: kubeai-demo=true,demo=demo2
    alb.ingress.kubernetes.io/group.name: demo2                    # co-locate chat UI + inference on one ALB
spec:
  ingressClassName: alb
  rules:
    - http:
        paths:
          - path: /v1
            pathType: Prefix
            backend:
              service:
                name: model-server
                port: { number: 8080 }
          - path: /healthz
            pathType: Prefix
            backend:
              service:
                name: model-server
                port: { number: 8080 }
          - path: /stats
            pathType: Prefix
            backend:
              service:
                name: model-server
                port: { number: 8080 }
          - path: /
            pathType: Prefix
            backend:
              service:
                name: chat-ui
                port: { number: 80 }
```

Design decisions:

- `target-type: ip` so ALB targets pods directly (works with `awsvpc` CNI, gives one hop).
- `idle_timeout.timeout_seconds=900` — chat streaming responses can run 30–60 s (a paragraph or two at 30 tok/s); ALB default of 60 s would kill them.
- Health check on `/healthz` (the ttft-observer's health, which in turn depends on llama-server's `/health`). Fast interval (10 s) and threshold-2 speed up "back to healthy" after cold-start.
- One ALB via `group.name: demo2` shared between `demo2-inference` and `demo2-chat-ui` Ingresses — one URL, path-routed. Simpler for the audience.

**Wait-for-healthy behavior (AC 6.2, 6.3)**: `scripts/demo2.sh wait-ingress` polls `aws elbv2 describe-target-health` on the target group associated with the `model-server` Service for up to 10 minutes, returns 0 iff ≥1 target is healthy, and returns non-zero with a formatted target-state message otherwise.

**503 behavior (AC 6.4, 6.5)**: ALB natively returns 503 when a target group has no healthy targets, which satisfies AC 6.5 directly. The request path is always ALB → Service → ttft-observer → llama-server. (An earlier revision specified an optional Envoy "inference-gate" that held requests open while a pod cold-started; it was descoped 2026-07-16 as an extra the demo does not need — the presenter warms the model with `demo2.sh warm` instead.)

#### 3.6 Chat_UI

**Selected**: minimal custom SPA served by nginx.

Compared:

| Option | Weight | Reliability risk | Fit |
|---|---|---|---|
| Open-WebUI | Heavy (needs its own SQLite / Postgres, auth, retrieval) | Higher — many moving parts | Overkill for demo |
| chatbot-ui | Moderate | Needs Node build step | Reasonable |
| **Custom minimal SPA** | **~200 lines JS, 0 build** | **Low — no state, no deps** | **Selected** |

The SPA is a single HTML file with vanilla JS that:
1. POSTs to `/v1/chat/completions` with `stream: true`.
2. Reads the SSE stream via `fetch` + `ReadableStream`.
3. Renders tokens incrementally into a `<div>` (AC 7.3).
4. On non-2xx, renders the response body as an error banner (AC 7.4).
5. Polls `GET /stats` every 2 s and renders a **live stats panel** (AC 10.3, 10.5): latest TTFT, tokens/sec, total requests, and a small sparkline of recent TTFT values. Entries flagged `"artifact": true` (zero TTFT) are excluded from the sparkline and shown only as a ⚠ count (AC 10.6). When `/stats` is unreachable (model scaled to zero), the panel shows "model offline" instead of erroring.

The stats panel is the audience's primary metrics view — the TTFT number updates within a poll interval of each response, on the same screen where the tokens just streamed.

Same-origin: the SPA is served from `/`, the API at `/v1/*`, and stats at `/stats` — no CORS. This matches the ALB routing above.

Deployment: `chat-ui` — 1 nginx replica, ConfigMap-mounted `index.html`, Service at port 80.

#### 3.7 Autoscaler (Karpenter)

**EC2NodeClass `inference`** (Karpenter v1):

```yaml
apiVersion: karpenter.k8s.aws/v1
kind: EC2NodeClass
metadata: { name: inference }
spec:
  amiFamily: Bottlerocket
  amiSelectorTerms:
    - alias: bottlerocket@latest
  role: KarpenterNodeRole-kubeai-demo
  subnetSelectorTerms: [{ tags: { karpenter.sh/discovery: kubeai-demo } }]
  securityGroupSelectorTerms: [{ tags: { karpenter.sh/discovery: kubeai-demo } }]
  blockDeviceMappings:
    - deviceName: /dev/xvda
      ebs: { volumeSize: 40Gi, volumeType: gp3, deleteOnTermination: true }
  tags:
    kubeai-demo: "true"
    demo: demo2
    karpenter.sh/discovery: kubeai-demo
```

Bottlerocket chosen because (a) Karpenter default, (b) fast boot on x86 instances, (c) minimal attack surface. The **standard** (non-NVIDIA) Bottlerocket variant is used because there is no GPU on these nodes; this shaves ~10 s off boot time compared to the NVIDIA variant.

40 GiB root volume is enough for the container images (`llama-server` ~80 MiB compressed, `ttft-observer` ~15 MiB, `s5cmd` ~20 MiB) with generous slack. The GGUF weight file is streamed into a **memory-backed** `emptyDir`, not onto EBS.

**NodePool `inference`**:

```yaml
apiVersion: karpenter.sh/v1
kind: NodePool
metadata: { name: inference }
spec:
  template:
    metadata:
      labels:
        role: inference-worker
    spec:
      nodeClassRef: { name: inference, kind: EC2NodeClass, group: karpenter.k8s.aws }
      taints:
        - key: demo/inference
          value: "true"
          effect: NoSchedule
      requirements:
        - key: node.kubernetes.io/instance-type
          operator: In
          values: [c7i.xlarge, c7i.2xlarge, c6i.2xlarge, m7i.2xlarge]
        - key: karpenter.sh/capacity-type
          operator: In
          values: [spot, on-demand]         # spot first, fall back to on-demand
        - key: kubernetes.io/arch
          operator: In
          values: [amd64]
      expireAfter: 24h
  limits:
    cpu: "32"      # cluster-wide safety cap (~4 c7i.2xlarge worst case)
  disruption:
    consolidationPolicy: WhenEmptyOrUnderutilized
    consolidateAfter: 60s
```

Design decisions:

- **Spot + on-demand**: spot first (cost — c7i.2xlarge spot in `us-west-2` typically runs about USD $0.05/hr vs on-demand ~$0.36/hr), on-demand fallback (reliability for a live demo).
- **c7i.2xlarge as the primary target**: 8 vCPU / 16 GiB, Sapphire Rapids with AVX-512 VNNI which llama.cpp uses for int8 matmul acceleration. `c7i.xlarge` (4 vCPU / 8 GiB) is included as a spot-availability fallback that still runs the 1.5B model comfortably at ~20–30 tok/s. `c6i.2xlarge` and `m7i.2xlarge` broaden the spot pool.
- **`consolidateAfter: 60s`**: short enough that the audience sees a node vanish inside the 5-minute Demo 2 window after `scale-to-zero`. AC 8.5 requires termination within the consolidation window; 60 s is well under any reasonable interpretation of "within".
- **Cluster-wide CPU cap** of 32 to prevent runaway spend during misconfiguration (~4 c7i.2xlarge worst case).
- **`expireAfter: 24h`** as a "did the presenter forget teardown?" safety valve.
- **Taint `demo/inference=true:NoSchedule`** replaces the previous `nvidia.com/gpu=true:NoSchedule` GPU taint. Its purpose is identical — prevent unrelated workloads from consuming inference-earmarked capacity. The `role=inference-worker` label on the node lets the Model_Server pod's `nodeSelector` target these nodes.

#### 3.8 Metrics_Stack (CloudWatch Container Insights + in-app stats panel)

Grafana was removed from the talk, so no Prometheus/Grafana runs on-cluster. The Metrics_Stack has two layers:

**Layer 1 — in-app stats panel (the audience's metrics view).** The `ttft-observer` sidecar (§3.4) records per-request TTFT and tokens/sec; the Chat_UI polls its `/stats` JSON every 2 s and renders the live panel (§3.6). This is the source of record for AC 10.2, 10.3, 10.5, and 10.6. No scrape pipeline sits between measurement and display, so a request's TTFT appears within one poll interval (≤ 5 s, satisfying AC 10.5 with margin).

**Layer 2 — CloudWatch Container Insights (the cluster view).** The `amazon-cloudwatch-observability` EKS add-on (installed via cluster.yaml, AC 10.1) runs the CloudWatch agent as a DaemonSet and publishes node and pod metrics. The agent DaemonSet must tolerate the `demo/inference=true:NoSchedule` taint so the Karpenter-provisioned inference node reports metrics — the add-on's default tolerations cover all taints, and a manifest static-analysis test asserts this remains true.

**CloudWatch dashboard (AC 10.4)**: `demo2.sh up` renders `manifests/demo2/cloudwatch-dashboard.json` (a template with `${AWS_REGION}` / `${CLUSTER_NAME}` placeholders) and calls `aws cloudwatch put-dashboard --dashboard-name $CW_DASHBOARD_NAME`. Idempotent by nature (put overwrites). The script prints the dashboard URL (`https://console.aws.amazon.com/cloudwatch/home?region=$AWS_REGION#dashboards:name=$CW_DASHBOARD_NAME`) as one of its stdout outputs (AC 11.4). Panels:

1. **Cluster node count** — Container Insights `cluster_node_count`. This is the panel for the Karpenter stage moments: it visibly steps up when the inference node joins and back down after scale-to-zero.
2. **Model_Server pod CPU** — Container Insights `pod_cpu_utilization` filtered to namespace `demo2`. Climbs toward saturation during generation, falls to idle after.
3. **ALB request count** — the ALB's `RequestCount` metric, tagged to the demo2 load balancer.

Container Insights has ~1-minute granularity — fine for the node-count story (provisioning and consolidation play out over minutes); the second-scale TTFT story lives in the in-app panel.

**Stage choreography**: the chat UI and its stats panel stay on the main screen; the CloudWatch dashboard is a second browser tab opened for the scale-up and scale-to-zero moments. This also name-checks slide 31 of the talk, whose first observability bullet is CloudWatch Container Insights.

### 4. Scripts (Deploy_Scripts + Teardown_Scripts)

#### 4.1 Layout

```
scripts/
  config.sh              # sourced by every script; env-var defaults + validation
  lib/
    log.sh               # log_info / log_warn / log_error / with_step wrapper
    aws.sh               # AWS CLI helpers, tag filters
    kube.sh              # kubectl wait wrappers, JSONPath helpers
    require.sh           # dependency + env var checks (AC 16.4)
  cluster.sh             # up | down | status
  addons.sh              # up | status | reinstall <name>
  models.sh              # upload <name> | verify <name> | list
  demo1.sh               # up | down | health | logs
  demo2.sh               # up | down | health | scale-zero | scale-up | warm
  teardown.sh            # --workloads | --all | --dry-run
  fallback.sh            # capture | verify
```

#### 4.2 Shared config

All scripts source `scripts/config.sh` first, which:

1. Reads a local override at `./.env.local` if present (git-ignored).
2. Defaults every required variable:
   ```
   : "${AWS_REGION:=us-west-2}"
   : "${CLUSTER_NAME:=kubeai-demo}"
   : "${ENV_NAME:=kubeai-demo}"
   : "${DEMO_TAG_KEY:=kubeai-demo}"
   : "${DEMO_TAG_VALUE:=true}"
   : "${MODEL_NAME:=qwen2.5-1.5b-instruct-Q4_K_M}"
   : "${MODEL_HF_ID:=Qwen/Qwen2.5-1.5B-Instruct-GGUF}"
   : "${MODEL_GGUF_FILE:=qwen2.5-1.5b-instruct-q4_k_m.gguf}"
   : "${CW_DASHBOARD_NAME:=kubeai-demo}"
   : "${CONSOLIDATION_AFTER:=60s}"
   : "${WEIGHT_LOAD_TIMEOUT:=120}"
   ```
3. Calls `require::env` and `require::tools` (aws, eksctl, kubectl, helm, jq, s5cmd, huggingface-cli). On missing values, exits 2 with a message listing every missing item (AC 16.4).

Config is single-source-of-truth — no script embeds region, cluster name, or bucket names as literals (AC 16.3).

The three changes from the prior config are: `MODEL_NAME` now points at the Q4 GGUF path prefix, `MODEL_GGUF_FILE` is added to name the single weight file (there is no multi-shard safetensors layout), and `WEIGHT_LOAD_TIMEOUT` drops from 300 s to 120 s because CPU cold-start is genuinely faster.

#### 4.3 Script contracts (AC 16.1, 16.2, 16.3)

Every script conforms to the following contract:

- **Executable**, `#!/usr/bin/env bash` shebang, `set -Eeuo pipefail`, `IFS=$'\n\t'`.
- **`--help`** flag: prints `USAGE: … | Purpose: … | Required env: … | Optional flags: …` and exits 0. Implemented via a shared `usage()` function pattern.
- **Verb-based sub-commands** (`up`, `down`, `health`, etc.) — one script per component/domain.
- **Exit codes**:
  - `0` — success (idempotent no-op counts as success).
  - `1` — one or more sub-steps failed; a summary is printed listing every failing step name.
  - `2` — pre-flight failure (missing env var, missing tool, invalid flag).
  - `130` — user interrupt (SIGINT).
- **Idempotency pattern**: every `up` step is expressed as "ensure X exists and has spec S" — using `kubectl apply` for K8s and `describe → create-if-absent` or upsert for AWS. No step is expressed as "create X" without a pre-check.
- **Structured logging**: `log_info`, `log_warn`, `log_error` write to stderr with timestamps and step names. stdout is reserved for machine-parseable output (URLs, resource IDs) at the end of `up` commands (satisfies AC 11.4).

#### 4.4 Standalone health-check (AC 13.5)

`scripts/demo1.sh health` and `scripts/demo2.sh health` perform read-only checks:

- Query `kubectl get deploy -n <ns> -o jsonpath='{range .items[*]}{.metadata.name} {.status.readyReplicas}/{.spec.replicas}{"\n"}{end}'`.
- For Demo 2 additionally: `kubectl get pods -n demo2 -l app=model-server`, ALB target health via `aws elbv2 describe-target-health`, and a synthetic `GET /healthz` against the ALB (the ttft-observer's aggregated health endpoint).

`health` never modifies cluster state (AC 13.5). Exit code 0 iff every component reports Ready.

#### 4.5 Scale-to-zero (AC 15.3, 15.4)

`scripts/demo2.sh scale-zero`:

1. `kubectl scale deploy/model-server -n demo2 --replicas=0`.
2. Wait until `kubectl get deploy/model-server -n demo2 -o jsonpath='{.status.readyReplicas}'` returns empty or `0`.
3. Wait until `kubectl get nodes -l karpenter.sh/nodepool=inference` returns no nodes, or timeout after `2 * consolidateAfter + 60s = 180s`.
4. Report `Inference node count: 0` on success. On timeout, print the still-present nodes and exit 1.

`scripts/demo2.sh warm`:
1. Set replicas to 1 (`kubectl scale ... --replicas=1`).
2. Wait for the pod to become Ready (this is the cold-start path — up to `WEIGHT_LOAD_TIMEOUT + 30s`).
3. Optionally send a "hello" chat completion via curl to seed KV cache and populate the TTFT panel.

### 5. Teardown

#### 5.1 Scopes and order

**`teardown.sh --workloads`** — remove demo workloads but keep the cluster:

1. `kubectl delete -k manifests/demo2/` (Ingresses, Deployments, ServiceAccounts, Services, ConfigMaps, Secrets), plus `aws cloudwatch delete-dashboards --dashboard-names $CW_DASHBOARD_NAME`.
2. Wait for the two demo2 Ingresses to be deleted, which triggers AWS LB Controller to delete the ALB and target groups. Poll for ALB gone (max 5 min).
3. `kubectl delete -k manifests/demo1/`.
4. Wait for demo1 Ingress ALB to be deleted.
5. `kubectl delete pvc -n demo1 --all` — triggers EBS CSI to delete the underlying gp3 volume. Poll `aws ec2 describe-volumes` filtered by `tag:kubeai-demo=true, tag:demo=demo1` until empty (max 5 min).
6. Karpenter observes no pending Model_Server pods → consolidates → the inference node terminates within one consolidation window.
7. Print a completion summary. Non-fatal errors (already-deleted resources) do not fail the run.

**`teardown.sh --all`** — everything:

1. Run `--workloads` first.
2. `helm uninstall karpenter -n karpenter` (deletes CRDs and stops provisioning).
3. `helm uninstall aws-load-balancer-controller -n kube-system`.
4. Delete Container Insights log groups (`aws logs delete-log-group` for `/aws/containerinsights/$CLUSTER_NAME/*`) — these outlive the cluster and would otherwise accrue storage cost.
5. Delete IRSA service accounts and IAM roles (`eksctl delete iamserviceaccount --all`).
6. `eksctl delete cluster --name $CLUSTER_NAME --disable-nodegroup-eviction --wait` — eksctl removes CloudFormation stacks in reverse dependency order.
7. `aws s3 rm s3://<bucket> --recursive` then `aws s3 rb s3://<bucket>` (unless `KEEP_S3=true`).
8. Sweep any remaining resources tagged `kubeai-demo=true` in region using Resource Groups Tagging API — an audit step that emits a warning (not error) for anything found. If nothing remains, AC 12.4 is met.

#### 5.2 Tag-based discovery and safety

- Every AWS resource created has tag `kubeai-demo=true`. Every K8s object created has label `kubeai-demo=true`.
- Teardown scopes:
  - Kubernetes: `kubectl delete -l kubeai-demo=true --all-namespaces` covers ad-hoc resources; primary deletion is via `kubectl delete -k <kustomize-path>` for ordering.
  - AWS: teardown always filters on `tag:kubeai-demo=true` before deleting. The sweep step in `--all` uses `aws resourcegroupstaggingapi get-resources --tag-filters Key=kubeai-demo,Values=true` and refuses to delete any resource whose ARN is not returned by that call.

#### 5.3 Continue-on-failure (AC 12.5)

Same `failed_steps=()` pattern as the cluster provisioner. Each deletion step is wrapped; a failure is logged and the script continues. Final summary lists every failing resource with its ARN and the error string.

#### 5.4 Idempotency (AC 12.6)

Every deletion step uses `... || true` for "not found" errors (`kubectl delete --ignore-not-found`, `aws ... 2>/dev/null || true` with grep for `NotFound`). Running teardown twice always exits 0 if the first run succeeded.

### 6. Fallback Assets

**Location**: `.kiro/specs/eks-kubeai-demos/fallback/` (inside the spec directory as AC 14.3 requires).

**Structure**:
```
fallback/
  FALLBACK.md
  demo1/
    01-cluster-nodes.png            # `kubectl get nodes` output
    02-kubectl-apply.png            # `kubectl apply -k demo1/` output
    03-pods-ready.png               # `kubectl get pods -n demo1` all Ready
    04-frontend-rendering.png       # Browser showing the message board with a submitted value
  demo2/
    01-model-server-scheduling.png  # `kubectl describe pod model-server-*` showing Pending → Karpenter → Scheduled
    02-chat-streamed.png            # Chat UI mid-stream with partial tokens
    03-stats-panel-cloudwatch.png   # Chat UI stats panel with TTFT populated + CloudWatch dashboard with node count
    04-scale-to-zero.png            # `kubectl get nodes` before/after showing the inference node terminated
```

**`FALLBACK.md`** is a table that maps each demo step (numbered to match the presenter script) to a screenshot filename and a one-sentence caption. Ordered chronologically per demo.

**Capture command (AC 14.4)**: `scripts/fallback.sh capture` runs a full dry-run:
1. Bring cluster up (or use existing).
2. Deploy Demo 1, then use headless Chromium (via `chromium --headless --screenshot`) to capture the frontend page and `kubectl get` outputs (rendered via `termshot` or `carbon-now`).
3. Deploy Demo 2, warm the model, hit the chat endpoint, wait for the stats panel and CloudWatch metrics to populate, capture each screenshot.
4. Scale to zero, wait for the inference node to disappear, capture the diff.
5. Write all files into `.kiro/specs/eks-kubeai-demos/fallback/` and update `FALLBACK.md`'s "last captured" timestamp.

`scripts/fallback.sh verify` checks that every screenshot referenced by `FALLBACK.md` exists and is a valid PNG.

## Data Models

### Config schema (`scripts/config.sh` environment contract)

| Variable | Default | Consumed by | Purpose |
|---|---|---|---|
| `AWS_REGION` | `us-west-2` | all AWS calls | Region for cluster + S3 |
| `CLUSTER_NAME` | `kubeai-demo` | cluster.sh, addons.sh | EKS cluster name |
| `ENV_NAME` | `kubeai-demo` | tag construction | Human-readable env label |
| `DEMO_TAG_KEY` | `kubeai-demo` | all AWS tagging + teardown | Tag key used for tag-scoped ops |
| `DEMO_TAG_VALUE` | `true` | all AWS tagging + teardown | Tag value |
| `MODEL_NAME` | `qwen2.5-1.5b-instruct-Q4_K_M` | models.sh, demo2 manifests | S3 prefix + `llama-server --alias` |
| `MODEL_HF_ID` | `Qwen/Qwen2.5-1.5B-Instruct-GGUF` | models.sh upload | HF hub source |
| `MODEL_GGUF_FILE` | `qwen2.5-1.5b-instruct-q4_k_m.gguf` | models.sh upload, llama-server args | Single-file GGUF weight name |
| `MODEL_BUCKET` | derived: `kubeai-demo-<acct>-<region>` | models.sh | S3 bucket name |
| `CW_DASHBOARD_NAME` | `kubeai-demo` | demo2.sh | CloudWatch dashboard name (AC 10.4) |
| `CONSOLIDATION_AFTER` | `60s` | Karpenter NodePool | Scale-to-zero window |
| `WEIGHT_LOAD_TIMEOUT` | `120` | llama-server liveness `initialDelaySeconds` | AC 5.6 timeout (dropped from 300 s vs GPU design) |
| `KEEP_S3` | `false` | teardown.sh | Preserve bucket on `--all` |

### Manifest layout (Kustomize)

```
manifests/
  base/                             # cluster-wide baselines (rare, e.g., namespaces + labels)
    namespaces.yaml
    kustomization.yaml
  addons/                           # helm values files
    aws-lb-controller-values.yaml
    karpenter-values.yaml
  demo1/
    kustomization.yaml
    frontend/
      deployment.yaml
      configmap-index-html.yaml
      service.yaml
    api/
      deployment.yaml
      service.yaml
      secret-db.yaml               # rendered by demo1.sh up (password generated at deploy)
    postgres/
      statefulset.yaml
      service.yaml
      configmap-init.yaml
    ingress.yaml
  demo2/
    kustomization.yaml
    model-server/
      deployment.yaml              # llama-server main + ttft-observer sidecar + weight-streamer init
      service.yaml
      serviceaccount-irsa.yaml     # patched by demo2.sh up with the IRSA role ARN
    chat-ui/
      deployment.yaml
      configmap-spa.yaml           # SPA includes the live stats panel (polls /stats)
      service.yaml
    autoscaler/
      nodepool.yaml                # inference NodePool (c7i/c6i/m7i)
      ec2nodeclass.yaml
    ingress.yaml
    cloudwatch-dashboard.json      # template rendered by demo2.sh up → aws cloudwatch put-dashboard
```

Kustomize overlays are not used in Phase 1 — a single base per demo keeps the audience-visible `kubectl apply -k demo1/` unambiguous. Overlays are a Phase-2 concern.

Notable removals versus prior revisions: no DCGM/node-exporter/ServiceMonitors (no Prometheus exists to scrape them), no Grafana ConfigMaps or dashboard JSON, and no inference-gate — observability is CloudWatch Container Insights plus the in-app stats panel.

### AWS resource tag schema

Every AWS resource created gets:
- `kubeai-demo=true` (universal — used for teardown scoping)
- `env=<ENV_NAME>` (for multi-environment isolation later)
- `demo=<demo1|demo2|shared>` (identifies which demo owns the resource; shared for cluster/addons/S3)
- `managed-by=scripts` (distinguishes from any future Terraform/CDK-managed resources)

### S3 model store layout

Already described in §3.2. The `MANIFEST.json` file is the source of truth for "does the model exist in S3?":

```json
{
  "model": "qwen2.5-1.5b-instruct-Q4_K_M",
  "hf_id": "Qwen/Qwen2.5-1.5B-Instruct-GGUF",
  "uploaded_at": "2024-XX-XXTHH:MM:SSZ",
  "total_bytes": 1033548288,
  "files": [
    { "path": "qwen2.5-1.5b-instruct-q4_k_m.gguf", "sha256": "…", "bytes": 1033548288 }
  ]
}
```

Reading `MANIFEST.json` from S3 and comparing to a locally-computed manifest for the intended source is how the upload script implements AC 4.3 (idempotent skip) and AC 4.4 (proceed on ambiguity). Because Q4 GGUF is a single file (rather than 4 safetensors shards), the manifest is trivial — one entry — but the same decision logic applies uniformly.


## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid executions of a system — essentially, a formal statement about what the system should do. Properties serve as the bridge between human-readable specifications and machine-verifiable correctness guarantees.*

The following properties are derived from the acceptance-criteria prework analysis. Each was retained after a property-reflection pass that collapsed redundant properties (see the prework record). Every property is universally quantified and each maps back to specific requirements.

Not every acceptance criterion becomes a property. Most of this system's behavior — EKS cluster creation, Karpenter provisioning, ALB target-health convergence, llama-server engine startup, CloudWatch dashboard rendering — is inherently integration- or smoke-testable rather than universally-quantifiable code we own. Property-based testing is applied only to the pure logic where random inputs meaningfully broaden coverage: the script harness, the model-upload decision function, the readiness aggregator, the message persistence round-trip, the ALB wait polling function, the resource-selection function used by teardown scoping, the tag-merger function, and the browser-side incremental token renderer. Everything else is covered by the integration and smoke tests specified in the Testing Strategy.

The switch from GPU (vLLM) to CPU (llama-server) does not change any property: every property here describes pure script logic, decision functions, UI-side rendering, or the API-through-Postgres persistence pipeline of Demo 1. None of the properties depend on the accelerator choice.

### Property 1: Step-failure summary is correct for any subset of failing steps

*For any* list of executed steps S and any subset F ⊆ S marked as failed, the harness (`with_step` wrapper used by cluster provisioning, teardown, and `require::*` pre-flight checks) SHALL exit with status 0 if F is empty and with non-zero status otherwise, AND SHALL emit a summary that lists exactly the elements of F (no missing entries, no extra entries).

**Validates: Requirements 1.5, 12.5, 16.4**

### Property 2: Readiness aggregation returns success iff every component is Ready

*For any* map M from component name to readiness boolean, the readiness-aggregation function invoked by every deploy script's post-apply wait SHALL return exit code 0 if every value in M is `true`, SHALL return a non-zero exit code otherwise, AND SHALL emit an error message that names every component whose value is `false` (and no others).

**Validates: Requirements 13.2, 13.3, 13.4**

### Property 3: Teardown resource-selection is correct for a given scope

*For any* set R of AWS resources annotated with `(tag, kubernetes-scope | aws-scope, demo)` and any scope σ ∈ {`--workloads`, `--all`}, the resource-selection pure function used by `teardown.sh` SHALL select exactly the resources satisfying: (a) they carry `kubeai-demo=true`, and (b) if σ = `--workloads` their `demo` tag is `demo1` or `demo2` (workload scope), or if σ = `--all` any value of `demo` is included.

**Validates: Requirements 12.1, 12.2**

### Property 4: ALB wait polling function is correct

*For any* sequence T of target-health observations returned to the ALB wait function within a bounded time window, the wait function SHALL return exit code 0 if T contains at least one `Healthy` state before the 10-minute deadline elapses, SHALL return non-zero otherwise, AND on non-zero exit SHALL emit a message that includes the most recent observed target-state string from T.

**Validates: Requirements 6.2, 6.3**

### Property 5: (removed — inference-gate descoped 2026-07-16)

The optional inference-gate proxy and its hold-open timeout behavior were removed from scope; the revised AC 6.5 (immediate 503 when no backend is Ready) is ALB-native behavior verified by integration test, not a property. Property numbering for P6–P9 is retained to keep references stable.

### Property 6: Model-upload decision function makes the correct decision from any manifest state

*For any* pair of manifests (local intended, remote observed) where the remote manifest may be well-formed-matching, well-formed-differing, malformed, missing, or error-returning, the upload-decision pure function used by `models.sh upload` SHALL return `skip` if and only if the remote manifest is well-formed and every file entry (path, sha256, bytes) matches the local intended manifest, AND SHALL return `upload` in every other case (including all ambiguity cases).

**Validates: Requirements 4.3, 4.4**

### Property 7: Every AWS create call carries the identifying tag

*For any* invocation of the tag-merger helper used by AWS create calls in `cluster.sh`, `addons.sh`, `models.sh`, and `demo2.sh`, the output tag map SHALL contain `kubeai-demo=true` regardless of the input tag map contents.

**Validates: Requirements 15.2**

### Property 8: Message persistence survives datastore pod restart

*For any* finite non-empty list W of valid message strings (non-empty UTF-8, length ≤ 4096 bytes), if each message w ∈ W is submitted via `POST /api/messages` and the Postgres StatefulSet's pod is subsequently deleted and rescheduled, then a subsequent `GET /api/messages` SHALL return a result set that contains every w ∈ W with byte-identical content.

**Validates: Requirements 2.4, 2.5** *(2.5 is subsumed — running the same test without pod deletion is a strict subcase.)*

### Property 9: Chat SPA renders the concatenation of streamed tokens after each frame

*For any* finite sequence of token strings [t₁, t₂, ..., tₙ] delivered as SSE `data:` frames to the Chat_UI's stream-consumer function, after the SPA processes the k-th frame (1 ≤ k ≤ n) the rendered response text in the DOM SHALL equal the concatenation t₁ ∥ t₂ ∥ ... ∥ tₖ. In particular the concatenation invariant holds at every intermediate step, not only at the end of stream.

**Validates: Requirements 7.3**

## Error Handling

### Failure taxonomy

Failure modes are grouped by where they surface, because the recovery pattern differs:

| Layer | Failure examples | Detection | Recovery |
|---|---|---|---|
| Pre-flight | Missing `aws` CLI, unset `AWS_REGION`, unauthenticated | `require::tools`, `require::env` at script start | Exit 2, print list of missing items (AC 16.4). No cluster state touched. |
| Cluster provisioning | eksctl CFN failure, subnet quota exceeded, node group Insufficient Capacity | eksctl exit code + CFN stack events | Wrap each provisioning step in `with_step`; continue independent steps; final summary lists failures; exit 1 (AC 1.5). |
| Add-on install | Helm timeout, CRD race with controller start | `helm --wait` return, `kubectl wait --for=condition=Available` on Deployments | Retry once with backoff; on second failure, add to failed_steps and continue. |
| Model upload | S3 access denied, HF Hub 429, checksum mismatch | boto3 exceptions, sha256 mismatch | Retry on transient (429, 503) up to 3 times with backoff; fatal on 403; on checksum mismatch, restart upload of the file. |
| Demo 1 deploy | Postgres image pull fail, PVC pending (no capacity in AZ) | `kubectl wait --for=condition=Ready` timeout | Print pod events (`kubectl describe`), exit 1. AC 13.3 satisfied. |
| Demo 2 deploy | Init container `s5cmd` failure (S3 access denied), llama-server CrashLoop on bad GGUF, ALB provisioning stuck | Init container exit code, main container logs, ALB describe-target-health | Print init container logs + main container logs + last target state; exit 1 (AC 6.3, 5.5). Do not attempt auto-fix. |
| Cold start over budget | Weight streaming slower than 8 s (e.g., spot instance placed in a subnet with saturated S3 endpoint), image pull cache miss | Timestamp diffs in init/main container logs, `demo_ttft_seconds` first observation | Non-fatal in Demo 2 up path (return success once endpoint is healthy); a WARN is logged; presenter falls back to `Fallback_Assets` if audience patience is exceeded. |
| Runtime inference errors | llama-server OOM (unlikely at 1 GiB model on 16 GiB node), pod termination during spot interruption | Pod restart via liveness (AC 5.6), spot interruption handler | Kubernetes restarts pod; Karpenter re-provisions node if lost to spot; the on-demand fallback in the NodePool re-schedules within ~60 s. Chat_UI surfaces the error banner (AC 7.4). |
| Teardown | ALB stuck in Deleting, PV stuck in Released, IAM role in use | AWS describe returns after multi-minute wait | `with_step` continues; final summary lists stuck resources. Operator can rerun `--all` (AC 12.6). |

### Retry pattern

A shared helper in `lib/aws.sh` provides:

```
retry <max_attempts> <sleep_seconds> -- <command...>
```

used consistently for AWS calls known to be eventually consistent (IAM propagation, ALB target-group registration). Idempotency of the wrapped command is a prerequisite — every wrapped call is either a `describe`, an `apply`-style upsert, or a `delete --ignore-not-found`.

### Continue-on-failure pattern

All top-level scripts use the same `with_step` wrapper:

```
with_step "install AWS LB Controller" install_alb_controller
with_step "install Karpenter"          install_karpenter
...
finalize_or_exit   # exits 1 with summary if failed_steps non-empty
```

`with_step` captures the failure, appends to `failed_steps`, and returns 0 to the outer script so subsequent independent steps still execute. This is the harness on which Property 1 is defined.

### Risk register (live-demo risks)

Ordered by expected impact on stage. Rebuilt for the CPU-inference implementation — GPU quota risk drops out entirely and is replaced with the CPU-inference-latency risk. Cost expectations are updated: a full pre-talk rehearsal plus the live run is expected to cost single-digit dollars, not tens of dollars.

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| **CPU inference latency exceeds the "streaming feels alive" threshold** (perceived generation < ~20 tok/s) | Low | Audience sees text streaming slowly enough to lose the "live" impression | Model selection specifically chosen (Qwen2.5-1.5B-Q4_K_M) to sustain 30–45 tok/s on c7i.2xlarge. NodePool prefers c7i (Sapphire Rapids AVX-512 VNNI) and includes m7i as fallback (same generation). `--n-threads 8` matches the c7i.2xlarge vCPU count. If a c7i.xlarge (4 vCPU) is placed instead, we still land ~20 tok/s — borderline but acceptable. If a c6i.2xlarge is placed, we get ~25–35 tok/s (no VNNI but AVX-512 is present). |
| **ALB provisioning delay** (3–5 min tail latency) | Medium | Demo 2 up-script may spend most of its 5-min budget just waiting for the ALB | Pre-warm: run `demo2.sh up` before the talk and leave the ALB standing; scale model-server to 0 for cost control (cost of an idle ALB is ~$0.02/hr). Live demo uses `demo2.sh warm` (fast) rather than full `up`. Wait function tolerates up to 10 min (AC 6.2). |
| **Weight upload took longer than expected pre-talk** (~1 GB on a slow uplink is minutes, not hours — but still worth flagging) | Low | Presenter is short on time day-of | Upload is done from an EC2 instance or CloudShell in the same region (10 Gbps to S3), turning the upload into seconds. Documented as a pre-talk step; `models.sh upload` is idempotent so partial runs resume. |
| **Cold-start budget overrun** (image pull cache miss adds 15–25 s) | Low | Cold-start over 120 s | Design's typical case is ~65 s with ~55 s of slack. Beyond that: fallback screenshot of a prior successful cold start. |
| **Spot interruption during demo** | Low over the demo window (interruptions are minutes-scale) | Model_Server pod dies mid-talk | NodePool includes `on-demand` fallback and four instance types across three families; deploy script can be run with `SPOT=false` to force on-demand for critical rehearsals. Kubernetes reschedules automatically; a fresh pod cold-starts in ~65 s. |
| **HF Hub 429 during upload** | Low (only affects pre-talk upload) | Upload script errors before completion | Retry with exponential backoff; upload script is resumable via `s5cmd cp` idempotence. |
| **Postgres pod fails to schedule** (PVC AZ mismatch) | Low (StorageClass uses WaitForFirstConsumer) | Demo 1 stuck | `WaitForFirstConsumer` binding mode + a 2-AZ system NodeGroup makes this unlikely by construction. |
| **AWS LB Controller webhook down at deploy time** | Low | Ingress admission fails | Add-on install waits for controller Ready before applying any Ingress. |
| **Weight file corruption on S3** (upload aborted mid-put) | Low | llama-server crashes on GGUF load | Upload script writes `MANIFEST.json` **last**, so its presence implies all files are complete. Verify command re-checksums remote files. GGUF has an internal magic number check; llama-server exits with a clear error message on corruption. |
| **Karpenter takes longer than 5 min to provision** | Low (typical is < 60 s on CPU nodes) | Cold-start budget exceeded | NodePool spans four instance types across three families; spot + on-demand. In near-worst case add on-demand-only fallback via `capacity-type: [on-demand]` override. |
| **Presenter's kubeconfig context stale** | Medium (day-of) | Any `kubectl` command hits the wrong cluster | Every script sources `config.sh` and re-runs `aws eks update-kubeconfig` before its first `kubectl` call. |
| **Stats panel or CloudWatch dashboard empty at demo time** (no chat requests yet) | Medium | The metrics "show nothing" moment | `demo2.sh warm` seeds a few requests so the stats panel has TTFT entries and Container Insights has pod-CPU datapoints before the presenter shows them. |
| **TTFT observer sidecar mis-counts** (e.g., first SSE frame is a role delimiter without content) | Low | TTFT panel reports slightly too-fast numbers | Sidecar records TTFT on the first frame whose `choices[0].delta.content` is a non-empty string, not merely the first `data:` frame. Property test covers this in a unit-level test of the sidecar's SSE parser. |

### Idempotency invariants

For every idempotent operation the design commits to, the invariant that makes it safe to re-run is stated explicitly:

- **`cluster.sh up`** relies on eksctl's `describe cluster` and `describe nodegroup` pre-check.
- **`addons.sh up`** uses `helm upgrade --install` (safe on repeat) and `kubectl apply` (safe on repeat).
- **`models.sh upload`** relies on Property 6 (upload decision function); if MANIFEST.json in S3 matches, no work is done.
- **`demo1.sh up` / `demo2.sh up`** use `kubectl apply -k` exclusively.
- **`teardown.sh`** uses `--ignore-not-found` and `2>/dev/null || true` around every deletion; Property 3 (resource-selection) ensures only tagged resources are considered.

## Testing Strategy

### Testing pyramid

The test surface is organized bottom-up:

1. **Unit tests (pure-function level)** — bash script libraries and any Python/Go helper functions (including the ttft-observer's SSE parser), tested with `bats-core` for bash, `pytest` for Python, and `go test` for the sidecar. Fast (<1s per test), no cluster required.
2. **Property tests** — implement the 8 active correctness properties above. Fast (target: full property suite runs in < 30s). Uses:
   - Python: `hypothesis` for the pure-function properties (P1–P4, P6, P7).
   - Python + `pytest-kubernetes` (or `kind`) for P8 (persistence round-trip) with random-input generators — the actual pod-delete-reschedule step runs against a `kind` cluster, not EKS, to keep iteration cost low; a single confirmatory run against EKS is a separate integration test.
   - JS: `fast-check` + `jsdom` for P9 (SPA rendering invariant).
3. **Manifest static-analysis tests** — for the many EXAMPLE-classified acceptance criteria that reduce to "the rendered manifest has property X" (e.g., readiness probes on every Deployment, the `role=inference-worker` node selector on Model_Server, the toleration for `demo/inference=true` taint, `target-type=ip` on Ingresses, IAM policy shape, the CloudWatch dashboard JSON contains node-count and pod-CPU widgets, the SPA source contains the stats panel and its zero-TTFT exclusion). Implemented as pytest cases that shell out to `kubectl kustomize` and parse the YAML.
4. **Integration tests** — end-to-end against a real EKS cluster. Because EKS provisioning is expensive, integration tests are grouped into a single "big test" that boots the cluster once, runs a scripted flow (deploy demo1, teardown demo1, deploy demo2, warm, scale-zero, teardown demo2, teardown --all), and asserts all assertions along the way. Sample counts for SLA assertions (cold start, wall-clock budgets) are 3.
5. **Smoke tests** — post-deploy assertions run automatically at the end of each `up` command (essentially the `health` command). Fast (< 5s), always run.

### Assessment of PBT applicability

Property-based testing IS applied for the properties enumerated above, where universal quantification meaningfully broadens coverage and the code under test is a pure function or has a testable pure-function boundary. In particular:

- P1, P2, P3, P4, P6, P7 test pure bash/Python helper functions in isolation with `hypothesis` — cheap, high iteration counts (200 iterations per property is the default), no cluster required.
- P8 exercises the API-through-storage pipeline. It uses a local `kind` cluster with EBS replaced by a `hostPath` StorageClass so iteration cost is bounded; 20 iterations rather than 200.
- P9 uses `fast-check` in a `jsdom` environment on the SPA source; 200 iterations.

PBT is **not** applied to:

- EKS cluster provisioning behavior (deterministic; input is a fixed YAML).
- Karpenter provisioning and consolidation SLAs (third-party; time-bounded integration test with N=3 samples).
- llama-server engine behavior (third-party; integration test with representative examples).
- ALB target-health convergence (external AWS service; observed via integration).
- CloudWatch dashboard rendering (structural JSON check of the template).
- End-to-end wall-clock budgets (measured, not property-tested).
- CPU inference throughput (measured on a live node, not property-tested — third-party runtime).

### Test tagging

Every property test is tagged with a comment that references the design property, in the required format:

```
# Feature: eks-kubeai-demos, Property 1: Step-failure summary is correct for any subset of failing steps
```

Every property test runs with a minimum of 100 iterations. Pure-function properties (P1–P4, P6, P7, P9) default to 200. P8 defaults to 20 because it involves real pod delete/reschedule cycles.

### Library selections

- **bash unit tests**: `bats-core`.
- **Python property tests**: `pytest` + `hypothesis`.
- **JS property tests**: `vitest` + `fast-check` + `jsdom`.
- **Go unit tests (ttft-observer sidecar)**: standard `go test`.
- **Local Kubernetes for P8**: `kind`.
- **Manifest static analysis**: `pytest` + `PyYAML` + shell-outs to `kubectl kustomize`.
- **Integration harness**: a single top-level `bats` file that orchestrates the scripts on a real EKS cluster; assertions inside use `jq` on `kubectl -o json` output.

None of these are implemented from scratch — every property-based testing capability is provided by the chosen library.

### Coverage matrix (requirements → tests)

| Requirement | Coverage type | Test location |
|---|---|---|
| 1.1, 1.3, 1.4 | Smoke | `integration/cluster.bats` |
| 1.2 | Integration (2-shot idempotency) | `integration/cluster.bats` |
| 1.5 | Property P1 + integration | `tests/property/test_harness.py` |
| 2.1, 2.2, 5.1, 5.6, 6.1, 8.1, 9.2, 9.3, 10.2, 10.3, 10.6, 11.4, 13.1, 13.5, 14.1, 14.2, 14.3, 15.3, 16.1, 16.2, 16.3 | Manifest/asset static analysis | `tests/manifest/test_*.py` |
| 2.3, 2.6, 6.4, 6.5, 7.2, 7.4, 12.3, 12.4, 4.5 | Example (unit/integration) | mixed |
| 2.4, 2.5 | Property P8 | `tests/property/test_persistence.py` |
| 2.5 (latency) | Smoke (3s ceiling) | `tests/smoke/test_demo1_latency.py` |
| 3.1, 3.4, 3.5, 4.1, 5.3, 7.1, 10.1, 10.4, 11.1, 11.3 | Smoke | `tests/smoke/` |
| 3.2, 5.2, 5.4, 5.5, 8.2, 8.3, 8.4, 8.5, 9.1, 10.2, 10.5, 11.2, 12.6, 14.4, 15.1, 15.4 | Integration | `integration/*.bats` |
| 3.3 | Example (broken-manifest scenario) | `integration/demo1.bats` |
| 4.2 | Example (checksum) | `tests/example/test_model_upload.py` |
| 4.3, 4.4 | Property P6 | `tests/property/test_upload_decision.py` |
| 6.2, 6.3 | Property P4 | `tests/property/test_alb_wait.py` |
| 7.3 | Property P9 | `tests/property/test_spa_render.js` |
| 12.1, 12.2 | Property P3 | `tests/property/test_teardown_selection.py` |
| 12.5, 16.4 | Property P1 | `tests/property/test_harness.py` |
| 13.2, 13.3, 13.4 | Property P2 | `tests/property/test_readiness_agg.py` |
| 15.2 | Property P7 | `tests/property/test_tag_merger.py` |

Every acceptance criterion has at least one row. The requirements were revised (2026-07-16) to be accelerator-neutral and CloudWatch-based, so no interpretation layer is needed — tests assert the requirements as written.

### Local vs. cloud test execution

- All property tests, all manifest static-analysis tests, and P9 run locally with no cloud dependency.
- P8 runs against `kind` locally.
- Integration and smoke tests require a real EKS cluster; they are run manually before the talk (rehearsal) and are the source of the `Fallback_Assets` captures.
