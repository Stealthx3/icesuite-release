# IceSuite Hello (Qt)

The smallest Qt 6 Widgets app. CI builds it with the reusable `windows.yml`, deploys Qt next to it with
`windeployqt`, packs an installer, installs it silently on the runner and runs `IceSuiteHelloQt --selftest <file>`.
It is never published to a real channel.
