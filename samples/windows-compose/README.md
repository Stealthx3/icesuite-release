# IceSuite Hello (Compose)

The smallest Compose Desktop app. CI builds its app image with `gradle createDistributable` through the reusable
`windows.yml`, packs an installer, installs it silently on the runner and runs
`IceSuiteHelloCompose --selftest <file>`. It is never published to a real channel.
