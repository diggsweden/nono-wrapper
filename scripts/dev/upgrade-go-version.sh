#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Digg - Agency for Digital Government
# SPDX-License-Identifier: CC0-1.0

set -euo pipefail

case "$#:${1:-}" in
0:) ;;
1:--check) ;;
*)
  printf 'usage: %s [--check]\n' "$0" >&2
  exit 2
  ;;
esac

current=$(sed -n 's/^go = "\([0-9.]*\)"$/\1/p' .mise.toml)
module=$(sed -n 's/^go \([0-9.]*\)$/\1/p' go.mod)
if [[ ! $current =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || $module != "$current" ]]; then
  printf 'Go pins must agree in .mise.toml and go.mod (found %s and %s)\n' "$current" "$module" >&2
  exit 1
fi

# Forge CI's digest-pinned Go image defines the supported major/minor series.
series=${current%.*}
version=$(mise latest "go@$series")
if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ${version%.*} != "$series" ]]; then
  printf 'Expected a stable Go %s patch; got %s\n' "$series" "$version" >&2
  exit 1
fi
if [[ $version == "$current" ]]; then
  printf 'Go %s is current within %s\n' "$current" "$series"
  exit 0
fi
printf 'Go %s -> %s\n' "$current" "$version"
[[ ${1:-} != --check ]] || exit 1

# Install the exact toolchain before changing either pin. The checkout's own
# postinstall hook still sees the old pin until both files have been updated.
mise install "go@$version"
sed -i.bak "s/^go = \"[0-9.]*\"$/go = \"$version\"/" .mise.toml
sed -i.bak "s/^go [0-9.]*$/go $version/" go.mod
rm -f -- .mise.toml.bak go.mod.bak
mise trust .mise.toml
