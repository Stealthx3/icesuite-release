# Changelog

All notable changes to this project are documented here. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow [SemVer](https://semver.org/).

## [Unreleased]

### Added

- Project structure per REPO-STRUCTURE-STANDARD.
- The publishing tool, catalog, icons, public key, docs and end-to-end test, moved in from `icesuite-test`, with the
  Jellyfin plug-in format (`publish-jellyfin`) from its `feat/jellyfin-plugins` branch.
- The replanned plan, `docs/PLAN.md`.
- The per-app Windows feed v1 (`schemas/windows-feed-v1.schema.json`, `docs/WINDOWS-FEED.md`): `publish-windows`
  writes and validates it, `check` validates every feed; `--arch`, `--min-manager`, `--notes-url`, `--signed`.
- The reusable `windows.yml` stub (build job only).
- WS2: `windows.yml` packs an Inno Setup per-user installer, installs it silently, runs the app's self-test,
  uninstalls it and publishes into the test channel's Windows feed (or a validated dry run). Signing step switched off
  until SignPath. Sample Qt and Compose apps in `samples/`.
- P2a: the release manifest schema (`schemas/release.schema.json`, a devkit plug-in section via `package.json`),
  `check-manifest`, the optional catalog `repo` field, and `--checks-file` / `--artifact-digest` on `publish-…`.
- P2b: the reusable `flatpak.yml` (arch matrix with QEMU, sandbox tests, one merged OSTree repository artifact,
  `flatpak-builder-lint` with an allow-list, actions pinned by SHA), `samples/flatpak-hello` and its CI proof
  `flatpak-test.yml` with `tools/test-flatpak-artifact.sh`.
- P2c: the central publisher `publish-test.yml`: `verify-run` (the five checks from GitHub's records, the artifact's
  sha256 computed and compared with GitHub's digest), `tools/publish-verified.sh` (dry run until the test-channel
  environment exists), `tools/fake-github.py` and the end-to-end cases for every refusal.
- `flatpak.yml` verifies the static docker download against a pinned sha256; the README shows the publishing flow.
- P2d: the reusable `image.yml` (native per-platform builds, SBOM, provenance, BuildKit secrets, Trivy) and
  `publish-image` (one index from the per-platform archives, pushed by digest with skopeo, tagged `test`), the
  `image` format in the catalog, manifest check, page and central publisher; `image-test.yml` proves it against a
  local registry with `tools/test-image-artifact.sh`.
- `prove-installer.ps1` checks the uninstall entry in both scopes (the exact command, the uninstaller's place, its `.dat`
  and `.msg`) and uninstalls with it; `tools/windows/test-prove-installer.ps1` shows each check refusing a wrong entry.
- `tools/publish-retry.sh`: `windows.yml` publishes again only after losing a race (`push` now exits 75 for that), not
  when the publisher refused.
- `tools/ci-log.sh`: only what failed in a CI run (failed jobs and steps, the lines before each error).
- The manager's feed fields inside Windows feed v1: `installers[].silentArgs`, `scopes`, `identity` and the top-level
  `publisher`, with an exact list of installer switches; `publish-windows --installer-meta` and `--publisher-subject`;
  `tools/windows/prove-installer.ps1` proves which scopes each installer obeys and writes `installer.json`, which
  counts only for that exact file and version; the installer file carries the app's name and version, and its uninstall
  key is always `IceSuite.<app>_is1` (`windows.yml`'s `app-id` input is gone);
  `windows/index.json` (`schemas/windows-index-v1.schema.json`) regenerated from the feeds on every site build and
  checked by `check`; shared fixtures in `schemas/examples/`. The installer script allows `/ALLUSERS` and
  `/CURRENTUSER` on the command line.
- Every `meta/builds.json` and `meta/history.json` entry and every gh-pages commit message names the tool that wrote
  it (`icesuite-release@<commit>`, `+dirty` with uncommitted changes, `copy-of-icesuite-tool@…` from another
  repository's copy), so a publish from a stale copy shows.
- `formats.flatpak.default_branch` in the catalog (IceFin Player: `stable`): the default `<app-id>.flatpakref` follows
  it, or a `master` end-of-life rebase, instead of always the `master` record. A retired (end-of-life) branch is shown
  as retired on the page and in `check`, and `publish-flatpak` refuses it without `--unretire`.

- `move-flatpak` sends the people on a retired branch or old app ID to another ref with one signed commit. `check`,
  `push` and every `publish-…` refuse a rename that leads to a ref that is missing or moved on itself, because Flatpak
  then leaves the app's data behind.

### Changed

- Publishing starts from a fresh copy of the site in `/dev/shm`, signed in the guest and pushed from the host
  (`docs/PUBLISHING.md`).
- `push` no longer asks git to negotiate: it printed a harmless "push negotiation failed" and saved nothing.
- `check`, `publish-flatpak` and `push` say how much room the site has left and warn from `site_warn_mb` (800 MB) on,
  instead of from 80% of the limit. The refusal above 950 MB is unchanged.
- `publish-…`: `--artifact-digest` is replaced by `--artifact-zip` (the tool computes the digest it records) and
  `--expect-digest` (GitHub's, refused on a mismatch).
