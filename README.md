# EKS KubeAI Demos — Presenter Runbook

> **Presenting?** Start with [DEMO_RUNBOOK.md](DEMO_RUNBOOK.md) — say/do/see beats for both demos.

Two script-driven live demos on a single EKS cluster for the KubeAI tech talk:

- **Demo 1 — "Deploy an App on EKS"** (4-minute budget): three-tier app (nginx frontend + FastAPI + Postgres/PVC) deployed live with `kubectl apply -k`.
- **Demo 2 — "Serve a Model on EKS"** (5-minute budget): llama-server (CPU) serving Qwen2.5-1.5B-Instruct Q4_K_M from S3, behind an ALB, with a chat SPA, a live in-app stats panel (TTFT, tokens/sec), CloudWatch Container Insights, and Karpenter scale-to-zero.

Every script sources `scripts/config.sh`, is idempotent, and supports `--help`. Overrides go in a git-ignored `./.env.local`.

## 1. Cold provisioning (day before, ~30-40 min wall clock)

Run in this exact order — each script blocks until its components are Ready:

```bash
scripts/cluster.sh up        # eksctl cluster + system nodegroup + add-ons (EBS CSI, metrics-server, Container Insights)
scripts/addons.sh up         # IRSA + AWS LB Controller + Karpenter (strict serial order)
scripts/models.sh upload "$MODEL_NAME"   # HF download → SHA-256 → s5cmd to S3; idempotent (skips if MANIFEST.json matches)
scripts/demo1.sh build       # build + push the demo1-api image to ECR
scripts/demo1.sh up          # deploy Demo 1, wait for Ready, print frontend URL
scripts/demo2.sh build       # build + push the ttft-observer image to ECR
scripts/demo2.sh up          # deploy Demo 2, put CloudWatch dashboard, wait for ALB healthy, print URLs
```

`demo2.sh up` prints three URLs on stdout: the **Chat_UI URL**, the **CloudWatch dashboard URL**, and the **Inference endpoint URL**. Bookmark all three.

## 2. Pre-talk checklist (morning of)

- [ ] **Kubeconfig fresh** — every script re-runs `aws eks update-kubeconfig` on start, but sanity-check with `kubectl get nodes` (expect 2 Ready `m6i.large` system nodes).
- [ ] **`.env.local` present** and pointing at the right account/region (`AWS_REGION`, `CLUSTER_NAME`, any overrides).
- [ ] **Model weights verified** — `scripts/models.sh verify "$MODEL_NAME"` re-checksums the GGUF in S3 against `MANIFEST.json`.
- [ ] **ALB pre-warmed** — ALB provisioning can take 3-5 minutes, so never run a full `demo2.sh up` live. Run `scripts/demo2.sh up` the night before and then `scripts/demo2.sh scale-zero`: the ALB and Ingress stay standing (an idle ALB costs ~$0.02/hr) while the inference node terminates. The live demo then only pays the fast `warm` path.
- [ ] **Health checks green** — `scripts/demo1.sh health && scripts/demo2.sh health` (read-only; exit 0 means everything Ready or intentionally scaled to zero).
- [ ] **Fallback assets current** — `scripts/fallback.sh verify` passes; screenshots open in `.kiro/specs/eks-kubeai-demos/fallback/FALLBACK.md`.
- [ ] Two browser tabs ready: Chat_UI, CloudWatch dashboard. One side terminal logged in and `cd`'d to the repo.

## 3. Live demo — Demo 1 (4 minutes)

```bash
# On screen, from the repo root:
kubectl apply -k manifests/demo1/

# Watch the declarative loop converge:
kubectl get pods -n demo1 -w        # Ctrl-C once all pods are Ready
```

Then open the frontend URL (printed earlier by `demo1.sh up`; also `kubectl get ingress -n demo1`). Submit a message on the message board — it round-trips through the API into Postgres and renders back in under 3 seconds. Optional persistence beat: delete the Postgres pod and show the messages survive the reschedule.

## 4. Live demo — Demo 2 (5 minutes)

```bash
# Side terminal, at the start of the segment (cold start typically ~50-80 s):
scripts/demo2.sh warm     # scales model-server 0→1, waits Ready, seeds a hello request
```

While `warm` runs, narrate the Karpenter story: `kubectl get pods -n demo2 -w` shows the Model_Server pod Pending → a fresh inference node appears → Running.

1. **Chat** — in the Chat_UI tab, send a prompt; tokens stream live (~30-45 tok/s).
2. **Stats panel** — point at the in-app stats panel next to the chat: TTFT for the request you just made, tokens/sec, and the TTFT sparkline (updates within ~2 s; zero-TTFT artifacts are excluded).
3. **CloudWatch tab** — switch to the CloudWatch dashboard: cluster node count stepped up when Karpenter provisioned the inference node; Model_Server pod CPU climbing during generation.
4. **Finish with scale-to-zero**:

```bash
scripts/demo2.sh scale-zero   # replicas→0, waits for the inference node to terminate (~60-180 s)
```

Show the node count dropping back on the CloudWatch dashboard (or `kubectl get nodes`).

## 5. Cost expectations

- A full rehearsal plus the live run costs **single-digit dollars**.
- While the cluster is up you pay the EKS control plane (**$0.10/hr**) plus **2× m6i.large** system nodes (~$0.19/hr on-demand); the inference node (c7i.2xlarge, spot-first, ~$0.05/hr spot) only exists between `warm` and `scale-zero`.
- An idle pre-warmed ALB is ~$0.02/hr. Container Insights log ingestion is cents at this scale.
- Cost discipline: `scale-zero` whenever you are not actively chatting; do not leave the cluster up overnight longer than needed.

## 6. Teardown

```bash
scripts/teardown.sh --workloads   # between rehearsals: demos + ALBs + PVCs + CloudWatch dashboard; cluster stays
scripts/teardown.sh --all         # after the talk: everything — cluster, S3 weights (unless KEEP_S3=true),
                                  # Container Insights log groups, IAM roles; ends with a tag-scoped sweep audit
scripts/teardown.sh --dry-run     # preview what would be deleted
```

Both scopes are safe to re-run (idempotent) and only touch resources tagged `kubeai-demo=true`.

## 7. If something breaks on stage

Fall back to the pre-captured screenshots: `.kiro/specs/eks-kubeai-demos/fallback/FALLBACK.md` maps every demo step to its screenshot. Refresh them after a successful rehearsal with `scripts/fallback.sh capture`.

For any script, `scripts/<name>.sh --help` prints its purpose, sub-commands, required environment, and flags.

## Running from a fresh EC2 instance

The scripts are self-contained once the CLIs exist. On a new instance:

1. **Launch the instance in the SAME AWS account you want the demo in** (the
   scripts derive account ID, S3 bucket, and ECR registry from the active
   credentials). t3.medium or larger, x86_64 or arm64, 20 GiB disk, and an
   instance role with administrator access (eksctl creates IAM roles, VPCs,
   and CloudFormation stacks). Alternatively `aws configure` with admin keys.
2. Bootstrap the tools (idempotent):
   ```bash
   git clone https://github.com/jessetop/eks-kubeai-demos.git && cd eks-kubeai-demos
   sudo bash scripts/setup-tools.sh
   newgrp docker   # or log out/in, only needed before `build` commands
   ```
3. Sanity-check identity, then run the normal order:
   ```bash
   aws sts get-caller-identity        # confirm the intended account
   scripts/cluster.sh up
   scripts/addons.sh up
   scripts/demo1.sh up                # images/model already in ECR/S3? then no build/upload needed
   scripts/demo2.sh up && scripts/demo2.sh warm
   ```
   `models.sh upload` and the two `build` commands are only needed the first
   time per account — both target accounts are already populated.

Every script refreshes the kubeconfig itself, so no kubectl setup is needed.
