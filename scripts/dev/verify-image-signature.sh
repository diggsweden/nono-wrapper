#!/usr/bin/env bash
# SPDX-FileCopyrightText: The Gommitlint Authors
#
# SPDX-License-Identifier: CC0-1.0
#
# Verify the publisher signature of a new image digest before an upgrade
# script writes it. Usage: verify-image-signature.sh <image> <sha256:digest>
#
# Exits 0 when the signature verifies or when the publisher has no documented
# keyless signing identity (logged as a skip), and 1 when verification fails.
# Dependencies: cosign (pinned in .mise.toml)

set -euo pipefail

if [[ -z ${NO_COLOR:-} && -t 2 ]]; then
  RED=$'\033[31m' GREEN=$'\033[32m' YELLOW=$'\033[33m' NC=$'\033[0m'
else
  RED='' GREEN='' YELLOW='' NC=''
fi

if [[ $# -ne 2 ]]; then
  printf "usage: %s <image> <sha256:digest>\n" "$0" >&2
  exit 1
fi

image="$1"
digest="$2"
identity_flag=""
identity=""
issuer=""

case "$image" in
# Keyless-signed; identity and issuer from the README of
# https://github.com/GoogleContainerTools/distroless
gcr.io/distroless/*)
  identity_flag="--certificate-identity"
  identity="keyless@distroless.iam.gserviceaccount.com"
  issuer="https://accounts.google.com"
  ;;
# Keyless-signed by the release workflows; from Trivy's signature verification
# docs (docs/getting-started/signature-verification.md)
ghcr.io/aquasecurity/trivy)
  identity_flag="--certificate-identity-regexp"
  identity='^https://github\.com/aquasecurity/trivy/\.github/workflows/.+'
  issuer="https://token.actions.githubusercontent.com"
  ;;
*)
  printf "  %s- %s: no documented signing identity, signature not verified%s\n" "$YELLOW" "$image" "$NC"
  exit 0
  ;;
esac

command -v cosign >/dev/null 2>&1 || {
  printf "  %s✗ cosign is required to verify %s (pinned in .mise.toml; run through mise exec)%s\n" "$RED" "$image" "$NC" >&2
  exit 1
}

if output=$(cosign verify \
  "$identity_flag" "$identity" \
  --certificate-oidc-issuer "$issuer" \
  "${image}@${digest}" 2>&1 >/dev/null); then
  printf "  %s✓ %s@%s signature verified%s\n" "$GREEN" "$image" "$digest" "$NC"
else
  printf "  %s✗ %s@%s signature verification failed, not written%s\n%s\n" "$RED" "$image" "$digest" "$NC" "$output" >&2
  exit 1
fi
