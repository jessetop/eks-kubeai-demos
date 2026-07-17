#!/usr/bin/env bash
# lib/kube.sh — kubectl wait wrappers, readiness aggregation, JSONPath helpers.
# Sourced by scripts/config.sh.

# kube_wait_ready <namespace> <label-selector> <timeout>
# Blocks until every pod matching the selector is Ready (e.g. timeout "300s").
kube_wait_ready() {
  local ns="$1" selector="$2" timeout="$3"
  kubectl wait pod \
    --namespace "${ns}" \
    --selector "${selector}" \
    --for=condition=Ready \
    --timeout="${timeout}"
}

# readiness_aggregate — Property 2 (AC 13.2/13.3/13.4).
# Reads "name bool" pairs (whitespace-separated) on stdin. Exit 0 iff every
# bool is "true"; otherwise logs exactly the names whose value is false
# (anything other than "true" counts as false) and returns 1.
readiness_aggregate() {
  local name state
  local -a not_ready=()
  while IFS=$' \t' read -r name state _; do
    [[ -z "${name}" ]] && continue
    if [[ "${state}" != "true" ]]; then
      not_ready+=("${name}")
    fi
  done
  if ((${#not_ready[@]} > 0)); then
    local IFS=' '
    log_error "components not Ready: ${not_ready[*]}"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# JSONPath helpers
# ---------------------------------------------------------------------------

# kube_jsonpath <kind/name> <namespace> <jsonpath-expr>
kube_jsonpath() {
  kubectl get "$1" -n "$2" -o "jsonpath=$3" 2>/dev/null || true
}

# kube_deploy_ready <namespace> <deployment> — echoes "true"/"false".
kube_deploy_ready() {
  local ns="$1" name="$2" ready desired
  ready="$(kube_jsonpath "deployment/${name}" "${ns}" '{.status.readyReplicas}')"
  desired="$(kube_jsonpath "deployment/${name}" "${ns}" '{.spec.replicas}')"
  if [[ -n "${desired}" && "${ready}" == "${desired}" ]]; then
    echo "true"
  else
    echo "false"
  fi
}

# kube_deploy_readiness <namespace>
# Emits "name bool" lines for every Deployment in the namespace — feed the
# output straight into readiness_aggregate.
kube_deploy_readiness() {
  local ns="$1"
  kubectl get deploy -n "${ns}" -o json 2>/dev/null \
    | jq -r '.items[]
        | "\(.metadata.name) \((.status.readyReplicas // 0) == (.spec.replicas // 1))"'
}

# kube_ingress_host <namespace> <ingress> — ALB DNS name (empty if none).
kube_ingress_host() {
  local ns="$1" ingress="$2"
  kubectl get ingress "${ingress}" -n "${ns}" \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true
}

# Refresh the kubeconfig entry for the demo cluster (warn-only: safe to call
# when the cluster does not exist yet, e.g. teardown re-runs or fresh boxes).
kube_ensure_kubeconfig() {
  if aws eks update-kubeconfig \
      --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    return 0
  fi
  log_warn "could not refresh kubeconfig for ${CLUSTER_NAME} in ${AWS_REGION} (cluster may not exist yet)"
  return 0
}
