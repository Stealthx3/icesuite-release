#!/usr/bin/env bash
# End-to-end test of tools/icesuite.py with throwaway keys, a local bare "GitHub" remote and file:// URLs.
# Needs: flatpak ostree apt-utils dpkg-dev gnupg git python3 fdroidserver; for the Android part also aapt,
# zipalign, apksigner and an android.jar (Debian/Ubuntu: aapt zipalign apksigner android-sdk-platform-23).
set -euo pipefail
[ -n "${E2E_TRACE:-}" ] && set -x
here=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
[ -n "${E2E_KEEP:-}" ] && echo "keeping $T" || trap 'rm -rf "$T"' EXIT
pass() { printf '  ok  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*" >&2; exit 1; }

# HOME moves to the temp folder (flatpak --user, apt, gpg stay isolated); keep pip --user installs such as fdroidserver
export PYTHONUSERBASE=${PYTHONUSERBASE:-$(python3 -m site --user-base)} PATH=$PATH:$(python3 -m site --user-base)/bin
export GNUPGHOME=$T/gnupg HOME=$T/home GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
mkdir -p "$GNUPGHOME" "$HOME" && chmod 700 "$GNUPGHOME"
gpg --batch -q --passphrase '' --quick-gen-key "Icesuite e2e test" ed25519 sign 1d
FPR=$(gpg --batch --with-colons --list-keys | awk -F: '/^fpr/{print $10; exit}')
gpg --batch --export "$FPR" > "$T/pub.gpg"
export ICESUITE_GPG_KEY=$FPR ICESUITE_PUBLIC_KEY=$T/pub.gpg

# config and catalog: the real ones, pointed at temp locations
SITE=$T/site
python3 - "$here/config.json" "$T/config.json" "$SITE" <<'EOF'
import json, sys
c = json.load(open(sys.argv[1]))
c["base_url"] = "file://" + sys.argv[3] + "/"
c["fdroid"]["keep_versions"] = 2
json.dump(c, open(sys.argv[2], "w"), indent=2)
EOF
mkdir -p "$T/catalog" "$T/icons" "$T/keys"
cp "$here"/icons/* "$T/icons/"
cat > "$T/catalog/hello.json" <<'EOF'
{"slug": "hello", "name": "Hello Test", "summary": "End-to-end test app", "homepage": "https://example.invalid/hello",
 "license": "MIT", "icon": "icons/icefin-player.svg",
 "formats": {"flatpak": {"app_id": "io.example.Hello", "needs_flathub": false}, "deb": {"package": "hello-test"},
             "android": {"package": "io.example.hello"}, "windows": {},
             "jellyfin": {"guid": "11111111-2222-4333-8444-555555555555", "category": "Channels", "target_abi": "12.0.0.0",
                          "image": "icons/icetube-plugin.png", "owner": "Stealthx3"},
             "image": {"images": ["ghcr.io/example/hello"]}},
 "notes": ["A <b>note</b> from the catalog."]}
EOF
ice() { python3 "$here/tools/icesuite.py" --config "$T/config.json" --site "$SITE" "$@"; }

# a local stand-in for GitHub with an empty gh-pages branch
git init -q --bare "$T/remote.git"
git init -q "$T/seed" && git -C "$T/seed" checkout -q -b gh-pages
echo seed > "$T/seed/README.md" && git -C "$T/seed" add -A && git -C "$T/seed" commit -qm seed
git -C "$T/seed" push -q "$T/remote.git" gh-pages
export ICESUITE_REMOTE=$T/remote.git
ice sync 2>/dev/null && [ -f "$SITE/README.md" ] && pass "sync clones the Pages branch"

echo "Flatpak"
mkdir -p "$T/fp"
# a minimal app directory by hand: build-init would need the SDK installed
mkdir -p "$T/fp/app/files/bin" "$T/fp/app/export"
printf '#!/bin/sh\necho hello\n' > "$T/fp/app/files/bin/hello" && chmod +x "$T/fp/app/files/bin/hello"
printf '[Application]\nname=io.example.Hello\nruntime=org.freedesktop.Platform/x86_64/24.08\nsdk=org.freedesktop.Sdk/x86_64/24.08\ncommand=hello\n' > "$T/fp/app/metadata"
flatpak build-export "$T/fp/src" "$T/fp/app" master >/dev/null 2>&1
ice publish-flatpak --app hello --src-repo "$T/fp/src" --version 1.0.0 --commit abc1234 2>"$T/log" || { cat "$T/log"; fail publish-flatpak; }
ostree refs --repo="$SITE/flatpak/repo" | grep -qx 'app/io.example.Hello/x86_64/master' && pass "app ref committed"
[ -f "$SITE/flatpak/repo/summary.sig" ] && pass "summary signed"
flatpak remote-add --user --if-not-exists e2e "$SITE/flatpak/icesuite-test.flatpakrepo"
flatpak remote-ls --user e2e --columns=application | grep -qx io.example.Hello \
  && pass ".flatpakrepo (embedded key) lists the app with signatures on"
grep -q '^Name=io.example.Hello$' "$SITE/flatpak/io.example.Hello.flatpakref" && pass ".flatpakref written"

echo "APT"
mkdeb() {  # name version arch
  local d=$T/deb/$1-$2-$3; mkdir -p "$d/DEBIAN" "$d/usr/share/doc/$1"
  printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: t <t@example.invalid>\nDescription: test\n' "$1" "$2" "$3" > "$d/DEBIAN/control"
  echo "$2" > "$d/usr/share/doc/$1/version"
  dpkg-deb --build --root-owner-group "$d" "$T/deb/$1_$2_$3.deb" >/dev/null
}
for v in 1.0 1.1 1.2; do mkdeb hello-test "$v" amd64; done
mkdeb hello-test-data 1.2 all
ice publish-deb --app hello --commit abc1234 "$T"/deb/hello-test_1.0_amd64.deb 2>/dev/null
ice publish-deb --app hello --commit abc1234 "$T"/deb/hello-test_1.1_amd64.deb 2>/dev/null
ice publish-deb --app hello --commit def5678 "$T"/deb/hello-test_1.2_amd64.deb "$T"/deb/hello-test-data_1.2_all.deb 2>/dev/null
ls "$SITE"/apt/pool/main/hello/ | tr '\n' ' ' | grep -q 'hello-test_1.1_amd64.deb hello-test_1.2_amd64.deb' \
  && ! ls "$SITE"/apt/pool/main/hello/hello-test_1.0_amd64.deb 2>/dev/null && pass "keeps the newest 2 versions"
P=$SITE/apt/dists/test/main/binary-arm64/Packages
grep -q '^Package: hello-test-data$' "$P" && ! grep -q '^Package: hello-test$' "$P" && pass "arch:all in arm64, amd64-only package not"
gpgv --keyring "$T/pub.gpg" "$SITE/apt/dists/test/InRelease" 2>/dev/null && pass "InRelease verifies"
gpgv --keyring "$T/pub.gpg" "$SITE/apt/dists/test/Release.gpg" "$SITE/apt/dists/test/Release" 2>/dev/null && pass "Release.gpg verifies"
# a real apt client against the repository, isolated from the system
A=$T/aptroot; mkdir -p "$A"/etc/apt/{sources.list.d,preferences.d,apt.conf.d} "$A"/var/lib/apt/lists/partial "$A"/var/cache/apt/archives/partial "$A"/var/lib/dpkg
touch "$A/var/lib/dpkg/status"
echo "deb [signed-by=$T/pub.gpg] file://$SITE/apt test main" > "$A/etc/apt/sources.list"
APT=(-o Dir="$A" -o Dir::State::status="$A/var/lib/dpkg/status" -o APT::Architecture=amd64 -o Debug::NoLocking=1)
apt-get "${APT[@]}" update -qq 2>&1 | grep -iE 'err|warn' && fail "apt-get update"
[ "$(apt-cache "${APT[@]}" policy hello-test | awk '/Candidate/{print $2}')" = 1.2 ] && pass "apt-get update + candidate 1.2"

echo "Flatpak default branch and end of life"
REF=$SITE/flatpak/io.example.Hello.flatpakref M=app/io.example.Hello/x86_64/master S=app/io.example.Hello/x86_64/stable
flatpak build-export "$T/fp/src" "$T/fp/app" stable >/dev/null 2>&1
ice publish-flatpak --app hello --src-repo "$T/fp/src" --branch stable --version 1.1.0 --commit abc1234 2>"$T/log" \
  || { cat "$T/log"; fail "publish on stable"; }
grep -qx 'Branch=master' "$REF" && grep -qx 'Branch=stable' "$SITE/flatpak/io.example.Hello-stable.flatpakref" \
  && pass "before retirement the default .flatpakref installs master; stable has its own" || fail "flatpakrefs before retirement"
# retire master the way the channel did on 30 Dec: an end-of-life commit that rebases master's users to stable
ostree commit --repo="$SITE/flatpak/repo" --branch="$M" --tree=ref="$M" -s "retire master" \
  --add-metadata-string=ostree.endoflife="Moved to the stable channel" --add-metadata-string=ostree.endoflife-rebase="$S" \
  --gpg-sign="$FPR" --gpg-homedir="$GNUPGHOME" >/dev/null
# publishing ANOTHER app rewrites every .flatpakref: hello's default must stay on stable
cat > "$T/catalog/other.json" <<'EOF5'
{"slug": "other", "name": "Other Test", "summary": "A second app", "homepage": "https://example.invalid/other",
 "formats": {"deb": {"package": "other-test"}}}
EOF5
mkdeb other-test 1.0 amd64
ice publish-deb --app other --commit abc1234 "$T"/deb/other-test_1.0_amd64.deb 2>"$T/log" || { cat "$T/log"; fail "publish other app"; }
grep -qx 'Branch=stable' "$REF" && grep -qx 'Title=Hello Test (stable)' "$REF" \
  && pass "publishing another app keeps hello's default .flatpakref on stable (derived from the end-of-life rebase)" \
  || { cat "$REF"; fail "default .flatpakref went back to master"; }
python3 -c "import json; e=json.load(open('$SITE/meta/builds.json'))['hello']['flatpak']['endoflife']; assert e['rebase']=='$S', e" \
  && pass "the end of life is recorded in meta/builds.json (kept for publishes without ostree)" || fail "endoflife not recorded"
grep -q 'Flatpak test builds (<code>master</code>)' "$SITE/index.html" && grep -q 'retired' "$SITE/index.html" \
  && grep -q 'Installs of the retired test builds move here' "$SITE/index.html" && ! grep -q 'Flatpak (Linux)' "$SITE/index.html" \
  && pass "the page shows master as retired, with no install command" || fail "page still offers the retired master"
ice check 2>/dev/null | grep -E '^hello +flatpak ' | grep -q 'retired (end of life, moved to stable)' \
  && ice check 2>/dev/null | grep -q 'hello .*default .flatpakref installs branch stable' \
  && pass "check lists master as retired and the default branch as stable" || { ice check; fail "check output"; }
if ice publish-flatpak --app hello --src-repo "$T/fp/src" --branch master --version 1.0.9 2>"$T/log"; then
  fail "published onto a retired branch"
else grep -q 'is end-of-life in the channel' "$T/log" && pass "publishing onto the retired master is refused" \
  || { cat "$T/log"; fail "wrong refusal"; }; fi
# an old app ID whose people went to master, before master itself moved on to stable: two renames in a row, after which
# Flatpak leaves the data folder behind. The live channel had this for IceFin Player's first app ID
O=app/io.example.OldHello/x86_64/master
mkdir -p "$T/fp/old/files/bin" "$T/fp/old/export" && cp "$T/fp/app/files/bin/hello" "$T/fp/old/files/bin/"
sed 's/^name=.*/name=io.example.OldHello/' "$T/fp/app/metadata" > "$T/fp/old/metadata"
flatpak build-export "$T/fp/src" "$T/fp/old" master >/dev/null 2>&1
flatpak build-commit-from --src-repo="$T/fp/src" --gpg-sign="$FPR" --no-update-summary "$SITE/flatpak/repo" "$O" >/dev/null
send() { # send REF: points the old ID there by hand, as it was done before move-flatpak
  ostree commit --repo="$SITE/flatpak/repo" --branch="$O" --tree=ref="$O" -s moved --keep-metadata=xa.metadata \
    --add-metadata-string=ostree.endoflife-rebase="$1" --gpg-sign="$FPR" --gpg-homedir="$GNUPGHOME" >/dev/null; }
no() { # no WHAT TEXT COMMAND…: must fail, saying TEXT
  local what=$1 text=$2; shift 2
  if "$@" >/dev/null 2>"$T/log"; then fail "$what: accepted"; fi
  grep -qF -- "$text" "$T/log" && pass "refused: $what" || { cat "$T/log"; fail "$what: wrong refusal"; }; }
mkdir -p "$T/noostree" && ln -sf "$(command -v git)" "$T/noostree/git"
ice check >/dev/null 2>&1 && pass "a single rename passes check" || fail "check refused a single rename"
send "$M"
twice="$O sends people to $M, which sends them on to $S"
no "check, two renames in a row" "$twice" ice check
no "push, two renames in a row" "$twice" ice push
no "a machine without ostree sees it too (the site is also pushed from one)" "$twice" env PATH="$T/noostree" \
  "$(command -v python3)" "$here/tools/icesuite.py" --config "$T/config.json" --site "$SITE" check
live_s=$(ostree rev-parse --repo="$SITE/flatpak/repo" "$S")
no "publish-flatpak onto such a site" "$twice" ice publish-flatpak --app hello --src-repo "$T/fp/src" --branch stable --version 1.1.1 --unretire
[ "$(ostree rev-parse --repo="$SITE/flatpak/repo" "$S")" = "$live_s" ] && pass "and the refused build isn't left in the site's copy" || fail "a refused build stayed behind"
send app/io.example.Gone/x86_64/master
no "a rename to a ref that isn't there" "$O sends people to app/io.example.Gone/x86_64/master, which isn't in the repository" ice check
send "$M"
mv_() { ice move-flatpak --app hello --from "$O" --to "$1"; }
no "move-flatpak to a ref that is moved on itself" "$M is moved on itself, to $S" mv_ "$M"
no "move-flatpak to a ref that isn't there" "isn't in the site's repository" mv_ app/io.example.Hello/x86_64/beta
no "move-flatpak to another app" "must be a ref of io.example.Hello" ice move-flatpak --app hello --from "$S" --to "$O"
A=app/io.example.Hello/aarch64/stable B=app/io.example.Hello/x86_64/beta
for r in "$A" "$B"; do ostree refs --repo="$SITE/flatpak/repo" --create="$r" "$S"; done
no "move-flatpak to another architecture" "for the same architecture" mv_ "$A"
ostree refs --repo="$SITE/flatpak/repo" --delete "$A"
ice move-flatpak --app hello --from "$B" --to "$S" 2>"$T/log" && grep -qF "still to correct before a push: $twice" "$T/log" \
  && pass "with two refs to correct, either can go first; the other is named" || { cat "$T/log"; fail "move-flatpak beside another bad ref"; }
no "the push until the other is corrected too" "$twice" ice push
ostree refs --repo="$SITE/flatpak/repo" --delete "$B"
objects() { (cd "$SITE/flatpak/repo/objects" && find . -type f | sort); }
was=$(ostree rev-parse --repo="$SITE/flatpak/repo" "$O"); objects > "$T/objects.before"
ice move-flatpak --app hello --from "$O" --to "$S" --reason "Hello has a new app ID" 2>"$T/log" || { cat "$T/log"; fail move-flatpak; }
ice check >/dev/null 2>"$T/log" && pass "move-flatpak points the old ID straight at stable, and check passes" || { cat "$T/log"; fail "check after move-flatpak"; }
meta() { ostree show --repo="$SITE/flatpak/repo" --print-metadata-key="$1" "$2"; }
[ "$(ostree rev-parse --repo="$SITE/flatpak/repo" "$O^")" = "$was" ] && [ -z "$(comm -23 "$T/objects.before" <(objects))" ] \
  && pass "as one new commit on top of the last; nothing is deleted" || fail "move-flatpak dropped something"
[ "$(ostree ls --repo="$SITE/flatpak/repo" -RC "$O")" = "$(ostree ls --repo="$SITE/flatpak/repo" -RC "$was")" ] \
  && [ "$(meta xa.metadata "$O")" = "$(meta xa.metadata "$was")" ] && meta ostree.ref-binding "$O" | grep -qF "$O" \
  && meta ostree.endoflife "$O" | grep -q "new app ID" && pass "with the same files and app metadata, and the reason" || fail "move-flatpak changed the build"
ostree init --repo="$T/sig" --mode=archive && ostree remote add --repo="$T/sig" --gpg-import="$T/pub.gpg" site "file://$SITE/flatpak/repo" >/dev/null
ostree pull --repo="$T/sig" --commit-metadata-only site "$O" >/dev/null 2>"$T/log" && pass "signed with the channel's key" || { cat "$T/log"; fail "not signed"; }
flatpak remote-ls --user --all e2e --columns=application | grep -qx io.example.OldHello && pass "a client still reads the signed summary" || fail "summary after move-flatpak"
for r in "$M" "$S" "$O"; do
  python3 -c "import sys; sys.path.insert(0, '$here/tools'); import icesuite; from pathlib import Path
print(icesuite.flatpak_rebases(Path('$SITE/flatpak/repo'))['$r'] or '')" > "$T/rebase"
  [ "$(cat "$T/rebase")" = "$(meta ostree.endoflife-rebase "$r" 2>/dev/null | tr -d "'")" ] || fail "$r: the tool reads another rebase than ostree"
done; pass "the tool reads every rebase as ostree does"
# moving a ref that others still point at would make two renames in a row
ostree refs --repo="$SITE/flatpak/repo" --create="$B" "$S"
no "move-flatpak of a ref that others point at" "$M, $O still sends people to $S" ice move-flatpak --app hello --from "$S" --to "$B"
[ "$(ostree rev-parse --repo="$SITE/flatpak/repo" "$S")" = "$live_s" ] && pass "before anything is written" || fail "the refused move left a commit"
ostree refs --repo="$SITE/flatpak/repo" --delete "$B"
# the catalog field wins over the derivation, and --unretire brings master back on purpose
ice publish-flatpak --app hello --src-repo "$T/fp/src" --branch master --version 1.0.9 --unretire 2>"$T/log" \
  || { cat "$T/log"; fail "--unretire"; }
grep -qx 'Branch=master' "$REF" && ! python3 -c "import json,sys; sys.exit('endoflife' not in json.load(open('$SITE/meta/builds.json'))['hello']['flatpak'])" \
  && pass "--unretire publishes master again and clears its end of life" || fail "unretire"
python3 -c "import json,sys; p=sys.argv[1]; c=json.load(open(p)); c['formats']['flatpak']['default_branch']='stable'; json.dump(c, open(p,'w'))" "$T/catalog/hello.json"
ice build-site 2>/dev/null
grep -qx 'Branch=stable' "$REF" && pass "formats.flatpak.default_branch picks the default .flatpakref's branch" || fail "catalog default_branch"
python3 -c "import json,sys; p=sys.argv[1]; c=json.load(open(p)); del c['formats']['flatpak']['default_branch']; json.dump(c, open(p,'w'))" "$T/catalog/hello.json"
ice build-site 2>/dev/null

echo "Android"
if command -v aapt >/dev/null && command -v apksigner >/dev/null && ls /usr/lib/android-sdk/platforms/*/android.jar >/dev/null 2>&1; then
  JAR=$(ls /usr/lib/android-sdk/platforms/*/android.jar | head -n1)
  keytool -genkeypair -keystore "$T/apk.p12" -storetype PKCS12 -alias a -keyalg RSA -keysize 2048 -validity 100 \
    -dname CN=app -storepass apkpass >/dev/null 2>&1
  mkapk() {  # versionCode versionName
    local d=$T/apk/$1; mkdir -p "$d"
    cat > "$d/AndroidManifest.xml" <<EOF
<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="io.example.hello"
  android:versionCode="$1" android:versionName="$2"><uses-sdk android:minSdkVersion="21" android:targetSdkVersion="23"/>
  <application android:label="Hello"/></manifest>
EOF
    aapt package -f -M "$d/AndroidManifest.xml" -I "$JAR" -F "$d/u.apk" >/dev/null
    zipalign -f 4 "$d/u.apk" "$d/a.apk"
    apksigner sign --ks "$T/apk.p12" --ks-pass pass:apkpass --out "$T/hello-$2.apk" "$d/a.apk"
  }
  for i in 1 2 3; do mkapk "$i" "1.$i"; done
  ice fdroid-keygen --dir "$T/fdkey" 2>/dev/null
  . "$T/fdkey/env"
  for i in 1 2 3; do ice publish-apk --app hello --commit abc1234 "$T/hello-1.$i.apk" 2>"$T/log-apk$i" || { cat "$T/log-apk$i"; fail publish-apk; }; done
  [ -f "$SITE/fdroid/repo/index-v1.jar" ] && [ -f "$SITE/fdroid/repo/entry.jar" ] && pass "signed F-Droid index"
  [ "$(ls "$SITE"/fdroid/repo/*.apk | wc -l)" = 2 ] && pass "keeps the newest 2 APKs"
  python3 -c "import json,sys; b=json.load(open('$SITE/meta/builds.json'))['hello']['android']; assert b['version']=='1.3' and b['version_code']==3, b" \
    && pass "page shows versionName 1.3"
  grep -q 'fingerprint=[0-9A-F]\{64\}' "$SITE/index.html" && pass "repo link carries the fingerprint"
else
  echo "  --  skipped: aapt, apksigner or android.jar missing"
fi

echo "Windows"
head -c 4096 /dev/urandom > "$T/Hello-Setup.exe"
ice publish-windows --app hello --version "1.0.0+abc1234" --commit abc1234 --dry-run "$T/Hello-Setup.exe" 2>/dev/null
python3 -c "import json; f=json.load(open('$SITE/windows/hello.json'))['releases'][0]['installers'][0]; assert f['url'].endswith('/hello-v1.0.0-abc1234/Hello-Setup.exe'), f" \
  && pass "feed points at the release asset" || fail "windows feed url"
head -c 2048 /dev/urandom > "$T/Hello-Setup-arm64.exe"
for v in 1.0.1 1.0.2 1.0.3; do
  ice publish-windows --app hello --version "$v" --commit def5678 --dry-run "$T/Hello-Setup.exe" "$T/Hello-Setup-arm64.exe" 2>/dev/null \
    || fail "publish-windows $v"
done
python3 - "$SITE/windows/hello.json" <<'EOF2' && pass "feed v1: newest 3 releases first, arch, SHA-256, size, notes, manager version" || fail "windows feed v1"
import json, sys
f = json.load(open(sys.argv[1]))
assert f["feedVersion"] == 1 and f["app"] == "hello" and f["channel"] == "test", f
assert [r["version"] for r in f["releases"]] == ["1.0.3", "1.0.2", "1.0.1"], f["releases"]
r = f["releases"][0]
assert r["minManagerVersion"] == "1.0.0" and r["signed"] is False and r["notesUrl"] == r["releaseUrl"], r
assert [i["arch"] for i in r["installers"]] == ["x64", "arm64"], r["installers"]
assert all(len(i["sha256"]) == 64 and i["size"] > 0 and i["type"] == "exe" for i in r["installers"]), r
EOF2
if ice publish-windows --app hello --version banana --dry-run "$T/Hello-Setup.exe" 2>/dev/null; then
  fail "a version the v1 schema refuses was published"
else pass "a feed that would not match the v1 schema is refused"; fi
if command -v check-jsonschema >/dev/null; then
  check-jsonschema -q --schemafile "$here/schemas/windows-feed-v1.schema.json" "$SITE/windows/hello.json" \
    && pass "feed validates against the v1 schema (check-jsonschema)" || fail "check-jsonschema"
else echo "  --  skipped: check-jsonschema not installed"; fi

echo "Windows feed: the manager's fields and windows/index.json"
cat > "$T/installer.json" <<EOF6
{"installer": {"name": "Hello-Setup.exe", "sha256": "$(sha256sum "$T/Hello-Setup.exe" | cut -d' ' -f1)", "version": "1.0.4", "product": "Hello Test"},
 "silentArgs": ["/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART"],
 "scopes": {"user": ["/CURRENTUSER"], "machine": ["/ALLUSERS"]}, "identity": {"uninstallKey": "IceSuite.hello_is1"}}
EOF6
head -c 1024 /dev/urandom > "$T/Hello.msi"
ice publish-windows --app hello --version 1.0.4 --commit def5678 --installer-meta "$T/installer.json" --dry-run \
  "$T/Hello-Setup.exe" "$T/Hello.msi" 2>"$T/log" || { cat "$T/log"; fail "publish-windows --installer-meta"; }
python3 - "$SITE/windows/hello.json" <<'EOF2' && pass "feed: silentArgs, scopes and identity on the .exe, none of them on the .msi beside it" || fail "installer fields"
import json, sys
exe, msi = json.load(open(sys.argv[1]))["releases"][0]["installers"]
assert exe["silentArgs"] == ["/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART"], exe
assert exe["scopes"] == {"user": ["/CURRENTUSER"], "machine": ["/ALLUSERS"]} and exe["identity"] == {"uninstallKey": "IceSuite.hello_is1"}, exe
assert msi["type"] == "msi" and not {"silentArgs", "scopes", "identity"} & set(msi), msi
EOF2
# one refusal of each kind, when the feed is made; a refused publish leaves the feed as it was
before=$(sha256sum "$SITE/windows/hello.json")
badmeta() {  # badmeta "<what>" "<expected message part>" FILE PYTHON-EDIT
  python3 -c "import json,sys; m=json.load(open(sys.argv[1])); m['installer'] = {'name': 'x', 'sha256': sys.argv[4], 'version': '1.0.5', 'product': 'Hello Test'}; exec(sys.argv[3]); json.dump(m, open(sys.argv[2],'w'))" "$T/installer.json" "$T/bad-installer.json" "$4" "$(sha256sum "$3" | cut -d' ' -f1)"
  if ice publish-windows --app hello --version 1.0.5 --installer-meta "$T/bad-installer.json" --dry-run "$3" 2>"$T/log"; then fail "published: $1"; fi
  grep -qF -- "$2" "$T/log" && [ "$(sha256sum "$SITE/windows/hello.json")" = "$before" ] && pass "refused: $1" || { cat "$T/log"; fail "refused $1 for the wrong reason"; }
}
X=$T/Hello-Setup.exe PC="m['identity'] = {'productCode': '{3F2504E0-4F89-41D3-9A0C-0305E82C3301}'}"
badmeta "a proof made on another installer" "was proven on" "$X" "m['installer']['sha256'] = 'a' * 64"
badmeta "a proof made on another version" "was proven on version '1.0.4', not '1.0.5'" "$X" "m['installer']['version'] = '1.0.4'"
badmeta "another app's uninstall key" "hello's is 'IceSuite.hello_is1'" "$X" "m['identity']['uninstallKey'] = 'IceSuite.other_is1'"
badmeta "an installer that calls itself something else" "calls itself 'Hello'" "$X" "m['installer']['product'] = 'Hello'"
badmeta "an .exe without silentArgs" "needs silentArgs" "$X" "del m['silentArgs']"
badmeta "a scope without its switch" "scopes.user: needs at least 1 item(s)" "$X" "m['scopes']['user'] = []"
badmeta "installer fields without a proof" "expected a JSON object with installer" "$X" "del m['installer']"
badmeta "a switch that isn't on the list" "silentArgs[3]: must be one of" "$X" "m['silentArgs'].append('/FORCECLOSEAPPLICATIONS')"
badmeta "a switch that takes a value" "silentArgs[3]: must be one of" "$X" "m['silentArgs'].append('/DIR=C:/x')"
badmeta "another spelling" "silentArgs[0]: must be one of" "$X" "m['silentArgs'][0] = '/verysilent'"
badmeta "a repeated switch" "silentArgs: repeats an item" "$X" "m['silentArgs'].append('/VERYSILENT')"
badmeta "/ALLUSERS for the user scope" "scopes.user[0]: must be one of" "$X" "m['scopes']['user'] = ['/ALLUSERS']"
badmeta "/CURRENTUSER for the machine scope" "scopes.machine[0]: must be one of" "$X" "m['scopes']['machine'] = ['/CURRENTUSER']"
badmeta "silentArgs on an .msi" 'must not match {"required": ["silentArgs"]}' "$T/Hello.msi" "$PC; m['scopes'] = {'user': []}"
badmeta "scope switches on an .msi" "scopes.user: at most 0 item(s)" "$T/Hello.msi" "$PC; del m['silentArgs']"
if ice publish-windows --app hello --version 1.0.5 --publisher-subject "CN=Example" --dry-run "$T/Hello-Setup.exe" 2>/dev/null; then
  fail "a publisher for unsigned installers was written"; else pass "publisher needs --signed"; fi
sed -i 's/"version": "1.0.4"/"version": "1.0.5"/' "$T/installer.json"
ice publish-windows --app hello --version 1.0.5 --signed --publisher-subject "CN=Example Signer" --installer-meta "$T/installer.json" \
  --dry-run "$T/Hello-Setup.exe" 2>/dev/null && python3 -c "import json; f=json.load(open('$SITE/windows/hello.json')); assert f['publisher']=={'subject':'CN=Example Signer'} and f['releases'][0]['signed'] is True, f" \
  && pass "a signed release records the publisher" || fail "publisher"
if ice publish-windows --app hello --version 1.0.6 --signed --dry-run "$T/Hello-Setup.exe" 2>/dev/null; then
  fail "a signed release without its publisher was published"; else pass "--signed needs the publisher's subject"; fi
cp "$SITE/windows/hello.json" "$T/hello.keep"
pub() { python3 -c "import json; f=json.load(open('$SITE/windows/hello.json')); print((f.get('publisher') or {}).get('subject'), *[r['version'] + ('+s' if r['signed'] else '') for r in f['releases']])"; }
ice publish-windows --app hello --version 1.0.6 --dry-run "$T/Hello-Setup.exe" 2>/dev/null
[ "$(pub)" = "CN=Example Signer 1.0.6 1.0.5+s 1.0.4" ] && pass "an unsigned release keeps the publisher of the signed one still listed" || { pub; fail "publisher lost"; }
ice publish-windows --app hello --version 1.0.7 --signed --publisher-subject "CN=New Signer" --dry-run "$T/Hello-Setup.exe" 2>/dev/null
[ "$(pub)" = "CN=New Signer 1.0.7+s 1.0.6 1.0.4" ] && pass "a new certificate drops the releases the old one signed" || { pub; fail "certificate change"; }
for v in 1.0.8 1.0.9 1.0.10; do ice publish-windows --app hello --version $v --dry-run "$T/Hello-Setup.exe" 2>/dev/null; done
[ "$(pub)" = "None 1.0.10 1.0.9 1.0.8" ] && pass "the publisher goes with the last signed release" || { pub; fail "stale publisher"; }
cp "$T/hello.keep" "$SITE/windows/hello.json"; ice build-site 2>/dev/null
python3 - "$SITE/windows/index.json" "$SITE/windows/hello.json" <<'EOF2' && pass "windows/index.json: regenerated from the feeds, newest version, relative feed and icon" || fail "index.json"
import json, sys
idx, feed = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
assert idx["indexVersion"] == 1 and idx["channel"] == "test" and idx["updated"] == feed["updated"], idx
a = [x for x in idx["apps"] if x["app"] == "hello"][0]
assert a == {"app": "hello", "name": "Hello Test", "feed": "hello.json", "version": "1.0.5", "minManagerVersion": "1.0.0",
             "summary": "End-to-end test app", "icon": "../icons/icefin-player.svg"}, a
EOF2
ice check >/dev/null 2>&1 && pass "check accepts the feeds and the index" || { ice check; fail "check"; }
cp "$SITE/windows/index.json" "$T/index.keep"
python3 -c "import json,sys; p=sys.argv[1]; i=json.load(open(p)); i['apps'][0]['version']='9.9.9'; json.dump(i, open(p,'w'))" "$SITE/windows/index.json"
if ice check >/dev/null 2>&1; then fail "an index that disagrees with the feeds passed check"; else pass "check refuses an index that disagrees with the feeds"; fi
rm "$SITE/windows/index.json"
if ice check >/dev/null 2>&1; then fail "a missing index passed check"; else pass "check refuses a site with feeds and no index"; fi
mkdir "$T/feeds.keep" && mv "$SITE"/windows/*.json "$T/feeds.keep/" && cp "$T/index.keep" "$SITE/windows/index.json"
ice build-site 2>/dev/null; [ ! -e "$SITE/windows/index.json" ] && pass "without feeds the index goes too" || fail "stale index kept"
mv "$T"/feeds.keep/*.json "$SITE/windows/" && ice build-site 2>/dev/null && ice check >/dev/null 2>&1 || fail "index not restored"
mkdir "$T/idxcat" && python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c['slug']='index'; json.dump(c, open(sys.argv[2],'w'))" "$T/catalog/hello.json" "$T/idxcat/index.json"
if ice --catalog "$T/idxcat" check >/dev/null 2>"$T/log"; then fail "an app called index was accepted"
else grep -q "slug 'index' is taken" "$T/log" && pass "an app can't take the slug index" || { cat "$T/log"; fail "wrong refusal for slug index"; }; fi
python3 - "$here" <<'EOF2' && pass "shared fixtures (schemas/examples) match the schemas; the switch list accepts and refuses what they say" || fail "fixtures"
import json, sys
sys.path.insert(0, sys.argv[1] + "/tools"); import icesuite as I
S, E = sys.argv[1] + "/schemas/", sys.argv[1] + "/schemas/examples/"
F, X = json.load(open(S + "windows-feed-v1.schema.json")), json.load(open(S + "windows-index-v1.schema.json"))
assert not I.validate_schema(json.load(open(E + "windows-feed-v1.example.json")), F)
assert not I.validate_schema(json.load(open(E + "windows-index-v1.example.json")), X)
a, feed = json.load(open(E + "windows-args.example.json")), json.load(open(E + "windows-feed-v1.example.json"))
exe = feed["releases"][0]["installers"][0]
def errors(k, v):
    keep, exe[k] = exe[k], v
    try: return I.validate_schema(feed, F)
    finally: exe[k] = keep
for k in ("silentArgs", "scopes"):
    assert not any(errors(k, v) for v in a[k]["valid"]), k
    passed = [w for w, v in a[k]["invalid"].items() if not errors(k, v)]
    assert not passed, (k, passed)
EOF2
if command -v check-jsonschema >/dev/null; then
  check-jsonschema -q --schemafile "$here/schemas/windows-feed-v1.schema.json" "$SITE/windows/hello.json" "$here/schemas/examples/windows-feed-v1.example.json" \
    && check-jsonschema -q --schemafile "$here/schemas/windows-index-v1.schema.json" "$SITE/windows/index.json" "$here/schemas/examples/windows-index-v1.example.json" \
    && pass "feed, index and fixtures validate with check-jsonschema too" || fail "check-jsonschema (fields, index)"
fi

echo "Jellyfin"
head -c 4096 /dev/urandom > "$T/hello.zip"
head -c 1024 /dev/urandom > "$T/hello-helper.tar.gz"
echo dummy > "$T/SHA256SUMS"
jf() { ice publish-jellyfin --app hello --dry-run "$@" 2>>"$T/log-jf"; }
jf --channel alpha --version 0.1.0-alpha.1 --commit abc1234 --notes "first alpha" "$T/hello.zip" "$T/hello-helper.tar.gz" "$T/SHA256SUMS" || fail "publish-jellyfin alpha.1"
jf --channel alpha --version 0.1.0-alpha.2 --commit abc1234 --notes "second alpha" "$T/hello.zip" || fail "publish-jellyfin alpha.2"
jf --channel beta --version 0.1.0-beta.1 --commit abc1234 --notes "first beta" "$T/hello.zip" || fail "publish-jellyfin beta.1"
python3 - "$SITE" "$T/hello.zip" <<'EOF2' && pass "manifests: four-part versions, MD5, image URL, newest first" || fail "jellyfin manifest"
import hashlib, json, sys
site, zp = sys.argv[1], sys.argv[2]
md5 = hashlib.md5(open(zp, "rb").read()).hexdigest()
for ch, want in (("alpha", ["0.1.0.2", "0.1.0.1"]), ("beta", ["0.1.0.101"])):
    m = json.load(open(f"{site}/jellyfin/{ch}/manifest.json"))
    assert isinstance(m, list) and len(m) == 1, m
    p = m[0]
    assert p["guid"] == "11111111-2222-4333-8444-555555555555" and p["name"] == "Hello Test", p
    assert p["imageUrl"] == f"file://{site}/jellyfin/images/hello.png", p["imageUrl"]
    assert [v["version"] for v in p["versions"]] == want, p["versions"]
    for v in p["versions"]:
        assert v["checksum"] == md5 and v["targetAbi"] == "12.0.0.0", v
        assert "/releases/download/hello-v0.1.0-" in v["sourceUrl"] and v["sourceUrl"].endswith("/hello.zip"), v
        assert v["timestamp"].endswith("Z") and v["changelog"], v
assert open(f"{site}/jellyfin/images/hello.png", "rb").read(4) == b"\x89PNG"
EOF2
python3 -c "import json; b=json.load(open('$SITE/meta/builds.json'))['hello']; assert b['jellyfin-alpha']['plugin_version']=='0.1.0.2' and b['jellyfin-beta']['plugin_version']=='0.1.0.101', b; assert [f['name'] for f in b['jellyfin-alpha']['files']]==['hello.zip'] and len(b['jellyfin-alpha']['files'][0]['sha256'])==64" \
  && pass "build recorded for each channel"
for v in 3 4; do jf --channel alpha --version 0.1.0-alpha.$v --notes "alpha $v" "$T/hello.zip" || fail "publish-jellyfin alpha.$v"; done
python3 -c "import json; v=[x['version'] for x in json.load(open('$SITE/jellyfin/alpha/manifest.json'))[0]['versions']]; assert v==['0.1.0.4','0.1.0.3','0.1.0.2'], v" \
  && pass "manifest keeps the newest 3 versions"
if jf --channel alpha --version 0.1.0-beta.2 "$T/hello.zip"; then fail "channel mismatch accepted"; else pass "version/channel mismatch rejected"; fi
if jf --channel beta --version 0.1.0 "$T/hello.zip"; then fail "stable version accepted"; else pass "non-pre-release version rejected"; fi
if jf --channel alpha --version 0.1.0-alpha.100 "$T/hello.zip"; then fail "alpha.100 accepted"; else pass "N above 99 rejected"; fi
if jf --channel alpha --version 0.1.0-alpha.5 "$T/hello.zip" "$T/hello.zip"; then fail "two zips accepted"; else pass "exactly one zip required"; fi
python3 -c "import json; v=[x['version'] for x in json.load(open('$SITE/jellyfin/alpha/manifest.json'))[0]['versions']]; assert v[0]=='0.1.0.4', v" \
  && pass "rejected publishes leave the manifest alone"

echo "Page"
H=$SITE/index.html
for s in 'id="hello"' 'Flatpak (Linux)' 'Debian / Ubuntu (.deb)' 'Windows <span' 'id="setup-flatpak"' 'id="setup-apt"' 'id="setup-jellyfin"' 'jellyfin/alpha/manifest.json' 'jellyfin/beta/manifest.json' 'Dashboard → Plugins → Repositories' 'A <b>note</b>'; do
  grep -qF "$s" "$H" || fail "index.html lacks $s"
done
grep -qF 'id="setup-android"' "$H" || ! command -v aapt >/dev/null || fail "index.html lacks Android setup"
python3 -c "import html.parser,sys; html.parser.HTMLParser().feed(open('$H').read())" && pass "index.html has every section"

echo "Push"
ice push 2>"$T/log" || { cat "$T/log"; fail push; }
git clone -q --branch gh-pages "$T/remote.git" "$T/check"
[ "$(git -C "$T/check" rev-list --count HEAD)" = 1 ] && pass "Pages branch is one parentless commit"
[ -f "$T/check/flatpak/repo/summary" ] && [ ! -e "$T/check/flatpak/repo/tmp" ] && pass "repo pushed, tmp/ ignored"
STAMP=icesuite-release@$(git -C "$here" rev-parse HEAD | cut -c1-12)
[ -z "$(git -C "$here" status --porcelain --untracked-files=no)" ] || STAMP=$STAMP+dirty
git -C "$T/check" log -1 --format=%B | grep -qxF "Tool: $STAMP" && pass "the gh-pages commit names the tool's commit ($STAMP)" \
  || { git -C "$T/check" log -1 --format=%B; fail "no tool stamp in the commit message"; }
python3 -c "import json,sys; b=json.load(open(sys.argv[1])); t={e.get('tool') for f in b.values() for e in f.values()}; assert t=={sys.argv[2]}, t" \
  "$T/check/meta/builds.json" "$STAMP" && pass "every meta/builds.json entry names the tool's commit" || fail "builds.json tool stamp"
git clone -q "$here" "$T/dirty" && echo "# local change" >> "$T/dirty/tools/icesuite.py"
python3 -c "import sys; sys.path.insert(0, sys.argv[1]); import icesuite; s=icesuite.tool_stamp(); assert s.endswith('+dirty'), s" "$T/dirty/tools" \
  && pass "a checkout with uncommitted changes is stamped dirty" || fail "dirty stamp"
git -C "$T/dirty" checkout -q tools/icesuite.py && echo '{}' > "$T/dirty/catalog/never-committed.json"
python3 -c "import sys; sys.path.insert(0, sys.argv[1]); import icesuite; s=icesuite.tool_stamp(); assert s.endswith('+dirty'), s" "$T/dirty/tools" \
  && pass "a catalog entry that was never committed is stamped dirty too" || fail "untracked catalog entry"
ice check 2>/dev/null | grep -F "written by $STAMP: " | grep -q 'hello flatpak' && pass "check lists each build by the tool that wrote it" \
  || { ice check; fail "check: tool"; }
ice publish-windows --app hello --version 1.0.1 --dry-run "$T/Hello-Setup.exe" 2>/dev/null
ice push -m "a hand-written message" 2>/dev/null
git -C "$T/check" fetch -q origin && [ "$(git -C "$T/check" rev-list --count origin/gh-pages)" = 1 ] && pass "second push still one commit"
git -C "$T/check" log -1 --format=%B origin/gh-pages | grep -qxF "Tool: $STAMP" && pass "push -m keeps the tool stamp" || fail "push -m dropped the stamp"
# someone else publishes between your publish and your push: the lease must refuse the push
other() { (cd "$T/check" && git fetch -q origin && git checkout -q -B gh-pages origin/gh-pages && echo "$1" > "$1" \
           && git add "$1" && git commit -qm other && git push -q origin gh-pages); }
ice publish-windows --app hello --version 1.0.4 --dry-run "$T/Hello-Setup.exe" 2>/dev/null || fail "publish 1.0.4"
other x
rc=0; ice push 2>/dev/null || rc=$?
case $rc in 75) pass "stale push refused (exit 75: publish again)" ;; 0) fail "push overwrote someone else's publish" ;;
  *) fail "stale push: exit $rc, expected 75" ;; esac
# ... and a publish onto the now stale copy is refused before it rebuilds anything from it
rc=0; ice publish-windows --app hello --version 1.0.5 --dry-run "$T/Hello-Setup.exe" 2>/dev/null || rc=$?
case $rc in 75) pass "publish onto a stale copy refused (exit 75)" ;; 0) fail "published onto a stale copy of the site" ;;
  *) fail "publish onto a stale copy: exit $rc, expected 75" ;; esac
ice sync --force 2>/dev/null && [ -f "$SITE/x" ] && pass "sync --force picks up the other publish"

echo "Release retention (a stand-in for gh)"
# releases live in $GHLOG as "create <tag>" / "upload <tag>" / "delete <tag>" lines
export GHLOG=$T/gh.log PATH="$T/bin:$PATH"; : > "$GHLOG"; mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'EOF2'
#!/usr/bin/env bash
live() { python3 -c '
import json, sys
live = []
for l in open(sys.argv[1]):
    op, tag = l.split()
    if op == "create" and tag not in live: live.append(tag)
    if op == "delete" and tag in live: live.remove(tag)
print(json.dumps([{"tagName": t, "createdAt": "2026-12-17T00:00:%02dZ" % i} for i, t in enumerate(live)]))' "$GHLOG"; }
case "$1 $2" in
  "release view") live | grep -q "\"$3\"" ;;
  "release create"|"release upload"|"release delete") echo "${2} $3" >> "$GHLOG"
    # RACE: a script that publishes something else at this moment, between the sync and the push
    if [ -n "${RACE:-}" ] && [ "$2" != delete ]; then "$RACE" >&2; fi ;;
  "release list") live ;;
  *) echo "fake gh: unexpected: $*" >&2; exit 1 ;;
esac
EOF2
chmod +x "$T/bin/gh"
for v in 2.0.0 2.0.1 2.0.2; do
  { ice publish-windows --app hello --version "$v" "$T/Hello-Setup.exe" && ice push; } 2>>"$T/log-gh" || { cat "$T/log-gh"; fail "publish $v"; }
done
ice publish-windows --app hello --version 2.0.3 "$T/Hello-Setup.exe" 2>>"$T/log-gh" || { cat "$T/log-gh"; fail "publish 2.0.3"; }
! grep -q '^delete' "$GHLOG" && pass "retention deletes nothing before the push" || fail "deleted before the push"
other y
if ice push 2>/dev/null; then fail "push overwrote someone else's publish"; fi
! grep -q '^delete' "$GHLOG" && pass "a refused push deletes nothing" || fail "deleted after a refused push"
ice sync --force 2>/dev/null && [ ! -e "$SITE/.git/icesuite-pending-deletes.json" ] && pass "sync forgets the queued deletions" \
  || fail "sync kept the queued deletions"
{ ice publish-windows --app hello --version 2.0.3 "$T/Hello-Setup.exe" && ice push; } 2>>"$T/log-gh" || { cat "$T/log-gh"; fail "publish 2.0.3 again"; }
[ "$(grep '^delete' "$GHLOG")" = "delete hello-v2.0.0" ] && [ ! -e "$SITE/.git/icesuite-pending-deletes.json" ] \
  && pass "the push deletes the dropped release, and only it" || { cat "$GHLOG"; fail "retention after push"; }
# re-publishing a live version with a bad proof must stop before the upload, which would replace the live installer
cp "$GHLOG" "$T/ghlog.before"
if ice publish-windows --app hello --version 2.0.3 --installer-meta "$T/bad-installer.json" "$T/Hello-Setup.exe" 2>"$T/log"; then
  fail "re-published with a bad proof"
else grep -q "refuse to publish" "$T/log" && cmp -s "$GHLOG" "$T/ghlog.before" && pass "a refused publish never touches the GitHub release" \
  || { cat "$T/log"; diff "$T/ghlog.before" "$GHLOG"; fail "a refused publish uploaded something"; }; fi
if ice publish-windows --app hello --version 2.0.3 --signed "$T/Hello-Setup.exe" 2>/dev/null || ! cmp -s "$GHLOG" "$T/ghlog.before"; then
  fail "--signed without a subject reached GitHub"; else pass "nor does --signed without its publisher"; fi
# the same for a site with a broken Flatpak rename: refused before the upload, not by the push after it
send app/io.example.Gone/x86_64/master
no "publish-windows on a site with a broken rename" "which isn't in the repository" ice publish-windows --app hello --version 2.0.3 "$T/Hello-Setup.exe"
cmp -s "$GHLOG" "$T/ghlog.before" && pass "and nothing was uploaded" || fail "uploaded before the refusal"
no "publish-jellyfin on such a site" "which isn't in the repository" ice publish-jellyfin --app hello --channel alpha --version 0.1.0-alpha.9 "$T/no-such.zip"
ice sync --force 2>/dev/null || fail sync

echo "Publishing again after a lost race, and only then (tools/publish-retry.sh, which windows.yml uses)"
# the real script beside a stand-in icesuite.py that counts the publishes and passes everything on with the test's config
mkdir -p "$T/retry"; cp "$here/tools/publish-retry.sh" "$T/retry/"
cat > "$T/retry/icesuite.py" <<EOF4
import subprocess, sys
if sys.argv[1] != "sync":
    open("$T/retry/count", "a").write("x\\n")
sys.exit(subprocess.run([sys.executable, "$here/tools/icesuite.py", "--config", "$T/config.json", "--site", "$SITE", *sys.argv[1:]]).returncode)
EOF4
cat > "$T/race.sh" <<EOF5
#!/usr/bin/env bash
set -euo pipefail
n=\$(cat "$T/races"); [ "\$n" -gt 0 ] || exit 0
echo \$((n - 1)) > "$T/races"
cd "$T/check"; git fetch -q origin; git checkout -q -B gh-pages origin/gh-pages
echo "\$n" > raced; git add raced; git commit -q --allow-empty -m other; git push -q origin gh-pages
EOF5
chmod +x "$T/race.sh"
retry() { # retry RACES EXIT-CODE PUBLISHES WHAT ARGS…: that many races lost, then what must come out
  local races=$1 want=$2 times=$3 what=$4 rc=0; shift 4
  echo "$races" > "$T/races"; : > "$T/retry/count"
  RACE=$T/race.sh RETRY_WAIT=0 "$T/retry/publish-retry.sh" publish-windows --app hello "$@" "$T/Hello-Setup.exe" 2>"$T/log" >&2 || rc=$?
  if [ "$rc" = "$want" ] && [ "$(wc -l < "$T/retry/count")" = "$times" ]; then pass "$what"
  else cat "$T/log"; fail "$what: exit $rc (expected $want) after $(wc -l < "$T/retry/count") publishes (expected $times)"; fi
}
retry 1 0 2 "a lost race is published again" --version 2.0.4
git -C "$T/check" fetch -q origin && git -C "$T/check" show origin/gh-pages:windows/hello.json | grep -q '"2\.0\.4"' \
  && git -C "$T/check" cat-file -e origin/gh-pages:raced && pass "with both publishes on the site" || fail "the retry lost a publish"
retry 9 75 3 "three lost races are enough" --version 2.0.5
retry 0 1 1 "a refused installer is not published again" --version 2.0.5 --installer-meta "$T/bad-installer.json"
grep -q "refuse to publish" "$T/log" || { cat "$T/log"; fail "refused for another reason"; }
printf '#!/bin/sh\necho "no access" >&2; exit 1\n' > "$T/remote.git/hooks/pre-receive"; chmod +x "$T/remote.git/hooks/pre-receive"
retry 0 1 1 "nor is a push GitHub turned down" --version 2.0.5
grep -q "push failed, and not because someone else published" "$T/log" || { cat "$T/log"; fail "failed for another reason"; }
rm "$T/remote.git/hooks/pre-receive"
# a git whose push reports failure: LOST=answer pushes first (the answer got lost), LOST=remote also loses the remote
real_git=$(command -v git); mkdir -p "$T/lost"
cat > "$T/lost/git" <<EOF6
#!/usr/bin/env bash
case " \$* " in
  *" push "*) [ "\$LOST" = remote ] || "$real_git" "\$@"; touch "$T/lost/pushed"; exit 1 ;;
  *" ls-remote "*) [ "\$LOST" = remote ] && [ -e "$T/lost/pushed" ] && exit 128 ;;
esac
exec "$real_git" "\$@"
EOF6
chmod +x "$T/lost/git"
LOST=remote PATH="$T/lost:$PATH" retry 0 1 1 "nor when the remote can't be read any more" --version 2.0.5
grep -q "can't be read to tell whether it moved" "$T/log" || { cat "$T/log"; fail "failed for another reason"; }
rm "$T/lost/pushed"
LOST=answer PATH="$T/lost:$PATH" retry 0 0 1 "a push that landed without an answer counts as published" --version 2.0.6
git -C "$T/check" fetch -q origin && git -C "$T/check" show origin/gh-pages:windows/hello.json | grep -q '"2\.0\.6"' \
  && pass "and it is live" || fail "2.0.6 is not live"
ice sync --force 2>/dev/null || fail "sync after the retries"
ice check >/dev/null 2>&1 && pass "check (Windows feeds validate)" || fail check
echo "Release manifest"
mf() { # mf NAME PYTHON-EDIT: write $T/NAME.icesuite.json from a good manifest for hello, edited by the snippet
  python3 - "$T/$1.icesuite.json" "$2" <<'EOF3'
import json, sys
rel = {"app": "hello", "channels": ["test"], "checks": ["build", "walk / smoke"], "smokeWalk": "walk / smoke",
       "workflow": ".github/workflows/hello.yml", "artifacts": {"deb": "deb-pkg"},
       "formats": {"deb": {}, "windows": {"build": "b", "output": "o", "exe": "e.exe"},
                   "jellyfin": {"project": "src/P", "guid": "11111111-2222-4333-8444-555555555555"}}}
exec(sys.argv[2])
json.dump({"schemaVersion": 1, "release": rel}, open(sys.argv[1], "w"))
EOF3
}
mf good "pass"
ice check-manifest "$T/good.icesuite.json" >/dev/null 2>&1 && pass "check-manifest accepts a good manifest" || fail "good manifest refused"
mf nosmoke "rel['checks'] = ['build']"
if ice check-manifest "$T/nosmoke.icesuite.json" >/dev/null 2>&1; then fail "smokeWalk outside checks accepted"
else pass "smokeWalk must be one of the checks"; fi
mf badguid "rel['formats']['jellyfin']['guid'] = '99999999-2222-4333-8444-555555555555'"
if ice check-manifest "$T/badguid.icesuite.json" >/dev/null 2>&1; then fail "a different jellyfin guid accepted"
else pass "a jellyfin guid that differs from the catalog is refused"; fi
mf badart "rel['artifacts']['flatpak'] = 'fp'"
if ice check-manifest "$T/badart.icesuite.json" >/dev/null 2>&1; then fail "artifact without a format accepted"
else pass "an artifact for a format not in formats is refused"; fi
mf goodimg "rel['formats']['image'] = {'images': [{'name': 'ghcr.io/example/hello', 'dockerfile': 'Dockerfile'}]}"
ice check-manifest "$T/goodimg.icesuite.json" >/dev/null 2>&1 && pass "an image the catalog lists is accepted" || fail "listed image refused"
mf badimg "rel['formats']['image'] = {'images': [{'name': 'ghcr.io/example/other', 'dockerfile': 'Dockerfile'}]}"
if ice check-manifest "$T/badimg.icesuite.json" 2>"$T/log" >/dev/null; then fail "an image the catalog doesn't list accepted"
else grep -q "'ghcr.io/example/other' is not in the catalog's images" "$T/log" && pass "an image the catalog doesn't list is refused" \
  || { cat "$T/log"; fail "wrong refusal for an unlisted image"; }; fi
python3 "$here/tools/icesuite.py" check-manifest "$here/examples/release.icesuite.json" >/dev/null 2>&1 \
  && pass "the example manifest matches the real catalog" || fail "example manifest refused"

echo "Recorded checks"
ice sync --force 2>/dev/null
python3 -c "import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], 'w'); z.write(sys.argv[2], 'Hello-Setup.exe'); z.close()" \
  "$T/win-artifact.zip" "$T/Hello-Setup.exe"
DIGEST=sha256:$(sha256sum "$T/win-artifact.zip" | cut -d' ' -f1)
printf '%s' '[{"name":"build","conclusion":"success","url":"https://example.invalid/1"},{"name":"walk / smoke","conclusion":"success","url":"https://example.invalid/2"}]' > "$T/checks-ok.json"
ice publish-windows --app hello --version 3.0.0 --dry-run --checks-file "$T/checks-ok.json" --artifact-zip "$T/win-artifact.zip" \
  --expect-digest "$DIGEST" "$T/Hello-Setup.exe" 2>/dev/null || fail "publish-windows with recorded checks"
python3 -c "import json,sys; e=json.load(open('$SITE/meta/builds.json'))['hello']['windows']; assert [c['name'] for c in e['checks']]==['build','walk / smoke'] and all(c['conclusion']=='success' for c in e['checks']) and e['artifact_digest']=='$DIGEST', e" \
  && pass "publish records the green checks and the artifact digest" || fail "checks or digest not recorded"
printf '%s' '[{"name":"build","conclusion":"success","url":"https://example.invalid/1"},{"name":"walk / smoke","conclusion":"failure","url":"https://example.invalid/2"}]' > "$T/checks-red.json"
if ice publish-windows --app hello --version 3.0.1 --dry-run --checks-file "$T/checks-red.json" "$T/Hello-Setup.exe" 2>/dev/null; then
  fail "published a build with a red check"
else pass "a red check stops the publish"; fi
OTHER=sha256:$(printf 'b%.0s' $(seq 64))
if ice publish-windows --app hello --version 3.0.2 --dry-run --artifact-zip "$T/win-artifact.zip" --expect-digest "$OTHER" \
     "$T/Hello-Setup.exe" 2>"$T/log"; then fail "published although the zip's digest differs from GitHub's"
else grep -q "GitHub reports $OTHER" "$T/log" && pass "publish-* refuses a zip whose digest differs from GitHub's" \
  || { cat "$T/log"; fail "wrong refusal"; }; fi
if ice publish-windows --app hello --version 3.0.3 --dry-run --artifact-digest "$DIGEST" "$T/Hello-Setup.exe" 2>/dev/null; then
  fail "a digest passed in was accepted"
else pass "a digest can't be passed in (--artifact-digest is gone)"; fi

echo "Central publisher (a stand-in for the GitHub API)"
ice sync --force 2>/dev/null
REPO=example/hello SHA=$(printf 'c%.0s' $(seq 40)) RUN=4242 ART=9001
# the artifact flatpak.yml uploads: flatpak-repo.tar (the OSTree repo from the Flatpak part above) and SHA256SUMS
mkdir -p "$T/art" && tar -C "$T/fp/src" -cf "$T/art/flatpak-repo.tar" . && (cd "$T/art" && sha256sum flatpak-repo.tar > SHA256SUMS)
python3 -c "import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], 'w')
for n in ('flatpak-repo.tar', 'SHA256SUMS'): z.write(sys.argv[2] + '/' + n, n)
z.close()" "$T/art.zip" "$T/art"
printf 'tampered' > "$T/art-tampered.zip"
GOOD=sha256:$(sha256sum "$T/art.zip" | cut -d' ' -f1)
mf pubman "rel['artifacts'] = {'flatpak': 'flatpak-repo'}; rel['formats']['flatpak'] = {'id': 'io.example.Hello', 'manifest': 'm.yml'}"
gh_state() {  # gh_state [PYTHON-EDIT]: the stand-in's answers for a good run, edited by the snippet
  python3 - "$T/gh-state.json" "$T" "$REPO" "$SHA" "$RUN" "$ART" "$GOOD" "${1:-pass}" <<'EOF4'
import json, sys
out, T, repo, sha, run, art, digest, edit = sys.argv[1:9]
R = f"/repos/{repo}"
ok = lambda name, suite=77, at="2026-12-17T10:00:00Z": {
    "name": name, "status": "completed", "conclusion": "success", "app": {"slug": "github-actions"},
    "check_suite": {"id": suite}, "started_at": at, "html_url": f"https://example.invalid/check/{name}"}
j = {
  R: {"full_name": repo, "default_branch": "main"},
  f"{R}/actions/runs/{run}": {"id": int(run), "repository": {"full_name": repo}, "head_repository": {"full_name": repo},
                              "head_sha": sha, "head_branch": "main", "event": "push", "status": "in_progress", "check_suite_id": 77,
                              "conclusion": None, "path": ".github/workflows/hello.yml",
                              "html_url": f"https://example.invalid/run/{run}"},
  f"{R}/compare/{sha}...main": {"status": "identical", "behind_by": 0},
  f"{R}/commits/{sha}/check-runs": {"check_runs": [ok("build"), ok("walk / smoke"), ok("unrelated")]},
  f"{R}/actions/runs/{run}/artifacts": {"artifacts": [{"id": int(art), "name": "flatpak-repo", "digest": digest,
                                        "size_in_bytes": 1000, "expired": False, "workflow_run": {"id": int(run)}}]},
}
raw = {f"{R}/contents/.icesuite.json": f"{T}/pubman.icesuite.json", "/blob/artifact": f"{T}/art.zip"}
redirect = {f"{R}/actions/artifacts/{art}/zip": "/blob/artifact"}
exec(edit)
json.dump({"json": j, "raw": raw, "redirect": redirect, "log": f"{T}/gh.log"}, open(out, "w"))
EOF4
}
gh_state
# the catalog gives hello its repository; the publisher never takes one from the caller
python3 -c "import json,sys; p=sys.argv[1]; c=json.load(open(p)); c['repo']='$REPO'; json.dump(c, open(p,'w'))" "$T/catalog/hello.json"
python3 "$here/tools/fake-github.py" "$T/gh-state.json" "$T/gh.port" & GHPID=$!
trap 'kill $GHPID 2>/dev/null; [ -n "${E2E_KEEP:-}" ] || rm -rf "$T"' EXIT
for _ in $(seq 50); do [ -s "$T/gh.port" ] && break; sleep 0.1; done
export ICESUITE_GITHUB_API=http://127.0.0.1:$(cat "$T/gh.port") ICESUITE_GITHUB_TOKEN=e2e-dummy-token
vr() { rm -rf "$T/v"; ice verify-run --app hello --run-id $RUN --commit $SHA --format flatpak --out "$T/v" "$@" 2>"$T/log"; }
refused() {  # refused "<what>" "<expected message part>" [PYTHON-EDIT]
  gh_state "${3:-pass}"
  if vr; then fail "verify-run accepted: $1"; fi
  grep -q -- "$2" "$T/log" && pass "refused: $1" || { cat "$T/log"; fail "refused $1 for the wrong reason"; }
  gh_state
}

: > "$T/gh.log"
vr || { cat "$T/log"; fail "verify-run on a good run"; }
python3 -c "import json,sys; v=json.load(open('$T/v/verified.json')); assert v['sha256']==v['github_digest']=='$GOOD' and v['repo']=='$REPO' and v['commit']=='$SHA', v" \
  && pass "verify-run: the five checks pass and its own sha256 equals GitHub's digest" || fail "verified.json"
[ -f "$T/v/files/flatpak-repo.tar" ] && (cd "$T/v/files" && sha256sum -c --quiet SHA256SUMS) && pass "artifact extracted intact" \
  || fail "artifact files"
grep -qx "/blob/artifact auth=no" "$T/gh.log" && grep -qx "/repos/$REPO auth=yes" "$T/gh.log" \
  && pass "the token goes to the API, never on to the download redirect" || { cat "$T/gh.log"; fail "token handling"; }
# published from the zip itself (no --src-repo), so the content is the bytes whose digest is recorded
ice publish-flatpak --app hello --version "$(python3 -c "import json; print(json.load(open('$T/v/verified.json'))['version'])")" \
  --commit $SHA --checks-file "$T/v/checks.json" --artifact-zip "$T/v/artifact.zip" --expect-digest "$GOOD" 2>"$T/log" \
  || { cat "$T/log"; fail "publish-flatpak from a verified run"; }
python3 -c "import json; e=json.load(open('$SITE/meta/builds.json'))['hello']['flatpak']; assert e['artifact_digest']=='$GOOD' and [c['name'] for c in e['checks']]==['build','walk / smoke'] and e['version']=='git-ccccccc', e" \
  && pass "publish records the checks and the digest it computed itself" || fail "build record"

CATALOG_DIR=$T/catalog bash "$here/tools/publish-verified.sh" --dry-run "$T/v" "$GOOD" >"$T/log" 2>&1 \
  && grep -q "dry run: hello flatpak git-ccccccc would be published, digest $GOOD" "$T/log" \
  && pass "publish-test.yml's publish step (dry run) records the computed digest" || { cat "$T/log"; fail "publish-verified.sh"; }
before=$(sha256sum "$SITE/meta/builds.json")
if ice publish-flatpak --app hello --version git-x --artifact-zip "$T/art.zip" --expect-digest "sha256:$(printf 'b%.0s' $(seq 64))" 2>/dev/null; then
  fail "publish-flatpak published a zip whose digest differs from GitHub's"
else [ "$(sha256sum "$SITE/meta/builds.json")" = "$before" ] && pass "publish-flatpak: a digest mismatch publishes nothing" \
  || fail "a refused publish changed the site"; fi
if ice publish-flatpak --app hello --version git-x --src-repo "$T/fp/src" --artifact-zip "$T/art.zip" 2>/dev/null; then
  fail "publish-flatpak took a folder next to the zip"; else pass "publish-flatpak publishes from the zip, never a folder beside it"; fi
printf 'not in the zip' > "$T/stray.exe"
if ice publish-windows --app hello --version 3.0.4 --dry-run --artifact-zip "$T/win-artifact.zip" "$T/stray.exe" 2>"$T/log"; then
  fail "published a file that isn't in the artifact"
else grep -q "not in --artifact-zip" "$T/log" && pass "publish-* refuse a file that isn't in the artifact zip" || { cat "$T/log"; fail "stray file"; }; fi
# the digest mismatch: GitHub's digest is for the real artifact, but the download is something else
refused "a downloaded artifact whose sha256 differs from GitHub's digest" "but GitHub reports $GOOD" \
  "raw['/blob/artifact'] = T + '/art-tampered.zip'"
[ -d "$T/v" ] && [ ! -e "$T/v/artifact.zip" ] && [ ! -e "$T/v/files" ] && [ ! -e "$T/v/verified.json" ] \
  && pass "a mismatched download is deleted and nothing is extracted" || fail "a mismatched artifact left something behind"
refused "a digest GitHub doesn't report" "reports no sha256 digest" \
  "j[f'{R}/actions/runs/{run}/artifacts']['artifacts'][0].pop('digest')"
refused "a run of another commit" "not $SHA" "j[f'{R}/actions/runs/{run}']['head_sha'] = 'd' * 40"
refused "a run of another repository" "is not a run of" "j[f'{R}/actions/runs/{run}']['repository'] = {'full_name': 'evil/hello'}"
refused "a pull request run" "not a push or a dispatch" "j[f'{R}/actions/runs/{run}']['event'] = 'pull_request'"
refused "a run on another branch" "not the default branch" "j[f'{R}/actions/runs/{run}']['head_branch'] = 'feature'"
refused "a fork's commit" "(a fork)" "j[f'{R}/actions/runs/{run}']['head_repository'] = {'full_name': 'evil/hello'}"
refused "a commit not on the default branch" "is not on" "j[f'{R}/compare/{sha}...main'] = {'status': 'diverged', 'behind_by': 2}"
refused "another workflow's run" "not the release workflow" "j[f'{R}/actions/runs/{run}']['path'] = '.github/workflows/other.yml'"
refused "a red check" "walk / smoke (failure)" \
  "j[f'{R}/commits/{sha}/check-runs']['check_runs'][1]['conclusion'] = 'failure'"
refused "a check this run failed, though a later run of the commit passed it" "walk / smoke (failure)" \
  "c = j[f'{R}/commits/{sha}/check-runs']['check_runs']; c[1]['conclusion'] = 'failure'; c.append(ok('walk / smoke', 99, '2026-12-17T11:00:00Z'))"
gh_state "c = j[f'{R}/commits/{sha}/check-runs']['check_runs']; c[1] = ok('walk / smoke', 88)"
vr && pass "a check from another workflow on the commit counts" || { cat "$T/log"; fail "check from another workflow refused"; }
gh_state
refused "a missing check" "walk / smoke (missing)" "j[f'{R}/commits/{sha}/check-runs']['check_runs'].pop(1)"
refused "a check run not made by GitHub Actions" "not green" \
  "j[f'{R}/commits/{sha}/check-runs']['check_runs'][0]['app'] = {'slug': 'some-app'}"
refused "a failed run" "finished failure" "j[f'{R}/actions/runs/{run}'].update(status='completed', conclusion='failure')"
refused "two artifacts of that name" "not exactly one" \
  "a = j[f'{R}/actions/runs/{run}/artifacts']['artifacts']; a.append(dict(a[0], id=9002))"
refused "an artifact of another run" "not exactly one" \
  "j[f'{R}/actions/runs/{run}/artifacts']['artifacts'][0]['workflow_run'] = {'id': 1}"
refused "a release manifest that disagrees with the catalog" "has problems" "raw[f'{R}/contents/.icesuite.json'] = T + '/badguid.icesuite.json'"
if ice verify-run --app hello --run-id $RUN --commit ccccccc --format flatpak --out "$T/v2" 2>/dev/null; then
  fail "a short commit accepted"; else pass "refused: a short commit"; fi

echo "Room left on the site (warning at 800 MB, refusal above 950 MB)"
ice sync --force 2>/dev/null || fail sync
MB=$((1024 * 1024))
site_bytes() { find "$SITE" -path "$SITE/.git" -prune -o -path '*/flatpak/repo/tmp/*' -prune -o -type f -printf '%s\n' | awk '{s += $1} END {printf "%d", s}'; }
fill_to() { # fill_to BYTES: sparse files, each under GitHub's 100 MB, until the site is exactly that big
  rm -rf "$SITE/fill"; mkdir "$SITE/fill"
  local need=$(($1 - $(site_bytes))) n=0 part
  while [ "$need" -gt 0 ]; do
    part=$((need > 90 * MB ? 90 * MB : need)); truncate -s "$part" "$SITE/fill/$n"; need=$((need - part)); n=$((n + 1))
  done
  [ "$(site_bytes)" = "$1" ] || fail "could not fill the site to $1 bytes"
}
room() { # room WHAT EXIT-CODE yes|no (a warning) TEXT COMMAND…
  local what=$1 want=$2 warned=$3 text=$4 rc=0 w=no; shift 4
  "$@" >/dev/null 2>"$T/log" || rc=$?
  if grep -q "warning: the site has reached" "$T/log"; then w=yes; fi
  if [ "$rc" = "$want" ] && [ "$w" = "$warned" ] && grep -qF -- "$text" "$T/log"; then pass "$what"
  else cat "$T/log"; fail "$what: exit $rc (expected $want), warning $w (expected $warned), or no '$text'"; fi
}
fill_to $((800 * MB - 1)); room "check: one byte under 800 MB, no warning" 0 no "of 950.0 MB: 150.0 MB left" ice check
fill_to $((800 * MB));     room "check: at 800 MB, a warning" 0 yes "site size 800.0 MB of 950.0 MB: 150.0 MB left" ice check
fill_to $((950 * MB));     room "check: at 950 MB, still allowed" 0 yes ": 0 B left" ice check
fill_to $((950 * MB + 1)); room "check: one byte over 950 MB, refused" 1 yes "over the size budget" ice check
room "push: one byte over 950 MB, refused" 1 yes "over the size budget" ice push
rm -r "$SITE/fill"
# push and publish-flatpak write the site, so their other sides use small limits instead of 950 MB of files
limits() { # limits WARN-BYTES LIMIT-BYTES
  python3 - "$T/config.json" "$T/limits.json" "$1" "$2" <<'EOF7'
import json, sys
c = json.load(open(sys.argv[1])); c["site_warn_mb"], c["site_limit_mb"] = (int(b) / 2 ** 20 for b in sys.argv[3:5])
json.dump(c, open(sys.argv[2], "w"))
EOF7
}
lim() { python3 "$here/tools/icesuite.py" --config "$T/limits.json" --site "$SITE" "$@"; }
now=$(site_bytes)
limits $((now + 1)) $((now + 2)); room "push: one byte under the warning" 0 no ": 2 B left" lim push
limits "$now" "$now";             room "push: at both limits, a warning only" 0 yes ": 0 B left" lim push
pf=(lim publish-flatpak --app hello --src-repo "$T/fp/src" --branch stable --unretire --version)
limits $((800 * MB)) $((950 * MB)); room "publish-flatpak: says the room left" 0 no " left" "${pf[@]}" 9.0.0
limits 1 $((950 * MB));             room "publish-flatpak: warns" 0 yes " left" "${pf[@]}" 9.0.1
limits 1 2;                         room "publish-flatpak: over the limit it says so; only push refuses" 0 yes " too much" "${pf[@]}" 9.0.2
room "and push then refuses" 1 yes "over the size budget" lim push
echo "all passed"
