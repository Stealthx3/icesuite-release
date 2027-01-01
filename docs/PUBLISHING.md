# Publishing builds

All publishing runs `tools/icesuite.py` from a checkout of `icesuite-release`'s `main`, on a machine that holds the signing keys (the lab
guest `lab-icefin-main` today). It works on a second checkout, the **site** (`icesuite-test`'s `gh-pages` branch), cloned
fresh for every session, and ends with one force-push.

```
sync  →  publish-… (any number, any apps, any formats)  →  push
```

Every `publish-…` first checks that the site checkout is current: if someone published since your `sync`, it stops
and asks you to `sync` again, so a stale copy can never rebuild the manifests and feeds without their builds. GitHub
releases that retention drops (Windows, Jellyfin) are deleted only after the `push` that stops linking to them
succeeds; a refused push deletes nothing, and `sync` forgets the queued deletions.

## Publisher setup (once per machine)
Debian 13:
```bash
sudo apt install flatpak ostree apt-utils dpkg-dev gnupg git gh python3 fdroidserver default-jdk-headless
git clone https://github.com/Stealthx3/icesuite-release.git ~/icesuite-release   # the tool, catalog, config
```
`fdroidserver` and the JDK are only needed for Android; `gh` (signed in, `gh auth login`) only for Windows.

### Keys
| Key | Signs | Where it lives | Losing it means |
|---|---|---|---|
| OpenPGP `532C A3B2 … 4D48 EB54` (ed25519, no passphrase, expires 2028-11-11) | Flatpak commits and summary, APT `InRelease`/`Release.gpg` | lab guest `~/icefin-test-gpg` (`GNUPGHOME`) | every user re-adds the Flatpak remote and the APT key |
| F-Droid keystore (RSA 4096, PKCS12) | the F-Droid index | lab guest `~/icesuite-fdroid-key/` | every user re-adds the F-Droid repo |

Neither private key ever goes in a repository. Back both folders up together.

Environment for a publishing session:
```bash
export GNUPGHOME=$HOME/icefin-test-gpg          # the OpenPGP key
. ~/icesuite-fdroid-key/env                     # ICESUITE_FDROID_KEYSTORE(_PASS), Android only
export ICESUITE_SITE=$(mktemp -d /dev/shm/icesuite-XXXXXX)/site   # a fresh copy in memory, for this session only
cd ~/icesuite-release && git pull
tools/icesuite.py sync                          # clones the live site into it
```
**Always start from a fresh copy.** An old site folder can hold local changes that `sync` refuses to overwrite, and it
fills the guest's disk. The copy takes about twice the site's size (the files and git's copy of them, about 1.7 GB
today). Check with `df -h /dev/shm`, and use a folder on a disk with room if it doesn't fit. Without `ICESUITE_SITE` the
tool uses `~/icesuite-site`; don't publish from that one.

Create the F-Droid keystore once, before the first Android publish:
```bash
tools/icesuite.py fdroid-keygen --dir ~/icesuite-fdroid-key
```

### Pushing
`push` uses the site checkout's `origin` (`https://github.com/Stealthx3/icesuite-test.git`, or `$ICESUITE_REMOTE`,
for example `git@github.com:Stealthx3/icesuite-test.git`).

The guest has the signing keys but no GitHub login, so it signs and the host pushes. Once `check` is clean in the guest,
copy the whole site folder to the host, `.git` included: it holds the commit `sync` started from, which the push guard
compares with the live site, and the releases to delete after the push. On the host, in an `icesuite-release` checkout at
the same commit as the guest's:
```bash
export ICESUITE_SITE=$(mktemp -d /dev/shm/icesuite-XXXXXX)/site
rsync -a <guest>:<the guest's ICESUITE_SITE>/ "$ICESUITE_SITE"/
tools/icesuite.py check && tools/icesuite.py push
```
Then delete both copies. If `push` says someone else published first, start again in the guest with a fresh copy. A
fine-grained token limited to `icesuite-test` in the guest would work too, without the copy.

## Each format

### Flatpak
Build with `flatpak-builder --repo=$HOME/fp-repo …` as usual, then:
```bash
tools/icesuite.py publish-flatpak --app icefin-player --src-repo ~/fp-repo \
  --version 0.1.0-alpha.3 --commit abc1234
tools/icesuite.py publish-flatpak --app icebreaker --src-repo ~/icebreaker-repo \
  --version 0.5.0 --commit def5678
```
It copies the app ref and its extensions (`.Locale`; `.Debug` only with `--with-debug`) for every arch and branch in
the source repo (narrow with `--arch`, `--branch`), signs each commit, and updates the summary and the shared appstream
for all apps. `flatpak.prune_depth` (3) keeps the last three commits of each ref so `flatpak update --commit=` can roll
back.

**From CI: `flatpak.yml`.** Apps build with the reusable workflow instead of by hand:
```yaml
jobs:
  flatpak:
    uses: Stealthx3/icesuite-release/.github/workflows/flatpak.yml@<sha>
    with:
      manifest: flatpak/io.github.stealthx3.icefinplayer.yml
      app-id: io.github.stealthx3.icefinplayer
      runtime: kde-6.11                 # tag of ghcr.io/flathub-infra/flatpak-github-actions
      arches: '["x86_64"]'              # '["x86_64", "aarch64"]' builds aarch64 under QEMU
      run-tests: true
      lint-allow: metainfo-missing-screenshots   # flatpak-builder-lint errors this app accepts
```
It builds each arch in Flathub's builder container, runs the manifest's tests in the build sandbox, merges the arches
into one OSTree repository and uploads it as one artifact (`flatpak-repo`, the manifest's `release.artifacts.flatpak`:
`flatpak-repo.tar` and `SHA256SUMS`), plus a `.flatpak` bundle per arch for testers. `flatpak-builder-lint` checks the
manifest and that repository; any error not in `lint-allow` fails the run, and a linter crash is never a pass. The
artifact's GitHub digest is the `artifact-digest` output. Unpack the tar and pass the folder as `--src-repo`.
`flatpak-test.yml` proves all of it on `samples/flatpak-hello` (`tools/test-flatpak-artifact.sh` publishes the
artifact into a throwaway site, installs the app from it and runs it).

**Release channels.** A build on a branch other than `flatpak.default_branch` (`master`) is a release channel, such as
`stable`: build it with `flatpak-builder --default-branch=stable` and publish with `--branch stable`. It gets its own
record (`flatpak@stable` in `meta/builds.json`), its own `<app-id>-stable.flatpakref` and its own block on the page, so
test builds published on `master` afterwards never replace it. Users install it with
`flatpak install --user icesuite-test <app-id>//stable`.

**The default `.flatpakref` and retiring a branch.** Every publish rewrites each app's `flatpak/<app-id>.flatpakref`.
It installs the app's default branch: the catalog's `formats.flatpak.default_branch` (IceFin Player: `stable`), else the
branch its `master` is end-of-life-rebased to, else `master`. To retire a branch or an old app ID, send its people to
another ref; `flatpak update` then moves existing installs:
```bash
tools/icesuite.py move-flatpak --app icefin-player --from app/io.github.stealthx3.IcefinPlayer/x86_64/master \
  --to app/io.github.stealthx3.icefinplayer/x86_64/stable
```
It adds one signed commit with the same files and the marker (`ostree.endoflife-rebase`), and deletes nothing. **One
rename only:** after two in a row Flatpak doesn't move the app's data folder, and people start with an empty profile.
So when a branch moves on, first point everything that leads to it at the new ref, then move the branch itself. `check`, `push` and
every `publish-…` refuse a site where a rename leads to a ref that is missing or moved on itself. The tool reads the marker on every site build, keeps it in
`meta/builds.json` (so a publish without ostree keeps it), shows the branch as retired on the page and in `check`,
and refuses to publish onto it unless `--unretire` is given.

### Debian / Ubuntu
```bash
tools/icesuite.py publish-deb --app icefin-player --commit abc1234 dist/*.deb
```
Packages go to `apt/pool/main/<app>/`. The tool regenerates `Packages` for each architecture in
`config.json` (`amd64`, `arm64`; `Architecture: all` packages appear in each) and signs `Release`. It keeps the
newest `apt.keep_versions` (2) of each package and architecture. Version the packages so they sort in order
(`0.1.0~alpha3`, not `0.1.0-alpha3`, sorts before `0.1.0`).

### Android
APKs must be signed with the app's own release key, the same key every time, or Android refuses the update.
```bash
tools/icesuite.py publish-apk --app some-app --commit abc1234 app/build/outputs/apk/release/app-release.apk
```
The tool writes F-Droid metadata from the catalog, runs `fdroid update`, keeps the newest `fdroid.keep_versions`
(3), and records the repository fingerprint on the page. `formats.android.package` in the catalog must match the APK's
application ID. The version code must go up with every build.

### Windows
```bash
tools/icesuite.py publish-windows --app some-app --version 0.1.0-alpha.3 --commit abc1234 \
  --installer-meta installer.json SomeApp-Setup.exe
```
`installer.json` comes with the installer from `windows.yml`: which scopes that very file obeys, proven by installing
it. Without it the installer is listed, but the manager can't install it. Everything is checked before the upload, so a
refused publish changes neither the release nor the feed.
Installers can be over Pages' 100 MB file limit, so they go to a GitHub pre-release on `icesuite-test`, tagged
`<app>-v<version>` (the tool keeps the newest `windows.keep_releases`, 3). The site gets `windows/<app>.json`,
the per-app Windows feed (version 1, [docs/WINDOWS-FEED.md](WINDOWS-FEED.md)) that the IceSuite manager and an
app's own updater read. Each publish adds a release at the top and keeps the newest 3; the feed is checked against
`schemas/windows-feed-v1.schema.json` before it is written, and `check` validates every feed on the site.
Options: `--arch` (default: `arm64` when the file name says so, else `x64`), `--min-manager` (default
`formats.windows.min_manager_version`, else `1.0.0`), `--notes-url` (default `formats.windows.notes_url`, else the
GitHub release), and `--signed` together with `--publisher-subject "CN=…"`. Test installers are not code-signed yet (SignPath comes later).

### Container images
Apps build with the reusable `image.yml` (each platform on a native runner, an SBOM and a provenance attestation,
credentials only as BuildKit secrets in `build-secrets`, a Trivy scan that fails on fixable vulnerabilities at
`scan-severity`, default `CRITICAL`). It pushes nothing: its artifact (`image`) holds one OCI archive per platform,
`image.json` and `SHA256SUMS`. The central publisher then runs
```bash
tools/icesuite.py publish-image --app icerom --artifact-zip artifact.zip --expect-digest sha256:… --version …
```
It checks `SHA256SUMS`, refuses an image name not in the catalog's `formats.image.images` and archives that disagree
with `image.json`, assembles one index over every platform's manifests and attestations, pushes it with
`skopeo copy --all --preserve-digests` to `<image>:test` (the only tag before P3; never `latest` or `stable`) and records
the index digest once the registry's tag resolves to it. The page shows `docker pull <image>:test` and the
digest. `image-test.yml` proves it on `samples/image-hello` against a local registry (`--registry-override`, for
tests only). The live job logs in to GHCR with `GHCR_PUSH_TOKEN` from the `test-channel` environment.

### Jellyfin plugins
```bash
tools/icesuite.py publish-jellyfin --app icetube --channel alpha --version 0.1.0-alpha.1 --commit abc1234 \
  --changelog-file CHANGELOG-0.1.0-alpha.1.md \
  icetube_0.1.0.1.zip icetube-fetcher_0.1.0-alpha.1_linux-x64.tar.gz icetube-src_0.1.0-alpha.1.tar.gz SHA256SUMS
```
Plugins are published to two channels, **alpha** and **beta**, each with its own repository URL
(`jellyfin/alpha/manifest.json`, `jellyfin/beta/manifest.json` on Pages). One manifest per channel lists every
IceSuite Jellyfin plugin, so a new plugin needs no new repository. Users add the URL under Dashboard → Plugins →
Repositories.

- **Files.** Exactly one plugin `.zip`, plus optional helper and source `.tar.gz` bundles and `SHA256SUMS`. They go
  to a GitHub pre-release on `icesuite-test` tagged `<app>-v<version>` (for example `icetube-v0.1.0-alpha.1`), as
  for Windows. The manifest gets the zip's URL and its MD5 (Jellyfin checks MD5).
- **Version mapping.** `--version` is SemVer and its pre-release tag must match `--channel`. Alpha `N` becomes
  plugin version `X.Y.Z.N` and beta `N` becomes `X.Y.Z.(100+N)` (N from 1 to 99), so a beta outranks the alphas of
  the same `X.Y.Z` and the next `X.Y.Z` outranks both.
- **Retention.** The newest `jellyfin.keep_versions` (3) versions per app and channel stay in the manifest; the
  older pre-releases are deleted with their tags.
- **Target ABI.** `--target-abi`, default `formats.jellyfin.target_abi` from the catalog (`12.0.0.0`).
- **Plugin image.** `formats.jellyfin.image` is copied to `jellyfin/images/<app>.png` and linked as `imageUrl`.
- **From CI.** The app's own repository runs this from its release workflow: it checks out `main` here with a
  fine-grained token limited to `icesuite-test` (Contents: read and write), then runs `sync`,
  `publish-jellyfin … --push`. Jellyfin manifests are not signed, so no signing key is needed. `--dry-run` skips
  GitHub and only writes the site files.

## Check and push
```bash
tools/icesuite.py check      # size budget and everything published
tools/icesuite.py push
```
`push` refuses if the site is over `site_limit_mb` (950 MB) or any file is 100 MB or more, then commits the whole site
as one parentless commit and force-pushes it with a lease. If someone published since your `sync`, the push is
refused (exit code 75, which no other failure gives) instead of overwriting their build: `sync --force`, publish again,
push. `tools/publish-retry.sh` does that for CI. Pages redeploys in about a minute.

Add `--push` to a `publish-…` command to do it in one step.

`check`, `publish-flatpak` and `push` say how much room the site has left, and warn once it reaches `site_warn_mb`
(800 MB). A Flatpak release with a new web engine adds about 100 MB.

Every build record (`meta/builds.json`, `meta/history.json`) and every gh-pages commit message carries
`icesuite-release@<commit>` (`Tool: …` in a commit message, with `-m` too). `+dirty` means the checkout had uncommitted
changes, or new files where the tool reads them. `copy-of-icesuite-tool@…` is a copy of this version in another
repository. **No stamp at all** on a build or commit after 31 December 2026 means a copy from before the stamp, such as
icesuite-test's old one, published it. `check` lists every build by the tool that wrote it. The stamp names the tool that
published the build, not one that later rebuilt the site.

## Release manifest
An app's `.icesuite.json` carries a `release` section, owned by this repository as an icesuite-devkit plug-in
(`package.json` points devkit at `schemas/release.schema.json`). `examples/release.icesuite.json` is a full example.
- `tools/icesuite.py check-manifest <path/to/.icesuite.json>` validates the section against the schema and the
  catalog (app, formats, Flatpak ID, Jellyfin GUID, `stable` channel); it needs no site and no keys.
- Every `publish-…` command takes `--checks-file F` (JSON list of `{name, conclusion, url}`; it refuses unless all
  are `success`) and `--artifact-zip F` (the artifact as downloaded): it computes that file's sha256 itself and
  records it, and with `--expect-digest sha256:<hex>` (GitHub's digest) it refuses when the two differ. A digest is
  never taken from the caller. The content published must come from that zip: `publish-flatpak --artifact-zip`
  publishes from the zip itself (no `--src-repo` beside it), and the other formats refuse any file that isn't one of
  the zip's files byte for byte.

## Publishing from CI (the central publisher)
Apps don't hold the test keys. Their CI builds and tests, uploads the artifact the manifest names, and at the end
asks this repository to publish it:
```yaml
  request-publish:
    needs: [flatpak, smoke]           # every job behind release.checks
    if: github.event_name == 'push' && github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - env:
          GH_TOKEN: ${{ secrets.ICESUITE_PUBLISH_TOKEN }}   # Actions: read and write on icesuite-release only
        run: gh workflow run publish-test.yml -R Stealthx3/icesuite-release
               -f app=icefin-player -f run-id=${{ github.run_id }} -f commit=${{ github.sha }}
```
`publish-test.yml` then runs `tools/icesuite.py verify-run`, which takes only those three values and checks
everything else with GitHub's own records, refusing on the first failure:
1. the run is one of the app's repository (from the catalog's `repo`) and built that commit (full SHA);
2. it ran on the default branch for a push or a dispatch (never a pull request or a fork), and the commit is on
   that branch (compare API);
3. it is the workflow `release.workflow` names, read from the app's `.icesuite.json` on the default branch, which must
   pass `check-manifest`;
4. every `release.checks` entry is a GitHub Actions check run that completed with `success` on the commit (so
   `request-publish` runs after them). A check the run itself made counts from that run only (its newest attempt),
   so a green rerun elsewhere can't cover a job that failed in this run; a check from another workflow counts by its
   newest run on the commit;
5. the artifact `release.artifacts.<format>` comes from that run only: the tool downloads it, computes its sha256 and
   refuses unless it equals the `digest` GitHub reports for it. The API token goes to the API host only, never on
   to the download's redirect.
Then `tools/publish-verified.sh` runs `publish-<format>` with `--checks-file`, `--artifact-zip` and
`--expect-digest`, so the digest is checked again where it is recorded, from the same bytes that are published.
Flatpak test builds are published on the default branch only (`--branch master`), never on `stable`. Live requests
dispatched from any ref but `main` fail. One publish runs at a time; GitHub keeps one pending request, so a third
cancels the second, and the app's next green `main` publishes again. Until the owner sets
up the `test-channel` environment (sitting queue 53), `dry-run` (the default) publishes into a throwaway site with a
throwaway key instead (images: a local registry). `tools/test-e2e.sh` covers every refusal against a local stand-in for the API
(`tools/fake-github.py`), the digest mismatch included. Formats wired so far: Flatpak and container images.

## Size budget
GitHub Pages allows 1 GB per site. Rough sizes today: IceFin Player's Flatpak (app + Locale, depth 3) about 220 MB.
IceBreaker bundles its own Java runtime: run `check` after its first publish and record its size here.
If `check` warns, lower `flatpak.prune_depth` to 1 or 2 first; deltas (`flatpak.static_deltas`) cost space and
are off.

## Troubleshooting
- `build-update-repo` stops at `opendir(refs/remotes)`: the tool creates the empty directories git drops; if you ran
  flatpak by hand, `mkdir -p flatpak/repo/refs/remotes flatpak/repo/refs/mirrors` in the site.
- `signing key … does not match the published public key`: `GNUPGHOME` points at the wrong keyring.
- Flatpak clients see the new build a few minutes late: Pages caches files for up to 10 minutes.
- A test run of the whole flow: `tools/test-e2e.sh` (throwaway keys, nothing leaves the machine).
