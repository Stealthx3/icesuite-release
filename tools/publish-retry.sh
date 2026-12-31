#!/usr/bin/env bash
# Syncs the site and publishes with --push; again, up to three times, only when someone else published in between
# (icesuite.py's exit code 75). Any other failure is final: a refused installer or login is refused the next time too.
#
# Usage: tools/publish-retry.sh <publish-command> <arguments…>   (ICESUITE_SITE and ICESUITE_REMOTE as for icesuite.py)
#   RETRY_WAIT: seconds between attempts (default 20)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[ $# -ge 1 ] || { echo "usage: $0 <publish-command> <arguments…>" >&2; exit 2; }
for attempt in 1 2 3; do
  python3 "$here/icesuite.py" sync --force
  rc=0; python3 "$here/icesuite.py" "$@" --push || rc=$?
  [ "$rc" = 75 ] || exit "$rc"
  echo "attempt $attempt: someone else published meanwhile" >&2
  [ "$attempt" = 3 ] || sleep "${RETRY_WAIT:-20}"
done
exit 75
