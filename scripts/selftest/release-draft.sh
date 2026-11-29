#!/usr/bin/env bash
# Cases of the "Refuse draft release notes" step of the release workflows, run
# with the exact step script. Both workflows must have the same script, before
# the step that creates the tag.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

for wf in go-package-release go-binary-release; do
  file="$root/.github/workflows/$wf.yml"
  python3 "$root/scripts/selftest/extract-step.py" "$file" "Refuse draft release notes" > "$work/$wf.sh"
  refuse=$(grep -n -- '- name: Refuse draft release notes' "$file" | cut -d: -f1)
  tag=$(grep -n -- '- name: Create and push annotated tag' "$file" | cut -d: -f1)
  [ "$refuse" -lt "$tag" ] || { echo "FAIL $wf refuses drafts after the tag"; exit 1; }
done
cmp "$work/go-package-release.sh" "$work/go-binary-release.sh" || { echo "FAIL the two steps differ"; exit 1; }

fail=0
check() { # name tag want-exit want-message, RELEASE.md on stdin ("-": no file)
  local got=0 out="$work/out"
  rm -rf "$work/repo"; mkdir "$work/repo"
  cat > "$work/repo/RELEASE.md"
  [ "$(cat "$work/repo/RELEASE.md")" != - ] || rm "$work/repo/RELEASE.md"
  git -C "$work/repo" init -q
  git -C "$work/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m v1.3.9
  git -C "$work/repo" tag v1.3.9
  (cd "$work/repo" && TAG=$2 GIT_TAG=$2 bash -e "$work/go-package-release.sh") > "$out" 2>&1 || got=$?
  if [ "$got" = "$3" ] && { [ -z "$4" ] && [ ! -s "$out" ] || grep -qF -- "$4" "$out"; }; then
    echo "ok   $1: exit $got"
  else
    echo "FAIL $1: exit $got, want exit $3 and '$4' in:"; cat "$out"; fail=1
  fi
}
old=$'---\n\n## v1.3.0\n\n- Old.\n\n---\n'

# Released as before: no Status line.
check no-file v1.4.0 0 "" <<< -
check finalized v1.4.0 0 "" <<< $'# Releases\n\n## v1.4.0\n\n**Date:** 2026-10-30\n\n- New.\n\n'"$old"
check no-section v1.4.0 0 "" <<< $'# Releases\n\n'"$old"
check old-formats v1.4.0 0 "" <<< $'## [1.4.0] - 2026\n\n- New, the status is open.\n\n### Status\n\n- **Status:** of a device is read.\n\n'"$old"
check status-in-notes v1.4.0 0 "" <<< $'## v1.4.0\n\n- A line `**Status:** draft` marks a draft.\n\n**Status:** interop runs are green.\n\n'"$old"
check example v1.4.0 0 "" <<< $'## v1.4.0\n\n- New:\n\n```markdown\n## v1.5.0\n\n**Status:** draft\n```\n\n'"$old"
# A patch release of the last version, with the next one under development.
check hotfix v1.3.1 0 "" <<< $'## v1.4.0\n\n**Status:** draft\n\n- New.\n\n---\n\n## v1.3.1\n\n- Fixed.\n\n'"$old"
# Assets of a published version without notes (bump: none).
check rebuild v1.3.9 0 "" <<< $'## v1.4.0\n\n**Status:** draft\n\n- New.\n\n'"$old"

# Refused.
check rebuild-draft v1.3.9 1 'the notes of v1.3.9 have the status "draft"' <<< $'## v1.3.9\n\n**Status:** draft\n\n- New.\n\n'"$old"
msg='the notes of v1.4.0 have the status "draft"'
check draft v1.4.0 1 "$msg" <<< $'# Releases\n\n## v1.4.0\n\n**Status:** draft\n**Date:** 2026-10-30\n\n- New.\n\n'"$old"
check draft-after-date v1.4.0 1 "$msg" <<< $'## v1.4.0\n\n**Date:** 2026-10-30\n**Status:** draft\n\n- New.\n\n'"$old"
check draft-case v1.4.0 1 "$msg" <<< $'## v1.4.0\n\n  **status**: Draft \n\n- New.\n\n'"$old"
check draft-crlf v1.4.0 1 "$msg" <<< $'## v1.4.0\r\n\r\n**Status:** draft\r\n\r\n- New.\r\n\r\n'"$old"
check draft-below-notes v1.4.0 1 "$msg" <<< $'## v1.4.0\n\n- New.\n\n**Status:** draft\n\n'"$old"
check draft-under-dated-heading v1.4.0 1 "$msg" <<< $'## v1.4.0 — 2026-10-30\n\n**Status:** draft\n\n- New.\n\n'"$old"
check draft-under-bracketed-heading v1.4.0 1 "$msg" <<< $'## [1.4.0]\n\n**Status:** draft\n\n- New.\n\n'"$old"
check other-status v1.4.0 1 'have the status "in review"' <<< $'## v1.4.0\n\n**Status:** In review\n\n- New.\n\n'"$old"
check other-bump v1.3.1 1 'there are no notes of v1.3.1, and those of v1.4.0 are a draft' <<< $'## v1.4.0\n\n**Status:** draft\n\n- New.\n\n'"$old"
check draft-below v1.5.0 1 'the notes of v1.4.0, below those of v1.5.0, are a draft' <<< $'## v1.5.0\n\n- Newer.\n\n## v1.4.0\n\n**Status:** draft\n\n- New.\n\n'"$old"
check open-code-block v1.4.0 1 'a code block of RELEASE.md is not closed' <<< $'## v1.5.0\n\n- A\n\n```\n\n## v1.4.0\n\n**Status:** draft\n\n- New.\n\n'"$old"
exit $fail
