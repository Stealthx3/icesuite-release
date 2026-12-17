#!/usr/bin/env bash
# Prints only what failed in a GitHub Actions run: each failed job, its failed steps, and the log lines just before
# each ##[error] (timestamps, echoed commands and group markers stripped). Replaces reading whole job logs.
#
# Usage: tools/ci-log.sh <run-id | --pr N | --branch B> [--context N] [--grep REGEX] [-R owner/repo]
#   --pr N      the failed runs of a pull request's checks
#   --branch B  the newest failed run on a branch
#   --context N lines before each error (default 20); --grep adds lines matching REGEX from anywhere in the log
set -euo pipefail
repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || true)
ctx=20 grep_re= runs=()
while [ $# -gt 0 ]; do
  case $1 in
    -R) repo=$2; shift 2 ;;
    --pr) mapfile -t runs < <(gh pr checks "$2" -R "$repo" 2>/dev/null | awk -F'\t' '$2=="fail"{print $4}' \
            | sed -n 's#.*/runs/\([0-9]*\)/.*#\1#p' | sort -u); shift 2 ;;
    --branch) runs=("$(gh run list -R "$repo" --branch "$2" --status failure --limit 1 --json databaseId --jq '.[0].databaseId')")
              shift 2 ;;
    --context) ctx=$2; shift 2 ;;
    --grep) grep_re=$2; shift 2 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) runs=("$1"); shift ;;
  esac
done
[ -n "$repo" ] || { echo "ci-log: no repository (run inside a checkout or pass -R owner/repo)" >&2; exit 2; }
[ ${#runs[@]} -gt 0 ] && [ -n "${runs[0]}" ] && [ "${runs[0]}" != null ] || { echo "ci-log: no failed run found" >&2; exit 1; }

for run in "${runs[@]}"; do
  gh run view "$run" -R "$repo" --json name,headBranch,conclusion,url \
    --jq '"run \(.name) on \(.headBranch): \(.conclusion // "in progress") \(.url)"'
  gh run view "$run" -R "$repo" --json jobs \
    --jq '.jobs[] | select(.conclusion == "failure") | "\(.databaseId)\t\(.name)\t\([.steps[] | select(.conclusion == "failure") | .name] | join(", "))"' |
  while IFS=$'\t' read -r job name steps; do
    echo "== $name: failed at ${steps:-?}"
    gh api "repos/$repo/actions/jobs/$job/logs" 2>/dev/null | python3 -c '
import re, sys
ctx, pat = int(sys.argv[1]), sys.argv[2]
lines = []
for raw in sys.stdin.read().splitlines():
    line = re.sub(r"^\d{4}-\d\d-\d\dT[\d:.]+Z ?", "", raw)
    if "\x1b[36;1m" in line or line.startswith(("##[group]", "##[endgroup]", "[command]")):
        continue
    lines.append(re.sub(r"\x1b\[[0-9;]*m", "", line))
keep = set()
for i, l in enumerate(lines):
    if l.startswith("##[error]"):
        keep.update(range(max(0, i - ctx), i + 1))
    elif pat and re.search(pat, l):
        keep.add(i)
last = -2
for i in sorted(keep):
    if i != last + 1:
        print("  ...")
    print("  " + lines[i])
    last = i
if not keep:
    print("  (no ##[error] line; the last lines:)")
    print("\n".join("  " + l for l in lines[-ctx:]))
' "$ctx" "$grep_re"
  done
done
