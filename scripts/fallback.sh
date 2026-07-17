#!/usr/bin/env bash
# fallback.sh — capture and verify the live-demo fallback screenshots (design §6, Req 14.1-14.4).
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FALLBACK_DIR="${REPO_ROOT}/.kiro/specs/eks-kubeai-demos/fallback"
FALLBACK_MD="${FALLBACK_DIR}/FALLBACK.md"

usage() {
  cat <<'EOF'
USAGE: fallback.sh <capture | verify | --help>

Purpose:
  capture   Run a full dry-run of both demos and (re)capture every fallback
            screenshot referenced by FALLBACK.md, then update its
            "Last captured:" timestamp. Requires a reachable AWS account,
            chromium (headless) and, optionally, termshot for terminal shots.
  verify    Check that every screenshot referenced by FALLBACK.md exists,
            is non-empty, and carries a valid PNG signature (first 8 bytes).
            Read-only; exits non-zero listing every failing file.

Required env: AWS_REGION, CLUSTER_NAME (defaulted by scripts/config.sh; override in ./.env.local)
Optional flags: --help   print this help and exit 0
EOF
}

# --help must work even before config.sh exists (task 1.2), so parse it first.
case "${1:-}" in
  --help|-h|help) usage; exit 0 ;;
esac

# Contract: every script sources scripts/config.sh first (AC 16.3).
if [[ -f "${SCRIPT_DIR}/config.sh" ]]; then
  # shellcheck source=/dev/null
  source "${SCRIPT_DIR}/config.sh"
else
  echo "WARN: ${SCRIPT_DIR}/config.sh not found; proceeding with environment as-is" >&2
fi

# Minimal logging fallbacks when scripts/lib/log.sh is not yet available.
if ! declare -F log_info >/dev/null 2>&1; then
  log_info()  { printf '%s [INFO]  %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
  log_warn()  { printf '%s [WARN]  %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
  log_error() { printf '%s [ERROR] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
fi

referenced_screenshots() {
  # Every screenshot path referenced by FALLBACK.md, relative to FALLBACK_DIR.
  grep -oE 'demo[12]/[0-9A-Za-z._-]+\.png' "${FALLBACK_MD}" | sort -u
}

find_chromium() {
  local candidate
  for candidate in chromium chromium-browser google-chrome google-chrome-stable; do
    if command -v "${candidate}" >/dev/null 2>&1; then
      command -v "${candidate}"
      return 0
    fi
  done
  return 1
}

capture_url() {
  # capture_url <url> <output.png> — headless Chromium screenshot of a browser page.
  local url="$1" out="$2"
  "${CHROMIUM_BIN}" --headless --disable-gpu --hide-scrollbars \
    --window-size=1440,900 --screenshot="${out}" "${url}" >/dev/null 2>&1
  log_info "captured ${out} from ${url}"
}

capture_cmd() {
  # capture_cmd <output.png> <command...> — render a terminal command's output as a PNG.
  local out="$1"; shift
  if command -v termshot >/dev/null 2>&1; then
    termshot --show-cmd --filename "${out}" -- "$@"
    log_info "captured ${out} from: $*"
  else
    log_warn "termshot not installed; ran '$*' but could not render ${out} — capture it manually"
    "$@" >&2 || true
    return 1
  fi
}

ingress_url() {
  # ingress_url <namespace> <ingress-name> — http URL of an ALB Ingress.
  local ns="$1" name="$2" host
  host="$(kubectl get ingress -n "${ns}" "${name}" \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
  [[ -n "${host}" ]] || { log_error "Ingress ${ns}/${name} has no hostname yet"; return 1; }
  printf 'http://%s' "${host}"
}

update_timestamp() {
  local now
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  sed -i "s/^Last captured: .*/Last captured: ${now}/" "${FALLBACK_MD}"
  log_info "FALLBACK.md 'Last captured' set to ${now}"
}

cmd_capture() {
  local failures=0
  local chat_url frontend_url

  CHROMIUM_BIN="$(find_chromium)" || {
    log_error "no chromium/chrome binary found on PATH (needed for --headless --screenshot)"
    exit 2
  }
  command -v kubectl >/dev/null 2>&1 || { log_error "kubectl not found"; exit 2; }

  mkdir -p "${FALLBACK_DIR}/demo1" "${FALLBACK_DIR}/demo2"

  # --- Shared infrastructure (idempotent) -----------------------------------
  "${SCRIPT_DIR}/cluster.sh" up
  "${SCRIPT_DIR}/addons.sh" up

  # --- Demo 1 ----------------------------------------------------------------
  capture_cmd "${FALLBACK_DIR}/demo1/01-cluster-nodes.png" \
    kubectl get nodes -o wide || failures=$((failures + 1))
  capture_cmd "${FALLBACK_DIR}/demo1/02-kubectl-apply.png" \
    kubectl apply -k "${REPO_ROOT}/manifests/demo1/" || failures=$((failures + 1))
  "${SCRIPT_DIR}/demo1.sh" up
  capture_cmd "${FALLBACK_DIR}/demo1/03-pods-ready.png" \
    kubectl get pods -n demo1 -o wide || failures=$((failures + 1))
  frontend_url="$(ingress_url demo1 demo1)"
  # Seed a message so the board renders a persisted value, then screenshot it.
  curl -fsS -X POST "${frontend_url}/api/messages" \
    -H 'Content-Type: application/json' \
    -d '{"message":"hello from fallback capture"}' >/dev/null || \
    log_warn "could not seed a demo1 message; frontend screenshot may show an empty board"
  capture_url "${frontend_url}/" "${FALLBACK_DIR}/demo1/04-frontend-rendering.png" \
    || failures=$((failures + 1))
  "${SCRIPT_DIR}/demo1.sh" down

  # --- Demo 2 ----------------------------------------------------------------
  "${SCRIPT_DIR}/demo2.sh" up
  "${SCRIPT_DIR}/demo2.sh" warm
  capture_cmd "${FALLBACK_DIR}/demo2/01-model-server-scheduling.png" \
    kubectl describe pod -n demo2 -l app=model-server || failures=$((failures + 1))
  chat_url="$(ingress_url demo2 demo2-inference)"
  # Kick off a streamed completion so the chat and stats panel are mid-flight,
  # then screenshot the SPA (chat + stream) and, after it settles, the stats
  # panel side-by-side with the CloudWatch dashboard's node-count widget.
  curl -fsS -N -m 60 "${chat_url}/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    -d '{"model":"'"${MODEL_NAME:-qwen2.5-1.5b-instruct}"'","stream":true,"messages":[{"role":"user","content":"Explain Kubernetes in one paragraph."}]}' \
    >/dev/null 2>&1 &
  local stream_pid=$!
  sleep 3
  capture_url "${chat_url}/" "${FALLBACK_DIR}/demo2/02-chat-streamed.png" \
    || failures=$((failures + 1))
  wait "${stream_pid}" || true
  # Give Container Insights (~1-min granularity) time to show the node step-up.
  log_info "waiting 120s for CloudWatch Container Insights datapoints to land"
  sleep 120
  capture_url "${chat_url}/?panel=stats" \
    "${FALLBACK_DIR}/demo2/03-stats-panel-cloudwatch.png" \
    || failures=$((failures + 1))
  log_warn "03-stats-panel-cloudwatch.png: composite with the CloudWatch dashboard tab" \
    "(https://console.aws.amazon.com/cloudwatch/home?region=${AWS_REGION:-us-west-2}#dashboards:name=${CW_DASHBOARD_NAME:-kubeai-demo})" \
    "— recapture manually if the console requires an authenticated session"

  # --- Scale to zero ---------------------------------------------------------
  "${SCRIPT_DIR}/demo2.sh" scale-zero
  capture_cmd "${FALLBACK_DIR}/demo2/04-scale-to-zero.png" \
    kubectl get nodes -L karpenter.sh/nodepool || failures=$((failures + 1))

  update_timestamp

  if (( failures > 0 )); then
    log_error "capture finished with ${failures} screenshot(s) missing or manual — run 'fallback.sh verify'"
    exit 1
  fi
  log_info "capture complete; all screenshots written under ${FALLBACK_DIR}"
  echo "${FALLBACK_DIR}"
}

cmd_verify() {
  local rel file sig bad=0 checked=0
  local expected_sig="89504e470d0a1a0a"   # \x89PNG\r\n\x1a\n

  [[ -f "${FALLBACK_MD}" ]] || { log_error "missing ${FALLBACK_MD}"; exit 1; }

  while IFS= read -r rel; do
    checked=$((checked + 1))
    file="${FALLBACK_DIR}/${rel}"
    if [[ ! -f "${file}" ]]; then
      log_error "missing: ${rel}"
      bad=$((bad + 1))
      continue
    fi
    if [[ ! -s "${file}" ]]; then
      log_error "empty (placeholder, not yet captured): ${rel}"
      bad=$((bad + 1))
      continue
    fi
    sig="$(head -c 8 "${file}" | od -An -tx1 | tr -d ' \n')"
    if [[ "${sig}" != "${expected_sig}" ]]; then
      log_error "invalid PNG signature: ${rel}"
      bad=$((bad + 1))
    fi
  done < <(referenced_screenshots)

  if (( checked == 0 )); then
    log_error "FALLBACK.md references no screenshots — is it malformed?"
    exit 1
  fi
  if (( bad > 0 )); then
    log_error "verify failed: ${bad}/${checked} referenced screenshot(s) missing or invalid"
    exit 1
  fi
  log_info "verify passed: ${checked}/${checked} referenced screenshots exist and are valid PNGs"
}

main() {
  case "${1:-}" in
    capture) cmd_capture ;;
    verify)  cmd_verify ;;
    "")      usage >&2; exit 2 ;;
    *)       log_error "unknown sub-command: $1"; usage >&2; exit 2 ;;
  esac
}

main "$@"
