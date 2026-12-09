#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Digg - Agency for Digital Government
# SPDX-License-Identifier: CC0-1.0

# The pull request's Build and test job, on any forge with Mise. Lint is not
# run here: Quality checks owns it, and `just verify` is the local gate.

set -euo pipefail

if [ "$#" -ne 0 ]; then
  printf 'usage: %s\n' "$0" >&2
  exit 2
fi

cd -- "$(dirname -- "$0")/.."
# A PR already runs the repository's code. Trust only its Mise config for
# this invocation, on a runner without release credentials.
export MISE_TRUSTED_CONFIG_PATHS="$PWD/.mise.toml"
# The build and tests are the pull request's code and get no forge token.
# Tools a set-up step installed are reused; a missing one is fetched from
# its public release without a token.
unset FORGEJO_TOKEN GITEA_TOKEN MISE_FORGEJO_TOKEN GITHUB_TOKEN GH_TOKEN MISE_GITHUB_TOKEN
mise install go just aqua:goreleaser/goreleaser
exec mise exec -- just ci-build-test
