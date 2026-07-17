#!/usr/bin/env bash
# cluster.sh — EKS cluster lifecycle: create (idempotent), delete, status.
set -Eeuo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
USAGE: cluster.sh <up|down|status> [--help]

Purpose: create, delete, or report on the demo EKS cluster (cluster.yaml).

Sub-commands:
  up      Create the EKS cluster from cluster.yaml if it does not exist
          (idempotent — an existing cluster is detected and reused), always
          refresh the local kubeconfig, and wait for the system nodes to be
          Ready. Prints cluster_name/region to stdout on success.
  down    Delete the EKS cluster and its eksctl-managed resources
          (eksctl delete cluster --disable-nodegroup-eviction --wait).
          Idempotent — a missing cluster is a successful no-op.
  status  Read-only: cluster existence/status and node readiness.

Required env (defaulted by scripts/config.sh; override via ./.env.local):
  AWS_REGION, CLUSTER_NAME

Optional flags:
  --help  Print this help and exit 0.

Exit codes: 0 success | 1 step failure(s) | 2 pre-flight/usage error | 130 SIGINT
EOF
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/config.sh
source "${SCRIPT_DIR}/config.sh"

trap 'log_error "cluster.sh: interrupted"; exit 130' INT

readonly CLUSTER_CONFIG="${ROOT_DIR}/cluster.yaml"

cluster_exists() {
  eksctl get cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# up
# ---------------------------------------------------------------------------

ensure_cluster() {
  if cluster_exists; then
    log_info "cluster ${CLUSTER_NAME} already exists in ${AWS_REGION}; skipping create (idempotent, AC 1.2)"
    return 0
  fi
  log_info "creating cluster ${CLUSTER_NAME} from ${CLUSTER_CONFIG} (~15-20 min)"
  eksctl create cluster -f "${CLUSTER_CONFIG}"
}

update_kubeconfig() {
  # Always refresh — protects against a stale day-of kubeconfig context.
  aws eks update-kubeconfig --name "${CLUSTER_NAME}" --region "${AWS_REGION}"
}

wait_system_nodes() {
  kubectl wait node --selector role=system --for=condition=Ready --timeout=600s
}

cmd_up() {
  with_step "create or reuse EKS cluster" ensure_cluster
  with_step "update kubeconfig" update_kubeconfig
  with_step "wait for system nodes Ready" wait_system_nodes
  finalize_or_exit
  # stdout is machine-parseable output only (AC 11.4 pattern).
  printf 'cluster_name=%s\n' "${CLUSTER_NAME}"
  printf 'region=%s\n' "${AWS_REGION}"
}

# ---------------------------------------------------------------------------
# down
# ---------------------------------------------------------------------------

delete_cluster() {
  if ! cluster_exists; then
    log_info "cluster ${CLUSTER_NAME} not found in ${AWS_REGION}; nothing to delete (idempotent)"
    return 0
  fi
  log_info "deleting cluster ${CLUSTER_NAME} (this takes ~10-15 min)"
  eksctl delete cluster \
    --name "${CLUSTER_NAME}" \
    --region "${AWS_REGION}" \
    --disable-nodegroup-eviction \
    --wait
}

cmd_down() {
  with_step "delete EKS cluster" delete_cluster
  finalize_or_exit
}

# ---------------------------------------------------------------------------
# status (read-only)
# ---------------------------------------------------------------------------

cmd_status() {
  if ! cluster_exists; then
    log_info "cluster ${CLUSTER_NAME} does not exist in ${AWS_REGION}"
    printf 'cluster_name=%s status=absent\n' "${CLUSTER_NAME}"
    return 0
  fi
  local status
  status="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
    --query 'cluster.status' --output text)"
  log_info "cluster ${CLUSTER_NAME}: ${status}"
  kubectl get nodes -o wide 1>&2 || log_warn "kubectl cannot reach the cluster (run: cluster.sh up)"
  printf 'cluster_name=%s status=%s\n' "${CLUSTER_NAME}" "${status}"
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
  local verb="${1:-}"
  case "${verb}" in
    up)     cmd_up ;;
    down)   cmd_down ;;
    status) cmd_status ;;
    "")
      usage >&2
      log_error "missing sub-command"
      exit 2
      ;;
    *)
      usage >&2
      log_error "unknown sub-command: ${verb}"
      exit 2
      ;;
  esac
}

main "$@"
