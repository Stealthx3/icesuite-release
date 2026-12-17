// IceSuite Hello (Qt). `IceSuiteHelloQt --selftest <file>` starts Qt (so the deployed DLLs and the platform plugin
// must load), writes "ok <version> <platform>" to <file> and exits: the install test in windows.yml uses it.
#include <QApplication>
#include <QFile>
#include <QLabel>
#include <QTimer>

int main(int argc, char *argv[])
{
    QApplication app(argc, argv);
    const QStringList args = app.arguments();
    const qsizetype i = args.indexOf(QStringLiteral("--selftest"));
    if (i >= 0 && i + 1 < args.size()) {
        QFile out(args.at(i + 1));
        if (!out.open(QIODevice::WriteOnly | QIODevice::Text))
            return 2;
        out.write(QStringLiteral("ok %1 %2\n").arg(QStringLiteral(APP_VERSION), QApplication::platformName()).toUtf8());
        return 0;
    }
    QLabel label(QStringLiteral("IceSuite Hello (Qt) " APP_VERSION));
    label.setMinimumSize(360, 120);
    label.setAlignment(Qt::AlignCenter);
    label.show();
    return app.exec();
}
