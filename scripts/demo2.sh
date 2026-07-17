#!/usr/bin/env bash
#
# demo2.sh — deploy / operate / tear down the Demo 2 inference stack
# (llama-server + ttft-observer + chat-ui + Karpenter autoscaler + ALB +
# CloudWatch dashboard). Design §3.3/§3.5/§3.7/§3.8/§4.
#
# Contract (design §4.3): set -Eeuo pipefail, verb subcommands, --help,
# exit 0 success / 1 step failure / 2 pre-flight / 130 SIGINT.
# stdout carries only machine-parseable output (URLs); logs go to stderr.
#
# Assumptions about the shared harness (written alongside this script):
#   scripts/config.sh       exports AWS_REGION CLUSTER_NAME MODEL_BUCKET
#                           MODEL_NAME MODEL_GGUF_FILE CW_DASHBOARD_NAME
#                           CONSOLIDATION_AFTER WEIGHT_LOAD_TIMEOUT
#                           ECR_REGISTRY ECR_REPO_TTFT IMAGE_TAG, and runs
#                           require::env / require::tools (exit 2 on failure).
#   scripts/lib/log.sh      log_info/log_warn/log_error, with_step,
#                           finalize_or_exit (exit 1 + summary if any step failed).
#   scripts/lib/aws.sh      retry <max> <sleep> -- <cmd...>;
#                           tag_merge_cli <demo> [k=v...] -> "Key=k,Value=v"
#                           lines (always includes kubeai-demo=true);
#                           alb_wait_healthy <tg-arn> <deadline-seconds>.
#   scripts/lib/kube.sh     readiness_aggregate ("name bool" pairs on stdin;
#                           exit 0 iff all true, names failures);
#                           kube_deploy_ready <ns> <deploy> -> true/false;
#                           kube_ingress_host <ns> <ingress> -> ALB DNS name.
#   addons.sh               created the IRSA role with
#                           `eksctl create iamserviceaccount --role-only
#                            --namespace demo2 --name model-server` so
#                           `eksctl get iamserviceaccount` can resolve its ARN.
#
# Placeholder substitution (documented in manifests/demo2/model-server/deployment.yaml):
#   rendered `kubectl kustomize` output is piped through sed for
#   MODEL_BUCKET_PLACEHOLDER, ECR_REGISTRY_PLACEHOLDER image, and
#   IRSA_ROLE_ARN_PLACEHOLDER before kubectl apply.

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
MANIFEST_DIR="${REPO_ROOT}/manifests/demo2"
BASE_DIR="${REPO_ROOT}/manifests/base"
NAMESPACE="demo2"
# ttft-observer build context (Go sidecar source at repo root; override to relocate).
TTFT_OBSERVER_SRC="${TTFT_OBSERVER_SRC:-${REPO_ROOT}/ttft-observer}"

# config.sh sources lib/{log,require,aws,kube}.sh itself.
# shellcheck source=config.sh
source "${SCRIPT_DIR}/config.sh"

trap 'log_warn "interrupted"; exit 130' INT

usage() {
  cat <<EOF
USAGE: demo2.sh <command> [args]

Purpose: deploy, operate, and tear down the Demo 2 inference stack
         (Model_Server, Inference_Endpoint, Chat_UI, Autoscaler config,
         CloudWatch dashboard) on the ${CLUSTER_NAME:-kubeai-demo} cluster.

Commands:
  build           Build and push the ttft-observer image to ECR (idempotent).
  up              Apply base + demo2 manifests, patch IRSA role ARN, create the
                  CloudWatch dashboard, wait for health, print URLs to stdout.
  down            Delete demo2 resources + dashboard, wait for the ALB to go away.
  health          Read-only health report (deployments, pods, ALB targets, /healthz).
  scale-zero      Scale model-server to 0 and wait for inference nodes to drain.
  scale-up [N]    Scale model-server to N replicas (default 1).
  warm            scale-up 1, wait Ready, send a hello completion to seed stats.
  wait-ingress    Wait (<=10 min) for >=1 healthy model-server ALB target.
  logs            Tail logs of weight-streamer, llama-server, ttft-observer, chat-ui.
  --help          Print this help.

Required env: provided by scripts/config.sh (AWS_REGION, CLUSTER_NAME,
              MODEL_BUCKET, ECR_REGISTRY, ...). Missing values exit 2.
Optional env: TTFT_OBSERVER_SRC (build context, default images/ttft-observer).

Exit codes: 0 success | 1 step failure | 2 pre-flight/usage | 130 interrupted.
EOF
}

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

ensure_kubeconfig() {
  # Guard against a stale kubeconfig context (design risk register).
  aws eks update-kubeconfig \
    --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null
}

# Resolve the IRSA role ARN created by addons.sh for demo2/model-server.
# Primary: eksctl (source of truth for eksctl-created iamserviceaccounts).
# Fallback: IAM role-name scan for the eksctl CFN naming convention
# (eksctl-<cluster>-addon-iamserviceaccount-demo2-model-server-*).
irsa_role_arn() {
  local arn=""
  if command -v eksctl >/dev/null 2>&1; then
    arn="$(eksctl get iamserviceaccount \
      --cluster "${CLUSTER_NAME}" --region "${AWS_REGION}" \
      --namespace "${NAMESPACE}" --name model-server -o json 2>/dev/null \
      | jq -r '.[0].status.roleARN // empty')" || arn=""
  fi
  if [[ -z "${arn}" ]]; then
    arn="$(aws iam list-roles --output text \
      --query "Roles[?contains(RoleName, 'iamserviceaccount-${NAMESPACE}-model') && contains(RoleName, '${CLUSTER_NAME}')] | [0].Arn")" || arn=""
    [[ "${arn}" == "None" ]] && arn=""
  fi
  [[ -n "${arn}" ]] || return 1
  printf '%s\n' "${arn}"
}

# Render the demo2 kustomization with all placeholders substituted.
# $1 (optional): IRSA role ARN; defaults to leaving the placeholder intact
# (fine for `kubectl delete`, which matches on names only).
render_manifests() {
  local role_arn="${1:-IRSA_ROLE_ARN_PLACEHOLDER}"
  kubectl kustomize "${MANIFEST_DIR}" \
    | sed \
        -e "s|MODEL_BUCKET_PLACEHOLDER|${MODEL_BUCKET}|g" \
        -e "s|ECR_REGISTRY_PLACEHOLDER/kubeai-demo/ttft-observer:v1|${ECR_REGISTRY}/${ECR_REPO_TTFT}:${IMAGE_TAG}|g" \
        -e "s|IRSA_ROLE_ARN_PLACEHOLDER|${role_arn}|g"
}

alb_hostname() {
  # demo2-inference and demo2-chat share one ALB (group.name: demo2), but the
  # LB controller sometimes stamps the hostname on only one member ingress —
  # try both.
  local host
  host="$(kube_ingress_host "${NAMESPACE}" demo2-inference)"
  [[ -n "${host}" ]] || host="$(kube_ingress_host "${NAMESPACE}" demo2-chat)"
  printf '%s' "${host}"
}

# Find the target group the LB controller created for the model-server
# Service (tagged elbv2.k8s.aws/cluster=<cluster> and
# ingress.k8s.aws/resource=demo2/demo2-inference-model-server:8080).
model_server_tg_arn() {
  local arn tags
  for arn in $(aws elbv2 describe-target-groups --region "${AWS_REGION}" \
      --query 'TargetGroups[].TargetGroupArn' --output text | tr '\t' '\n'); do
    [[ -n "${arn}" ]] || continue
    tags="$(aws elbv2 describe-tags --region "${AWS_REGION}" \
      --resource-arns "${arn}" \
      --query 'TagDescriptions[0].Tags' --output json 2>/dev/null)" || continue
    if jq -e --arg cluster "${CLUSTER_NAME}" '
        (map(select(.Key == "elbv2.k8s.aws/cluster" and .Value == $cluster)) | length > 0)
        and
        (map(select(.Key == "ingress.k8s.aws/resource" and (.Value | contains("model-server")))) | length > 0)
      ' <<<"${tags}" >/dev/null; then
      printf '%s\n' "${arn}"
      return 0
    fi
  done
  return 1
}

wait_rollout() {
  # wait_rollout <deployment> <timeout-seconds>; non-fatal (caller aggregates).
  local name="$1" timeout="$2"
  kubectl rollout status "deploy/${name}" -n "${NAMESPACE}" \
    --timeout="${timeout}s" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# build
# ---------------------------------------------------------------------------

ensure_ecr_repo() {
  if aws ecr describe-repositories --region "${AWS_REGION}" \
      --repository-names "${ECR_REPO_TTFT}" >/dev/null 2>&1; then
    log_info "ECR repository ${ECR_REPO_TTFT} already exists"
  else
    local -a tag_args
    mapfile -t tag_args < <(tag_merge_cli demo2)
    aws ecr create-repository --region "${AWS_REGION}" \
      --repository-name "${ECR_REPO_TTFT}" \
      --tags "${tag_args[@]}" >/dev/null
    log_info "created ECR repository ${ECR_REPO_TTFT}"
  fi
}

ecr_login() {
  aws ecr get-login-password --region "${AWS_REGION}" \
    | docker login --username AWS --password-stdin "${ECR_REGISTRY}" >/dev/null
}

build_image() {
  [[ -d "${TTFT_OBSERVER_SRC}" ]] || {
    log_error "ttft-observer source not found at ${TTFT_OBSERVER_SRC} (set TTFT_OBSERVER_SRC)"
    return 1
  }
  docker build -t "${ECR_REGISTRY}/${ECR_REPO_TTFT}:${IMAGE_TAG}" "${TTFT_OBSERVER_SRC}"
}

push_image() {
  docker push "${ECR_REGISTRY}/${ECR_REPO_TTFT}:${IMAGE_TAG}"
}

cmd_build() {
  with_step "ensure ECR repository" ensure_ecr_repo
  with_step "ECR docker login" ecr_login
  with_step "build ttft-observer image" build_image
  with_step "push ttft-observer image" push_image
  finalize_or_exit
  log_info "pushed ${ECR_REGISTRY}/${ECR_REPO_TTFT}:${IMAGE_TAG}"
}

# ---------------------------------------------------------------------------
# up
# ---------------------------------------------------------------------------

apply_base() {
  kubectl apply -k "${BASE_DIR}" >/dev/null
}

apply_demo2() {
  local role_arn
  role_arn="$(irsa_role_arn)" || {
    log_error "could not resolve IRSA role ARN for ${NAMESPACE}/model-server (run addons.sh up first)"
    return 1
  }
  log_info "IRSA role: ${role_arn}"
  render_manifests "${role_arn}" | kubectl apply -f - >/dev/null
}

wait_workloads_ready() {
  # chat-ui lands on the always-on system nodegroup: short timeout.
  # model-server replicas=1 triggers a Karpenter cold start: node provision
  # (~60 s) + image pull + weight stream + engine init, so allow
  # WEIGHT_LOAD_TIMEOUT + 180 s. (Alternative "deploy at 0 replicas and use
  # `warm` later" was considered; deploying at 1 keeps `up` health-gated
  # end-to-end per AC 11.1/13.2.)
  wait_rollout chat-ui 180 || log_warn "chat-ui rollout did not complete in 180s"
  wait_rollout model-server "$(( WEIGHT_LOAD_TIMEOUT + 180 ))" \
    || log_warn "model-server rollout did not complete in $(( WEIGHT_LOAD_TIMEOUT + 180 ))s"
  {
    printf 'chat-ui %s\n' "$(kube_deploy_ready "${NAMESPACE}" chat-ui)"
    printf 'model-server %s\n' "$(kube_deploy_ready "${NAMESPACE}" model-server)"
  } | readiness_aggregate
}

put_dashboard() {
  local body
  body="$(AWS_REGION="${AWS_REGION}" CLUSTER_NAME="${CLUSTER_NAME}" \
    envsubst '${AWS_REGION}${CLUSTER_NAME}' \
    < "${MANIFEST_DIR}/cloudwatch-dashboard.json")"
  # Note: the dashboard's ALB widget uses a SEARCH() expression with the free
  # text term "demo2" to match the LBC-generated LB name (k8s-demo2-*), so no
  # LoadBalancer dimension needs to be filled in at deploy time.
  aws cloudwatch put-dashboard --region "${AWS_REGION}" \
    --dashboard-name "${CW_DASHBOARD_NAME}" \
    --dashboard-body "${body}" >/dev/null
}

cmd_up() {
  with_step "update kubeconfig" ensure_kubeconfig
  with_step "apply base manifests" apply_base
  with_step "apply demo2 manifests" apply_demo2
  with_step "wait for workloads Ready" wait_workloads_ready
  with_step "put CloudWatch dashboard" put_dashboard
  with_step "wait for healthy ALB target" cmd_wait_ingress
  finalize_or_exit

  local host
  host="$(alb_hostname)"
  # stdout: machine-parseable outputs only (AC 11.4).
  printf 'Chat UI URL: http://%s/\n' "${host}"
  printf 'Inference endpoint URL: http://%s/v1\n' "${host}"
  printf 'CloudWatch dashboard URL: https://console.aws.amazon.com/cloudwatch/home?region=%s#dashboards:name=%s\n' \
    "${AWS_REGION}" "${CW_DASHBOARD_NAME}"
}

# ---------------------------------------------------------------------------
# wait-ingress
# ---------------------------------------------------------------------------

cmd_wait_ingress() {
  local tg
  log_info "resolving model-server target group..."
  if ! tg="$(retry 6 10 -- model_server_tg_arn)"; then
    log_error "Inference_Endpoint: no target group found for ${NAMESPACE}/model-server (is the ALB provisioned?)"
    return 1
  fi
  log_info "target group: ${tg}"
  # Polls target health up to the deadline; on failure emits the most recent
  # target-state string (AC 6.2/6.3, Property 4).
  alb_wait_healthy "${tg}" 600
}

# ---------------------------------------------------------------------------
# scale-zero / scale-up / warm
# ---------------------------------------------------------------------------

cmd_scale_zero() {
  kubectl scale "deploy/model-server" -n "${NAMESPACE}" --replicas=0 >/dev/null
  log_info "scaled model-server to 0 replicas; waiting for readyReplicas=0"

  local deadline=$(( SECONDS + 120 )) ready
  while (( SECONDS < deadline )); do
    ready="$(kubectl get deploy model-server -n "${NAMESPACE}" \
      -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" || ready=""
    [[ -z "${ready}" || "${ready}" == "0" ]] && break
    sleep 5
  done
  if [[ -n "${ready:-}" && "${ready}" != "0" ]]; then
    log_error "model-server still reports ${ready} ready replicas"
    return 1
  fi

  # Karpenter consolidation: 2 * consolidateAfter + 60s slack (design §4.5).
  local window=$(( 2 * ${CONSOLIDATION_AFTER%s} + 60 ))
  log_info "waiting up to ${window}s for inference nodes to drain (consolidateAfter=${CONSOLIDATION_AFTER})"
  deadline=$(( SECONDS + window ))
  local nodes
  while (( SECONDS < deadline )); do
    nodes="$(kubectl get nodes -l karpenter.sh/nodepool=inference \
      --no-headers 2>/dev/null)" || nodes=""
    [[ -z "${nodes}" ]] && break
    sleep 10
  done
  if [[ -n "${nodes:-}" ]]; then
    log_error "inference nodes still present after ${window}s:"
    printf '%s\n' "${nodes}" >&2
    return 1
  fi
  echo "Inference node count: 0"
}

cmd_scale_up() {
  local replicas="${1:-1}"
  [[ "${replicas}" =~ ^[0-9]+$ ]] || { log_error "scale-up: N must be an integer"; exit 2; }
  kubectl scale "deploy/model-server" -n "${NAMESPACE}" --replicas="${replicas}" >/dev/null
  log_info "scaled model-server to ${replicas} replica(s); Karpenter will provision capacity if needed"
}

send_hello_completion() {
  local host payload
  host="$(alb_hostname)"
  [[ -n "${host}" ]] || { log_error "no ALB hostname on demo2-inference or demo2-chat ingress"; return 1; }
  payload='{"model":"qwen2.5-1.5b-instruct","messages":[{"role":"user","content":"Say hello to the audience in one short sentence."}],"stream":false,"max_tokens":48}'
  # Retry: the pod can be Ready slightly before the ALB target flips healthy.
  retry 6 10 -- curl -fsS -m 120 \
    -H 'Content-Type: application/json' \
    -d "${payload}" \
    "http://${host}/v1/chat/completions" >/dev/null
}

cmd_warm() {
  cmd_scale_up 1
  local timeout=$(( WEIGHT_LOAD_TIMEOUT + 120 ))
  log_info "waiting up to ${timeout}s for model-server Ready (cold-start path)"
  if ! wait_rollout model-server "${timeout}"; then
    log_error "model-server did not become Ready within ${timeout}s"
    kubectl get pods -n "${NAMESPACE}" -l app=model-server >&2 || true
    return 1
  fi
  log_info "sending hello completion to seed the TTFT stats panel"
  send_hello_completion
  log_info "warm complete — stats panel and Container Insights now have datapoints"
}

# ---------------------------------------------------------------------------
# health (read-only, AC 13.5)
# ---------------------------------------------------------------------------

cmd_health() {
  log_info "deployments in ${NAMESPACE}:"
  kubectl get deploy -n "${NAMESPACE}" >&2 || true
  log_info "model-server pods:"
  kubectl get pods -n "${NAMESPACE}" -l app=model-server >&2 || true

  local chat_ok ms_ok tg tg_ok=false hz_ok=false host
  chat_ok="$(kube_deploy_ready "${NAMESPACE}" chat-ui)"
  ms_ok="$(kube_deploy_ready "${NAMESPACE}" model-server)"

  if tg="$(model_server_tg_arn 2>/dev/null)"; then
    if aws elbv2 describe-target-health --region "${AWS_REGION}" \
        --target-group-arn "${tg}" \
        --query 'TargetHealthDescriptions[?TargetHealth.State==`healthy`]' \
        --output text 2>/dev/null | grep -q .; then
      tg_ok=true
    fi
    log_info "target health ($(basename "${tg}")):"
    aws elbv2 describe-target-health --region "${AWS_REGION}" \
      --target-group-arn "${tg}" \
      --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Description]' \
      --output table >&2 || true
  else
    log_warn "no model-server target group found"
  fi

  host="$(alb_hostname)"
  if [[ -n "${host}" ]] && curl -fsS -m 10 "http://${host}/healthz" >/dev/null 2>&1; then
    hz_ok=true
  fi

  {
    printf 'chat-ui %s\n' "${chat_ok}"
    printf 'model-server %s\n' "${ms_ok}"
    printf 'alb-target-health %s\n' "${tg_ok}"
    printf 'endpoint-healthz %s\n' "${hz_ok}"
  } | readiness_aggregate
}

# ---------------------------------------------------------------------------
# logs (read-only)
# ---------------------------------------------------------------------------

cmd_logs() {
  local c
  for c in weight-streamer llama-server ttft-observer; do
    log_info "--- model-server / ${c} ---"
    kubectl logs -n "${NAMESPACE}" deploy/model-server -c "${c}" --tail=200 >&2 || true
  done
  log_info "--- chat-ui ---"
  kubectl logs -n "${NAMESPACE}" deploy/chat-ui --tail=100 >&2 || true
}

# ---------------------------------------------------------------------------
# down
# ---------------------------------------------------------------------------

delete_demo2_resources() {
  # Placeholder values are irrelevant for delete (matching is by name), so
  # render without substitution. Namespace demo2 itself is owned by
  # manifests/base and intentionally left standing.
  render_manifests | kubectl delete -f - --ignore-not-found >/dev/null 2>&1 || true
}

delete_dashboard() {
  aws cloudwatch delete-dashboards --region "${AWS_REGION}" \
    --dashboard-names "${CW_DASHBOARD_NAME}" >/dev/null 2>&1 || true
}

wait_alb_gone() {
  # Ingress deletion makes the LB controller delete the ALB (tagged
  # ingress.k8s.aws/stack=demo2). Poll until gone, max 5 min.
  local deadline=$(( SECONDS + 300 )) count
  while (( SECONDS < deadline )); do
    count="$(aws resourcegroupstaggingapi get-resources --region "${AWS_REGION}" \
      --resource-type-filters 'elasticloadbalancing:loadbalancer' \
      --tag-filters "Key=ingress.k8s.aws/stack,Values=demo2" \
      --query 'length(ResourceTagMappingList)' --output text 2>/dev/null)" || count=""
    if [[ "${count}" == "0" ]]; then
      log_info "demo2 ALB deleted"
      return 0
    fi
    log_info "waiting for demo2 ALB deletion (${count:-?} remaining)..."
    sleep 15
  done
  log_error "demo2 ALB still present after 300s"
  return 1
}

cmd_down() {
  with_step "update kubeconfig" ensure_kubeconfig
  with_step "delete demo2 kubernetes resources" delete_demo2_resources
  with_step "delete CloudWatch dashboard" delete_dashboard
  with_step "wait for ALB deletion" wait_alb_gone
  finalize_or_exit
  log_info "demo2 down complete"
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
  local cmd="${1:-}"
  if [[ -z "${cmd}" ]]; then
    usage >&2
    exit 2
  fi
  shift || true
  case "${cmd}" in
    --help | -h | help) usage; exit 0 ;;
    build)              cmd_build "$@" ;;
    up)                 cmd_up "$@" ;;
    down)               cmd_down "$@" ;;
    health)             cmd_health "$@" ;;
    scale-zero)         cmd_scale_zero "$@" ;;
    scale-up)           cmd_scale_up "$@" ;;
    warm)               cmd_warm "$@" ;;
    wait-ingress)       cmd_wait_ingress "$@" ;;
    logs)               cmd_logs "$@" ;;
    *)
      log_error "unknown command: ${cmd}"
      usage >&2
      exit 2
      ;;
  esac
}

main "$@"
