# shellcheck shell=bash
# Shared helpers for the homelab-deploy scripts. Sourced, not run.
set -euo pipefail

err()  { echo "::error title=homelab-deploy::$*" >&2; exit 1; }
note() { echo "homelab-deploy: $*"; }

# GitHub's environment files; tests point these at temporary files.
: "${GITHUB_ENV:?GITHUB_ENV is not set (not running in GitHub Actions?)}"
: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is not set}"
: "${RUNNER_TEMP:?RUNNER_TEMP is not set}"

# Words of a space/newline-separated list, one per line, no blanks.
words() { tr -s ' \t\r\n' '\n' <<<"${1:-}" | sed '/^$/d'; }

# Non-blank, non-comment lines of a multi-line input, leading/trailing spaces trimmed.
lines() { sed -e 's/\r$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"${1:-}" | sed -e '/^$/d' -e '/^#/d'; }

is_true() { [[ ${1:-} =~ ^(true|yes|1|on)$ ]]; }
