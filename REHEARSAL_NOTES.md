# Overnight Rehearsal Notes — 2026-07-17 (for the talk today)

Claude ran this autonomously overnight. **Commitment: full `teardown.sh --all` (with `KEEP_S3=true`) runs at the end, success or failure**, so no big overnight bill. Only S3 (~1 GB model, pennies) and ECR images survive.

## Status log

- 01:12 **Attempt 1 cluster create FAILED in 10s** — eksctl: `autoApplyPodIdentityAssociations` requires the `eks-pod-identity-agent` add-on. FIXED in cluster.yaml.
  - NOTE: my background wrappers masked exit codes (trailing `echo`), so failures initially reported as success. Wrappers fixed — all reruns report honest exit codes.
- 01:13 **Image builds SUCCEEDED** (genuine): `demo1-api:v1` and `ttft-observer:v1` both pushed to ECR. Go sidecar compiled first try.
- 01:14 **Attempt 1 model upload FAILED** — huggingface_hub 1.x removed `huggingface-cli`; must use `hf download`. FIXED in models.sh.
- 01:29 Attempt 1 addons + demo1 up failed (no cluster; kubeconfig pointed at a stale us-east-1 context). Will re-run after cluster exists.
- 01:33 **Attempt 2 launched**: cluster.sh up + models.sh upload running in parallel.

## Remaining plan (updated as it happens)

1. cluster.sh up (attempt 2) — ✅ DONE (2 system nodes Ready, EKS 1.34)
2. models.sh upload (attempt 2) — ✅ DONE (GGUF + MANIFEST.json verified in S3)
3. addons.sh up — ✅ DONE (LBC, Karpenter, NodePool, IRSA all in)
4. demo1.sh up — ✅ DONE + verified (POST 201/GET 200 in ~80ms via ALB)
5. demo2.sh up — ✅ DONE + verified (streamed completion via ALB, /stats TTFT=0.085s, CloudWatch dashboard exists). Cold start: node provision→Ready ~50s
6. teardown --all — ✅ DONE (see Final state below)

## Morning checklist (fresh provisioning for the talk)

```bash
cd ~/Projects/Kiro/eks_model_demo
scripts/cluster.sh up      # ~20 min
scripts/addons.sh up       # ~8 min
scripts/demo1.sh up        # images + model already in ECR/S3
scripts/demo2.sh up
scripts/demo2.sh warm      # then scale-zero to park until the talk
```

Budget ~45 min before the talk. See README.md for the live-demo command beats.

## Known fixes applied tonight (already committed to the scripts)

- cluster.yaml: added `eks-pod-identity-agent` add-on
- models.sh: `huggingface-cli download` → `hf download`
- demo2 kustomization: Karpenter CRs moved out (applied by addons.sh); llama.cpp image pinned to verified `ghcr.io/ggml-org/llama.cpp:server-b5350`

## Final state — verified ~03:20 (2026-07-17)

**Sweep verified clean of anything billable:**
- EC2 instances: both terminated (verified by state, not just tags); zero running/stopped instances tagged kubeai-demo
- EBS volumes: gone (NotFound)
- ALBs: none. NAT gateways: none. EKS cluster: deleted.
- CFN stack `eksctl-kubeai-demo-cluster`: hit DELETE_FAILED once (subnets still had ENIs at first pass — a known eksctl race); delete re-issued after ENIs cleared, now DELETE_IN_PROGRESS on the empty VPC shell. Zero cost either way.
- RGT tag sweep shows stale entries for already-deleted resources — normal, clears within hours.

**Deliberately kept (pennies):** S3 bucket with the 1.1 GB model + manifest; ECR repos demo1-api:v1 and ttft-observer:v1.

## Rehearsal verdict: PASS

Both demos deployed and verified end-to-end by script. Demo 1: POST/GET via ALB ~80 ms. Demo 2: Karpenter spot node ~50 s to Ready, streamed completion via ALB, /stats TTFT 0.085 s, CloudWatch dashboard created, scale-to-zero within the consolidation window. Four integration bugs found and fixed in the repo (see status log). Untested: chat UI in a real browser — click it during morning setup.
