#!/usr/bin/env bash
# scripts/config.sh — single source of truth for all configuration.
#
# Sourced (never executed) by every script in scripts/. Load order:
#   1. lib helpers (logging, pre-flight checks, AWS + kube helpers)
#   2. ./.env.local overrides, if present (git-ignored) — loaded BEFORE defaults
#   3. defaults for every variable (design "Config schema" table)
#   4. derived values (MODEL_BUCKET, ECR_REGISTRY) via one cached STS call
#   5. pre-flight validation: require::env + require::tools (exit 2 on missing)
#
# To avoid the STS call entirely (e.g. offline tests), export AWS_ACCOUNT_ID
# or both MODEL_BUCKET and ECR_REGISTRY before sourcing.

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  echo "config.sh must be sourced, not executed" >&2
  exit 2
fi

_KUBEAI_CONFIG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 1. Libraries -----------------------------------------------------------------
# shellcheck source=lib/log.sh
source "${_KUBEAI_CONFIG_DIR}/lib/log.sh"
# shellcheck source=lib/require.sh
source "${_KUBEAI_CONFIG_DIR}/lib/require.sh"
# shellcheck source=lib/aws.sh
source "${_KUBEAI_CONFIG_DIR}/lib/aws.sh"
# shellcheck source=lib/kube.sh
source "${_KUBEAI_CONFIG_DIR}/lib/kube.sh"

# 2. Local overrides (BEFORE defaults, so .env.local wins over defaults but
#    the process environment wins over .env.local via the := fallbacks below
#    only when .env.local leaves a variable unset).
if [[ -f ./.env.local ]]; then
  # shellcheck disable=SC1091
  source ./.env.local
fi

# 3. Defaults (design §Data Models config table) --------------------------------
: "${AWS_REGION:=us-west-2}"
: "${CLUSTER_NAME:=kubeai-demo}"
: "${ENV_NAME:=kubeai-demo}"
: "${DEMO_TAG_KEY:=kubeai-demo}"
: "${DEMO_TAG_VALUE:=true}"
: "${MODEL_NAME:=qwen2.5-1.5b-instruct-Q4_K_M}"
: "${MODEL_HF_ID:=Qwen/Qwen2.5-1.5B-Instruct-GGUF}"
: "${MODEL_GGUF_FILE:=qwen2.5-1.5b-instruct-q4_k_m.gguf}"
: "${CW_DASHBOARD_NAME:=kubeai-demo}"
: "${CONSOLIDATION_AFTER:=60s}"
: "${WEIGHT_LOAD_TIMEOUT:=120}"
: "${KEEP_S3:=false}"

# Container images built by this repo (pushed to ECR).
: "${ECR_REPO_DEMO1_API:=kubeai-demo/demo1-api}"
: "${ECR_REPO_TTFT:=kubeai-demo/ttft-observer}"
: "${IMAGE_TAG:=v1}"

# Shared IAM artifact names (created by addons.sh, deleted by teardown.sh --all).
: "${LBC_IAM_POLICY_NAME:=AWSLoadBalancerControllerIAMPolicy-${CLUSTER_NAME}}"
: "${KARPENTER_CONTROLLER_POLICY_NAME:=KarpenterControllerPolicy-${CLUSTER_NAME}}"
: "${KARPENTER_NODE_ROLE_NAME:=KarpenterNodeRole-${CLUSTER_NAME}}"
: "${MODEL_SERVER_POLICY_NAME:=KubeaiDemoModelServerS3Read-${CLUSTER_NAME}}"

# 4. Derived values --------------------------------------------------------------
# aws_account_id — resolves the account id once and caches it in AWS_ACCOUNT_ID
# (exported, so child scripts inherit the cache and make no further STS calls).
aws_account_id() {
  if [[ -z "${AWS_ACCOUNT_ID:-}" ]]; then
    if ! AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" \
      || [[ -z "${AWS_ACCOUNT_ID}" ]]; then
      log_error "pre-flight: cannot resolve AWS account id (aws sts get-caller-identity failed — are AWS credentials configured?)"
      exit 2
    fi
    export AWS_ACCOUNT_ID
  fi
  printf '%s\n' "${AWS_ACCOUNT_ID}"
}

if [[ -z "${MODEL_BUCKET:-}" || -z "${ECR_REGISTRY:-}" ]]; then
  _kubeai_acct="$(aws_account_id)"
  : "${MODEL_BUCKET:=${ENV_NAME}-${_kubeai_acct}-${AWS_REGION}}"
  : "${ECR_REGISTRY:=${_kubeai_acct}.dkr.ecr.${AWS_REGION}.amazonaws.com}"
  unset _kubeai_acct
fi

export AWS_REGION CLUSTER_NAME ENV_NAME DEMO_TAG_KEY DEMO_TAG_VALUE
export MODEL_NAME MODEL_HF_ID MODEL_GGUF_FILE MODEL_BUCKET
export CW_DASHBOARD_NAME CONSOLIDATION_AFTER WEIGHT_LOAD_TIMEOUT KEEP_S3
export ECR_REGISTRY ECR_REPO_DEMO1_API ECR_REPO_TTFT IMAGE_TAG
export LBC_IAM_POLICY_NAME KARPENTER_CONTROLLER_POLICY_NAME
export KARPENTER_NODE_ROLE_NAME MODEL_SERVER_POLICY_NAME

# 5. Pre-flight (AC 16.4) --------------------------------------------------------
require::env AWS_REGION CLUSTER_NAME ENV_NAME DEMO_TAG_KEY DEMO_TAG_VALUE \
  MODEL_NAME MODEL_HF_ID MODEL_GGUF_FILE MODEL_BUCKET \
  CW_DASHBOARD_NAME CONSOLIDATION_AFTER WEIGHT_LOAD_TIMEOUT KEEP_S3 \
  ECR_REGISTRY ECR_REPO_DEMO1_API ECR_REPO_TTFT IMAGE_TAG

# huggingface-cli is deliberately NOT checked here — only models.sh needs it
# and checks for it itself.
require::tools aws eksctl kubectl helm jq s5cmd docker
