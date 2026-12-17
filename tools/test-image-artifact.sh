#!/usr/bin/env bash
# Takes image.yml's artifact through the central publisher's publish step, the way publish-test.yml's dry run does:
# wraps it like verify-run's output, runs publish-verified.sh --dry-run (publish-image into a local registry and a
# throwaway site), then pulls the image by its tag and runs it. Also checks the build secret is in no layer, and that
# publish-image refuses an image the catalog doesn't list and archives that disagree with image.json.
# Usage: tools/test-image-artifact.sh <artifact dir> <image name> <expected output> <secret value that must not appear>
# Needs: docker, skopeo, python3, git, gnupg, a registry on localhost:5000 (DRY_RUN_REGISTRY).
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
dir=$(cd "$1" && pwd) name=$2 want=$3 secret=$4
reg=${DRY_RUN_REGISTRY:-localhost:5000} local_name=${DRY_RUN_REGISTRY:-localhost:5000}/${2#*/}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass() { printf '  ok  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*" >&2; exit 1; }

(cd "$dir" && sha256sum -c --quiet SHA256SUMS) && pass "SHA256SUMS matches" || fail "checksums"
for t in "$dir"/*.tar; do
  mkdir -p "$T/scan" && tar -C "$T/scan" -xf "$t"
  # layer blobs are compressed: search each blob decompressed (gzip, zstd) as well as raw
  for b in "$T"/scan/blobs/sha256/*; do
    { cat "$b"; gzip -dc "$b" 2>/dev/null || true; zstd -dc "$b" 2>/dev/null || true; } | grep -qaF -- "$secret" \
      && fail "the build secret is stored in $(basename "$t") blob $(basename "$b")"
  done
  rm -rf "$T/scan"
done
pass "the build secret is in no layer, manifest or attestation"

mkdir -p "$T/catalog" "$T/v"
cat > "$T/catalog/sample.json" <<JSON
{"slug": "sample", "name": "IceSuite Hello", "summary": "Sample app for the release tests",
 "homepage": "https://example.invalid/sample", "license": "MIT", "icon": "icons/icefin-player.svg",
 "formats": {"image": {"images": ["$name"]}}}
JSON
(cd "$dir" && python3 -c "import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], 'w')
for f in sys.argv[2:]: z.write(f)
z.close()" "$T/v/artifact.zip" *)
DIGEST=sha256:$(sha256sum "$T/v/artifact.zip" | cut -d' ' -f1)
echo '[{"name":"build","conclusion":"success","url":"https://example.invalid/1"}]' > "$T/v/checks.json"
python3 - "$T/v/verified.json" <<'PY'
import json, sys
json.dump({"app": "sample", "format": "image", "commit": "c" * 40, "version": "git-ccccccc",
           "run_url": "https://example.invalid/run/1"}, open(sys.argv[1], "w"))
PY
CATALOG_DIR=$T/catalog bash "$here/tools/publish-verified.sh" --dry-run "$T/v" "$DIGEST" >"$T/log" 2>&1 \
  || { cat "$T/log"; fail "publish-verified.sh --dry-run (image)"; }
python3 -c "import json,sys; m=json.load(open(sys.argv[1])); assert m['scan']['result']=='passed', m" "$dir/image.json" \
  && pass "image.json records the passed scan" || fail "no scan record"
grep -q "dry run: sample image git-ccccccc would be published, digest $DIGEST" "$T/log" \
  && pass "published through publish-verified.sh, the artifact's own digest recorded" || { cat "$T/log"; fail "record"; }
pushed=$(sed -n "s|.*published $local_name:test = \(sha256:[0-9a-f]*\).*|\1|p" "$T/log")
[ -n "$pushed" ] || { cat "$T/log"; fail "no pushed digest in the log"; }
raw=$(skopeo inspect --raw --tls-verify=false "docker://$local_name:test")
[ "sha256:$(printf '%s' "$raw" | sha256sum | cut -d' ' -f1)" = "$pushed" ] && pass "the registry's :test is the pushed index $pushed" \
  || fail "tag and pushed digest differ"
python3 - "$raw" <<'PY' && pass "one index: both platforms, each with its SBOM and provenance attestation" || fail "index contents"
import json, sys
m = json.loads(sys.argv[1])["manifests"]
att = [x for x in m if (x.get("annotations") or {}).get("vnd.docker.reference.type") == "attestation-manifest"]
img = sorted(f"{x['platform']['os']}/{x['platform']['architecture']}" for x in m if x not in att)
assert img == ["linux/amd64", "linux/arm64"] and len(att) == 2, (img, len(att))
PY
for p in linux/amd64 linux/arm64; do
  got=$(docker run --rm --platform "$p" "$local_name:test")
  [ "$got" = "$want" ] && pass "the published image runs on $p: $got" || fail "$p printed '$got'"
done

# refusals: an image the catalog doesn't list, archives that disagree with image.json
sed -i "s|$name|ghcr.io/example/other|" "$T/catalog/sample.json"
if CATALOG_DIR=$T/catalog bash "$here/tools/publish-verified.sh" --dry-run "$T/v" "$DIGEST" >"$T/log" 2>&1; then
  fail "published an image the catalog doesn't list"
else grep -q "is not one of catalog/sample.json" "$T/log" && pass "refused: an image the catalog doesn't list" || { cat "$T/log"; fail "wrong refusal"; }; fi
sed -i "s|ghcr.io/example/other|$name|" "$T/catalog/sample.json"
mkdir "$T/bad" && cp "$dir"/* "$T/bad/"
python3 - "$T/bad/image.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); m["platforms"] = ["linux/amd64"]; json.dump(m, open(sys.argv[1], "w"))
PY
(cd "$T/bad" && sha256sum -- $(ls | grep -v SHA256SUMS) > SHA256SUMS && rm -f "$T/v/artifact.zip" \
  && python3 -c "import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], 'w')
for f in sys.argv[2:]: z.write(f)
z.close()" "$T/v/artifact.zip" *)
D2=sha256:$(sha256sum "$T/v/artifact.zip" | cut -d' ' -f1)
if CATALOG_DIR=$T/catalog bash "$here/tools/publish-verified.sh" --dry-run "$T/v" "$D2" >"$T/log" 2>&1; then
  fail "published archives that disagree with image.json"
else grep -q "the archives hold platforms" "$T/log" && pass "refused: archives that disagree with image.json" || { cat "$T/log"; fail "wrong refusal"; }; fi
echo "image artifact: all passed"
