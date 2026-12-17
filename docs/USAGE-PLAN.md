# Usage Plan — icesuite-release
_Standard: TOKEN-USAGE-OPTIMIZATION-STANDARD v1.3 · Created 2026-12-17_
_Plan: Claude Max · weekly reset and the project's share follow the suite plan (IceSuite planning folder, SUITE-USAGE-PLAN.md)_

## Routing (A)
Project default effort (`.claude/settings.json` → `effortLevel`): medium
| Task type | Tier | Effort | Why |
|---|---|---|---|
| Planning, replanning, phase design (P2 manifest, P3 keys and promote) | opus | high | decisions other apps build on; expensive to reverse |
| Review of publishing, retention or signing changes | opus | high | a mistake can break testers' channels or delete releases |
| Executing planned work (tool commands, workflows, samples) | sonnet | medium | the default build work |
| Inventory of an app's release setup, "where is X" | haiku | low | read-only, conclusion only |
| Running tests, reading CI logs | haiku | low | only failures matter |
| Mechanical edits (changelog, decision log, version bumps) | haiku | low | fully specified |

## Agents (B)
| Agent | Model | Effort | Tools | Used for |
|---|---|---|---|---|
| scout | haiku | low | Read, Grep, Glob | locate code, workflows and docs, here and in app repositories |
| implementer | sonnet | medium | all | scoped edits to named files from a decided design |
| reviewer | opus | high | Read, Grep, Glob, Bash (read-only) | review of publishing, retention and signing diffs |
| runner | haiku | low | Bash, Read | lab-guest tests and CI logs, failures only |

## Tools (C)
| Tool | Path | Scope | Replaces |
|---|---|---|---|
| icesuite.py | tools/icesuite.py | project | hand-publishing every format |
| test-e2e.sh | tools/test-e2e.sh | project | checking each format by hand |
| test-jellyfin-install.sh | tools/test-jellyfin-install.sh | project | installing a plugin into Jellyfin by hand |
| ci-log.sh | tools/ci-log.sh | project | reading whole CI job logs: prints failed jobs, failed steps and the lines before each error |
| icesuite (devkit 1.1.0) | ../icesuite-devkit | shared | PII scan, repo check, lab |
Candidates to watch: P3's key-sitting checklist. (ci-log came up in P2b and P2c and is built: `tools/ci-log.sh`.)

## Pacing (D)
One session per 5-hour window; heavy sessions early in the week.
| Session | Covers | Size | Checkpoint |
|---|---|---|---|
| 1 (17 Dec) | P0, P1, P4, WS2 in CI, review fixes | L | PRs #1–#4 merged or ready |
| 2 | WS2 guest proof (when WS1's guest exists) | S | proof logged |
| 3 (from 26 Dec) | P2 design (opus/high), then build (sonnet/medium) | M + M | manifest and workflows merged |
| 4 (28 Dec – 6 Jan) | P3 after the key sitting | M | promote proven in a guest |

## Context (E)
- Never read by default: `**/bin/`, `**/obj/`, `**/build/`, `.gradle/`, `.kotlin/`, `__pycache__/`, `dist/`, CI logs
  in full (use the runner), `docs/standards/` (vendored; read a section only when needed).
- On-demand docs: `docs/PLAN.md`, `docs/PUBLISHING.md`, `docs/WINDOWS-FEED.md`, `docs/DECISIONS.md`, the binding plan.
- CLAUDE.md line budget: 60 (none yet; this repo's rules come from its session brief).

## Log
- 2026-12-17 — Session 2 (P2b–P2d, ci-log, WS2 guest proof): opus/medium for the build work, reviewer agent at
  opus/high for each publishing diff (P2c: 7 findings, P2d: 8, all fixed). No slides.
- 2026-12-17 — Plan created at the owner's request (every IceSuite session follows v1.3 fully). Session 1 ran on
  opus with no slides; reviews in session 1 were done in the main thread, before these agents existed.

## Handoff
Done: P0, P1, P4, WS2 (CI and the Windows 11 guest), P2a–P2d (#7–#9, #11), ci-log (#10). Next: the apps move to
flatpak.yml / image.yml / request-publish through their sessions; the first live publish waits for sitting queue 53
(test-channel environment and secrets); then P3 (key sitting, queue 45). Open for the owner: 44, 45, 46, 53.
