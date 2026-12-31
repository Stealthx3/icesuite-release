# Shared fixtures for the Windows feed v1 and the channel index

Copied by icesuite-manager's tests, so the publisher and the manager read the same examples. When either side
changes them, update both.

- `windows-feed-v1.example.json`: a feed using every optional field (`publisher`; an `.exe` installer with
  `silentArgs`, both `scopes` and an `uninstallKey`; an `.msi` with empty scope arguments and a `productCode`; an older
  unsigned release without them, which the manager lists but doesn't install).
- `windows-index-v1.example.json`: `windows/index.json` for that feed.
- `windows-args.example.json`: installer arguments the shared rule refuses (`invalid`, each alone), accepts (`valid`),
  and a list one item over the limit of 16 (`tooMany`).

`tools/test-e2e.sh` checks all three against `schemas/windows-feed-v1.schema.json` and
`schemas/windows-index-v1.schema.json`.
