#!/usr/bin/env bash
# Run the step "Fit the release notes into a GitHub release" of both release
# workflows: short notes stay as they are, long ones are cut below the limit of
# a release body (125000 characters), with all of them as an asset.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
for wf in go-package-release go-binary-release; do
  tmp=$(mktemp -d)
  python3 scripts/selftest/extract-step.py ".github/workflows/$wf.yml" \
    "Fit the release notes into a GitHub release" > "$tmp/step.sh"
  run() {
    : > "$tmp/out"
    NOTES_FILE="$1" TAG="$2" RUNNER_TEMP="$tmp" GITHUB_OUTPUT="$tmp/out" \
      GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=otfabric/x bash "$tmp/step.sh"
    file=$(sed -n 's/^file=//p' "$tmp/out")
    full=$(sed -n 's/^full=//p' "$tmp/out")
  }
  fail() { echo "$wf: $*"; exit 1; }

  # Short notes: the file itself, no asset.
  cp "$root/testdata/release-notes/v2.0.0.golden" "$tmp/short.md"
  run "$tmp/short.md" v2.0.0
  [ "$file" = "$tmp/short.md" ] && [ -z "$full" ] || fail "short notes changed: $file $full"

  # Exactly the limit: unchanged. One byte more: cut.
  python3 -c 'import sys; sys.stdout.write("x" * 119999 + "\n")' > "$tmp/limit.md"
  run "$tmp/limit.md" v1.0.0
  [ "$file" = "$tmp/limit.md" ] && [ -z "$full" ] || fail "notes of the limit changed"

  # Long notes of each shape: cut at a heading, with the fence closed, at a
  # paragraph, in the middle of one line, and with characters of three bytes.
  python3 - "$tmp" <<'PY'
import pathlib, sys
d = pathlib.Path(sys.argv[1])
(d / "headings.md").write_text("".join(f"### Part {i}\n\n- " + "word " * 400 + "\n\n" for i in range(90)))
(d / "fence.md").write_text("### A\n\n```go\n" + "x := 1\n" * 30000 + "```\n")
(d / "lines.md").write_text("".join(f"- entry {i}\n" for i in range(20000)))
(d / "oneline.md").write_text("x" * 200000)
(d / "wide.md").write_text("€" * 60000)
PY
  for name in headings fence lines oneline wide; do
    run "$tmp/$name.md" sub/v1.2.0
    cmp -s "$tmp/$name.md" "$full" || fail "$name: the asset is not the notes"
    [ "$(basename "$full")" = release-notes.md ] || fail "$name: asset $full"
    python3 - "$file" "$name" <<'PY' || fail "$name: body"
import sys
b = open(sys.argv[1], encoding="utf-8").read()
assert len(b) <= 125000, len(b)
assert len(b.encode()) > 55000, len(b)
assert b.count("https://github.com/otfabric/x/releases/download/sub%2Fv1.2.0/release-notes.md") == 2, b[:300]
assert sum(l.lstrip().startswith("```") for l in b.splitlines()) % 2 == 0
if sys.argv[2] == "headings":
    # Whole sections only.
    assert b.count("### Part ") * 400 == b.count("word"), (b.count("### Part "), b.count("word"))
PY
  done
  rm -rf "$tmp"
  echo "$wf: release bodies fit"
done
