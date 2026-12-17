// IceSuite Hello (Compose): the smallest Compose Desktop app, the test payload for windows.yml. Never published for real.
// `gradle createDistributable` writes the app image (launcher .exe and its Java runtime) to
// build/compose/binaries/main/app/IceSuiteHelloCompose/.
plugins {
    kotlin("jvm") version "2.2.20"
    id("org.jetbrains.kotlin.plugin.compose") version "2.2.20"
    id("org.jetbrains.compose") version "1.9.0"
}

dependencies {
    implementation(compose.desktop.currentOs)
}

kotlin {
    jvmToolchain(21)
}

compose.desktop {
    application {
        mainClass = "MainKt"
        nativeDistributions {
            packageName = "IceSuiteHelloCompose"
            packageVersion = "0.1.0"
        }
    }
}
