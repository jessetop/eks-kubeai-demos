#!/usr/bin/env bash
# addons.sh — shared cluster add-ons: AWS LB Controller, Karpenter, IRSA,
# Karpenter discovery tags, S3 gateway endpoint, ECR repositories.
set -Eeuo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
USAGE: addons.sh <up|status|reinstall <name>> [--help]

Purpose: install and verify the shared add-on layer on an existing cluster,
strictly serially (design §Shared Infrastructure install order).

Sub-commands:
  up                 Idempotent converge:
                       1. apply base namespaces (demo1, demo2, karpenter)
                       2. verify EKS add-ons ACTIVE (ebs-csi, metrics-server,
                          amazon-cloudwatch-observability)
                       3. ensure IAM OIDC provider
                       4. IRSA: aws-load-balancer-controller (kube-system),
                          karpenter (karpenter), model-server (demo2,
                          S3 read-only per design §3.3)
                       5. helm install AWS LB Controller (--wait)
                       6. helm install Karpenter (--wait)
                       7. tag VPC subnets + cluster SG with
                          karpenter.sh/discovery=<cluster>
                       8. ensure S3 gateway VPC endpoint (cold-start path)
                       9. apply Karpenter EC2NodeClass + NodePool
                          (manifests/demo2/autoscaler/)
                      10. ensure ECR repositories (demo1-api, ttft-observer)
  status             Read-only report: helm releases, EKS add-on states,
                     controller pod readiness.
  reinstall <name>   Uninstall + reinstall one Helm release:
                     aws-load-balancer-controller | karpenter

Required env (defaulted by scripts/config.sh):
  AWS_REGION, CLUSTER_NAME, ECR_REPO_DEMO1_API, ECR_REPO_TTFT

Optional env:
  KARPENTER_VERSION (default 1.6.2), LBC_CHART_VERSION (default 1.13.3),
  LBC_IAM_POLICY_VERSION (default v2.13.3)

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

# Fresh boxes (e.g. a new EC2 instance) have no kubeconfig at all.
kube_ensure_kubeconfig

require::tools curl

trap 'log_error "addons.sh: interrupted"; exit 130' INT

# Chart / policy version pins (overridable via env or ./.env.local).
: "${KARPENTER_VERSION:=1.6.2}"
: "${LBC_CHART_VERSION:=1.13.3}"
: "${LBC_IAM_POLICY_VERSION:=v2.13.3}"

readonly VALUES_DIR="${ROOT_DIR}/manifests/addons"
readonly AUTOSCALER_DIR="${ROOT_DIR}/manifests/demo2/autoscaler"

WORK_DIR="$(mktemp -d)"
# shellcheck disable=SC2064 — expand WORK_DIR now.
trap "rm -rf '${WORK_DIR}'" EXIT

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

cluster_vpc_id() {
  aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
    --query 'cluster.resourcesVpcConfig.vpcId' --output text
}

# ensure_iam_policy <policy-name> <policy-json-file> <demo-tag> → echoes ARN.
ensure_iam_policy() {
  local name="$1" file="$2" demo="$3"
  local acct arn
  acct="$(aws_account_id)"
  arn="arn:aws:iam::${acct}:policy/${name}"
  if aws iam get-policy --policy-arn "${arn}" >/dev/null 2>&1; then
    log_info "IAM policy ${name} already exists"
  else
    log_info "creating IAM policy ${name}"
    local -a tag_args
    mapfile -t tag_args < <(tag_merge_cli "${demo}")
    aws iam create-policy \
      --policy-name "${name}" \
      --policy-document "file://${file}" \
      --tags "${tag_args[@]}" 1>&2
  fi
  printf '%s\n' "${arn}"
}

# ensure_irsa <namespace> <sa-name> <policy-arn>
ensure_irsa() {
  local ns="$1" sa="$2" policy_arn="$3"
  eksctl create iamserviceaccount \
    --cluster "${CLUSTER_NAME}" \
    --region "${AWS_REGION}" \
    --namespace "${ns}" \
    --name "${sa}" \
    --attach-policy-arn "${policy_arn}" \
    --override-existing-serviceaccounts \
    --approve 1>&2
}

# ---------------------------------------------------------------------------
# Steps (in install order)
# ---------------------------------------------------------------------------

apply_base_namespaces() {
  kubectl apply -f "${ROOT_DIR}/manifests/base/namespaces.yaml"
  # Karpenter's namespace is add-on infrastructure, not a demo namespace.
  kubectl create namespace karpenter --dry-run=client -o yaml | kubectl apply -f -
  kubectl label namespace karpenter "${DEMO_TAG_KEY}=${DEMO_TAG_VALUE}" --overwrite
}

addon_active() {
  local name="$1" status
  status="$(aws eks describe-addon \
    --cluster-name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
    --addon-name "${name}" \
    --query 'addon.status' --output text 2>/dev/null || echo "MISSING")"
  if [[ "${status}" == "ACTIVE" ]]; then
    log_info "EKS add-on ${name}: ACTIVE"
    return 0
  fi
  log_warn "EKS add-on ${name}: ${status}"
  return 1
}

verify_eks_addons() {
  local a
  for a in aws-ebs-csi-driver metrics-server amazon-cloudwatch-observability; do
    retry 30 10 -- addon_active "${a}"
  done
}

ensure_oidc_provider() {
  eksctl utils associate-iam-oidc-provider \
    --cluster "${CLUSTER_NAME}" --region "${AWS_REGION}" --approve
}

ensure_lbc_irsa() {
  local policy_file="${WORK_DIR}/lbc-iam-policy.json" arn
  retry 3 5 -- curl -fsSL -o "${policy_file}" \
    "https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/${LBC_IAM_POLICY_VERSION}/docs/install/iam_policy.json"
  arn="$(ensure_iam_policy "${LBC_IAM_POLICY_NAME}" "${policy_file}" shared)"
  ensure_irsa kube-system aws-load-balancer-controller "${arn}"
}

ensure_karpenter_node_role() {
  local role="${KARPENTER_NODE_ROLE_NAME}"
  if aws iam get-role --role-name "${role}" >/dev/null 2>&1; then
    log_info "IAM role ${role} already exists"
  else
    log_info "creating IAM role ${role}"
    local trust='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
    local -a tag_args
    mapfile -t tag_args < <(tag_merge_cli shared)
    aws iam create-role \
      --role-name "${role}" \
      --assume-role-policy-document "${trust}" \
      --tags "${tag_args[@]}" 1>&2
  fi
  local p
  for p in AmazonEKSWorkerNodePolicy AmazonEKS_CNI_Policy \
           AmazonEC2ContainerRegistryReadOnly AmazonSSMManagedInstanceCore; do
    aws iam attach-role-policy \
      --role-name "${role}" \
      --policy-arn "arn:aws:iam::aws:policy/${p}"
  done
  # EKS access entry so nodes launched with this role can join the cluster.
  local acct role_arn
  acct="$(aws_account_id)"
  role_arn="arn:aws:iam::${acct}:role/${role}"
  if aws eks describe-access-entry \
    --cluster-name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
    --principal-arn "${role_arn}" >/dev/null 2>&1; then
    log_info "EKS access entry for ${role} already exists"
  else
    # retry: a freshly created IAM role can take ~10-60s to propagate;
    # CreateAccessEntry rejects it with "invalid principal" until then.
    retry 6 15 -- aws eks create-access-entry \
      --cluster-name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
      --principal-arn "${role_arn}" \
      --type EC2_LINUX 1>&2
  fi
}

ensure_karpenter_irsa() {
  local acct policy_file="${WORK_DIR}/karpenter-controller-policy.json" arn
  acct="$(aws_account_id)"
  local node_role_arn="arn:aws:iam::${acct}:role/${KARPENTER_NODE_ROLE_NAME}"
  cat > "${policy_file}" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "Ec2NodeManagement",
      "Effect": "Allow",
      "Action": [
        "ec2:CreateFleet",
        "ec2:CreateLaunchTemplate",
        "ec2:CreateTags",
        "ec2:DeleteLaunchTemplate",
        "ec2:DescribeAvailabilityZones",
        "ec2:DescribeImages",
        "ec2:DescribeInstanceTypeOfferings",
        "ec2:DescribeInstanceTypes",
        "ec2:DescribeInstances",
        "ec2:DescribeLaunchTemplates",
        "ec2:DescribeSecurityGroups",
        "ec2:DescribeSpotPriceHistory",
        "ec2:DescribeSubnets",
        "ec2:RunInstances",
        "ec2:TerminateInstances"
      ],
      "Resource": "*"
    },
    {
      "Sid": "Pricing",
      "Effect": "Allow",
      "Action": "pricing:GetProducts",
      "Resource": "*"
    },
    {
      "Sid": "SsmAmiLookup",
      "Effect": "Allow",
      "Action": "ssm:GetParameter",
      "Resource": "arn:aws:ssm:${AWS_REGION}::parameter/aws/service/*"
    },
    {
      "Sid": "PassNodeRole",
      "Effect": "Allow",
      "Action": "iam:PassRole",
      "Resource": "${node_role_arn}"
    },
    {
      "Sid": "EksDescribe",
      "Effect": "Allow",
      "Action": "eks:DescribeCluster",
      "Resource": "arn:aws:eks:${AWS_REGION}:${acct}:cluster/${CLUSTER_NAME}"
    },
    {
      "Sid": "InstanceProfileManagement",
      "Effect": "Allow",
      "Action": [
        "iam:AddRoleToInstanceProfile",
        "iam:CreateInstanceProfile",
        "iam:DeleteInstanceProfile",
        "iam:GetInstanceProfile",
        "iam:RemoveRoleFromInstanceProfile",
        "iam:TagInstanceProfile"
      ],
      "Resource": "*"
    }
  ]
}
EOF
  arn="$(ensure_iam_policy "${KARPENTER_CONTROLLER_POLICY_NAME}" "${policy_file}" shared)"
  ensure_irsa karpenter karpenter "${arn}"
}

# Model_Server S3 read-only IRSA (design §3.3 — no Put/Delete, AC 4.5).
ensure_model_server_irsa() {
  local policy_file="${WORK_DIR}/model-server-s3-policy.json" arn
  cat > "${policy_file}" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:ListBucket"],
      "Resource": [
        "arn:aws:s3:::${MODEL_BUCKET}",
        "arn:aws:s3:::${MODEL_BUCKET}/models/*"
      ]
    }
  ]
}
EOF
  arn="$(ensure_iam_policy "${MODEL_SERVER_POLICY_NAME}" "${policy_file}" demo2)"
  ensure_irsa demo2 model-server "${arn}"
}

install_lbc() {
  helm repo add eks https://aws.github.io/eks-charts --force-update
  helm repo update eks
  local vpc_id
  vpc_id="$(cluster_vpc_id)"
  helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
    --namespace kube-system \
    --version "${LBC_CHART_VERSION}" \
    -f "${VALUES_DIR}/aws-lb-controller-values.yaml" \
    --set clusterName="${CLUSTER_NAME}" \
    --set region="${AWS_REGION}" \
    --set vpcId="${vpc_id}" \
    --set defaultTags."${DEMO_TAG_KEY}"="${DEMO_TAG_VALUE}" \
    --set defaultTags.env="${ENV_NAME}" \
    --wait --timeout 10m
}

install_karpenter() {
  helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \
    --namespace karpenter \
    --version "${KARPENTER_VERSION}" \
    -f "${VALUES_DIR}/karpenter-values.yaml" \
    --set settings.clusterName="${CLUSTER_NAME}" \
    --wait --timeout 10m
}

# Tag private subnets + the cluster SG so the inference EC2NodeClass's
# subnetSelectorTerms/securityGroupSelectorTerms resolve.
tag_karpenter_discovery() {
  local vpc_id subnets sg r
  vpc_id="$(cluster_vpc_id)"
  subnets="$(aws ec2 describe-subnets --region "${AWS_REGION}" \
    --filters "Name=vpc-id,Values=${vpc_id}" \
              "Name=tag:kubernetes.io/role/internal-elb,Values=1" \
    --query 'Subnets[].SubnetId' --output text)"
  if [[ -z "${subnets}" || "${subnets}" == "None" ]]; then
    log_warn "no private subnets found by role tag; falling back to all cluster subnets"
    subnets="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
      --query 'cluster.resourcesVpcConfig.subnetIds' --output text)"
  fi
  sg="$(aws eks describe-cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" \
    --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text)"
  local -a resources=()
  for r in ${subnets} ${sg}; do
    resources+=("${r}")
  done
  log_info "tagging karpenter.sh/discovery=${CLUSTER_NAME} on: ${resources[*]}"
  aws ec2 create-tags --region "${AWS_REGION}" \
    --resources "${resources[@]}" \
    --tags "Key=karpenter.sh/discovery,Value=${CLUSTER_NAME}" \
           "Key=${DEMO_TAG_KEY},Value=${DEMO_TAG_VALUE}"
}

# S3 gateway endpoint: weight streaming rides the AWS backbone, no NAT cost.
ensure_s3_gateway_endpoint() {
  local vpc_id ep rt_ids rt
  vpc_id="$(cluster_vpc_id)"
  ep="$(aws ec2 describe-vpc-endpoints --region "${AWS_REGION}" \
    --filters "Name=vpc-id,Values=${vpc_id}" \
              "Name=service-name,Values=com.amazonaws.${AWS_REGION}.s3" \
              "Name=vpc-endpoint-type,Values=Gateway" \
    --query 'VpcEndpoints[].VpcEndpointId' --output text)"
  if [[ -n "${ep}" && "${ep}" != "None" ]]; then
    log_info "S3 gateway endpoint already exists: ${ep}"
    return 0
  fi
  rt_ids="$(aws ec2 describe-route-tables --region "${AWS_REGION}" \
    --filters "Name=vpc-id,Values=${vpc_id}" \
    --query 'RouteTables[].RouteTableId' --output text)"
  local -a rts=()
  for rt in ${rt_ids}; do
    rts+=("${rt}")
  done
  log_info "creating S3 gateway endpoint in ${vpc_id}"
  aws ec2 create-vpc-endpoint --region "${AWS_REGION}" \
    --vpc-id "${vpc_id}" \
    --service-name "com.amazonaws.${AWS_REGION}.s3" \
    --vpc-endpoint-type Gateway \
    --route-table-ids "${rts[@]}" \
    --tag-specifications "ResourceType=vpc-endpoint,Tags=[{Key=${DEMO_TAG_KEY},Value=${DEMO_TAG_VALUE}},{Key=env,Value=${ENV_NAME}},{Key=demo,Value=shared},{Key=managed-by,Value=scripts}]" 1>&2
}

apply_autoscaler_manifests() {
  kubectl apply -f "${AUTOSCALER_DIR}/"
}

ensure_ecr_repos() {
  local repo demo
  for repo in "${ECR_REPO_DEMO1_API}" "${ECR_REPO_TTFT}"; do
    case "${repo}" in
      "${ECR_REPO_DEMO1_API}") demo="demo1" ;;
      *)                       demo="demo2" ;;
    esac
    if aws ecr describe-repositories --region "${AWS_REGION}" \
      --repository-names "${repo}" >/dev/null 2>&1; then
      log_info "ECR repository ${repo} already exists"
    else
      log_info "creating ECR repository ${repo}"
      local -a tag_args
      mapfile -t tag_args < <(tag_merge_cli "${demo}")
      aws ecr create-repository --region "${AWS_REGION}" \
        --repository-name "${repo}" \
        --image-tag-mutability MUTABLE \
        --tags "${tag_args[@]}" 1>&2
    fi
  done
}

# ---------------------------------------------------------------------------
# Verbs
# ---------------------------------------------------------------------------

cmd_up() {
  with_step "apply base namespaces" apply_base_namespaces
  with_step "verify EKS add-ons ACTIVE" verify_eks_addons
  with_step "ensure IAM OIDC provider" ensure_oidc_provider
  with_step "IRSA: aws-load-balancer-controller" ensure_lbc_irsa
  with_step "IAM: Karpenter node role + access entry" ensure_karpenter_node_role
  with_step "IRSA: karpenter controller" ensure_karpenter_irsa
  with_step "IRSA: model-server S3 read-only" ensure_model_server_irsa
  with_step "install AWS Load Balancer Controller" install_lbc
  with_step "install Karpenter" install_karpenter
  with_step "tag subnets and cluster SG for Karpenter discovery" tag_karpenter_discovery
  with_step "ensure S3 gateway VPC endpoint" ensure_s3_gateway_endpoint
  with_step "apply Karpenter EC2NodeClass + NodePool" apply_autoscaler_manifests
  with_step "ensure ECR repositories" ensure_ecr_repos
  finalize_or_exit
  printf 'ecr_registry=%s\n' "${ECR_REGISTRY}"
  printf 'karpenter_node_role=%s\n' "${KARPENTER_NODE_ROLE_NAME}"
}

cmd_status() {
  log_info "helm releases:"
  helm list --all-namespaces 1>&2 || true
  local a
  for a in vpc-cni coredns kube-proxy aws-ebs-csi-driver metrics-server amazon-cloudwatch-observability; do
    addon_active "${a}" || true
  done
  log_info "controller pod readiness:"
  {
    kube_deploy_readiness kube-system | grep -E '^aws-load-balancer-controller ' || true
    kube_deploy_readiness karpenter || true
  } | tee /dev/stderr | readiness_aggregate
}

cmd_reinstall() {
  local name="${1:-}"
  case "${name}" in
    aws-load-balancer-controller)
      with_step "uninstall AWS Load Balancer Controller" \
        helm uninstall aws-load-balancer-controller --namespace kube-system --ignore-not-found
      with_step "install AWS Load Balancer Controller" install_lbc
      ;;
    karpenter)
      with_step "uninstall Karpenter" \
        helm uninstall karpenter --namespace karpenter --ignore-not-found
      with_step "install Karpenter" install_karpenter
      ;;
    "")
      usage >&2
      log_error "reinstall requires a release name (aws-load-balancer-controller | karpenter)"
      exit 2
      ;;
    *)
      usage >&2
      log_error "unknown release for reinstall: ${name}"
      exit 2
      ;;
  esac
  finalize_or_exit
}

main() {
  local verb="${1:-}"
  case "${verb}" in
    up)        cmd_up ;;
    status)    cmd_status ;;
    reinstall) shift; cmd_reinstall "${1:-}" ;;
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
