#!/usr/bin/env bash
# Cases of the step of go-ci.yml that drops the go-versions below the go
# directive, run with the exact step script; the default go-versions is read
# from the workflow, not copied.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
wf=.github/workflows/go-ci.yml
python3 scripts/selftest/extract-step.py "$wf" "Drop versions below the go directive" > "$tmp/floor.sh"
default=$(sed -nE "/^      go-versions:/,/default:/s/^ *default: '(.*)'$/\1/p" "$wf")
[ -n "$default" ] || { echo "FAIL no default go-versions in $wf"; exit 1; }

fail=0
# floor <case> <go.mod go line, or "-" for none> <go-versions> <want exit> <want versions, or the error's text>
floor() {
  local d="$tmp/$1" got=0
  mkdir -p "$d"
  if [ "$2" = - ]; then printf 'module m\n' > "$d/go.mod"; else printf 'module m\n\ngo %s\n' "$2" > "$d/go.mod"; fi
  : > "$d/out"
  (cd "$d" && MATRIX="$3" GITHUB_OUTPUT="$d/out" bash "$tmp/floor.sh") > "$d/log" 2>&1 || got=$?
  if [ "$got" != "$4" ]; then
    echo "FAIL $1: exit $got, want $4"; cat "$d/log"; fail=1; return
  fi
  if [ "$4" = 0 ]; then
    if [ "$(cat "$d/out")" = "versions=$5" ]; then echo "ok   $1: $5"; else echo "FAIL $1: $(cat "$d/out"), want versions=$5"; fail=1; fi
  else
    if grep -q "^::error::.*$5" "$d/log" && [ ! -s "$d/out" ]; then echo "ok   $1: fails, $5"; else echo "FAIL $1: no '::error::…$5', or an output"; cat "$d/log" "$d/out"; fail=1; fi
  fi
}

floor "default is 1.26 and 1.27" 1.26.0 "$default" 0 '["1.26","1.27"]'
floor "default, go 1.23 keeps 1.26 and 1.27" 1.23 "$default" 0 '["1.26","1.27"]'
floor "default, go 1.27 drops 1.26" 1.27.0 "$default" 0 '["1.27"]'
floor "default, go 1.28 uses the floor" 1.28 "$default" 0 '["1.28"]'
floor "versions below go.mod are dropped" 1.25.0 '["1.23","1.24","1.25","1.26"]' 0 '["1.25","1.26"]'
floor "a floor above every version uses the floor" 1.27.3 '["1.23","1.26"]' 0 '["1.27"]'
floor "an empty go-versions uses the floor" 1.26.0 '[]' 0 '["1.26"]'
floor "no go directive fails" - "$default" 1 'no go directive'
floor "no go directive, empty go-versions fails" - '[]' 1 'no go directive'
floor "go-versions not an array fails" 1.26.0 '"1.26"' 1 'not a JSON array'
floor "go-versions not JSON fails" 1.26.0 '1.26,1.27' 1 'not a JSON array'
exit "$fail"
