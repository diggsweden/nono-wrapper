#!/usr/bin/env bash
# SPDX-FileCopyrightText: The Itiquette Authors
#
# SPDX-License-Identifier: CC0-1.0
#
# Moves workflow action pins, `uses: <action>@<40-hex sha> # vX.Y.Z`, to the
# newest release tag of the same major version that is at least
# MIN_RELEASE_AGE_DAYS old (default 7, the .mise.toml quarantine). It also
# checks that each pinned SHA is the commit its comment names, and rewrites a
# short comment (`# v4`) to the full tag of the pinned commit.
#
# An action is `owner/repo[/path]` on github.com, or a full https:// URL on
# another forge. Placeholder pins (an all-caps ref or owner such as
# PIN_FORGE_CI_SHA or OWNER), Forge CI's own actions, which move with its
# engine pins, and pins without a version comment are left alone;
# scripts/dev/check-pins.sh reports the last.
# `hold <owner/repo>` in scripts/dev/pins.conf keeps an action at its pin.
#
# Usage: scripts/dev/upgrade-actions.sh [--check] [--major] FILE...
#   --check  report only; exit 1 when a pin is wrong or a newer release exists
#   --major  also move to a newer major version
# Run from the project root. Dependencies: git, curl, jq, date.
# GITHUB_TOKEN, when set, raises the GitHub API rate limit.

set -euo pipefail
((BASH_VERSINFO[0] >= 4)) || {
  printf 'This script needs Bash 4 or newer\n' >&2
  exit 2
}

if [[ -z ${NO_COLOR:-} && -t 2 ]]; then
  RED=$'\033[31m' GREEN=$'\033[32m' YELLOW=$'\033[33m' DIM=$'\033[2m' NC=$'\033[0m'
else
  RED='' GREEN='' YELLOW='' DIM='' NC=''
fi

usage() {
  printf 'usage: %s [--check] [--major] FILE...\n' "$0" >&2
  exit 2
}

check=0
major=0
while [[ $# -gt 0 ]]; do
  case "$1" in
  --check) check=1 ;;
  --major) major=1 ;;
  -h | --help) usage ;;
  --) shift && break ;;
  -*) usage ;;
  *) break ;;
  esac
  shift
done
[[ $# -gt 0 ]] || usage

for tool in git curl jq date; do
  command -v "$tool" >/dev/null 2>&1 || {
    printf '%s✗ %s is required%s\n' "$RED" "$tool" "$NC" >&2
    exit 1
  }
done

min_age_days=${MIN_RELEASE_AGE_DAYS:-7}
now=$(date +%s)

declare -A holds=()
if [[ -f scripts/dev/pins.conf ]]; then
  while read -r kind name _; do
    [[ $kind == hold && -n ${name:-} ]] && holds["$name"]=1
  done <scripts/dev/pins.conf
fi

declare -A tag_commit=() listed=() commit_age=()

# list_tags URL: cache "tag commit" pairs, preferring the peeled commit of an
# annotated tag.
list_tags() {
  local url=$1 sha ref
  [[ -n ${listed["$url"]:-} ]] && return 0
  local output
  output=$(git ls-remote --tags "$url" 2>/dev/null) || return 1
  while read -r sha ref; do
    ref=${ref#refs/tags/}
    if [[ $ref == *'^{}' ]]; then
      tag_commit["$url ${ref%'^{}'}"]=$sha
    elif [[ -z ${tag_commit["$url $ref"]:-} ]]; then
      tag_commit["$url $ref"]=$sha
    fi
  done <<<"$output"
  listed["$url"]=1
}

# release_tags URL: every plain release tag of URL, oldest first.
release_tags() {
  local url=$1 key
  for key in "${!tag_commit[@]}"; do
    [[ $key == "$url "* ]] || continue
    key=${key#"$url "}
    [[ $key =~ ^v?[0-9]+(\.[0-9]+){0,2}$ ]] && printf '%s\n' "$key"
  done | sort -V
}

# age_days HOST OWNER REPO SHA: days since the commit, or nothing when unknown.
age_days() {
  local host=$1 owner=$2 repo=$3 sha=$4 api date seconds
  local -a auth=()
  if [[ -n ${commit_age["$host/$owner/$repo@$sha"]:-} ]]; then
    printf '%s\n' "${commit_age["$host/$owner/$repo@$sha"]}"
    return 0
  fi
  if [[ $host == github.com ]]; then
    api="https://api.github.com/repos/$owner/$repo/commits/$sha"
    [[ -n ${GITHUB_TOKEN:-} ]] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  else
    api="https://$host/api/v1/repos/$owner/$repo/git/commits/$sha"
  fi
  date=$(curl --proto =https -fsSL "${auth[@]}" "$api" 2>/dev/null | jq -r '.commit.committer.date // empty') || return 0
  [[ -n $date ]] || return 0
  seconds=$(date -d "$date" +%s 2>/dev/null) || return 0
  commit_age["$host/$owner/$repo@$sha"]=$(((now - seconds) / 86400))
  printf '%s\n' "${commit_age["$host/$owner/$repo@$sha"]}"
}

escape() { printf '%s' "$1" | sed 's/[][\.*^$+?(){}|,]/\\&/g'; }

updated=0
problems=0
outdated=0
declare -A seen=()
pin_re='uses:[[:space:]]*([^@[:space:]]+)@([0-9a-f]{40})[[:space:]]+#[[:space:]]*(v?[0-9]+(\.[0-9]+){0,2})([^0-9.]|$)'

for file in "$@"; do
  [[ -f $file ]] || {
    printf '%s✗ %s: no such file%s\n' "$RED" "$file" "$NC" >&2
    problems=$((problems + 1))
    continue
  }
  while IFS= read -r line; do
    [[ $line =~ $pin_re ]] || continue
    action=${BASH_REMATCH[1]} sha=${BASH_REMATCH[2]} comment=${BASH_REMATCH[3]}
    [[ -z ${seen["$file $action@$sha $comment"]:-} ]] || continue
    seen["$file $action@$sha $comment"]=1

    if [[ $action == https://* ]]; then
      IFS=/ read -r host owner repo _ <<<"${action#https://}"
    else
      host=github.com
      IFS=/ read -r owner repo _ <<<"$action"
    fi
    [[ $owner =~ ^[A-Z][A-Z0-9_]+$ ]] && continue
    # Forge CI's actions move with its engine and signer pins, not alone.
    [[ $repo == forge-ci ]] && continue
    url="https://$host/$owner/$repo"
    name="$owner/$repo"

    list_tags "$url" || {
      printf '  %s✗ %s: cannot list tags of %s%s\n' "$RED" "$file" "$url" "$NC" >&2
      problems=$((problems + 1))
      continue
    }

    # The pinned commit is what runs, so the comment follows the SHA.
    current=""
    if [[ ${tag_commit["$url $comment"]:-} == "$sha" && $comment == *.*.* ]]; then
      current=$comment
    else
      while read -r tag; do
        [[ ${tag_commit["$url $tag"]} == "$sha" ]] && current=$tag
      done < <(release_tags "$url")
    fi
    if [[ -z $current ]]; then
      printf '  %s✗ %s: %s@%s is no release tag (comment says %s)%s\n' "$RED" "$file" "$action" "${sha:0:12}" "$comment" "$NC" >&2
      problems=$((problems + 1))
      continue
    fi
    if [[ $current != "$comment" ]]; then
      if ((check)); then
        printf '  %s✗ %s: %s comment says %s, the pinned commit is %s%s\n' "$RED" "$file" "$action" "$comment" "$current" "$NC" >&2
        problems=$((problems + 1))
      fi
    fi

    target=$current
    if [[ -z ${holds["$name"]:-} ]]; then
      series=${current#v}
      series=${series%%.*}
      while read -r tag; do
        [[ $tag =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
        candidate=${tag#v}
        ((major)) || [[ ${candidate%%.*} == "$series" ]] || continue
        [[ $(printf '%s\n%s\n' "$target" "$tag" | sort -V | tail -1) == "$tag" && $tag != "$target" ]] || continue
        age=$(age_days "$host" "$owner" "$repo" "${tag_commit["$url $tag"]}")
        if [[ -z $age ]]; then
          printf '  %s- %s %s: release age unknown, skipped%s\n' "$YELLOW" "$action" "$tag" "$NC" >&2
          continue
        fi
        ((age >= min_age_days)) && target=$tag
      done < <(release_tags "$url")
    fi

    new_sha=${tag_commit["$url $target"]}
    if [[ $target == "$current" && $current == "$comment" ]]; then
      printf '  %s· %s %s up to date%s\n' "$DIM" "$action" "$current" "$NC"
      continue
    fi
    if ((check)); then
      if [[ $target != "$current" ]]; then
        printf '  %s↑ %s: %s %s -> %s%s\n' "$YELLOW" "$file" "$action" "$current" "$target" "$NC"
        outdated=$((outdated + 1))
      fi
      continue
    fi
    sed -i.bak -E "s,$(escape "$action")@${sha}([[:space:]]+#[[:space:]]*)$(escape "$comment")([^0-9.]|$),${action}@${new_sha}\\1${target}\\2,g" "$file"
    rm -f -- "$file.bak"
    printf '  %s✓ %s: %s %s -> %s%s\n' "$GREEN" "$file" "$action" "$comment" "$target" "$NC"
    updated=$((updated + 1))
  done < <(grep -E 'uses:' "$file" || true)
done

if ((check)); then
  if ((problems + outdated == 0)); then
    printf '%s✓ Action pins are current%s\n' "$GREEN" "$NC"
  else
    printf '%s✗ %d wrong and %d outdated action pin(s)%s\n' "$RED" "$problems" "$outdated" "$NC" >&2
  fi
  ((problems + outdated == 0))
  exit
fi
if ((updated == 0)); then
  printf '%s  No action pins changed%s\n' "$DIM" "$NC"
else
  printf '%s✓ Updated %d action pin(s)%s\n' "$GREEN" "$updated" "$NC"
fi
((problems == 0))
