import Foundation
import IconCore

let names = ["Safari", "Mail", "Terminal"]
let apps = ApplicationCatalog.scan()
print("Найдено \(apps.count) приложений.")
for name in names {
    guard let app = apps.first(where: { $0.name == name || $0.url.lastPathComponent == name + ".app" }) else {
        print("\(name)\tне найдено")
        continue
    }
    print("\(name)\t\(app.bundleID)\t\(app.availability.rawValue)\t\(app.resolvedURL.path)")
}
let args = CommandLine.arguments
if args.contains("--snapshots") {
    let report = try NativeSnapshotStore().status()
    let catalog = apps.compactMap(NativeTarget.init(app:))
    print("Системных целей для снимка: \(catalog.count).")
    print("Подтверждённых оригиналов: \(report.icons.filter { $0.state == .applied }.count).")
    print("Safari: \(apps.first { $0.bundleID == "com.apple.Safari" }.map { NativeIconMethod.method(for: $0).title } ?? "недоступно").")
    print("Finder: \(report.icons.first { $0.target.isFinder }?.state.rawValue ?? "не отслеживается").")
    print("Загружен: \(report.boot.active.uuidString). Следующий: \(report.boot.next?.uuidString ?? "не определён").")
    exit(0)
}
if args.count > 1 {
    let theme = URL(fileURLWithPath: args[1])
    let rows = try Theme.importFolder(theme, apps: apps)
    print("Иконки из темы: \(rows.filter(\.enabled).count), требуют выбора: \(rows.filter(\.requiresChoice).count).")
    if args.count == 3 {
        let executable = URL(fileURLWithPath: args[2])
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("IconStudioProbe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let system = rows.filter { $0.enabled && $0.app.availability == .system }
        let shortcuts = DockShortcut(directory: temp)
        for row in system {
            guard let icon = row.image else { throw IconError.invalidImage }
            let built = try shortcuts.create(for: row.app, image: icon, executable: executable)
            let fork = try Data(contentsOf: built.appendingPathComponent("Icon\r/..namedfork/rsrc"))
            guard let bundle = Bundle(url: built),
                  bundle.object(forInfoDictionaryKey: "TargetAppBundleID") as? String == row.app.bundleID,
                  let binary = bundle.executableURL,
                  FileManager.default.isExecutableFile(atPath: binary.path),
                  DockShortcut(directory: temp).existing(for: row.app) == built,
                  !fork.isEmpty else { throw IconError.writeNotConfirmed }
            let process = Process()
            let output = Pipe()
            process.executableURL = binary
            process.arguments = ["--verify-target"]
            process.standardOutput = output
            try process.run()
            process.waitUntilExit()
            let reply = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard process.terminationStatus == 0,
                  reply.trimmingCharacters(in: .whitespacesAndNewlines) == row.app.bundleID else {
                throw IconError.writeNotConfirmed
            }
        }
        print("Временные ярлыки и проверка их целей: \(system.count).")
    }
}
