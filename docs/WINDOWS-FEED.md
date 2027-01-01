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
| `installers[].silentArgs` | *Optional, added 31 Dec.* How to run an `.exe` unattended: a list of arguments, never one string. Only on `exe`; the manager runs `msi`, `msix` and `zip` quietly itself. |
| `installers[].scopes` | *Optional.* The scopes the installer supports (`user`, `machine`) and the extra arguments each needs (`.exe` only; empty for `msi` and `msix`). The manager offers only these. |
| `installers[].identity` | *Optional.* Exactly one of `uninstallKey` (an `.exe`'s key name under `…\CurrentVersion\Uninstall`, no `\` or `/`), `productCode` (`.msi`) or `packageFamilyName` (`.msix`). The manager reads the installed version back from it. |
| `publisher` | *Optional, top level.* `{subject: "CN=…"}` of the signing certificate; absent until there is one. The manager pins the allowed subject per channel itself, so this never widens what it accepts. |

**Only listed switches.** `silentArgs` may hold `/VERYSILENT`, `/SUPPRESSMSGBOXES`, `/NORESTART`, `/NOCANCEL` and
`/SP-`; `scopes.user` only `/CURRENTUSER` and `scopes.machine` only `/ALLUSERS`. Exact spelling, no repeats, `.exe`
only, and nothing that takes a value (`/DIR=`, `/LOG=`, `/LOADINF=`). The schema states the list and the publisher
refuses anything else; the manager keeps the same list, so a new switch needs a manager release first. The fields come from icesuite-manager's `docs/FEED-PROPOSAL.md`, accepted on 31 December.

**Where they come from: a proof, not a declaration.** An Inno Setup installer declares `asInvoker` whatever it was
built with, so the file doesn't say whether it obeys `/CURRENTUSER`; only its build settings decide
(`PrivilegesRequired=lowest`, or `PrivilegesRequiredOverridesAllowed=commandline`). `windows.yml` therefore runs
`tools/windows/prove-installer.ps1` on every installer it builds. For each scope it installs with that switch, and
Windows must list the app in that scope and in no other (32-bit list included), with the right version; the self-test
must pass. The uninstaller run is the one in Windows' entry, because the manager runs
that command: it must be one quoted path to `unins<digits>.exe` with no arguments, directly in `InstallLocation`, with
a `.dat` beside it that isn't empty (an interrupted install leaves an empty one) and, if the uninstaller is signed, its
`.msg`. `UninstallString`, `InstallLocation` and `DisplayVersion` must be plain strings (`REG_SZ`), the only type the
manager reads. Within 10 seconds of the uninstall the entry, the app, the uninstaller and its `.dat` must be gone; a
folder that stays is only a warning. One more install for the current user, without `/DIR`, must land in the standard
folder, `%LOCALAPPDATA%\Programs\IceSuite\<name>`. If `/CURRENTUSER` isn't obeyed the build fails. `machine` is written only
if `/ALLUSERS` was obeyed. The result, `installer.json`, names the installer's sha256, and
`publish-windows --installer-meta installer.json` uses the fields for exactly that file: any other installer is listed
without them, and a proof that matches none of the files is refused. The proof also has to be of the version being published, and the
product name in the file has to equal the feed's `name`. All of this is checked before anything is uploaded.
`windows-test` runs it on installers built to ignore a switch and on an old one labelled as new, too.

**What the proof can't show.** It runs with administrator rights, which the manager never has: an installer or
uninstaller that needs them passes here, and only the lab can show that it fails for an ordinary user. Nor does it check
what the manager refuses besides: links in place of the folder, the uninstaller or its `.dat`, and folders it never
uninstalls from, such as `%LOCALAPPDATA%\Programs` itself or one that holds another app. The standard folder is proven
for the current user only, not for all users.

**The uninstall key is fixed.** `installer.iss` uses the AppId `IceSuite.<app>`, where `<app>` is the catalog slug, and
Inno Setup adds `_is1`: `IceSuite.icesuite-hello-qt_is1`. `publish-windows` refuses any other key, and the manager
builds the same one itself instead of trusting the feed.

**The installer file names its own version.** Its version information holds the app's name (`ProductName`), the whole
version as text (`ProductVersion` and `FileVersion`, such as `0.2.0-beta.1`) and `X.Y.Z.0` in the numeric fields, which
can't express a pre-release. `prove-installer.ps1` checks all of it on the built file, and the manager reads it before
running anything. Inno Setup may pad the strings with spaces, so compare them trimmed. `--signed` needs `--publisher-subject`, which writes
`publisher`. It stays while the feed lists a signed release; after a change of certificate, releases the old one signed
leave the feed.

## The channel index: `windows/index.json`

The manager's catalog in one fetch (`schemas/windows-index-v1.schema.json`). Every site build regenerates it from
the `windows/<app>.json` feeds, so it can't disagree with them, and `check` refuses one that does or that is missing. No app can have the slug `index`. Per app: `app`,
`name`, `summary` and `icon` (from the catalog; `icon` relative to the index, `../icons/<file>`), `feed` (relative,
`<app>.json`), and the newest release's `version` and `minManagerVersion`. `updated` is the newest feed's.

**Shared fixtures.** `schemas/examples/` holds a feed using every optional field, its index, and the switch lists
accepted and refused. icesuite-manager's tests copy them; `tools/test-e2e.sh` checks them.

## How a manager picks a release

Take the first release in `releases` whose `minManagerVersion` the manager meets and that has an installer for the
machine's architecture (or `neutral`). Download it, check its size and SHA-256 against the feed, and only then run it.

## Changes

Version 1 is frozen from 20 December 2026. New optional fields may be added (managers ignore fields they don't know);
anything else needs `feedVersion: 2` and a new schema file beside this one. Feeds written before v1 (a single entry
with `files`) are replaced by the next publish, and `check` reports them.
