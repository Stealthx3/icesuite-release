#!/usr/bin/env bash
# Install test for the Jellyfin channel (P1 gate): publish a plugin zip with publish-jellyfin into a throwaway site,
# serve that site over HTTP, and have a real Jellyfin 12 server (a container) add the channel's manifest as a plugin
# repository, install the plugin from it, restart, and load it.
#
#   tools/test-jellyfin-install.sh <plugin.zip> <version> [guid] [name]
#     version: X.Y.Z-alpha.N or X.Y.Z-beta.N; guid and name default to the sample plugin (samples/jellyfin-hello)
#
# Needs docker (or podman: CONTAINER=podman), curl, jq, python3. JELLYFIN_IMAGE picks the server (default
# jellyfin/jellyfin:12). The server and the site use the host network on 127.0.0.1 (ports 8096 and $SITE_PORT).
set -euo pipefail
[ -n "${E2E_TRACE:-}" ] && set -x
ZIP=$(realpath "$1"); VERSION=$2
GUID=${3:-5a3c0e1d-7b42-4f6e-9d18-2c4b6a8e0f13}; NAME=${4:-IceSuite Hello}
here=$(cd "$(dirname "$0")/.." && pwd)
CONTAINER=${CONTAINER:-docker}; IMAGE=${JELLYFIN_IMAGE:-jellyfin/jellyfin:12}
SITE_PORT=${SITE_PORT:-8099}; J=http://127.0.0.1:8096; BASE=http://127.0.0.1:$SITE_PORT
T=$(mktemp -d); CN=icesuite-jf-test-$$
cleanup() {
  [ -n "${SERVER_PID:-}" ] && kill "$SERVER_PID" 2>/dev/null || true
  if [ -n "${KEEP:-}" ]; then echo "keeping $T and container $CN"; return; fi
  $CONTAINER rm -f "$CN" >/dev/null 2>&1 || true; rm -rf "$T"
}
trap cleanup EXIT
pass() { printf '  ok  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*" >&2; [ -n "${CID:-}" ] && $CONTAINER logs --tail 80 "$CN" >&2 || true; exit 1; }
case "$VERSION" in *-alpha.*) CH=alpha ;; *-beta.*) CH=beta ;; *) fail "version must be X.Y.Z-alpha.N or -beta.N" ;; esac

echo "Publish into a throwaway site"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
SITE=$T/site
python3 - "$here/config.json" "$T/config.json" "$BASE" <<'EOF'
import json, sys
c = json.load(open(sys.argv[1])); c["base_url"] = sys.argv[3] + "/"
json.dump(c, open(sys.argv[2], "w"), indent=2)
EOF
mkdir -p "$T/catalog" "$T/icons" "$T/keys" && cp "$here"/icons/* "$T/icons/" && cp "$here"/keys/* "$T/keys/"
python3 - "$T/catalog/hello.json" "$GUID" "$NAME" <<'EOF'
import json, sys
json.dump({"slug": "hello", "name": sys.argv[3], "summary": "Install test", "homepage": "https://example.invalid/hello",
           "license": "MIT", "icon": "icons/icetube.svg",
           "formats": {"jellyfin": {"guid": sys.argv[2], "category": "General", "target_abi": "12.0.0.0",
                                    "image": "icons/icetube-plugin.png", "owner": "Stealthx3"}}},
          open(sys.argv[1], "w"), indent=2)
EOF
git init -q --bare "$T/remote.git"
git init -q "$T/seed" && git -C "$T/seed" checkout -q -b gh-pages
echo seed > "$T/seed/README.md" && git -C "$T/seed" add -A && git -C "$T/seed" commit -qm seed
git -C "$T/seed" push -q "$T/remote.git" gh-pages
export ICESUITE_REMOTE=$T/remote.git
ice() { python3 "$here/tools/icesuite.py" --config "$T/config.json" --site "$SITE" "$@"; }
ice sync 2>/dev/null
ice publish-jellyfin --app hello --channel "$CH" --version "$VERSION" --commit test --dry-run "$ZIP" 2>"$T/log" \
  || { cat "$T/log"; fail publish-jellyfin; }
# a dry run points sourceUrl at the GitHub pre-release it would have made; serve the zip from the site instead
mkdir -p "$SITE/assets" && cp "$ZIP" "$SITE/assets/"
python3 - "$SITE/jellyfin/$CH/manifest.json" "$BASE/assets/$(basename "$ZIP")" <<'EOF'
import json, sys
m = json.load(open(sys.argv[1]))
for p in m:
    p["versions"][0]["sourceUrl"] = sys.argv[2]
json.dump(m, open(sys.argv[1], "w"), indent=2)
EOF
PV=$(jq -r --arg g "$GUID" '.[] | select(.guid == $g) | .versions[0].version' "$SITE/jellyfin/$CH/manifest.json")
[ -n "$PV" ] && [ "$PV" != null ] && pass "manifest $CH: $NAME $PV"
python3 -m http.server "$SITE_PORT" --bind 127.0.0.1 --directory "$SITE" >"$T/http.log" 2>&1 & SERVER_PID=$!
for _ in $(seq 1 20); do curl -fs "$BASE/jellyfin/$CH/manifest.json" >/dev/null && break; sleep 0.5; done
MANIFEST_URL=$BASE/jellyfin/$CH/manifest.json
curl -fs "$MANIFEST_URL" >/dev/null && pass "site served at $BASE"

echo "Jellyfin server ($IMAGE)"
CID=$($CONTAINER run -d --name "$CN" --network host "$IMAGE")
# up once it reports its version: during start-up migrations the server already answers, without one
up() { for _ in $(seq 1 180); do curl -fs "$J/System/Info/Public" 2>/dev/null | jq -e '.Version | strings' >/dev/null && return 0; sleep 1; done; return 1; }
up || fail "server did not start"
SV=$(curl -fs "$J/System/Info/Public" | jq -r .Version); pass "server $SV is up"
case "$SV" in 12.*) ;; *) fail "expected a Jellyfin 12.x server, got $SV" ;; esac
PW=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
H='MediaBrowser Client="icesuite-release-test", Device="ci", DeviceId="icesuite-release-test", Version="1"'
post() { curl -fs -X POST -H 'Content-Type: application/json' "$@"; }
post "$J/Startup/Configuration" -d '{"UICulture":"en-US","MetadataCountryCode":"US","PreferredMetadataLanguage":"en"}'
curl -fs "$J/Startup/User" >/dev/null
post "$J/Startup/User" -d "{\"Name\":\"ci\",\"Password\":\"$PW\"}"
post "$J/Startup/RemoteAccess" -d '{"EnableRemoteAccess":false,"EnableAutomaticPortMapping":false}' || true
post "$J/Startup/Complete"
AUTH_URL="$J/Users/AuthenticateByName"  # pii-scan: allow (Jellyfin API path, not a home folder)
TOKEN=$(post "$AUTH_URL" -H "Authorization: $H" -d "{\"Username\":\"ci\",\"Pw\":\"$PW\"}" | jq -r .AccessToken)
[ -n "$TOKEN" ] && [ "$TOKEN" != null ] || fail "sign-in"
pass "startup wizard done, signed in"
api() { local p=$1; shift; curl -fs -H "Authorization: $H, Token=\"$TOKEN\"" "$@" "$J$p"; }

echo "Install from the channel"
api /Repositories -X POST -H 'Content-Type: application/json' \
  -d "[{\"Name\":\"IceSuite test ($CH)\",\"Url\":\"$MANIFEST_URL\",\"Enabled\":true}]" || fail "add repository"
api /Repositories | jq -e --arg u "$MANIFEST_URL" 'any(.[]; .Url == $u)' >/dev/null && pass "repository added"
api /Packages | jq -e --arg g "$GUID" --arg v "$PV" \
  'any(.[]; (.guid | ascii_downcase | gsub("-"; "")) == ($g | gsub("-"; "")) and any(.versions[]; .version == $v))' >/dev/null \
  || { api /Packages | jq -c '[.[] | {name, guid, versions: [.versions[].version]}]' >&2; fail "plugin not in the catalog"; }
pass "the server lists $NAME $PV"
ENAME=$(jq -rn --arg n "$NAME" '$n | @uri')
api "/Packages/Installed/$ENAME?assemblyGuid=$GUID&version=$PV&repositoryUrl=$(jq -rn --arg u "$MANIFEST_URL" '$u | @uri')" \
  -X POST || fail "install request"
for _ in $(seq 1 60); do
  grep -q "GET /assets/$(basename "$ZIP")" "$T/http.log" && break; sleep 1
done
grep -q "GET /assets/$(basename "$ZIP")" "$T/http.log" && pass "server downloaded the zip from the channel" || fail "zip never downloaded"
sleep 3
$CONTAINER restart "$CN" >/dev/null && up || fail "restart"
G=${GUID//-/}
for _ in $(seq 1 30); do
  st=$(api /Plugins | jq -r --arg g "$GUID" --arg g2 "$G" '.[] | select(.Id == $g or .Id == $g2) | "\(.Version) \(.Status)"')
  [ -n "$st" ] && break; sleep 1
done
echo "      plugin: ${st:-none}"
[ "$st" = "$PV Active" ] && pass "$NAME $PV installed from the channel and Active" || fail "plugin not active after restart"
echo "Jellyfin channel install test passed"
