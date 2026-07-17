#!/usr/bin/env bash
# lib/aws.sh — AWS CLI helpers: retry, tag merging, ALB health waits,
# tag-scoped resource discovery. Sourced by scripts/config.sh.

# retry <max_attempts> <sleep_seconds> -- <command...>
# Re-runs the command until it succeeds or max_attempts is reached. The
# wrapped command MUST be idempotent (describe / upsert / delete-if-present).
retry() {
  local max="$1" sleep_s="$2"
  shift 2
  if [[ "${1:-}" == "--" ]]; then
    shift
  fi
  local attempt=1 rc desc
  desc="$(IFS=' '; printf '%s' "$*")"
  while true; do
    rc=0
    "$@" || rc=$?
    if ((rc == 0)); then
      return 0
    fi
    if ((attempt >= max)); then
      log_error "retry: failed after ${max} attempt(s) (rc=${rc}): ${desc}"
      return "$rc"
    fi
    log_warn "retry: attempt ${attempt}/${max} failed (rc=${rc}); retrying in ${sleep_s}s: ${desc}"
    sleep "$sleep_s"
    attempt=$((attempt + 1))
  done
}

# tag_merge <demo> [key=value ...]
# Pure function (Property 7). Merges caller-supplied tags with the mandatory
# demo tags, which are ALWAYS present and always win on key collision:
#   kubeai-demo=true  env=$ENV_NAME  demo=<arg>  managed-by=scripts
# Output: one "key=value" per line on stdout.
tag_merge() {
  local demo="$1"
  shift
  local -A tags=()
  local kv
  for kv in "$@"; do
    tags["${kv%%=*}"]="${kv#*=}"
  done
  tags["${DEMO_TAG_KEY:-kubeai-demo}"]="${DEMO_TAG_VALUE:-true}"
  tags["env"]="${ENV_NAME:-kubeai-demo}"
  tags["demo"]="${demo}"
  tags["managed-by"]="scripts"
  local k
  for k in "${!tags[@]}"; do
    printf '%s=%s\n' "$k" "${tags[$k]}"
  done
}

# tag_merge_cli <demo> [key=value ...]
# tag_merge formatted for `aws ... --tags`: one "Key=k,Value=v" per line.
# Consume with:  mapfile -t tag_args < <(tag_merge_cli demo2)
tag_merge_cli() {
  local line
  while IFS= read -r line; do
    printf 'Key=%s,Value=%s\n' "${line%%=*}" "${line#*=}"
  done < <(tag_merge "$@")
}

# ---------------------------------------------------------------------------
# ALB target-health wait (AC 6.2, 6.3 / Property 4)
# ---------------------------------------------------------------------------

# alb_wait_healthy <target-group-arn> [deadline-seconds]
# alb_wait_healthy <namespace> <ingress-name> [deadline-seconds]
#
# Returns 0 as soon as a Healthy target is observed. On timeout returns
# non-zero and logs the most recently observed target-state string.
# Default deadline: 600s (the 10-minute window of AC 6.2).
alb_wait_healthy() {
  if [[ "${1:-}" == arn:* ]]; then
    alb_wait_tg_healthy "$1" "${2:-600}"
  else
    alb_wait_ingress_healthy "$1" "$2" "${3:-600}"
  fi
}

# alb_wait_tg_healthy <tg-arn> <deadline-seconds> — 0 on first Healthy target.
alb_wait_tg_healthy() {
  local tg_arn="$1" deadline="$2"
  local start now states last="no-observation"
  start="$(date +%s)"
  while true; do
    states="$(aws elbv2 describe-target-health \
      --region "${AWS_REGION}" \
      --target-group-arn "${tg_arn}" \
      --query 'TargetHealthDescriptions[].TargetHealth.State' \
      --output text 2>/dev/null || true)"
    if [[ -n "${states}" && "${states}" != "None" ]]; then
      last="${states}"
    fi
    if grep -qw healthy <<<"${states}"; then
      log_info "alb_wait_healthy: healthy target observed in ${tg_arn##*/}"
      return 0
    fi
    now="$(date +%s)"
    if ((now - start >= deadline)); then
      log_error "alb_wait_healthy: timed out after ${deadline}s for ${tg_arn}; last observed target state(s): ${last}"
      return 1
    fi
    sleep 10
  done
}

# alb_wait_ingress_healthy <namespace> <ingress> <deadline-seconds>
# Resolves the ALB behind an Ingress and waits until EVERY target group of
# that ALB reports at least one healthy target.
alb_wait_ingress_healthy() {
  local ns="$1" ingress="$2" deadline="$3"
  local start now host lb_arn tg_arns tg states all_healthy
  local last="no-observation"
  start="$(date +%s)"
  while true; do
    now="$(date +%s)"
    if ((now - start >= deadline)); then
      log_error "alb_wait_healthy: timed out after ${deadline}s for ingress ${ns}/${ingress}; last observed target state(s): ${last}"
      return 1
    fi

    host="$(kubectl get ingress "${ingress}" -n "${ns}" \
      -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    if [[ -z "${host}" ]]; then
      last="ingress ${ns}/${ingress} has no ALB hostname yet"
      sleep 10
      continue
    fi

    lb_arn="$(aws elbv2 describe-load-balancers --region "${AWS_REGION}" \
      --query "LoadBalancers[?DNSName=='${host}'].LoadBalancerArn" \
      --output text 2>/dev/null || true)"
    if [[ -z "${lb_arn}" || "${lb_arn}" == "None" ]]; then
      last="no ALB found for DNS name ${host}"
      sleep 10
      continue
    fi

    tg_arns="$(aws elbv2 describe-target-groups --region "${AWS_REGION}" \
      --load-balancer-arn "${lb_arn}" \
      --query 'TargetGroups[].TargetGroupArn' --output text 2>/dev/null || true)"
    if [[ -z "${tg_arns}" || "${tg_arns}" == "None" ]]; then
      last="ALB ${host} has no target groups yet"
      sleep 10
      continue
    fi

    all_healthy=true
    last=""
    for tg in ${tg_arns}; do
      states="$(aws elbv2 describe-target-health --region "${AWS_REGION}" \
        --target-group-arn "${tg}" \
        --query 'TargetHealthDescriptions[].TargetHealth.State' \
        --output text 2>/dev/null || true)"
      last+="${tg##*/}=[${states:-none}] "
      if ! grep -qw healthy <<<"${states}"; then
        all_healthy=false
      fi
    done
    if [[ "${all_healthy}" == "true" ]]; then
      log_info "alb_wait_healthy: all target groups healthy for ingress ${ns}/${ingress}"
      return 0
    fi
    sleep 10
  done
}

# ---------------------------------------------------------------------------
# Tag-scoped discovery (teardown safety, AC 12.4)
# ---------------------------------------------------------------------------

# rgt_query_by_tag [extra-tag-filter ...]
# Lists ARNs of every resource tagged $DEMO_TAG_KEY=$DEMO_TAG_VALUE in the
# region, one per line. Extra filters are passed straight through, e.g.:
#   rgt_query_by_tag "Key=demo,Values=demo1"
rgt_query_by_tag() {
  aws resourcegroupstaggingapi get-resources \
    --region "${AWS_REGION}" \
    --tag-filters "Key=${DEMO_TAG_KEY},Values=${DEMO_TAG_VALUE}" "$@" \
    --query 'ResourceTagMappingList[].ResourceARN' \
    --output text 2>/dev/null | tr '\t' '\n' | sed '/^None$/d;/^$/d'
}
