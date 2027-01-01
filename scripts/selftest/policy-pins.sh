#!/usr/bin/env bash
# The default policy-version of go-ci.yml and docs-check.yml reads the pins
# of the organisation's repositories: the checker evaluates a repository at
# the policy version it pins, up to its own, and one without
# .otfabric/policy.yaml in report mode. Runs the real checker, so it needs
# read access to github.com/otfabric/engineering (OTFABRIC_READ_TOKEN in CI).
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

default() { sed -nE '/policy-version:/,/default:/s/^ *default: "(v[^"]+)"$/\1/p' "$1"; }
version=$(default .github/workflows/go-ci.yml)
docs=$(default .github/workflows/docs-check.yml)
[ -n "$version" ] || { echo "FAIL no default policy-version in go-ci.yml"; exit 1; }
[ "$version" = "$docs" ] || { echo "FAIL default policy-version: go-ci.yml $version, docs-check.yml $docs"; exit 1; }
echo "ok   default policy-version $version in go-ci.yml and docs-check.yml"

GOBIN="$tmp/bin" GOWORK=off GOPRIVATE=github.com/otfabric/engineering \
  go install "github.com/otfabric/engineering/cmd/otfabric-policy@${version}"

fail=0
# check <fixture> <want pinned> <want config errors>
check() {
  local got=0
  "$tmp/bin/otfabric-policy" check -format json "$root/testdata/policy-pins/$1" > "$tmp/out" 2> "$tmp/err" || got=$?
  local res
  res=$(jq -r '"\(.pinned // "none") \((.config_errors // []) | length)"' "$tmp/out") || res="unreadable"
  if [ "$got" = 0 ] && [ "$res" = "$2 $3" ]; then
    echo "ok   $1: exit 0, pinned $2, $3 config errors"
  else
    echo "FAIL $1: exit $got, got '$res', want '$2 $3'"; cat "$tmp/err"; jq -c '.config_errors' "$tmp/out" 2>/dev/null || true; fail=1
  fi
}

check 1.6 1.6 0
check 1.7 1.7 0
check 1.8 1.8 0
check 1.9 1.9 0
check 1.10 1.10 0
check 1.11 1.11 0
check 1.12 1.12 0
check none none 0
# The control: a pin newer than any checker is reported, so the cases above
# would see one. Move it when the default checker reads a newer policy.
check 1.13 1.13 1
# The job summary: the Policy job writes `check -format markdown` to
# $GITHUB_STEP_SUMMARY. From engineering v1.9.1 it shows the pin and every
# configuration error, so a report-mode run, which exits 0, no longer hides
# a pin the checker cannot read.
# summary <fixture> <want grep pattern>
summary() {
  "$tmp/bin/otfabric-policy" check -format markdown "$root/testdata/policy-pins/$1" > "$tmp/md" 2> "$tmp/err" || true
  if grep -qF -- "$2" "$tmp/md"; then
    echo "ok   $1: job summary shows '$2'"
  else
    echo "FAIL $1: job summary lacks '$2'"; cat "$tmp/md"; fail=1
  fi
}
summary 1.9 "Pinned policy 1.9"
summary 1.12 "Pinned policy 1.12"
summary 1.13 "Pinned policy 1.13"
summary 1.13 "**Configuration error:**"
# This repository's own pin, which go-ci-defaults checks with the default.
pin=$(sed -nE 's/^policy: "?([0-9.]+)"?$/\1/p' .otfabric/policy.yaml)
"$tmp/bin/otfabric-policy" check -format json . > "$tmp/out" || { echo "FAIL repository root: exit $?"; fail=1; }
if [ "$(jq -r '(.config_errors // []) | length' "$tmp/out")" = 0 ]; then
  echo "ok   repository root: pin $pin read"
else
  echo "FAIL repository root: pin $pin: $(jq -c .config_errors "$tmp/out")"; fail=1
fi
exit "$fail"
