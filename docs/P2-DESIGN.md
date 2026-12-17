# P2 design: publishing from CI

Status: **proposed, 17 Dec 2026.** P2 of [PLAN.md](PLAN.md). Its gate: a commit to IceFin Player's `main` reaches
the test channel with nobody at the lab guest, and IceBreaker's Flatpak build runs again. The binding plan's design
(release manifest, `flatpak.yml`, `image.yml`, `publish-test.yml`) is kept. This file settles how, from an inventory of
the apps' CI on 17 December.

## What the apps do today

| App | Builds with | Publishes | Notes |
| --- | --- | --- | --- |
| IceFin Player | `icefin-flatpak.yml`: flatpak-builder action v6.8 in the `kde-6.11` container, x86_64 only, `run-tests: true`, plus an HDR protocol test job | The rolling `nightly` pre-release (deleted and recreated on every green `main`) | No `flatpak-builder-lint` |
| IceBreaker | `flatpak.yml`: the Flathub offline build in `freedesktop-26.08`, x86_64 and aarch64 (QEMU), then a lint job that fails on any error but one allowed exception | Nothing from CI | The repository is now `icebreaker-client`, so the guard matches and the build runs again (last green run 17 Dec). The binding plan's "fix IceBreaker's Flatpak workflow" is already done |
| IceRom | `build.yml`: native amd64 and arm64 runners, build-push-action by digest, merged with `imagetools`, SBOM, provenance; cosign only for Docker Hub; scan in a separate workflow | GHCR and Docker Hub, still under upstream names | Upstream's workflow, never run in IceRom's repository; its credential build-args become `ENV` in `docker/Dockerfile`, so they'd persist in any image built with them (logged for IceRom 3.0.0, Phase 4b) |
| IceSignal | `docker-images.yml` (five images, QEMU, push on `main`) and `release.yml` (tags) | GHCR, tags only, upstream names in `release.yml` | No scan, SBOM or SHA pinning |
| IceTube | `release.yml`: its plugin job, then `publish-jellyfin` from `icesuite-test` | `icesuite-test` pre-releases and manifests | Moves to `jellyfin-plugin.yml` and this repo's tool (P1 done) |

## Decisions proposed

### 1. The release manifest is a devkit plug-in section

The `release` section of an app's `.icesuite.json` is owned by icesuite-release as an icesuite-devkit plug-in, the way
icesuite-forkkit owns `fork`. This repository gains a `package.json` with
`"icesuite": { "sections": { "release": "schemas/release.schema.json" } }`, so devkit validates the section with no
change to devkit itself. Apps list `"plugins": { "icesuite-release": "<version>" }`.

```json
"release": {
  "app": "icefin-player",
  "channels": ["test"],
  "checks": ["flatpak / build", "flatpak / hdr", "walk / smoke"],
  "smokeWalk": "walk / smoke",
  "workflow": ".github/workflows/icefin-flatpak.yml",
  "artifacts": { "flatpak": "flatpak-repo" },
  "flathub": false,
  "formats": {
    "flatpak": { "id": "io.github.stealthx3.icefinplayer", "manifest": "flatpak/io.github.stealthx3.icefinplayer.yml",
                 "runtime": "kde-6.11", "arches": ["x86_64"], "tests": true },
    "image":   { "images": [{ "name": "ghcr.io/stealthx3/icerom", "dockerfile": "docker/Dockerfile", "target": "full-image" }],
                 "platforms": ["linux/amd64", "linux/arm64"] },
    "jellyfin": { "project": "src/IceTube.Plugin", "guid": "e90a41f1-a024-4d75-a12e-e9ba0069c109" },
    "windows": { "build": "…", "output": "…", "exe": "…" }
  }
}
```

- `workflow` is the only workflow whose runs may be published, and `artifacts` names the artifact per format.
- `checks` are the names of check runs on the commit, `smokeWalk` must be one of them, and publishing refuses
  without it (binding plan).
- Every ID in `formats` (`flatpak.id`, `jellyfin.guid`) is checked against `catalog/<app>.json`, and a difference
  stops the publish. The catalog stays the single source of IDs.
- `tools/icesuite.py check-manifest <path/to/.icesuite.json>` validates the section with the same stdlib validator
  as the Windows feed, so the workflows don't need Node.

### 2. One central publisher, not keys in every app repository

Reusable workflows run in the calling repository, so publishing from each app's CI would put the test OpenPGP key
and the F-Droid keystore into an environment in **every** app repository (personal accounts have no organisation
secrets). Instead:

- Each app's CI builds and tests with the reusable `flatpak.yml`, `image.yml`, `jellyfin-plugin.yml` or `windows.yml`,
  and uploads the result as an artifact. At the end, a small `request-publish` job asks icesuite-release to publish
  it (`workflow_dispatch` of `publish-test.yml`, with app, repository, run ID and commit).
- `publish-test.yml` runs **here**, in an environment `test-channel` that only `main` can use, and holds the test keys
  in that one place. It does not trust the caller: of the dispatch inputs it uses only the app slug, the run ID and
  the commit, and it checks every one of them before anything is published:
  1. **The run belongs to the app's repository.** The repository comes from the catalog (`catalog/<app>.json` gains
     `repo`, e.g. `Stealthx3/icefin-player`), never from the caller. The run is fetched through that repository's API
     by ID, and its `head_sha` must equal the given commit.
  2. **The run comes from the app's default branch.** Its event is `push` or `workflow_dispatch`, its `head_branch`
     is the default branch, and its head repository is the app's own (never `pull_request`, never a fork). The
     commit must also be on the default branch: the compare API between the commit and the branch reports
     `behind_by` 0 or `identical`.
  3. **The run is the named workflow.** Its `path` must equal `release.workflow` in the app's manifest (read from
     the app's default branch, not from the caller), so another workflow in the app's repository can't supply the
     artifact.
  4. **The checks are green.** Every check run named in `release.checks` (the smoke walk included) is `success` on
     that commit.
  5. **The artifact is taken by name from that run only** (`release.artifacts.<format>`). Its digest is recorded in
     `meta/builds.json` next to the check runs (name, conclusion, URL), and P3's `promote` refuses a build without
     both.

  Then it checks the IDs against the catalog and publishes with `--push`.
- The app's token can only start workflows here (fine-grained, "Actions: read and write" on icesuite-release only),
  and cannot write code or read the keys. The same permission also lets its holder re-run or cancel this
  repository's workflow runs. That is accepted: a re-run publishes nothing that checks 1–4 don't allow, and a
  cancelled publish leaves the site as it was, because the push either lands whole or not at all.

The binding plan's decision ("the test keys go in a GitHub environment secret limited to `main`") holds. This only
chooses one environment over one per app. The same publisher serves P3's `promote-stable.yml`.

### 3. The reusable build workflows

- **`flatpak.yml`** (from IceFin Player and IceBreaker): flatpak-builder in the Flathub container named by `runtime`,
  an arch matrix (aarch64 through QEMU, as IceBreaker does), optional sandbox tests, `flatpak-builder-lint` with an
  allow-list of exceptions, and an exported OSTree repository as the artifact that `publish-flatpak --src-repo` reads.
  Actions are pinned by commit SHA.
- **`image.yml`** (from IceRom): native amd64 and arm64 runners, push by digest to GHCR only, merge with
  `imagetools`, SBOM and provenance attestation, and a Trivy scan that fails on fixable criticals. Credentials only as
  BuildKit secrets, never build-args. The output is the digest. `publish-image` (new tool command) tags that digest
  `:test` and records it in the catalog's build record. Images are never rebuilt for stable (P3).
  *As built (P2d, 17 Dec):* `image.yml` pushes nothing. It uploads each platform's OCI archive (with its SBOM and
  provenance) as the artifact, and `publish-image` in the central publisher assembles the index and pushes it by
  digest with `skopeo`. App repositories need no registry write access, and image bytes go through the same artifact
  digest check as every other format. See DECISIONS.

### 4. What moves, and through whom

| Change | Repository | Through |
| --- | --- | --- |
| `release` section, `flatpak.yml`, `request-publish`; retire the rolling `nightly` | IceFin Player | IceFin Player's session |
| `release` section, `flatpak.yml` with its lint allow-list, `request-publish` | IceBreaker | IceBreaker's session |
| Tool checkout from icesuite-release, then `jellyfin-plugin.yml` | IceTube | IceTube's session |
| `image.yml` | IceRom, IceSignal | Phase 2b (cleanup), with their image renames |

## Order of work

1. **P2a:** `package.json` (plug-in), `schemas/release.schema.json`, `check-manifest`, `--checks` recorded by every
   `publish-*`; e2e cases.
2. **P2b:** `flatpak.yml`, proved in CI on a sample Flatpak (a tiny app on the freedesktop runtime), lint included.
3. **P2c:** `publish-test.yml` (the central publisher) with the check-run verification, first as a dry run against
   a throwaway site. The live run waits for the owner's secrets.
4. **P2d:** `image.yml` and `publish-image`, proved against a local registry in CI.
5. The app moves through their sessions; the gate run is IceFin Player's next green `main`.

## Needs the owner

- Create the `test-channel` environment in icesuite-release (deployment branches: `main` only) with the test OpenPGP
  private key, the F-Droid keystore and its password, and a token that can push to `icesuite-test`. I never see
  the keys.
- A fine-grained token per publishing app ("Actions: read and write" on icesuite-release only), as a secret in that
  app's repository.
- For a private app (IceTube today): a token that can read its workflow artifacts ("Actions: read" on that
  repository only), in the `test-channel` environment. Public apps' artifacts need no extra token.
- The choice in decision 2 itself: one central publisher (recommended) or the test keys in every app repository.
