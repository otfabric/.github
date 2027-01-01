#!/usr/bin/env bash
# What a release builds and publishes, with the exact step scripts of the
# release workflows, on fixture repositories and a stub gh. Nothing is tagged,
# pushed or uploaded.
#
# - "Verify default branch" of both release workflows compares the full ref,
#   so a tag with the name of the default branch is refused.
# - go-binary-release.yml with bump=none builds the latest tag's own commit,
#   never the run's; BUILD_DATE is the commit date.
# - "Select release assets" keeps published assets unless
#   replace-release-assets is true, and the checksums file then lists the
#   published bytes; "Upload release assets" replaces only what it must.
# - Provenance is attested only for what the run built and uploads; the
#   checksums file keeps lines of assets not rebuilt, also when replacing,
#   and reads sha256sum's binary-mode lines.
# - The workflows keep the hardening: least-privilege permissions, module
#   code only in read-only jobs, no token in the global git config, the read
#   token only in env of fetching steps and scoped to github.com/otfabric/,
#   no step output interpolated into a script, no module cache in a release,
#   and fallback notes never overwrite published ones.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
sel="$root/scripts/selftest"
bin_wf="$root/.github/workflows/go-binary-release.yml"
pkg_wf="$root/.github/workflows/go-package-release.yml"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=selftest GIT_AUTHOR_EMAIL=selftest@example.invalid
export GIT_COMMITTER_NAME=selftest GIT_COMMITTER_EMAIL=selftest@example.invalid

steps="$work/steps"; mkdir -p "$steps"
extract() { python3 "$sel/extract-step.py" "$1" "$2" > "$steps/$3.sh"; }
extract "$bin_wf" "Verify default branch" bin-branch
extract "$pkg_wf" "Verify default branch" pkg-branch
extract "$bin_wf" "Resolve version" version
extract "$bin_wf" "Check out the release source" source
extract "$bin_wf" "Build binary" build
extract "$bin_wf" "Select release assets" select
extract "$bin_wf" "Upload release assets" upload

fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }

# --- default branch: the full ref -------------------------------------------
branch() { # step ref want-exit
  local got=0
  DEFAULT_BRANCH=main CURRENT_REF="$2" bash -e "$steps/$1.sh" > "$work/out" 2>&1 || got=$?
  if [ "$got" = "$3" ]; then ok "$1: $2 exits $got"; else bad "$1: $2 exits $got, want $3"; cat "$work/out"; fi
}
for s in bin-branch pkg-branch; do
  branch "$s" refs/heads/main 0
  branch "$s" refs/tags/main 1
  branch "$s" refs/heads/feature 1
  branch "$s" main 1
done

# --- bump=none builds the tag's commit ----------------------------------------
repo="$work/repo"
git init -q -b main "$repo"
(
  cd "$repo"
  echo one > f; git add f
  GIT_COMMITTER_DATE="2026-11-05T10:20:30+02:00" git commit -qm one
  git tag -a v1.0.0 -m v1.0.0
  echo two > f
  GIT_COMMITTER_DATE="2026-12-01T00:00:00Z" git commit -qam two
)
tagged=$(git -C "$repo" rev-parse 'v1.0.0^{commit}')
head=$(git -C "$repo" rev-parse HEAD)

run_source() { # bump
  : > "$work/output"
  ( cd "$repo" && BUMP="$1" GITHUB_OUTPUT="$work/output" bash -e "$steps/version.sh" ) > "$work/out" 2>&1 || { bad "resolve version $1"; cat "$work/out"; return 1; }
  local mode tag
  mode=$(sed -n 's/^mode=//p' "$work/output"); tag=$(sed -n 's/^tag=//p' "$work/output")
  : > "$work/output"
  ( cd "$repo" && MODE="$mode" TAG="$tag" SHA="$head" GITHUB_OUTPUT="$work/output" bash -e "$steps/source.sh" ) > "$work/out" 2>&1 || { bad "source $1"; cat "$work/out"; return 1; }
  commit=$(sed -n 's/^commit=//p' "$work/output")
  checked_out=$(git -C "$repo" rev-parse HEAD)
}
run_source none
[ "$commit" = "$tagged" ] && [ "$checked_out" = "$tagged" ] \
  && ok "bump=none: builds v1.0.0 at its commit, not the run's" \
  || bad "bump=none: commit $commit, checkout $checked_out, want $tagged"
git -C "$repo" checkout -q main
run_source patch
[ "$commit" = "$head" ] && [ "$checked_out" = "$head" ] \
  && ok "bump=patch: builds the run's commit" \
  || bad "bump=patch: commit $commit, checkout $checked_out, want $head"

# --- BUILD_DATE is the commit date --------------------------------------------
stub="$work/bin"; mkdir -p "$stub"
cat > "$stub/go" <<'EOF'
#!/usr/bin/env bash
# Records the ldflags and writes the -o file.
out=""; flags=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift ;;
    -ldflags) flags=$2; shift ;;
  esac
  shift
done
printf '%s\n' "$flags" > "$GO_STUB_LOG"
echo binary > "$out"
EOF
chmod +x "$stub/go"
build() { # commit
  ( cd "$repo" && rm -rf build dist &&
    PATH="$stub:$PATH" GO_STUB_LOG="$work/ldflags" VERSION=1.0.0 TAG=v1.0.0 COMMIT="$1" \
    GOOS=linux GOARCH=amd64 GOARM= CGO_ENABLED=0 BINARY_NAME=app MAIN_PATH=./cmd/app MODULE_DIR=. \
    BINARY_EXT= TARGET_LABEL=linux-amd64 ARCHIVE_KIND=tar.gz \
    LDFLAGS_TEMPLATE='-X main.commit=${COMMIT} -X main.date=${BUILD_DATE}' bash -e "$steps/build.sh" ) > "$work/out" 2>&1
}
if build "$tagged"; then
  want="-X main.commit=$tagged -X main.date=2026-11-05T08:20:30Z"
  got=$(cat "$work/ldflags")
  [ "$got" = "$want" ] && ok "BUILD_DATE is the commit date in UTC" || bad "ldflags '$got', want '$want'"
else
  bad "build step failed"; cat "$work/out"
fi

# --- assets: kept unless replaced, checksums of the published bytes -----------
cat > "$stub/gh" <<'EOF'
#!/usr/bin/env bash
# A release whose assets are the files in $GH_STUB_RELEASE; uploads are logged.
set -euo pipefail
case "$1 $2" in
  "release view") ls "$GH_STUB_RELEASE" ;;
  "release download")
    shift 3; pattern=""; output=""; dir=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --pattern) pattern=$2; shift ;;
        --output) output=$2; shift ;;
        --dir) dir=$2; shift ;;
      esac
      shift
    done
    if [ -n "$output" ]; then cp "$GH_STUB_RELEASE/$pattern" "$output"; else mkdir -p "$dir"; cp "$GH_STUB_RELEASE/$pattern" "$dir/"; fi ;;
  "release upload") shift 3; echo "upload $*" >> "$GH_STUB_LOG" ;;
  *) echo "gh stub: unexpected $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$stub/gh"
sha() { (cd "$(dirname "$1")" && sha256sum "$(basename "$1")"); }

# assets <case> <clobber> <published files...>: built app-a and app-b.
assets() {
  local c=$1 clobber=$2; shift 2
  local d="$work/assets/$c"
  rm -rf "$d"; mkdir -p "$d/artifacts/x" "$d/release" "$d/tmp"
  echo built-a > "$d/artifacts/x/app-1.0.0-a.tar.gz"
  echo built-b > "$d/artifacts/x/app-1.0.0-b.zip"
  ( cd "$d/artifacts/x" && sha256sum app-1.0.0-a.tar.gz app-1.0.0-b.zip ) > "$d/tmp/app-1.0.0-checksums.txt"
  for f in "$@"; do
    case "$f" in
      checksums) printf '%s\n' "$(cd "$d/release" && echo published-a > app-1.0.0-a.tar.gz && sha256sum app-1.0.0-a.tar.gz)" \
                   "$(cd "$d/release" && echo published-c > app-1.0.0-c.tar.gz && sha256sum app-1.0.0-c.tar.gz)" > "$d/release/app-1.0.0-checksums.txt" ;;
      # The same, in sha256sum's binary mode: "<hash> *<name>".
      checksums-star) printf '%s\n' "$(cd "$d/release" && echo published-a > app-1.0.0-a.tar.gz && sha256sum app-1.0.0-a.tar.gz | sed 's/  / */')" \
                   "$(cd "$d/release" && echo published-c > app-1.0.0-c.tar.gz && sha256sum app-1.0.0-c.tar.gz | sed 's/  / */')" > "$d/release/app-1.0.0-checksums.txt" ;;
      *) echo "published-$f" > "$d/release/$f" ;;
    esac
  done
  : > "$d/log"; : > "$d/output"
  ( cd "$d" && PATH="$stub:$PATH" GH_STUB_RELEASE="$d/release" GH_STUB_LOG="$d/log" RUNNER_TEMP="$d/tmp" \
      GITHUB_OUTPUT="$d/output" GH_TOKEN=x TAG=v1.0.0 CLOBBER="$clobber" \
      CHECKSUMS_FILE="$d/tmp/app-1.0.0-checksums.txt" ARTIFACTS=artifacts bash -e "$steps/select.sh" ) > "$d/out" 2>&1 \
    || { bad "$c: select failed"; cat "$d/out"; return 0; }
  local dir replace
  dir=$(sed -n 's/^dir=//p' "$d/output"); replace=$(sed -n 's/^replace_checksums=//p' "$d/output")
  ( cd "$d" && PATH="$stub:$PATH" GH_STUB_LOG="$d/log" GH_TOKEN=x TAG=v1.0.0 CLOBBER="$clobber" PUBLISH_DIR="$dir" \
      CHECKSUMS_FILE="$d/tmp/app-1.0.0-checksums.txt" REPLACE_CHECKSUMS="$replace" bash -e "$steps/upload.sh" ) >> "$d/out" 2>&1 \
    || { bad "$c: upload failed"; cat "$d/out"; }
  published="$d/release"; uploaded="$d/log"; sums="$dir/app-1.0.0-checksums.txt"; count=$(sed -n 's/^count=//p' "$d/output")
  local adir; adir=$(sed -n 's/^attest_dir=//p' "$d/output")
  attested=none
  if [ -n "$adir" ]; then attested=$(ls "$adir" | tr '\n' ';'); fi
}
# The subjects of the provenance: only what this run built and uploads.
expect_attest() { # case want
  [ "$attested" = "$2" ] && ok "$1: attests '$attested'" || bad "$1: attests '$attested', want '$2'"
}
uploads() { sed -E 's#^upload [^ ]*/##' "$uploaded" | sort | tr '\n' ';'; }
expect() { # case want-uploads
  local got; got=$(uploads)
  [ "$got" = "$2" ] && ok "$1: uploads '$got'" || { bad "$1: uploads '$got', want '$2'"; cat "$uploaded"; }
}

assets new false
expect new "app-1.0.0-a.tar.gz;app-1.0.0-b.zip;app-1.0.0-checksums.txt;"
expect_attest new "app-1.0.0-a.tar.gz;app-1.0.0-b.zip;app-1.0.0-checksums.txt;"

assets missing-one false app-1.0.0-a.tar.gz checksums
expect missing-one "app-1.0.0-b.zip;app-1.0.0-checksums.txt --clobber;"
want=$(printf '%s\n%s\n%s\n' "$(sha "$published/app-1.0.0-a.tar.gz")" "$(cd "$work/assets/missing-one/artifacts/x" && sha256sum app-1.0.0-b.zip)" "$(sha "$published/app-1.0.0-c.tar.gz")")
[ "$(cat "$sums")" = "$want" ] && ok "missing-one: checksums keep the published lines and add the new archive" \
  || { bad "missing-one: checksums"; cat "$sums"; echo "want:"; echo "$want"; }
expect_attest missing-one "app-1.0.0-b.zip;"

# Binary-mode lines of the published checksums are the same assets.
assets star false app-1.0.0-a.tar.gz checksums-star
expect star "app-1.0.0-b.zip;app-1.0.0-checksums.txt --clobber;"
[ "$(cat "$sums")" = "$want" ] && ok "star: '*name' lines are read as the same asset, no duplicates" \
  || { bad "star: checksums"; cat "$sums"; echo "want:"; echo "$want"; }

assets no-checksum-line false app-1.0.0-a.tar.gz
expect no-checksum-line "app-1.0.0-b.zip;app-1.0.0-checksums.txt;"
grep -qF "$(sha "$published/app-1.0.0-a.tar.gz")" "$sums" && ok "no-checksum-line: a kept asset is hashed as published" \
  || { bad "no-checksum-line: kept asset hashed from the rebuild"; cat "$sums"; }

assets complete false app-1.0.0-a.tar.gz app-1.0.0-b.zip
expect complete "app-1.0.0-checksums.txt;"
expect_attest complete ""

assets replace true app-1.0.0-a.tar.gz checksums
expect replace "app-1.0.0-a.tar.gz --clobber;app-1.0.0-b.zip --clobber;app-1.0.0-checksums.txt --clobber;"
grep -qF "$(sha "$published/app-1.0.0-c.tar.gz")" "$sums" && ok "replace: the line of an asset not rebuilt stays" \
  || { bad "replace: the line of app-1.0.0-c.tar.gz is lost"; cat "$sums"; }
grep -qF "$(cd "$work/assets/replace/artifacts/x" && sha256sum app-1.0.0-a.tar.gz)" "$sums" && ok "replace: a rebuilt asset gets its new line" \
  || { bad "replace: app-1.0.0-a.tar.gz keeps its old line"; cat "$sums"; }
expect_attest replace "app-1.0.0-a.tar.gz;app-1.0.0-b.zip;"

# --- static: permissions, token, interpolation, cache ----------------------------
if python3 - "$root/.github/workflows" <<'EOF'; then
import pathlib, re, sys
d = pathlib.Path(sys.argv[1])
problems = []
def job(text, name):
    m = re.search(rf"^  {re.escape(name)}:\n((?:    .*\n|\n)*)", text, re.M)
    return m.group(1) if m else ""
for wf in sorted(d.glob("*.yml")):
    text = wf.read_text()
    for line in text.splitlines():
        if "steps.pkgs.outputs" in line and not re.fullmatch(r" +[A-Za-z_]+: \$\{\{ steps\.pkgs\.outputs\.list \}\}", line):
            problems.append(f"{wf.name}: the package list is used outside env: {line.strip()}")
    if re.search(r'insteadOf "https://github.com/"|GIT_CONFIG_VALUE_0="https://github.com/"$', text, re.M):
        problems.append(f"{wf.name}: the read token rewrites all of github.com/")
    for line in text.splitlines():
        if "git config --global" in line and ("TOKEN" in line or "x-access-token" in line):
            problems.append(f"{wf.name}: a token is written to the global git config")
top = lambda t: re.search(r"^permissions:\n((?:  .*\n)+)", t, re.M).group(1)
ci = (d / "go-ci.yml").read_text()
if "id-token" in top(ci):
    problems.append("go-ci.yml: id-token: write is workflow-wide")
if "id-token: write" not in job(ci, "lint-and-coverage"):
    problems.append("go-ci.yml: lint-and-coverage has no id-token: write for Codecov")
binr = (d / "go-binary-release.yml").read_text()
if top(binr).strip() != "contents: read":
    problems.append(f"go-binary-release.yml: workflow permissions are {top(binr).strip()!r}")
rel = job(binr, "release-binary")
for p in ("contents: write", "id-token: write", "attestations: write"):
    if p not in rel:
        problems.append(f"go-binary-release.yml: release-binary lacks {p}")
for j in ("prepare-release", "build-binary"):
    if "contents: write" in job(binr, j):
        problems.append(f"go-binary-release.yml: {j} can write")
# Module code runs only in the read-only validate job, after prepare fixed
# the version, the commit and the matrix.
prep = job(binr, "prepare-release")
for cmd in ("go test", "go vet", "go mod", "go build"):
    if cmd in prep:
        problems.append(f"go-binary-release.yml: prepare-release runs {cmd}")
val = job(binr, "validate")
if "permissions:\n      contents: read\n" not in val or "write" in val:
    problems.append("go-binary-release.yml: validate is not read-only")
if "go test" not in val:
    problems.append("go-binary-release.yml: validate does not run the tests")
if "needs: [prepare-release, validate]" not in job(binr, "build-binary") or "      - validate\n" not in rel:
    problems.append("go-binary-release.yml: build or release does not wait for validate")
m = re.search(r"- name: Update release notes \(existing release\)\n        if: (.+)", binr)
if not m or "steps.notes.outputs.used_release_md == 'true'" not in m.group(1):
    problems.append("go-binary-release.yml: fallback notes can overwrite published notes")
for j in ("validate", "build-binary", "release-binary"):
    if "ref: ${{ needs.prepare-release.outputs.commit }}" not in job(binr, j):
        problems.append(f"go-binary-release.yml: {j} does not check out the release commit")
if "github.sha" in rel or "github.sha" in job(binr, "build-binary"):
    problems.append("go-binary-release.yml: build or release uses github.sha instead of the release commit")
if not re.search(r"^      replace-release-assets:\n(?:        .*\n)*?        default: false$", binr, re.M):
    problems.append("go-binary-release.yml: replace-release-assets does not default to false")
if not re.search(r"uses: actions/attest-build-provenance@v\d+$", binr, re.M):
    problems.append("go-binary-release.yml: no build provenance")
for name in ("go-package-release.yml", "go-binary-release.yml"):
    text = (d / name).read_text()
    if re.search(r"^ +cache: true$", text, re.M):
        problems.append(f"{name}: setup-go uses the module cache")
    for m in re.finditer(r"uses: actions/checkout@v\d+\n((?: {8,}.*\n)*)", text):
        if "persist-credentials: false" not in m.group(1):
            problems.append(f"{name}: a checkout keeps credentials")
    if "git push" in text and "PUSH_TOKEN" not in text:
        problems.append(f"{name}: a push without the explicit token")
for p in problems:
    print("FAIL static:", p)
sys.exit(1 if problems else 0)
EOF
  ok "static: permissions, token scope, no interpolated package list, no release cache, credentials only where pushed"
else
  fail=1
fi
exit "$fail"
