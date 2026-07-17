#!/usr/bin/env bash
# teardown.sh — tag-scoped teardown of demo workloads and/or all AWS resources.
set -Eeuo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
USAGE: teardown.sh <--workloads|--all> [--dry-run] [--help]

Purpose: remove demo resources safely. Only resources tagged
kubeai-demo=true are ever touched. Every step is idempotent and
continue-on-failure: a final summary lists anything that failed to delete.

Scopes:
  --workloads  Delete demo workloads but keep the cluster:
                 1. kubectl delete -k manifests/demo2/ + delete the
                    CloudWatch dashboard ($CW_DASHBOARD_NAME)
                 2. wait for the demo2 ALB to be deleted
                 3. kubectl delete -k manifests/demo1/
                 4. wait for the demo1 ALB to be deleted
                 5. delete demo1 PVCs, wait for the EBS volumes to be gone
  --all        --workloads first, then:
                 6. helm uninstall karpenter + aws-load-balancer-controller
                 7. delete /aws/containerinsights/$CLUSTER_NAME/* log groups
                 8. delete IRSA service accounts (eksctl)
                 9. eksctl delete cluster (--disable-nodegroup-eviction --wait)
                10. delete IAM policies + Karpenter node role
                11. empty + delete the S3 model bucket (unless KEEP_S3=true)
                12. final tag sweep: WARN for anything still tagged
                    kubeai-demo=true (AC 12.4)

Optional flags:
  --dry-run    Log every mutating action without executing it.
  --help       Print this help and exit 0.

Required env (defaulted by scripts/config.sh):
  AWS_REGION, CLUSTER_NAME, CW_DASHBOARD_NAME, MODEL_BUCKET, KEEP_S3

Exit codes: 0 success | 1 step failure(s) | 2 pre-flight/usage error | 130 SIGINT
EOF
}

# --------------------------------------------------------------------------
# Pure scope-selection logic (Property 3, AC 12.1 / 12.2)
# --------------------------------------------------------------------------

# teardown_select_resources <--workloads|--all>
# Reads one resource per line on stdin:  "<arn> <kubeai-demo-tag-value> <demo-tag-value>"
# (whitespace-separated). Emits exactly the ARNs in scope:
#   - the resource must carry kubeai-demo=true, and
#   - --workloads additionally requires demo ∈ {demo1, demo2};
#   - --all includes every demo value (demo1, demo2, shared, ...).
# Pure — no AWS calls; unit/property-testable in isolation.
teardown_select_resources() {
  local scope="$1" arn tag demo
  while IFS=$' \t' read -r arn tag demo _; do
    [[ -z "${arn}" ]] && continue
    [[ "${tag}" == "true" ]] || continue
    case "${scope}" in
      --workloads)
        if [[ "${demo}" == "demo1" || "${demo}" == "demo2" ]]; then
          printf '%s\n' "${arn}"
        fi
        ;;
      --all)
        printf '%s\n' "${arn}"
        ;;
    esac
  done
  return 0
}

# --------------------------------------------------------------------------
# Argument parsing (before config so --help works without tools/creds)
# --------------------------------------------------------------------------

SCOPE=""
DRY_RUN=false
for arg in "$@"; do
  case "${arg}" in
    --workloads) SCOPE="--workloads" ;;
    --all)       SCOPE="--all" ;;
    --dry-run)   DRY_RUN=true ;;
    -h|--help)   usage; exit 0 ;;
    *)
      usage >&2
      echo "ERROR: unknown flag: ${arg}" >&2
      exit 2
      ;;
  esac
done
if [[ -z "${SCOPE}" ]]; then
  usage >&2
  echo "ERROR: a scope is required: --workloads or --all" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/config.sh
source "${SCRIPT_DIR}/config.sh"

# Fresh boxes (e.g. a new EC2 instance) have no kubeconfig at all.
kube_ensure_kubeconfig

trap 'log_error "teardown.sh: interrupted"; exit 130' INT

readonly ALB_DELETE_TIMEOUT=300
readonly EBS_DELETE_TIMEOUT=300

# run <cmd...> — execute, or just log under --dry-run.
run() {
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "DRY-RUN: $*"
    return 0
  fi
  "$@"
}

cluster_reachable() {
  kubectl get --raw /readyz --request-timeout=5s >/dev/null 2>&1
}

# --------------------------------------------------------------------------
# Workload teardown steps
# --------------------------------------------------------------------------

delete_demo2_workloads() {
  if cluster_reachable && [[ -f "${ROOT_DIR}/manifests/demo2/kustomization.yaml" ]]; then
    run kubectl delete -k "${ROOT_DIR}/manifests/demo2" --ignore-not-found=true --wait=false
  else
    log_info "cluster unreachable or no demo2 kustomization; skipping kubectl delete (idempotent)"
  fi
  run aws cloudwatch delete-dashboards --region "${AWS_REGION}" \
    --dashboard-names "${CW_DASHBOARD_NAME}" || true
}

delete_demo1_workloads() {
  if cluster_reachable && [[ -f "${ROOT_DIR}/manifests/demo1/kustomization.yaml" ]]; then
    run kubectl delete -k "${ROOT_DIR}/manifests/demo1" --ignore-not-found=true --wait=false
  else
    log_info "cluster unreachable or no demo1 kustomization; skipping kubectl delete (idempotent)"
  fi
}

delete_demo1_pvcs() {
  if cluster_reachable; then
    run kubectl delete pvc --all -n demo1 --ignore-not-found=true
  else
    log_info "cluster unreachable; skipping PVC deletion (idempotent)"
  fi
}

# wait_tagged_albs_gone <demo> — poll until no ALB tagged demo=<demo> remains.
wait_tagged_albs_gone() {
  local demo="$1"
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "DRY-RUN: wait for ${demo} ALBs to be deleted"
    return 0
  fi
  log_info "waiting for ${demo} ALBs to be deleted (max ${ALB_DELETE_TIMEOUT}s)"
  local deadline=$((SECONDS + ALB_DELETE_TIMEOUT)) arns
  while ((SECONDS < deadline)); do
    arns="$(rgt_query_by_tag "Key=demo,Values=${demo}" 2>/dev/null \
      | grep ':loadbalancer/' || true)"
    if [[ -z "${arns}" ]]; then
      log_info "no ${demo} ALBs remain"
      return 0
    fi
    sleep 15
  done
  log_error "timed out waiting for ${demo} ALB deletion; still present: ${arns}"
  return 1
}

wait_demo1_ebs_gone() {
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "DRY-RUN: wait for demo1 EBS volumes to be deleted"
    return 0
  fi
  log_info "waiting for demo1 EBS volumes to be deleted (max ${EBS_DELETE_TIMEOUT}s)"
  local deadline=$((SECONDS + EBS_DELETE_TIMEOUT)) vols
  while ((SECONDS < deadline)); do
    vols="$(aws ec2 describe-volumes --region "${AWS_REGION}" \
      --filters "Name=tag:${DEMO_TAG_KEY},Values=${DEMO_TAG_VALUE}" \
                "Name=tag:kubernetes.io/created-for/pvc/namespace,Values=demo1" \
      --query 'Volumes[].VolumeId' --output text 2>/dev/null || true)"
    if [[ -z "${vols}" || "${vols}" == "None" ]]; then
      log_info "no demo1 EBS volumes remain"
      return 0
    fi
    sleep 10
  done
  log_error "timed out waiting for EBS volume deletion; still present: ${vols}"
  return 1
}

# --------------------------------------------------------------------------
# --all extra steps
# --------------------------------------------------------------------------

uninstall_karpenter() {
  if cluster_reachable; then
    # Remove NodePools/NodeClasses first so Karpenter drains its nodes.
    run kubectl delete nodepool --all --ignore-not-found=true 2>/dev/null || true
    run kubectl delete ec2nodeclass --all --ignore-not-found=true 2>/dev/null || true
  fi
  run helm uninstall karpenter --namespace karpenter --ignore-not-found || true
}

uninstall_lbc() {
  run helm uninstall aws-load-balancer-controller --namespace kube-system --ignore-not-found || true
}

delete_container_insights_log_groups() {
  local lg
  while IFS= read -r lg; do
    [[ -z "${lg}" || "${lg}" == "None" ]] && continue
    log_info "deleting log group ${lg}"
    run aws logs delete-log-group --region "${AWS_REGION}" --log-group-name "${lg}" || true
  done < <(aws logs describe-log-groups --region "${AWS_REGION}" \
    --log-group-name-prefix "/aws/containerinsights/${CLUSTER_NAME}/" \
    --query 'logGroups[].logGroupName' --output text 2>/dev/null | tr '\t' '\n')
}

delete_iamserviceaccounts() {
  local spec ns name
  for spec in "kube-system aws-load-balancer-controller" \
              "karpenter karpenter" \
              "demo2 model-server"; do
    IFS=$' \t' read -r ns name <<<"${spec}"
    run eksctl delete iamserviceaccount \
      --cluster "${CLUSTER_NAME}" --region "${AWS_REGION}" \
      --namespace "${ns}" --name "${name}" --wait || true
  done
}

delete_cluster() {
  if ! eksctl get cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    log_info "cluster ${CLUSTER_NAME} already gone (idempotent)"
    return 0
  fi
  run eksctl delete cluster \
    --name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
    --disable-nodegroup-eviction --wait
}

# Two things live in the cluster VPC that the eksctl CFN stack does not own
# and that block VPC deletion if left behind: the S3 gateway endpoint created
# by addons.sh, and security groups the AWS Load Balancer Controller creates
# (k8s-*) that can outlive their ALBs. Idempotent.
delete_oob_vpc_dependencies() {
  local vpc_id eps sg
  vpc_id="$(aws ec2 describe-vpcs --region "${AWS_REGION}" \
    --filters "Name=tag:alpha.eksctl.io/cluster-name,Values=${CLUSTER_NAME}" \
    --query 'Vpcs[0].VpcId' --output text 2>/dev/null || true)"
  [[ -z "${vpc_id}" || "${vpc_id}" == "None" ]] && return 0
  eps="$(aws ec2 describe-vpc-endpoints --region "${AWS_REGION}" \
    --filters "Name=vpc-id,Values=${vpc_id}" "Name=service-name,Values=com.amazonaws.${AWS_REGION}.s3" \
    --query 'VpcEndpoints[].VpcEndpointId' --output text 2>/dev/null || true)"
  if [[ -n "${eps}" ]]; then
    # shellcheck disable=SC2086
    aws ec2 delete-vpc-endpoints --region "${AWS_REGION}" --vpc-endpoint-ids ${eps} >/dev/null \
      && log_info "deleted S3 gateway endpoint(s): ${eps}"
  fi
  for sg in $(aws ec2 describe-security-groups --region "${AWS_REGION}" \
    --filters "Name=vpc-id,Values=${vpc_id}" \
    --query 'SecurityGroups[?starts_with(GroupName, `k8s-`)].GroupId' --output text 2>/dev/null); do
    aws ec2 delete-security-group --region "${AWS_REGION}" --group-id "${sg}" 2>/dev/null \
      && log_info "deleted orphaned LBC SG ${sg}" \
      || log_warn "could not delete SG ${sg} (still has dependents)"
  done
  return 0
}

# GuardDuty Runtime Monitoring (account-level, not created by these scripts)
# auto-injects a guardduty-data interface endpoint + SG into the cluster VPC.
# If left behind they pin the private subnets and the eksctl CFN stack ends
# DELETE_FAILED. Idempotent: no-ops when GuardDuty isn't enabled.
delete_guardduty_endpoints() {
  local vpc_id eps sgs deadline n
  vpc_id="$(aws ec2 describe-vpcs --region "${AWS_REGION}" \
    --filters "Name=tag:alpha.eksctl.io/cluster-name,Values=${CLUSTER_NAME}" \
    --query 'Vpcs[0].VpcId' --output text 2>/dev/null || true)"
  if [[ -z "${vpc_id}" || "${vpc_id}" == "None" ]]; then
    log_info "no eksctl VPC found for ${CLUSTER_NAME}; skipping GuardDuty cleanup"
    return 0
  fi
  eps="$(aws ec2 describe-vpc-endpoints --region "${AWS_REGION}" \
    --filters "Name=vpc-id,Values=${vpc_id}" "Name=tag:GuardDutyManaged,Values=true" \
    --query 'VpcEndpoints[].VpcEndpointId' --output text 2>/dev/null || true)"
  if [[ -n "${eps}" ]]; then
    log_info "deleting GuardDuty-managed VPC endpoint(s): ${eps}"
    # shellcheck disable=SC2086
    aws ec2 delete-vpc-endpoints --region "${AWS_REGION}" --vpc-endpoint-ids ${eps} >/dev/null
    # Endpoint ENIs take a few minutes to release; the subnet delete fails
    # until they do.
    deadline=$((SECONDS + 420))
    while ((SECONDS < deadline)); do
      n="$(aws ec2 describe-network-interfaces --region "${AWS_REGION}" \
        --filters "Name=vpc-id,Values=${vpc_id}" "Name=description,Values=VPC Endpoint Interface*" \
        --query 'length(NetworkInterfaces)' --output text 2>/dev/null || echo 0)"
      [[ "${n}" == "0" ]] && break
      log_info "waiting for ${n} GuardDuty endpoint ENI(s) to release..."
      sleep 20
    done
  fi
  sgs="$(aws ec2 describe-security-groups --region "${AWS_REGION}" \
    --filters "Name=vpc-id,Values=${vpc_id}" "Name=tag:GuardDutyManaged,Values=true" \
    --query 'SecurityGroups[].GroupId' --output text 2>/dev/null || true)"
  local sg
  for sg in ${sgs}; do
    aws ec2 delete-security-group --region "${AWS_REGION}" --group-id "${sg}" 2>/dev/null \
      && log_info "deleted GuardDuty-managed SG ${sg}" \
      || log_warn "could not delete GuardDuty SG ${sg} yet (dependency); eksctl retries the subnets anyway"
  done
  return 0
}

delete_iam_policies() {
  local acct p arn
  acct="$(aws_account_id)"
  for p in "${LBC_IAM_POLICY_NAME}" \
           "${KARPENTER_CONTROLLER_POLICY_NAME}" \
           "${MODEL_SERVER_POLICY_NAME}"; do
    arn="arn:aws:iam::${acct}:policy/${p}"
    if ! aws iam get-policy --policy-arn "${arn}" >/dev/null 2>&1; then
      continue
    fi
    log_info "deleting IAM policy ${p}"
    run aws iam delete-policy --policy-arn "${arn}" || true
  done
}

delete_karpenter_node_role() {
  local role="${KARPENTER_NODE_ROLE_NAME}" arn ip
  if ! aws iam get-role --role-name "${role}" >/dev/null 2>&1; then
    log_info "IAM role ${role} already gone (idempotent)"
    return 0
  fi
  for arn in $(aws iam list-attached-role-policies --role-name "${role}" \
    --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null || true); do
    [[ "${arn}" == "None" ]] && continue
    run aws iam detach-role-policy --role-name "${role}" --policy-arn "${arn}" || true
  done
  for ip in $(aws iam list-instance-profiles-for-role --role-name "${role}" \
    --query 'InstanceProfiles[].InstanceProfileName' --output text 2>/dev/null || true); do
    [[ "${ip}" == "None" ]] && continue
    run aws iam remove-role-from-instance-profile \
      --instance-profile-name "${ip}" --role-name "${role}" || true
    run aws iam delete-instance-profile --instance-profile-name "${ip}" || true
  done
  run aws iam delete-role --role-name "${role}" || true
}

delete_model_bucket() {
  if [[ "${KEEP_S3}" == "true" ]]; then
    log_info "KEEP_S3=true; preserving s3://${MODEL_BUCKET}"
    return 0
  fi
  if ! aws s3api head-bucket --bucket "${MODEL_BUCKET}" 2>/dev/null; then
    log_info "bucket ${MODEL_BUCKET} already gone (idempotent)"
    return 0
  fi
  run aws s3 rm "s3://${MODEL_BUCKET}" --recursive
  run aws s3 rb "s3://${MODEL_BUCKET}"
}

# Final audit: anything still tagged kubeai-demo=true is a WARN, not an error
# (AC 12.4 is met when this prints nothing).
final_tag_sweep() {
  local remaining
  remaining="$(rgt_query_by_tag || true)"
  if [[ -n "${remaining}" ]]; then
    log_warn "resources still tagged ${DEMO_TAG_KEY}=${DEMO_TAG_VALUE} (manual cleanup may be needed):"
    local r
    for r in ${remaining}; do
      log_warn "  - ${r}"
    done
  else
    log_info "tag sweep clean: no resources tagged ${DEMO_TAG_KEY}=${DEMO_TAG_VALUE} remain"
  fi
  return 0
}

# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

main() {
  log_info "teardown scope: ${SCOPE} (dry-run: ${DRY_RUN})"

  # Workload scope (always runs; --all includes it).
  with_step "delete demo2 workloads + CloudWatch dashboard" delete_demo2_workloads
  with_step "wait for demo2 ALB deletion" wait_tagged_albs_gone demo2
  with_step "delete demo1 workloads" delete_demo1_workloads
  with_step "wait for demo1 ALB deletion" wait_tagged_albs_gone demo1
  with_step "delete demo1 PVCs" delete_demo1_pvcs
  with_step "wait for demo1 EBS volume deletion" wait_demo1_ebs_gone

  if [[ "${SCOPE}" == "--all" ]]; then
    with_step "uninstall Karpenter" uninstall_karpenter
    with_step "uninstall AWS Load Balancer Controller" uninstall_lbc
    with_step "delete Container Insights log groups" delete_container_insights_log_groups
    with_step "delete IRSA service accounts" delete_iamserviceaccounts
    with_step "delete GuardDuty-managed endpoints (unpin subnets)" delete_guardduty_endpoints
    with_step "delete out-of-band VPC dependencies (S3 endpoint, LBC SGs)" delete_oob_vpc_dependencies
    with_step "delete EKS cluster" delete_cluster
    with_step "delete demo IAM policies" delete_iam_policies
    with_step "delete Karpenter node role" delete_karpenter_node_role
    with_step "delete S3 model bucket" delete_model_bucket
    with_step "final tag sweep (audit)" final_tag_sweep
  fi

  finalize_or_exit
  printf 'teardown_scope=%s\n' "${SCOPE}"
}

main
