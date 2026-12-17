#!/usr/bin/env bash
# Takes flatpak.yml's artifact the way the publisher will: checks SHA256SUMS, unpacks the OSTree repository,
# publishes it with publish-flatpak into a throwaway site signed with a throwaway key (local stand-in for GitHub),
# then installs the app from that site's .flatpakrepo and runs it.
# Usage: tools/test-flatpak-artifact.sh <artifact dir> <app id> <expected output> <arch>...
# Needs: flatpak ostree gnupg git python3, and the app's runtime installable (Flathub remote in the user installation).
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
dir=$(cd "$1" && pwd) id=$2 want=$3; shift 3
arches=("$@"); [ ${#arches[@]} -gt 0 ] || arches=(x86_64)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass() { printf '  ok  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*" >&2; exit 1; }

(cd "$dir" && sha256sum -c --quiet SHA256SUMS) && pass "SHA256SUMS matches flatpak-repo.tar" || fail "checksum"
mkdir "$T/src" && tar -C "$T/src" -xf "$dir/flatpak-repo.tar"
refs=$(ostree refs --repo="$T/src" | sed 's/^[^:]*://')
for a in "${arches[@]}"; do
  grep -qx "app/$id/$a/master" <<<"$refs" && pass "artifact has app/$id/$a/master" || fail "no app/$id/$a/master"
done

export GNUPGHOME=$T/gnupg GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
mkdir -p "$GNUPGHOME" && chmod 700 "$GNUPGHOME"
gpg --batch -q --passphrase '' --quick-gen-key "Icesuite flatpak test" ed25519 sign 1d
FPR=$(gpg --batch --with-colons --list-keys | awk -F: '/^fpr/{print $10; exit}')
gpg --batch --export "$FPR" > "$T/pub.gpg"
export ICESUITE_GPG_KEY=$FPR ICESUITE_PUBLIC_KEY=$T/pub.gpg

SITE=$T/site
python3 - "$here/config.json" "$T/config.json" "$SITE" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["base_url"] = "file://" + sys.argv[3] + "/"
json.dump(c, open(sys.argv[2], "w"), indent=2)
PY
mkdir -p "$T/catalog" && cp -r "$here/icons" "$T/icons"
cat > "$T/catalog/sample.json" <<JSON
{"slug": "sample", "name": "IceSuite Hello", "summary": "Sample app for the release tests",
 "homepage": "https://example.invalid/sample", "license": "MIT", "icon": "icons/icefin-player.svg",
 "formats": {"flatpak": {"app_id": "$id", "needs_flathub": true}}}
JSON
ice() { python3 "$here/tools/icesuite.py" --config "$T/config.json" --catalog "$T/catalog" --site "$SITE" "$@"; }

git init -q --bare "$T/remote.git"
git init -q "$T/seed" && git -C "$T/seed" checkout -q -b gh-pages
echo seed > "$T/seed/README.md" && git -C "$T/seed" add -A && git -C "$T/seed" commit -qm seed
git -C "$T/seed" push -q "$T/remote.git" gh-pages
export ICESUITE_REMOTE=$T/remote.git
ice sync 2>/dev/null

ice publish-flatpak --app sample --src-repo "$T/src" --version 0.1.0 --commit abc1234 2>"$T/log" \
  || { cat "$T/log"; fail publish-flatpak; }
site_refs=$(ostree refs --repo="$SITE/flatpak/repo" | sed 's/^[^:]*://')
for a in "${arches[@]}"; do
  grep -qx "app/$id/$a/master" <<<"$site_refs" && pass "published app/$id/$a/master" || fail "app/$id/$a/master not published"
done
[ -f "$SITE/flatpak/repo/summary.sig" ] && pass "summary signed" || fail "summary not signed"

flatpak remote-add --user --if-not-exists icesuite-flatpak-test "$SITE/flatpak/icesuite-test.flatpakrepo"
flatpak install --user -y --noninteractive icesuite-flatpak-test "$id" >/dev/null || fail "install from the site"
pass "installed $id from the throwaway site (signatures on)"
got=$(flatpak run --user "$id")
[ "$got" = "$want" ] && pass "the installed app runs: $got" || fail "app printed '$got', wanted '$want'"
flatpak uninstall --user -y --noninteractive "$id" >/dev/null
flatpak remote-delete --user icesuite-flatpak-test
echo "flatpak artifact: all passed"
