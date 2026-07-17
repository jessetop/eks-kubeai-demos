#!/usr/bin/env bash
# demo-watch.sh — the second-terminal watch for Demo 2's Karpenter beats.
# Shows nodes (with their role label) and Karpenter NodeClaims, live.
# The audience watches the inference node vanish on scale-zero and a fresh
# spot node appear on warm. Ctrl-C to exit.
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
source "${SCRIPT_DIR}/config.sh"
kube_ensure_kubeconfig

echo "== Watching nodes + Karpenter NodeClaims (Ctrl-C to stop) ==" >&2
kubectl get nodes -L role -L karpenter.sh/nodepool --watch &
NODES_PID=$!
trap 'kill "${NODES_PID}" 2>/dev/null || true' EXIT INT
kubectl get nodeclaims --watch 2>/dev/null || wait "${NODES_PID}"
