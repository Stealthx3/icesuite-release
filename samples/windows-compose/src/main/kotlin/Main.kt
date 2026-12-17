// IceSuite Hello (Compose). `IceSuiteHelloCompose --selftest <file>` writes "ok <version> <java version>" to <file>
// and exits without a window: the install test in windows.yml uses it.
import androidx.compose.material.Text
import androidx.compose.ui.window.Window
import androidx.compose.ui.window.application
import java.io.File

const val VERSION = "0.1.0"

fun main(args: Array<String>) {
    val i = args.indexOf("--selftest")
    if (i >= 0 && i + 1 < args.size) {
        File(args[i + 1]).writeText("ok $VERSION ${System.getProperty("java.version")}\n")
        return
    }
    application {
        Window(onCloseRequest = ::exitApplication, title = "IceSuite Hello (Compose)") {
            Text("IceSuite Hello (Compose) $VERSION")
        }
    }
}
