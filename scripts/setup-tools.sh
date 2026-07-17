#!/usr/bin/env bash
# setup-tools.sh — bootstrap every CLI the demo scripts need on a fresh box
# (EC2 Amazon Linux 2023 / Ubuntu-Debian). Idempotent: skips tools already
# on PATH. Run with sudo (or as root); installs to /usr/local/bin.
#
#   sudo bash scripts/setup-tools.sh
#
# Installs: awscli v2 (if missing), kubectl, eksctl, helm, jq, s5cmd,
#           docker (via distro package), git, curl, unzip, hf (huggingface CLI).
# Note: hf is only needed for `models.sh upload`; skip is harmless if pip fails.
set -Eeuo pipefail
IFS=$'\n\t'

BIN_DIR=/usr/local/bin
ARCH="$(uname -m)"                       # x86_64 | aarch64
case "${ARCH}" in
  x86_64)  ALT_ARCH=amd64 ;;
  aarch64) ALT_ARCH=arm64 ;;
  *) echo "unsupported arch: ${ARCH}" >&2; exit 1 ;;
esac

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

# --- distro packages -------------------------------------------------------
# Only request packages whose COMMAND is actually missing. Blindly asking for
# `curl` breaks Amazon Linux 2023, whose preinstalled curl-minimal provides
# the command but conflicts with the full curl package.
collect_missing() {
  # args: cmd:package pairs; echoes the packages whose command is absent
  local spec cmd pkg
  for spec in "$@"; do
    cmd="${spec%%:*}"; pkg="${spec#*:}"
    have "${cmd}" || printf '%s\n' "${pkg}"
  done
}

if have dnf; then
  mapfile -t PKGS < <(collect_missing git:git curl:curl unzip:unzip jq:jq \
    tar:tar gzip:gzip docker:docker pip3:python3-pip)
  if ((${#PKGS[@]})); then
    log "installing via dnf: ${PKGS[*]}"
    # --allowerasing lets dnf swap conflicting minimal variants (curl-minimal,
    # gnupg2-minimal) for the full package when one truly must be installed.
    dnf install -y -q --allowerasing "${PKGS[@]}" >/dev/null
  else
    log "all distro packages already present"
  fi
  systemctl enable --now docker >/dev/null 2>&1 || true
elif have apt-get; then
  mapfile -t PKGS < <(collect_missing git:git curl:curl unzip:unzip jq:jq \
    tar:tar gzip:gzip docker:docker.io pip3:python3-pip)
  if ((${#PKGS[@]})); then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    log "installing via apt: ${PKGS[*]}"
    apt-get install -y -qq "${PKGS[@]}" >/dev/null
  else
    log "all distro packages already present"
  fi
  systemctl enable --now docker >/dev/null 2>&1 || true
else
  log "no dnf/apt-get; install git curl unzip jq docker manually"
fi

# Let the invoking (non-root) user run docker without sudo.
REAL_USER="${SUDO_USER:-}"
if [[ -n "${REAL_USER}" ]]; then
  usermod -aG docker "${REAL_USER}" 2>/dev/null || true
  log "added ${REAL_USER} to the docker group (re-login or 'newgrp docker' to apply)"
fi

# --- aws cli v2 ------------------------------------------------------------
if ! have aws; then
  log "installing awscli v2"
  tmp="$(mktemp -d)"
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${ARCH}.zip" -o "${tmp}/aws.zip"
  unzip -q "${tmp}/aws.zip" -d "${tmp}"
  "${tmp}/aws/install" >/dev/null
  rm -rf "${tmp}"
fi

# --- kubectl ---------------------------------------------------------------
if ! have kubectl; then
  log "installing kubectl"
  KVER="$(curl -fsSL https://dl.k8s.io/release/stable.txt)"
  curl -fsSL "https://dl.k8s.io/release/${KVER}/bin/linux/${ALT_ARCH}/kubectl" -o "${BIN_DIR}/kubectl"
  chmod +x "${BIN_DIR}/kubectl"
fi

# --- eksctl ----------------------------------------------------------------
if ! have eksctl; then
  log "installing eksctl"
  curl -fsSL "https://github.com/eksctl-io/eksctl/releases/latest/download/eksctl_Linux_${ALT_ARCH}.tar.gz" \
    | tar xz -C "${BIN_DIR}" eksctl
fi

# --- helm ------------------------------------------------------------------
if ! have helm; then
  log "installing helm"
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash >/dev/null
fi

# --- s5cmd -----------------------------------------------------------------
if ! have s5cmd; then
  log "installing s5cmd"
  S5_ARCH="64bit"; [[ "${ALT_ARCH}" == "arm64" ]] && S5_ARCH="arm64"
  curl -fsSL "https://github.com/peak/s5cmd/releases/download/v2.3.0/s5cmd_2.3.0_Linux-${S5_ARCH}.tar.gz" \
    | tar xz -C "${BIN_DIR}" s5cmd
fi

# --- hf (huggingface_hub CLI; only needed for models.sh upload) ------------
if ! have hf; then
  log "installing hf (huggingface_hub)"
  pip3 install --quiet --break-system-packages huggingface_hub 2>/dev/null \
    || pip3 install --quiet huggingface_hub 2>/dev/null \
    || log "WARN: could not install hf — only needed for models.sh upload"
fi

log "verifying:"
for t in aws kubectl eksctl helm jq s5cmd docker git; do
  if have "$t"; then log "  $t OK"; else log "  $t MISSING"; fi
done
log "done. If docker was just installed, re-login (or run 'newgrp docker') before demo1.sh/demo2.sh build."
