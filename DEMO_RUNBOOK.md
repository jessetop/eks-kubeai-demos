# Presenter Runbook — the two live demos, beat by beat

Every beat: **SAY** (the point) → **DO** (exact command) → **SEE** (what appears).
Grab URLs any time:

```bash
echo "demo1:  http://$(kubectl get ingress -n demo1 -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')"
echo "demo2:  http://$(kubectl get ingress demo2-chat -n demo2 -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
```

## Pre-talk (30+ min before)

```bash
./scripts/demo1.sh health && ./scripts/demo2.sh health   # everything Ready?
./scripts/demo2.sh warm                                  # model up + stats panel seeded
```

Open 3 browser tabs: demo1 app, demo2 chat, CloudWatch → Dashboards →
`kubeai-demo` (ROI account, us-west-2). Open 2 terminals in the repo root.
If anything is broken: `.kiro/specs/eks-kubeai-demos/fallback/FALLBACK.md`.

---

## Demo 1 — "Deploy an App on EKS" (4 min, slide 20)

*No Karpenter here — Demo 1 scales PODS on the fixed system nodes. Node
scaling is Demo 2's punchline; the contrast is deliberate.*

**Beat 1 — the declarative loop.**
SAY: "I don't script steps. I declare what I want in YAML and Kubernetes makes it real."
DO: `kubectl apply -k manifests/demo1/`
SEE: `...unchanged` lines — it already matches (idempotency IS the demo). Then
`kubectl get pods -n demo1` — frontend ×2, api ×2, postgres-0, all Running.

**Beat 2 — it's a real app.**
SAY: "Three tiers: nginx, an API, Postgres with a real disk — behind one load balancer."
DO: open the demo1 URL, post a message.
SEE: it renders back — written to Postgres and read back through the API.

**Beat 3 — scale by editing a file.**
SAY: "Scaling is not a procedure. It's changing one number in a file."
DO: edit `manifests/demo1/frontend/deployment.yaml` → `replicas: 2` → `5`, then
`kubectl apply -k manifests/demo1/` and `kubectl get pods -n demo1 -w`
SEE: three new frontend pods race to Running in seconds. (Revert to 2 after.)

**Beat 4 — self-healing + persistence.**
SAY: "What if the database dies at 3am? Nobody gets paged."
DO: `kubectl delete pod postgres-0 -n demo1` then `kubectl get pods -n demo1 -w`
SEE: postgres-0 recreated on the same volume. Refresh the browser — messages
survived. That's the PersistentVolume doing its job.

---

## Demo 2 — "Serve a Model on EKS" (5 min, slide 25)

*YES, this is Karpenter: the `inference` NodePool provisions a spot node when
the model pod is Pending, and consolidates it away ~60s after it empties.
You can watch nodes appear and vanish live.*

**Terminal setup for the node beats** (second terminal, leave running):

```bash
./scripts/demo-watch.sh        # = kubectl get nodes,nodeclaims -w with labels
```

**Beat 1 — chat with the model.**
SAY: "An open-weight LLM, self-hosted on this cluster, behind an OpenAI-compatible API. Just Deployments and Services — no special AI platform."
DO: demo2 chat tab, ask something ("explain Kubernetes in two sentences").
SEE: tokens stream live; the stats panel updates — point at **TTFT ~0.1–0.3 s**
and **~30 tokens/sec**. "Time-to-first-token is the metric your users feel."

**Beat 2 — the dashboard.**
SAY: "Slide 31 said observability first — this is CloudWatch Container Insights, zero exporters installed."
DO: CloudWatch tab, dashboard `kubeai-demo`.
SEE: node count, model-server pod CPU (spikes during generation), ALB requests.

**Beat 3 — scale to ZERO (the money beat).**
SAY: "This node costs real money. Watch what happens when the model isn't needed."
DO (terminal 1): `./scripts/demo2.sh scale-zero`   *(blocks until done, ~2 min)*
SEE (watch terminal): the model pod terminates → the `inference` node drains →
**the node disappears from the list**. Karpenter consolidated it. SAY: "Zero
replicas means zero GPU-class nodes. I stop paying the moment I stop serving."
CloudWatch node count steps down a minute later.

**Beat 4 — cold start from zero.**
SAY: "And when a request shows up? Karpenter buys me a machine."
DO (terminal 1): `./scripts/demo2.sh warm`
SEE (watch terminal): a NodeClaim appears instantly → a fresh spot node joins
(~60–90 s) → model pod pulls, streams 1.1 GB of weights from S3 into memory,
goes Ready → `warm` fires a completion. Back to the chat tab: ask something —
tokens stream again. Total: about 2 minutes, request to first token.

**Close:** "Same cluster, same primitives as the boring web app in Demo 1.
That's the whole point — slide 33's cost levers (spot, scale-to-zero,
consolidation) are just Kubernetes objects."

---

## If something breaks on stage

- Fallback screenshots: `.kiro/specs/eks-kubeai-demos/fallback/FALLBACK.md`
- Model pod stuck? `kubectl describe pod -n demo2 -l app=model-server | tail -20`
- ALB 503 on chat? Model is at 0 replicas — run `./scripts/demo2.sh warm`.
- Anything worse: narrate over the screenshots; the architecture story stands.

## After the talk

```bash
./scripts/demo2.sh scale-zero      # immediately — parks the expensive node
./scripts/teardown.sh --all        # when fully done (KEEP_S3=true to keep the model)
```
