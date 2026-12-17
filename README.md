# icesuite-release

Release tooling for IceSuite: the publishing tool, the app catalog and the reusable CI workflows behind the test
channel ([`icesuite-test`](https://github.com/Stealthx3/icesuite-test), install page
<https://stealthx3.github.io/icesuite-test/>) and, from P3, the stable channel (`icesuite-stable`).

Testers never need this repository: they add the remotes from the install page once. This repository is for
publishers and for the apps' CI.

## Goals

- One versioned home for the tool (`tools/icesuite.py`), the catalog and the reusable workflows, so each app stops
  carrying its own copy.
- Every IceSuite format from one tool: Flatpak, APT, F-Droid, the per-app Windows feed, the Jellyfin plug-in
  repository and, later, container images.
- Two channels, test and stable, each with its own key. Nothing reaches stable without the owner's approval.
- No build is published until its checks pass.

Done when 1.0 is tagged: see [docs/PLAN.md](docs/PLAN.md).

## Screenshots

The tool has no interface of its own. How a test build reaches the test channel ([P2 design](docs/P2-DESIGN.md)):

![From an app's CI through the central publisher to the test channel](docs/images/publishing-flow.svg)

## Features

- `tools/icesuite.py`: `sync`, then `publish-flatpak`, `publish-deb`, `publish-apk`, `publish-windows` or
  `publish-jellyfin`, then `push` (one parentless commit to the site's Pages branch, refused if someone published
  since your `sync`).
- `catalog/<app>.json`: one file per app, with its IDs per format. A publish whose ID differs from the catalog stops.
- `tools/test-e2e.sh`: an end-to-end test of every format with throwaway keys, run by CI on every pull request.

## Layout

```
config.json            the test channel: site URL, site repository, signing key fingerprint, retention
catalog/<app>.json     one file per IceSuite app: name, links, package IDs per format
icons/                 app icons used on the page and in .flatpakref files
keys/icesuite-test.gpg the test channel's public OpenPGP key (Flatpak + APT)
tools/icesuite.py      the publisher
tools/test-e2e.sh      end-to-end test with throwaway keys (also run by CI)
docs/                  plan, publishing guide, adding an app, decision logs
```

## Documentation

- [Plan (replanned 17 Dec)](docs/PLAN.md)
- [Publishing builds](docs/PUBLISHING.md)
- [Adding an app](docs/ADDING-AN-APP.md)
- [Decision & action log](docs/DECISIONS.md), and [icesuite-test's earlier log](docs/DECISIONS-icesuite-test.md)
- [Changelog](docs/CHANGELOG.md)
- [Usage plan](docs/USAGE-PLAN.md) and the [standards this repository follows](docs/standards/)

## License

MIT. See [LICENSE](LICENSE).
