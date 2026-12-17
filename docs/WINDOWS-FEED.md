# The per-app Windows feed, version 1

What the IceSuite manager reads to install and update one app on Windows. Each channel's site has one file per app,
`windows/<app>.json`. `tools/icesuite.py publish-windows` writes it, and the installers themselves sit on a GitHub
release (they can be over the Pages file limit). Schema: [`schemas/windows-feed-v1.schema.json`](../schemas/windows-feed-v1.schema.json).

```json
{
  "feedVersion": 1,
  "app": "example-app",
  "name": "Example App",
  "channel": "test",
  "homepage": "https://github.com/Stealthx3/example-app",
  "updated": "2026-12-20T12:00:00Z",
  "releases": [
    {
      "version": "0.2.0-alpha.1",
      "commit": "abc1234",
      "published": "2026-12-20T12:00:00Z",
      "notesUrl": "https://github.com/Stealthx3/example-app/blob/main/docs/CHANGELOG.md",
      "releaseUrl": "https://github.com/Stealthx3/icesuite-test/releases/tag/example-app-v0.2.0-alpha.1",
      "minManagerVersion": "1.0.0",
      "signed": false,
      "installers": [
        {
          "arch": "x64",
          "type": "exe",
          "name": "ExampleApp-Setup-x64.exe",
          "url": "https://github.com/Stealthx3/icesuite-test/releases/download/example-app-v0.2.0-alpha.1/ExampleApp-Setup-x64.exe",
          "sha256": "<64 hex digits>",
          "size": 48213504
        }
      ]
    }
  ]
}
```

## Fields

| Field | Meaning |
| --- | --- |
| `feedVersion` | Always `1` for this format. A manager refuses a feed version it doesn't know. |
| `app`, `name` | The catalog slug and the display name. |
| `channel` | `test` or `stable`; the same app has one feed per channel site. |
| `updated` | When the feed was last written. |
| `releases` | Newest first; the newest 3 are kept (`windows.keep_releases`). |
| `version` | The app's version (SemVer, build metadata allowed). |
| `published` | When this release was published. |
| `notesUrl` | Release notes for this version. |
| `releaseUrl` | The GitHub release holding the installers. |
| `minManagerVersion` | The lowest IceSuite manager version that can install this release. |
| `signed` | Whether the installers are Authenticode-signed. Test builds are unsigned until SignPath is in. |
| `installers` | One per architecture and type: `arch` (`x64`, `arm64` or `neutral`), `type` (`exe`, `msi`, `msix` or `zip`), the HTTPS `url`, `sha256` and `size` in bytes. |

## How a manager picks a release

Take the first release in `releases` whose `minManagerVersion` the manager meets and that has an installer for the
machine's architecture (or `neutral`). Download it, check its size and SHA-256 against the feed, and only then run it.

## Changes

Version 1 is frozen from 20 December 2026. New optional fields may be added (managers ignore fields they don't know);
anything else needs `feedVersion: 2` and a new schema file beside this one. Feeds written before v1 (a single entry
with `files`) are replaced by the next publish, and `check` reports them.
