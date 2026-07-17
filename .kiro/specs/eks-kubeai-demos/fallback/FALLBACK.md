# FALLBACK.md — Live-Demo Fallback Assets

If a live step fails on stage, present the matching screenshot below and keep talking.
Screenshots are refreshed from a successful dry run with `scripts/fallback.sh capture`
and validated with `scripts/fallback.sh verify` (existence + PNG signature).

Last captured: never

## Demo 1 — "Deploy an App on EKS"

| Step | Presenter step | Screenshot | Caption |
|---|---|---|---|
| 1 | Show the cluster is up (`kubectl get nodes`) | `demo1/01-cluster-nodes.png` | Two Ready m6i.large system nodes before any demo workload is deployed. |
| 2 | Deploy live (`kubectl apply -k manifests/demo1/`) | `demo1/02-kubectl-apply.png` | `kubectl apply -k` output listing every created/configured demo1 resource. |
| 3 | Watch pods converge (`kubectl get pods -n demo1`) | `demo1/03-pods-ready.png` | All frontend, API, and Postgres pods Running and Ready in namespace demo1. |
| 4 | Open the frontend and submit a message | `demo1/04-frontend-rendering.png` | The message board rendering a submitted value read back from Postgres through the API. |

## Demo 2 — "Serve a Model on EKS"

| Step | Presenter step | Screenshot | Caption |
|---|---|---|---|
| 1 | `demo2.sh warm` — Karpenter provisions the inference node | `demo2/01-model-server-scheduling.png` | Model_Server pod events: Pending → Karpenter nominates a node → Scheduled and Running. |
| 2 | Chat in the SPA — tokens stream live | `demo2/02-chat-streamed.png` | Chat UI mid-stream with a partially rendered response arriving token by token. |
| 3 | Show the stats panel and the CloudWatch dashboard | `demo2/03-stats-panel-cloudwatch.png` | In-app stats panel with TTFT and tokens/sec populated, alongside the CloudWatch dashboard showing the cluster node count stepped up. |
| 4 | `demo2.sh scale-zero` — the inference node terminates | `demo2/04-scale-to-zero.png` | `kubectl get nodes` before/after: the Karpenter inference node is gone within the consolidation window. |
