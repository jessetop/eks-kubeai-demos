#!/usr/bin/env bash
# models.sh — model weight lifecycle: HF Hub → local checksum → S3 (design §3.2).
set -Eeuo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
USAGE: models.sh <upload [name]|verify [name]|list> [--help]

Purpose: manage GGUF model weights in the S3 Model_Weights_Store.

Sub-commands:
  upload [name]  Download $MODEL_GGUF_FILE from $MODEL_HF_ID (HF Hub) to a
                 temp dir, compute sha256, and upload via s5cmd to
                 s3://$MODEL_BUCKET/models/<name>/. MANIFEST.json is written
                 LAST (its presence implies a complete upload). Skips the
                 upload iff the remote MANIFEST.json is well-formed and every
                 file entry matches (AC 4.3); uploads on ANY ambiguity
                 (AC 4.4). Creates the bucket if absent (SSE-S3, public
                 access blocked, tagged). name defaults to $MODEL_NAME.
  verify [name]  Re-checksum every file listed in the remote MANIFEST.json
                 (streamed, no temp copy) and compare. Exit 0 iff all match.
  list           List objects under s3://$MODEL_BUCKET/models/ to stdout.

Required env (defaulted by scripts/config.sh):
  AWS_REGION, MODEL_BUCKET, MODEL_NAME, MODEL_HF_ID, MODEL_GGUF_FILE

Required tools: everything config.sh checks, plus hf (huggingface_hub CLI, upload only).

Optional flags:
  --help  Print this help and exit 0.

Exit codes: 0 success | 1 step failure | 2 pre-flight/usage error | 130 SIGINT
EOF
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/config.sh
source "${SCRIPT_DIR}/config.sh"

trap 'log_error "models.sh: interrupted"; exit 130' INT
trap 'log_error "models.sh: a step failed"; exit 1' ERR

# ---------------------------------------------------------------------------
# Pure decision logic (Property 6, AC 4.3 / 4.4)
# ---------------------------------------------------------------------------

# upload_decision <local-manifest-json> <remote-manifest-json-or-empty>
# Prints "skip" iff the remote manifest is well-formed AND its file entries
# (path, sha256, bytes) exactly match the local intended manifest.
# Prints "upload" in EVERY other case: remote missing, unparsable, wrong
# shape, empty file list, or any entry differing. Pure — no AWS calls.
upload_decision() {
  local local_manifest="$1" remote_manifest="$2"
  if [[ -z "${remote_manifest}" ]]; then
    printf 'upload\n'
    return 0
  fi
  if ! jq -e . >/dev/null 2>&1 <<<"${remote_manifest}"; then
    printf 'upload\n'
    return 0
  fi
  local match
  match="$(jq -n \
    --argjson l "${local_manifest}" \
    --argjson r "${remote_manifest}" '
      (($r.files? | type) == "array")
      and (($r.files | length) > 0)
      and ($r.files | all(
            (type == "object")
            and ((.path? | type) == "string")
            and ((.sha256? | type) == "string")
            and ((.bytes? | type) == "number")))
      and (($r.files | map({path, sha256, bytes}) | sort_by(.path))
           == ($l.files | map({path, sha256, bytes}) | sort_by(.path)))
    ' 2>/dev/null)" || match=false
  if [[ "${match}" == "true" ]]; then
    printf 'skip\n'
  else
    printf 'upload\n'
  fi
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# build_local_manifest <file-path> <model-name> → manifest JSON on stdout.
build_local_manifest() {
  local file="$1" name="$2" sha bytes
  sha="$(sha256sum "${file}" | awk '{print $1}')"
  bytes="$(stat -c%s "${file}")"
  jq -n \
    --arg model "${name}" \
    --arg hf_id "${MODEL_HF_ID}" \
    --arg path "$(basename "${file}")" \
    --arg sha "${sha}" \
    --argjson bytes "${bytes}" \
    '{
      model: $model,
      hf_id: $hf_id,
      uploaded_at: (now | todate),
      total_bytes: $bytes,
      files: [ { path: $path, sha256: $sha, bytes: $bytes } ]
    }'
}

fetch_remote_manifest() {
  local name="$1"
  aws s3 cp "s3://${MODEL_BUCKET}/models/${name}/MANIFEST.json" - 2>/dev/null || true
}

ensure_bucket() {
  if aws s3api head-bucket --bucket "${MODEL_BUCKET}" 2>/dev/null; then
    log_info "bucket ${MODEL_BUCKET} already exists"
  else
    log_info "creating bucket ${MODEL_BUCKET} in ${AWS_REGION}"
    if [[ "${AWS_REGION}" == "us-east-1" ]]; then
      aws s3api create-bucket --bucket "${MODEL_BUCKET}" 1>&2
    else
      aws s3api create-bucket --bucket "${MODEL_BUCKET}" \
        --region "${AWS_REGION}" \
        --create-bucket-configuration "LocationConstraint=${AWS_REGION}" 1>&2
    fi
  fi
  # Idempotent hardening: SSE-S3, all public access blocked, demo tags.
  aws s3api put-bucket-encryption --bucket "${MODEL_BUCKET}" \
    --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
  aws s3api put-public-access-block --bucket "${MODEL_BUCKET}" \
    --public-access-block-configuration \
    'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true'
  local tagset
  tagset="$(tag_merge shared \
    | jq -R 'capture("^(?<Key>[^=]+)=(?<Value>.*)$")' \
    | jq -s '{TagSet: .}')"
  aws s3api put-bucket-tagging --bucket "${MODEL_BUCKET}" --tagging "${tagset}"
}

# ---------------------------------------------------------------------------
# Verbs
# ---------------------------------------------------------------------------

cmd_upload() {
  local name="${1:-${MODEL_NAME}}"
  require::tools hf
  ensure_bucket

  local tmp
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064 — expand tmp now.
  trap "rm -rf '${tmp}'" EXIT

  log_info "downloading ${MODEL_HF_ID}/${MODEL_GGUF_FILE} from Hugging Face Hub"
  retry 3 30 -- hf download "${MODEL_HF_ID}" "${MODEL_GGUF_FILE}" \
    --local-dir "${tmp}" 1>&2

  local weight_file="${tmp}/${MODEL_GGUF_FILE}"
  if [[ ! -f "${weight_file}" ]]; then
    log_error "download did not produce ${weight_file}"
    exit 1
  fi

  log_info "computing sha256 of ${MODEL_GGUF_FILE}"
  local local_manifest remote_manifest decision
  local_manifest="$(build_local_manifest "${weight_file}" "${name}")"
  remote_manifest="$(fetch_remote_manifest "${name}")"
  decision="$(upload_decision "${local_manifest}" "${remote_manifest}")"

  local s3_prefix="s3://${MODEL_BUCKET}/models/${name}"
  if [[ "${decision}" == "skip" ]]; then
    log_info "remote MANIFEST.json matches local artifacts; skipping upload (idempotent, AC 4.3)"
    printf '%s/\n' "${s3_prefix}"
    return 0
  fi

  log_info "uploading ${MODEL_GGUF_FILE} to ${s3_prefix}/ via s5cmd"
  s5cmd cp --concurrency 32 "${weight_file}" "${s3_prefix}/" 1>&2

  # MANIFEST.json goes LAST: its presence implies every file is complete.
  log_info "writing MANIFEST.json (last)"
  printf '%s\n' "${local_manifest}" > "${tmp}/MANIFEST.json"
  s5cmd cp "${tmp}/MANIFEST.json" "${s3_prefix}/" 1>&2

  log_info "upload complete"
  printf '%s/\n' "${s3_prefix}"
}

cmd_verify() {
  local name="${1:-${MODEL_NAME}}"
  local remote_manifest
  remote_manifest="$(fetch_remote_manifest "${name}")"
  if [[ -z "${remote_manifest}" ]]; then
    log_error "no MANIFEST.json at s3://${MODEL_BUCKET}/models/${name}/ — run: models.sh upload ${name}"
    exit 1
  fi
  if ! jq -e '.files | type == "array"' >/dev/null 2>&1 <<<"${remote_manifest}"; then
    log_error "remote MANIFEST.json is malformed"
    exit 1
  fi

  local failures=0 path expected actual
  while IFS=$'\t' read -r path expected; do
    [[ -z "${path}" ]] && continue
    log_info "verifying ${path}"
    actual="$(aws s3 cp "s3://${MODEL_BUCKET}/models/${name}/${path}" - 2>/dev/null \
      | sha256sum | awk '{print $1}')"
    if [[ "${actual}" == "${expected}" ]]; then
      log_info "  OK  ${path} sha256=${actual}"
    else
      log_error "  MISMATCH ${path}: expected=${expected} actual=${actual:-<unreadable>}"
      failures=$((failures + 1))
    fi
  done < <(jq -r '.files[] | [.path, .sha256] | @tsv' <<<"${remote_manifest}")

  if ((failures > 0)); then
    log_error "verify failed: ${failures} file(s) did not match MANIFEST.json"
    exit 1
  fi
  log_info "verify OK: all files match MANIFEST.json"
  printf 'verified=s3://%s/models/%s/\n' "${MODEL_BUCKET}" "${name}"
}

cmd_list() {
  log_info "objects under s3://${MODEL_BUCKET}/models/"
  if ! aws s3api head-bucket --bucket "${MODEL_BUCKET}" 2>/dev/null; then
    log_warn "bucket ${MODEL_BUCKET} does not exist yet"
    return 0
  fi
  aws s3 ls "s3://${MODEL_BUCKET}/models/" --recursive
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
  local verb="${1:-}"
  case "${verb}" in
    upload) shift; cmd_upload "${1:-}" ;;
    verify) shift; cmd_verify "${1:-}" ;;
    list)   cmd_list ;;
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
