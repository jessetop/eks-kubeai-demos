#!/usr/bin/env bash
# lib/log.sh — structured logging + continue-on-failure step harness.
#
# Sourced by scripts/config.sh. All log output goes to stderr; stdout stays
# reserved for machine-parseable output (URLs, resource IDs).
#
# Harness (design §4.3, Property 1):
#   with_step "<label>" <cmd...>   run a step; on failure append the label to
#                                  failed_steps and return 0 (so independent
#                                  steps keep running).
#   finalize_or_exit               print a summary naming every failed step and
#                                  exit 1 if any step failed; return 0 otherwise.

# Global accumulator for with_step / finalize_or_exit.
declare -a failed_steps=()

_log_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

log_info()  { printf '%s [INFO ] %s\n' "$(_log_ts)" "$*" >&2; }
log_warn()  { printf '%s [WARN ] %s\n' "$(_log_ts)" "$*" >&2; }
log_error() { printf '%s [ERROR] %s\n' "$(_log_ts)" "$*" >&2; }

# with_step <label> <command> [args...]
# Runs the command; stdout is redirected to stderr so steps can never pollute
# the script's machine-parseable stdout. Failures are recorded, not fatal.
with_step() {
  local label="$1"
  shift
  log_info "step start: ${label}"
  if "$@" 1>&2; then
    log_info "step ok:    ${label}"
  else
    local rc=$?
    log_error "step FAILED (rc=${rc}): ${label}"
    failed_steps+=("${label}")
  fi
  return 0
}

# finalize_or_exit — summary of every failed step; exit 1 if any (AC 1.5, 12.5).
finalize_or_exit() {
  if ((${#failed_steps[@]} > 0)); then
    log_error "${#failed_steps[@]} step(s) failed:"
    local s
    for s in "${failed_steps[@]}"; do
      log_error "  - ${s}"
    done
    exit 1
  fi
  log_info "all steps succeeded"
  return 0
}
