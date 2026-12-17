#!/usr/bin/env bash
# The publish step of publish-test.yml: publishes what verify-run checked. publish-* read the content from
# artifact.zip itself (--artifact-zip), so what is published is exactly the file whose sha256 they compute, compare
# with GitHub's digest (--expect-digest) and record. Flatpak test builds go on the default branch only, never stable.
#
# Usage: tools/publish-verified.sh [--dry-run] <verify-run's out folder> <GitHub's digest, sha256:…>
#   live:      the environment holds the signing key (GNUPGHOME, ICESUITE_GPG_KEY) and push access; pushes the site.
#   --dry-run: a throwaway key and a local stand-in for the site's remote; images go to a local registry
#              (DRY_RUN_REGISTRY, default localhost:5000). Nothing leaves the machine. Empty
#              arrays with set -u need bash 4.4 or later.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
dry=; [ "${1:-}" = --dry-run ] && { dry=1; shift; }
[ $# -eq 2 ] || { echo "usage: $0 [--dry-run] <verified dir> <sha256:digest>" >&2; exit 2; }
V=$(cd "$1" && pwd) expect=$2
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
field() { python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$V/verified.json" "$1"; }
app=$(field app) fmt=$(field format) commit=$(field commit) version=$(field version) run_url=$(field run_url)

args=(--app "$app" --commit "$commit" --checks-file "$V/checks.json" --artifact-zip "$V/artifact.zip"
      --expect-digest "$expect" --notes "CI run: $run_url")
push=(--push)
if [ -n "$dry" ]; then
  push=()
  export GNUPGHOME=$W/gnupg GIT_AUTHOR_NAME=dry-run GIT_AUTHOR_EMAIL=test@example.invalid
  export GIT_COMMITTER_NAME=dry-run GIT_COMMITTER_EMAIL=test@example.invalid
  mkdir -p "$GNUPGHOME" && chmod 700 "$GNUPGHOME"
  gpg --batch -q --passphrase '' --quick-gen-key "IceSuite publisher dry run" ed25519 sign 1d
  fpr=$(gpg --batch --with-colons --list-keys | awk -F: '/^fpr/{print $10; exit}')
  gpg --batch --export "$fpr" > "$W/pub.gpg"
  export ICESUITE_GPG_KEY=$fpr ICESUITE_PUBLIC_KEY=$W/pub.gpg
  python3 - "$here/config.json" "$W/config.json" "$W/site" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["base_url"] = "file://" + sys.argv[3] + "/"
json.dump(c, open(sys.argv[2], "w"), indent=2)
PY
  # CATALOG_DIR: tests only (the end-to-end test's own catalog); the live run always uses this repository's
  ln -s "${CATALOG_DIR:-$here/catalog}" "$W/catalog" && ln -s "$here/icons" "$W/icons"
  git init -q --bare "$W/remote.git"
  git init -q "$W/seed" && git -C "$W/seed" checkout -q -b gh-pages
  echo seed > "$W/seed/README.md" && git -C "$W/seed" add -A && git -C "$W/seed" commit -qm seed
  git -C "$W/seed" push -q "$W/remote.git" gh-pages
  export ICESUITE_REMOTE=$W/remote.git ICESUITE_SITE=$W/site
  ice() { python3 "$here/tools/icesuite.py" --config "$W/config.json" "$@"; }
else
  ice() { python3 "$here/tools/icesuite.py" "$@"; }
fi
ice sync
case $fmt in
  flatpak)
    branch=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['flatpak']['default_branch'])" "$here/config.json")
    ice publish-flatpak "${args[@]}" "${push[@]}" --branch "$branch" --version "$version" ;;
  image)
    # a dry run pushes to a local registry (DRY_RUN_REGISTRY, default localhost:5000) the caller has started
    reg=(); [ -n "$dry" ] && reg=(--registry-override "${DRY_RUN_REGISTRY:-localhost:5000}")
    ice publish-image "${args[@]}" "${push[@]}" "${reg[@]}" --version "$version" ;;
  *) echo "publish-verified: format $fmt is not wired yet" >&2; exit 1 ;;
esac
ice check
if [ -n "$dry" ]; then
  python3 - "$W/site/meta/builds.json" "$app" "$fmt" "$expect" <<'PY'
import json, sys
b, app, fmt, digest = json.load(open(sys.argv[1])), *sys.argv[2:]
recs = b[app]
key = fmt if fmt in recs else next(k for k in recs if k.startswith(fmt + "@"))
e = recs[key]
assert e["artifact_digest"] == digest and e["checks"], e
print(f"dry run: {app} {fmt} {e['version']} would be published, digest {digest}, {len(e['checks'])} green checks")
PY
fi
