# CLAUDE.md — icesuite-release

IceSuite's release tooling: the publishing tool (`tools/icesuite.py`, Python standard library only), the app catalog
and the reusable CI workflows behind the test channel (`Stealthx3/icesuite-test`) and, from P3, `icesuite-stable`.
Read `docs/USAGE-PLAN.md` (its handoff note first), then `docs/PLAN.md` and `docs/DECISIONS.md`.

## Standards (vendored in docs/standards/)
- `TOKEN-USAGE-OPTIMIZATION-STANDARD.md` v1.3: route work per `docs/USAGE-PLAN.md`; agents in `.claude/agents/`.
- `PII-REDACTION-STANDARD.md` v1: placeholders only; `icesuite pii scan` before every push. Allowlist in
  `.pii-redaction.json` (four-part plugin versions, throwaway test addresses).
- `REPO-STRUCTURE-STANDARD.md` v1.1: `icesuite repo-check check`; log decisions with `icesuite repo-check log`.
- `VM-LAB-STANDARD.md` v1.4: build and test only in CI or the lab guest (`lab.env`, pool `VMDisks`), never on the
  host; at most 3 IceSuite guests at once; shut yours down after each unit of work.

`icesuite` is icesuite-devkit 1.1.0 (`node ../icesuite-devkit/bin/icesuite.mjs`), pinned in `.icesuite.json`.

## Test
- `tools/test-e2e.sh`: every format with throwaway keys and a local stand-in for GitHub (CI: `test`).
- `tools/test-jellyfin-install.sh <zip> <version>`: a real Jellyfin 12 installs a plugin from a channel (CI: `jellyfin`).
- `windows-test`: the sample Qt and Compose apps through `windows.yml` (CI only).
- `flatpak-test`: the sample Flatpak through `flatpak.yml`, then published, installed and run (CI only).

## Rules
- Branch, then commit; every change through a pull request. Public identity repo-locally: `Stealthx3`,
  `6005279+Stealthx3@users.noreply.github.com`. No force-pushes, history rewrites or `git reset --hard`.
- Owner-only: tags and releases, publishing to stable, app IDs and licences, GitHub settings and secrets, phase gates.
- Never push to `icesuite-test`'s `gh-pages` without checking it hasn't moved (the tool's `sync` and push guard do).
- Keys never go in a repository; CI uses GitHub environment secrets only.
- Never read by default: `**/bin/`, `**/obj/`, `**/build/`, `.gradle/`, `.kotlin/`, `dist/`, full CI logs.
