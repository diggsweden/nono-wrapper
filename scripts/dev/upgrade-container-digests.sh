#!/usr/bin/env bash
# SPDX-FileCopyrightText: The Gommitlint Authors
#
# SPDX-License-Identifier: CC0-1.0
#
# Updates the pinned container image digests (image:tag@sha256:..., and a
# kustomize images entry's name/newTag/digest lines) in the given files to
# the current digest of each tag. Each new digest is
# signature-verified with scripts/dev/verify-image-signature.sh before it is
# written. A bare `ARG <NAME>_DIGEST=<old digest>` line in the given files
# moves with its pin. A tag that cannot be inspected (except a pruned rolling
# YYYYMMDD date tag, which advances to the newest surviving date tag at least
# 7 days old) or a digest that fails verification leaves its pin untouched and
# fails the run.
# With --check nothing is written: the run reports each pin whose tag has a
# newer digest and exits 1 when there is one.
# Usage: ./scripts/dev/upgrade-container-digests.sh [--check] FILE... (run from project root)
# Dependencies: skopeo, cosign, jq

set -euo pipefail
((BASH_VERSINFO[0] >= 4)) || {
  printf 'This script needs Bash 4 or newer (macOS: sudo port install bash, then put it on PATH)\n' >&2
  exit 2
}

if [[ -z ${NO_COLOR:-} && -t 2 ]]; then
  RED=$'\033[31m' GREEN=$'\033[32m' DIM=$'\033[2m' NC=$'\033[0m'
else
  RED='' GREEN='' DIM='' NC=''
fi

check=0
if [[ ${1:-} == --check ]]; then
  check=1
  shift
fi
if [[ $# -eq 0 ]]; then
  printf "usage: %s [--check] FILE...\n" "$0" >&2
  exit 2
fi
files=("$@")

command -v skopeo >/dev/null 2>&1 || {
  printf "%s✗ skopeo is required (run through mise exec)%s\n" "$RED" "$NC" >&2
  exit 1
}

verify="$(dirname "$0")/verify-image-signature.sh"
updated=0
failed=0
uninspected=()
declare -A verified=()

# resolve_pruned_date_tag IMAGE TAG: when a rolling YYYYMMDD snapshot tag (such
# as openSUSE Tumbleweed) has been pruned by the registry, select the newest
# surviving YYYYMMDD tag that is at least 7 days old (or the newest available).
resolve_pruned_date_tag() {
  local image=$1 tag=$2 cutoff tags candidate
  [[ $tag =~ ^[0-9]{8}$ ]] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  cutoff=$(date -u -d '7 days ago' +%Y%m%d 2>/dev/null || date -u -v-7d +%Y%m%d 2>/dev/null || printf '99999999')
  tags=$(skopeo list-tags "docker://${image}" 2>/dev/null | jq -r '.Tags[] | select(test("^[0-9]{8}$"))' | sort) || return 1
  [[ -n $tags ]] || return 1
  candidate=$(awk -v c="$cutoff" '$1 <= c { best = $1 } END { print best }' <<<"$tags")
  if [[ -z $candidate ]]; then
    candidate=$(tail -n 1 <<<"$tags")
  fi
  [[ -n $candidate && $candidate != "$tag" ]] || return 1
  printf '%s\n' "$candidate"
}

# refresh FILE IMAGE TAG OLD_DIGEST [LINE]: move one pin to the tag's current
# digest. LINE names a kustomize `digest:` line; without it the pin is the
# image:tag@digest text.
refresh() {
  local file=$1 image=$2 tag=$3 old_digest=$4 line=${5:-} new_tag new_digest target
  new_tag=$tag
  if ! new_digest=$(skopeo inspect --format '{{.Digest}}' "docker://${image}:${tag}" 2>/dev/null); then
    if [[ -z $line ]] && new_tag=$(resolve_pruned_date_tag "$image" "$tag") &&
      new_digest=$(skopeo inspect --format '{{.Digest}}' "docker://${image}:${new_tag}" 2>/dev/null); then
      :
    else
      printf "  %s✗ Could not inspect %s:%s%s\n" "$RED" "$image" "$tag" "$NC" >&2
      uninspected+=("${image}:${tag} (${file})")
      return 0
    fi
  fi

  if [[ "$new_tag" == "$tag" && "$new_digest" == "$old_digest" ]]; then
    printf "  %s· %s:%s up to date%s\n" "$DIM" "$image" "$tag" "$NC"
    return 0
  fi

  if ((check)); then
    if [[ "$new_tag" != "$tag" ]]; then
      printf "  %s↑ %s:%s was pruned; newer snapshot %s available (%s)%s\n" "$RED" "$image" "$tag" "$new_tag" "$file" "$NC"
    else
      printf "  %s↑ %s:%s has a newer digest (%s)%s\n" "$RED" "$image" "$tag" "$file" "$NC"
    fi
    updated=$((updated + 1))
    return 0
  fi

  # The same image can be pinned in several files; verify it once.
  if [[ -z "${verified["${image}@${new_digest}"]:-}" ]]; then
    "$verify" "$image" "$new_digest" || {
      failed=$((failed + 1))
      return 0
    }
    verified["${image}@${new_digest}"]=1
  fi

  if [[ -n $line ]]; then
    sed -i.bak "${line}s|${old_digest}|${new_digest}|" "$file"
  else
    sed -i.bak "s|${image}:${tag}@${old_digest}|${image}:${new_tag}@${new_digest}|g" "$file"
  fi
  rm -f -- "$file.bak"
  for target in "${files[@]}"; do
    [[ -f "$target" ]] || continue
    sed -i.bak "s|^\(ARG [A-Z0-9_]*_DIGEST=\)${old_digest}\$|\1${new_digest}|" "$target"
    rm -f -- "$target.bak"
  done
  if [[ "$new_tag" != "$tag" ]]; then
    printf "  %s✓ %s:%s → %s%s digest updated in %s\n" "$GREEN" "$image" "$tag" "$new_tag" "$NC" "$file"
  else
    printf "  %s✓ %s:%s%s digest updated in %s\n" "$GREEN" "$image" "$tag" "$NC" "$file"
  fi
  updated=$((updated + 1))
}

for file in "${files[@]}"; do
  [[ -f "$file" ]] || continue

  while IFS= read -r line; do
    # The image starts with a letter or digit, so a `${VAR:-image}` default
    # in a justfile does not read as an image named `-image`.
    if [[ "$line" =~ ([a-zA-Z0-9][a-zA-Z0-9._/-]*):([a-zA-Z0-9._-]+)@(sha256:[a-f0-9]{64}) ]]; then
      # An earlier line of this file may already have moved this pin.
      grep -qF "${BASH_REMATCH[0]}" "$file" || continue
      refresh "$file" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
    fi
  done < <(grep '@sha256:' "$file" || true)

  # A kustomize images entry spreads one pin over name, newTag and digest.
  while read -r number image tag old_digest; do
    refresh "$file" "$image" "$tag" "$old_digest" "$number"
  done < <(awk '
    /^[[:space:]]*-[[:space:]]*name:/ { name = $NF; tag = ""; gsub(/"/, "", name) }
    /^[[:space:]]*newTag:/ { tag = $2; gsub(/"/, "", tag) }
    /^[[:space:]]*digest:[[:space:]]*"?sha256:[0-9a-f]+"?[[:space:]]*$/ && name != "" && tag != "" {
      digest = $2; gsub(/"/, "", digest)
      if (length(digest) == 71) print FNR, name, tag, digest
    }' "$file")
done

if ((check)); then
  status=0
  ((updated == 0)) || status=1
  ((${#uninspected[@]} == 0)) || status=1
  ((status == 0)) && printf "%s✓ Container image digests are current%s\n" "$GREEN" "$NC"
  ((status == 0)) || printf "%s✗ %d pin(s) outdated, %d tag(s) not inspected%s\n" "$RED" "$updated" "${#uninspected[@]}" "$NC" >&2
  exit "$status"
fi
if [[ $updated -eq 0 ]]; then
  printf "%s  No container image pins changed%s\n" "$DIM" "$NC"
else
  printf "%s✓ Updated %d container image pin(s)%s\n" "$GREEN" "$updated" "$NC"
fi
status=0
if [[ ${#uninspected[@]} -gt 0 ]]; then
  printf "%s✗ %d tag(s) could not be inspected and were not checked:%s\n" "$RED" "${#uninspected[@]}" "$NC" >&2
  printf "    %s\n" "${uninspected[@]}" >&2
  status=1
fi
if [[ $failed -gt 0 ]]; then
  printf "%s✗ %d new digest(s) failed signature verification and were not written%s\n" "$RED" "$failed" "$NC" >&2
  status=1
fi
exit "$status"
