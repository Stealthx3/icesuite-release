# icesuite-release plan (replanned 17 Dec 2026)

**Status: replanned.** Work started on 17 December, two weeks after the binding plan's start (7 December). The scope,
design and decisions of the binding plan (IceSuite planning folder, `plan/components/release.md`) are unchanged. Only
the order and the dates move, so the most urgent users are served first:

1. **IceTube's alpha** waits for the Jellyfin plug-in channel. IceTube's gate batches finish on 19 December, and the
   owner's verdict comes on 23 December.
2. **The Windows pipeline (WS2)** needs the Windows feed v1 (master plan milestone 20 December) and should be ready
   around 24 December.
3. **IceFin Player's stable channel** keeps using the interim `stable` branch on `icesuite-test` until
   `icesuite-stable` is live, so P3 can follow WS2.

## Phases

| Phase | Dates | Work | Gate |
| --- | --- | --- | --- |
| P0 Move in | 17–18 Dec | `icesuite-test` PR #3 (`feat/jellyfin-plugins`) brought up to date with `main` and sent for merge. The tool, catalog, icons, public key, docs and end-to-end test copied into this repository; this repository becomes the source of truth for them | The end-to-end test passes here in CI, and the `icesuite-test` page, address and remotes are unchanged for testers |
| P1 Jellyfin channel | 17–19 Dec | `publish-jellyfin` (from PR #3); reusable `jellyfin-plugin.yml` (build the .NET plug-in, zip it, checksum); an end-to-end case against a Jellyfin 12 container | A Jellyfin 12 server installs a test plug-in from the repository address, in CI and in a lab guest. IceTube can publish its alpha before the owner's verdict on 23 Dec |
| P4 Windows feed v1 | 19–20 Dec | The per-app Windows feed v1 and its JSON schema; the tool validates every feed it writes; the `windows.yml` stub (build job only) | The feed validates against its schema and WS2 can start on it (milestone 20 Dec) |
| WS2 Windows pipeline | 20–24 Dec | `windows.yml` gains the installer and publish steps: unsigned test builds published into the test channel's Windows feed. A signing step is present and **switched off** until SignPath is in. Proved with a sample Qt app and a sample Compose app | Both samples build and package in CI and appear in the test feed. Both installers from CI install per-user, pass their self-test and uninstall cleanly in the Windows 11 lab guest (done 17 Dec, DECISIONS) |
| P2 Publishing from CI | 17 Dec – 2 Jan (design: [P2-DESIGN.md](P2-DESIGN.md)) | The release manifest; `flatpak.yml`, `image.yml`, `publish-test.yml`. IceFin Player and IceBreaker move to them through their own sessions; IceBreaker's Flatpak workflow fixed | A commit to IceFin Player's `main` reaches the test channel with nobody at the lab guest; IceBreaker's Flatpak build runs again |
| P3 Stable channel | 28 Dec – 6 Jan | Stable keys (a sitting with the owner), the `icesuite-stable` site, `promote` and `promote-stable.yml` behind a GitHub environment the owner reviews; the interim `stable` branch migrates. **Signed Windows feeds:** each `windows/<app>.json` gets a detached signature beside it (`windows/<app>.json.sig`, made with that channel's key), and the IceSuite manager (WS8) verifies it against the channel's public key before trusting any `sha256` in the feed. No schema change. **Build provenance (from P2d):** today the publisher trusts that the run of `release.workflow` built its artifact with this repository's `flatpak.yml` or `image.yml`; P3 checks it, from the run's `referenced_workflows` (this repository's workflow at a known commit) or from build attestations, before `promote` accepts a build | A sample app promoted end to end, re-signed, installed in a lab guest from the stable remote |
| P0b Clean-up in `icesuite-test` | After P2 | `icesuite-test`'s `main` keeps only its README (pointing here), the public key and the site; the tool and catalog copies there are removed | Every publisher uses this repository; the page is unchanged |
| 1.0 | After P3 | Tag 1.0 (the owner's) | All gates above passed |

## What changed from the binding plan

- **The order:** P4 (the Windows feed) moves ahead of P2 and P3, because WS2 is dated 24 December and needs it.
- **Tag 1.0 moves to after P3.** The binding plan tags 1.0 at P4; with P2 and P3 still open on 20 December, 1.0
  would be tagged before publishing from CI and the stable channel exist. The feed's v1 schema is still frozen on
  20 December, so WS2 builds on a fixed format. The tag is the owner's call either way.
- **The tool is copied, not moved with its history.** `icesuite-test`'s history has commits written by GitHub
  with the account's profile name. Each copied file names its source commit in the decision log.
- **Clean-up in `icesuite-test` waits (P0b)**, so IceFin Player's and IceBreaker's publishing keeps working while
  they move here in P2.
- **Code signing waits** (owner, 17 Dec: "start signpath later"). WS2 publishes unsigned test builds; the SignPath
  Foundation application is a later owner item, not a blocker.

## Waiting on the owner

Parked in the IceSuite sitting queue under icesuite-release:

- **The Windows installer format** (asked when WS2 starts). WS2 starts on the recommended default and can switch.
- **The stable-key sitting** (P3).
- **Applying to SignPath Foundation** (later).
