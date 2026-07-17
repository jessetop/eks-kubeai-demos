#!/usr/bin/env bash
# demo1.sh — lifecycle for Demo 1 ("Deploy an App on EKS"): three-tier
# message board (nginx frontend, FastAPI API, Postgres StatefulSet + PVC).
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=scripts/config.sh
source "${SCRIPT_DIR}/config.sh"

# Fresh boxes (e.g. a new EC2 instance) have no kubeconfig at all.
kube_ensure_kubeconfig

# Defensive defaults (config.sh is the source of truth for these).
: "${ECR_REPO_DEMO1_API:=kubeai-demo/demo1-api}"
: "${IMAGE_TAG:=v1}"

readonly NAMESPACE="demo1"
readonly INGRESS_NAME="demo1"
readonly SECRET_NAME="demo1-db-creds"
readonly IMAGE_PLACEHOLDER="kubeai-demo/demo1-api"
readonly BASE_DIR="${REPO_ROOT}/manifests/base"
readonly MANIFEST_DIR="${REPO_ROOT}/manifests/demo1"
readonly API_BUILD_CONTEXT="${REPO_ROOT}/demo1-api"
readonly ALB_DELETE_TIMEOUT_SECONDS=300
readonly EBS_DELETE_TIMEOUT_SECONDS=300

IMAGE_URI="${ECR_REGISTRY}/${ECR_REPO_DEMO1_API}:${IMAGE_TAG}"

trap 'log_error "demo1.sh: interrupted"; exit 130' INT

usage() {
  cat <<EOF
USAGE: demo1.sh <build|up|down|health|logs> [--help]

Purpose: build, deploy, verify, and tear down Demo 1 (namespace ${NAMESPACE}).

Sub-commands:
  build    Ensure the ECR repo exists, docker build demo1-api/, push to ECR.
           Prints the pushed image URI to stdout.
  up       Apply manifests/base/ (namespaces + gp3 StorageClass), create the
           demo1-db-creds Secret if absent, kubectl apply -k manifests/demo1/
           with the ECR image, wait for all workloads Ready and the ALB
           healthy. Prints the frontend URL to stdout. Idempotent.
  down     kubectl delete -k manifests/demo1/, wait for the ALB to be
           deleted, delete PVCs, wait for the EBS volumes to be deleted.
           Idempotent; continues on failure and summarises.
  health   Read-only readiness report for every Demo 1 component.
           Exit 0 iff everything is Ready. Never modifies cluster state.
  logs     Merged, prefixed log tail of frontend + api + postgres pods.

Required env (defaulted by scripts/config.sh):
  AWS_REGION, CLUSTER_NAME, ECR_REGISTRY, ECR_REPO_DEMO1_API, IMAGE_TAG

Optional flags:
  --help   Print this help and exit 0.

Exit codes: 0 success | 1 step failure | 2 pre-flight/usage error | 130 SIGINT
EOF
}

# ---------------------------------------------------------------------------
# Readiness helpers
# ---------------------------------------------------------------------------

# workload_ready <kind> <name> — echo "true" iff readyReplicas == spec.replicas.
workload_ready() {
  local kind="$1" name="$2" ready desired
  ready="$(kubectl get "${kind}" "${name}" -n "${NAMESPACE}" \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
  desired="$(kubectl get "${kind}" "${name}" -n "${NAMESPACE}" \
    -o jsonpath='{.spec.replicas}' 2>/dev/null || true)"
  if [[ -n "${desired}" && "${ready}" == "${desired}" ]]; then
    echo "true"
  else
    echo "false"
  fi
}

# Emit "name bool" pairs for every Demo 1 component (readiness_aggregate input).
readiness_snapshot() {
  printf 'frontend %s\n' "$(workload_ready deployment frontend)"
  printf 'api %s\n' "$(workload_ready deployment api)"
  printf 'postgres %s\n' "$(workload_ready statefulset postgres)"
}

# Wait indefinitely for every component to be Ready (SIGINT-interruptible, AC 3.3).
wait_all_ready() {
  log_info "waiting for Demo 1 workloads to become Ready (Ctrl-C to interrupt)"
  while true; do
    if readiness_snapshot | readiness_aggregate; then
      log_info "all Demo 1 workloads are Ready"
      return 0
    fi
    sleep 5
  done
}

alb_hostname() {
  kubectl get ingress "${INGRESS_NAME}" -n "${NAMESPACE}" \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# build
# ---------------------------------------------------------------------------

cmd_build() {
  if ! aws ecr describe-repositories \
    --repository-names "${ECR_REPO_DEMO1_API}" \
    --region "${AWS_REGION}" >/dev/null 2>&1; then
    log_info "creating ECR repository ${ECR_REPO_DEMO1_API}"
    aws ecr create-repository \
      --repository-name "${ECR_REPO_DEMO1_API}" \
      --region "${AWS_REGION}" \
      --image-tag-mutability MUTABLE \
      --tags Key=kubeai-demo,Value=true Key=demo,Value=demo1 Key=managed-by,Value=scripts \
      >/dev/null
  else
    log_info "ECR repository ${ECR_REPO_DEMO1_API} already exists"
  fi

  log_info "logging in to ${ECR_REGISTRY}"
  aws ecr get-login-password --region "${AWS_REGION}" \
    | docker login --username AWS --password-stdin "${ECR_REGISTRY}" >/dev/null

  log_info "building ${IMAGE_URI}"
  docker build -t "${IMAGE_URI}" "${API_BUILD_CONTEXT}"

  log_info "pushing ${IMAGE_URI}"
  docker push "${IMAGE_URI}"

  log_info "build complete"
  printf '%s\n' "${IMAGE_URI}"
}

# ---------------------------------------------------------------------------
# up
# ---------------------------------------------------------------------------

# Create demo1-db-creds only if absent, so the Postgres password survives
# re-runs (the PGDATA volume was initialised with the first password).
ensure_db_secret() {
  if kubectl get secret "${SECRET_NAME}" -n "${NAMESPACE}" >/dev/null 2>&1; then
    log_info "secret ${SECRET_NAME} already exists; keeping existing credentials"
    return 0
  fi
  log_info "generating Postgres credentials into secret ${SECRET_NAME}"
  local pg_password database_url
  pg_password="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"
  database_url="postgresql://postgres:${pg_password}@postgres.${NAMESPACE}.svc.cluster.local:5432/postgres"
  kubectl create secret generic "${SECRET_NAME}" -n "${NAMESPACE}" \
    --from-literal=POSTGRES_PASSWORD="${pg_password}" \
    --from-literal=DATABASE_URL="${database_url}" \
    --dry-run=client -o yaml \
    | kubectl label --local -f - kubeai-demo=true demo=demo1 -o yaml \
    | kubectl apply -f -
}

# Pin the resolved ECR image into the CHECKED-IN kustomization.yaml (in
# place, idempotent). Deliberate: during the talk the presenter runs
# `kubectl apply -k manifests/demo1/` verbatim, edits these files live, and
# re-applies — the checked-in kustomization must therefore reference the
# real image, not a placeholder. Leaves the file locally modified with the
# account-specific registry; that is expected on a demo box.
ensure_image_pin() {
  local kfile="${MANIFEST_DIR}/kustomization.yaml"
  if grep -q "newName:" "${kfile}"; then
    sed -i "s|newName: .*|newName: ${ECR_REGISTRY}/${ECR_REPO_DEMO1_API}|" "${kfile}"
  else
    sed -i "s|- name: ${IMAGE_PLACEHOLDER}|- name: ${IMAGE_PLACEHOLDER}\n    newName: ${ECR_REGISTRY}/${ECR_REPO_DEMO1_API}|" "${kfile}"
  fi
  log_info "pinned api image in kustomization.yaml: ${ECR_REGISTRY}/${ECR_REPO_DEMO1_API}:${IMAGE_TAG}"
}

cmd_up() {
  log_info "applying base manifests (namespaces + gp3 StorageClass)"
  kubectl apply -k "${BASE_DIR}"

  ensure_db_secret

  ensure_image_pin

  log_info "applying Demo 1 manifests (api image: ${IMAGE_URI})"
  kubectl apply -k "${MANIFEST_DIR}"

  wait_all_ready

  log_info "waiting for the Demo 1 ALB to report healthy targets"
  alb_wait_healthy "${NAMESPACE}" "${INGRESS_NAME}"

  local alb_dns
  alb_dns="$(alb_hostname)"
  if [[ -z "${alb_dns}" ]]; then
    log_error "ingress ${INGRESS_NAME} has no ALB hostname"
    return 1
  fi
  log_info "Demo 1 is up — frontend URL follows on stdout"
  printf 'http://%s/\n' "${alb_dns}"
}

# ---------------------------------------------------------------------------
# down
# ---------------------------------------------------------------------------

wait_alb_gone() {
  log_info "waiting for the Demo 1 ALB to be deleted (max ${ALB_DELETE_TIMEOUT_SECONDS}s)"
  local deadline=$((SECONDS + ALB_DELETE_TIMEOUT_SECONDS)) arns
  while ((SECONDS < deadline)); do
    arns="$(aws resourcegroupstaggingapi get-resources \
      --region "${AWS_REGION}" \
      --resource-type-filters "elasticloadbalancing:loadbalancer" \
      --tag-filters "Key=kubeai-demo,Values=true" "Key=demo,Values=demo1" \
      --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null || true)"
    if [[ -z "${arns}" || "${arns}" == "None" ]]; then
      log_info "Demo 1 ALB is gone"
      return 0
    fi
    sleep 10
  done
  log_error "timed out waiting for ALB deletion; still present: ${arns}"
  return 1
}

wait_ebs_volumes_gone() {
  log_info "waiting for Demo 1 EBS volumes to be deleted (max ${EBS_DELETE_TIMEOUT_SECONDS}s)"
  local deadline=$((SECONDS + EBS_DELETE_TIMEOUT_SECONDS)) vols
  while ((SECONDS < deadline)); do
    vols="$(aws ec2 describe-volumes \
      --region "${AWS_REGION}" \
      --filters "Name=tag:kubeai-demo,Values=true" \
                "Name=tag:kubernetes.io/created-for/pvc/namespace,Values=${NAMESPACE}" \
      --query 'Volumes[].VolumeId' --output text 2>/dev/null || true)"
    if [[ -z "${vols}" || "${vols}" == "None" ]]; then
      log_info "Demo 1 EBS volumes are gone"
      return 0
    fi
    sleep 10
  done
  log_error "timed out waiting for EBS volume deletion; still present: ${vols}"
  return 1
}

cmd_down() {
  with_step "delete-demo1-manifests" \
    kubectl delete -k "${MANIFEST_DIR}" --ignore-not-found=true --wait=true
  with_step "wait-alb-deleted" wait_alb_gone
  with_step "delete-demo1-pvcs" \
    kubectl delete pvc --all -n "${NAMESPACE}" --ignore-not-found=true --wait=true
  with_step "wait-ebs-volumes-deleted" wait_ebs_volumes_gone
  finalize_or_exit
}

# ---------------------------------------------------------------------------
# health (read-only, AC 13.5)
# ---------------------------------------------------------------------------

cmd_health() {
  log_info "Demo 1 workload readiness (namespace ${NAMESPACE}):"
  local summary
  summary="$(kubectl get deploy,statefulset -n "${NAMESPACE}" \
    -o jsonpath='{range .items[*]}{.kind}{"/"}{.metadata.name}{" "}{.status.readyReplicas}{"/"}{.spec.replicas}{"\n"}{end}' \
    2>/dev/null || true)"
  if [[ -n "${summary}" ]]; then
    while IFS=' ' read -r workload ratio; do
      if [[ -n "${workload}" ]]; then
        log_info "  ${workload} ready=${ratio}"
      fi
    done <<< "${summary}"
  else
    log_warn "  no Demo 1 workloads found in namespace ${NAMESPACE}"
  fi

  local alb_dns
  alb_dns="$(alb_hostname)"
  if [[ -n "${alb_dns}" ]]; then
    log_info "  ingress ${INGRESS_NAME}: http://${alb_dns}/"
  else
    log_warn "  ingress ${INGRESS_NAME}: no ALB hostname yet"
  fi

  readiness_snapshot | readiness_aggregate
}

# ---------------------------------------------------------------------------
# logs
# ---------------------------------------------------------------------------

cmd_logs() {
  log_info "tailing merged logs for frontend + api + postgres (Ctrl-C to stop)"
  kubectl logs -n "${NAMESPACE}" \
    -l 'app in (frontend,api,postgres)' \
    --all-containers=true --prefix=true --tail=100 --max-log-requests=12 -f
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
  local arg
  for arg in "$@"; do
    if [[ "${arg}" == "--help" || "${arg}" == "-h" ]]; then
      usage
      exit 0
    fi
  done

  local cmd="${1:-}"
  case "${cmd}" in
    build)  cmd_build ;;
    up)     cmd_up ;;
    down)   cmd_down ;;
    health) cmd_health ;;
    logs)   cmd_logs ;;
    "")
      usage >&2
      log_error "missing sub-command"
      exit 2
      ;;
    *)
      usage >&2
      log_error "unknown sub-command: ${cmd}"
      exit 2
      ;;
  esac
}

main "$@"
