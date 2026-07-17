#!/usr/bin/env bash
# lib/require.sh — pre-flight dependency and environment checks (AC 16.4).
#
# Both helpers accumulate EVERY missing item and exit 2 with a single message
# naming all of them, so the presenter fixes everything in one pass.

# require::env VAR [VAR...] — every named variable must be set and non-empty.
require::env() {
  local missing=() v
  for v in "$@"; do
    if [[ -z "${!v:-}" ]]; then
      missing+=("$v")
    fi
  done
  if ((${#missing[@]} > 0)); then
    local IFS=' '
    log_error "pre-flight: missing required environment variable(s): ${missing[*]}"
    exit 2
  fi
  return 0
}

# require::tools TOOL [TOOL...] — every named executable must be on PATH.
require::tools() {
  local missing=() t
  for t in "$@"; do
    if ! command -v "$t" >/dev/null 2>&1; then
      missing+=("$t")
    fi
  done
  if ((${#missing[@]} > 0)); then
    local IFS=' '
    log_error "pre-flight: missing required tool(s): ${missing[*]} (install them and re-run)"
    exit 2
  fi
  return 0
}
