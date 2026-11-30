import AppKit
import Darwin
import Foundation
import IconCore

private struct Arguments {
    var values: [String: [String]] = [:]
    var flags: Set<String> = []
    var positionals: [String] = []

    init(_ tokens: [String]) throws {
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            guard token.hasPrefix("--") else { positionals.append(token); index += 1; continue }
            if token == "--json" || token == "--help" || token == "-h" {
                flags.insert(token)
                index += 1
                continue
            }
            guard index + 1 < tokens.count, !tokens[index + 1].hasPrefix("--") else {
                throw CLIError.usage("Для \(token) нужно значение.")
            }
            values[token, default: []].append(tokens[index + 1])
            index += 2
        }
    }

    func one(_ key: String, required: Bool = false) throws -> String? {
        let matches = values[key] ?? []
        guard matches.count <= 1 else { throw CLIError.usage("Параметр \(key) можно указать только один раз.") }
        if required && matches.first == nil { throw CLIError.usage("Укажи обязательный параметр \(key).") }
        return matches.first
    }

    func many(_ key: String) -> [String] { values[key] ?? [] }

    func requireNoPositionals() throws {
        guard positionals.isEmpty else { throw CLIError.usage("Неожиданные аргументы: \(positionals.joined(separator: " ")).") }
    }
}

private enum CLIError: LocalizedError {
    case usage(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .usage(let message), .failed(let message): return message
        }
    }
}

private struct TargetSummary: Encodable {
    let path: String
    let name: String
    let kind: String
    let bundleID: String?
    let availability: String
    let canSetIconDirectly: Bool
    let iconMethod: NativeIconMethod?
    let hasBackup: Bool
    let currentIconPath: String?
    let orphanedMirror: Bool?
    let dockMirrorReferences: Int?
    let launchpadMirrorReference: Bool?
}

private struct ImportSummary: Encodable {
    let asset: IconAsset
    let associatedTarget: String?
}

private struct ThemeImportSummary: Encodable {
    let profile: CustomizationProfile
    let importedAssets: Int
    let assignedTargets: Int
    let needsChoice: Int
}

private struct CapabilitySummary: Encodable {
    let id: String
    let status: String
    let detail: String
}

private let library = IconAssetLibrary()
private let store = IconStore(directory: IconAssetLibrary.root.appendingPathComponent("Backups", isDirectory: true))
private let systemApps = SystemAppPresentationStore()
private let appearanceStore = DesktopAppearanceStore()
private let manager = CustomizationManager(library: library, icons: store, appearance: appearanceStore)
private var jsonOutput = false

private let helpText = """
Stealcoat CLI — управление значками и профилями macOS

Команды:
  targets list [--query TEXT]
  targets inspect --path PATH
  icons import IMAGE [--target PATH]
  icons list [--target PATH]
  icons apply --target PATH --asset ID [--bundle-id ID]
  icons set --target PATH --image IMAGE [--bundle-id ID]
  icons restore --target PATH [--bundle-id ID]
  themes import FOLDER [--name PROFILE]
  profiles list
  profiles show NAME_OR_ID
  profiles create --name NAME [--icon PATH=ASSET_ID]... [--bundle PATH=BUNDLE_ID]... [appearance options]
  profiles apply NAME_OR_ID
  profiles restore NAME_OR_ID
  profiles delete NAME_OR_ID
  snapshots status
  snapshots plan --profile NAME
  snapshots stage PLAN_ID
  snapshots verify
  snapshots rollback --snapshot UUID
  snapshots restore --target PATH [--target PATH...]
  snapshots repair
  appearance show
  appearance apply [appearance options]
  appearance restore
  appearance dock-reload
  capabilities

Параметры оформления:
  --mode unchanged|automatic|light|dark
  --wallpaper PATH
  --dock-position unchanged|bottom|left|right
  --dock-size 16...128
  --dock-magnification true|false
  --magnification-size 16...128
  --accent -1...6
  --sound NAME
  --dock-font unchanged|original|bold|italic|bold-italic|bold-script|bold-fraktur|script|fraktur|double-struck|sans-serif|sans-serif-bold|sans-serif-italic|sans-serif-bold-italic|monospace|circled|negative-circled|full-width
  --pointer-size 1.0...4.0
  --pointer-fill #RRGGBB
  --pointer-outline #RRGGBB
  --pointer-colors default|custom

Результаты выдаются как JSON; добавь --json для форматированного вывода. Для app-пакетов icons apply/set/restore требуют --bundle-id.
Снимки: plan, restore, repair и системные icons set/apply/restore готовят план. Stage запрашивает пароль администратора; rollback выбирает снимок после авторизации. Перезагрузка выполняется вручную.
Для Safari используется серая копия. Обновление Dock доступно отдельной командой appearance dock-reload.
"""

private func output<T: Encodable>(_ value: T) throws {
    if jsonOutput {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0a]))
    } else {
        let data = try JSONEncoder().encode(value)
        print(String(decoding: data, as: UTF8.self))
    }
}

private func splitPair(_ raw: String, option: String) throws -> (String, String) {
    guard let separator = raw.firstIndex(of: "=") else { throw CLIError.usage("\(option) должен иметь вид PATH=VALUE.") }
    let left = String(raw[..<separator])
    let right = String(raw[raw.index(after: separator)...])
    guard !left.isEmpty, !right.isEmpty else { throw CLIError.usage("\(option) должен иметь вид PATH=VALUE.") }
    return (left, right)
}

private func targetSummary(_ path: String) throws -> TargetSummary {
    let input = URL(fileURLWithPath: path)
    guard let target = CustomizationTarget(url: input) else { throw CLIError.failed("Цель не найдена: \(path)") }
    let app = InstalledApp(url: input)
    let method = app.map(NativeIconMethod.method(for:))
    let availability = method?.title ?? (target.canSetIconDirectly ? "Прямая запись" : "Недоступно для прямой записи")
    let currentIcon = app.map { app in
        app.availability == .system ? systemApps.currentImageURL(for: app) : store.currentImageURL(for: app)
    } ?? store.currentImageURL(for: target.url)
    let mirrorStatus: SystemAppMirrorStatus?
    if let app, app.availability == .system { mirrorStatus = try systemApps.inspect(app) }
    else { mirrorStatus = nil }
    return TargetSummary(path: target.path, name: app?.name ?? target.name, kind: target.kind.rawValue,
                         bundleID: target.bundleID, availability: availability,
                         canSetIconDirectly: target.canSetIconDirectly, iconMethod: method,
                         hasBackup: app.map { $0.availability == .system ? systemApps.hasOverride(for: $0) : store.hasBackup(for: $0) }
                            ?? store.hasBackup(for: target.url),
                         currentIconPath: currentIcon?.path,
                         orphanedMirror: mirrorStatus?.orphanedMirror,
                         dockMirrorReferences: mirrorStatus?.dockMirrorReferences,
                         launchpadMirrorReference: mirrorStatus?.launchpadMirrorReference)
}

private func validateBundleID(path: String, expected: String?) throws -> InstalledApp? {
    let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    guard let app = InstalledApp(url: url) else { return nil }
    guard let expected, expected == app.bundleID else {
        throw CLIError.failed("Для приложения укажи точный --bundle-id \(app.bundleID); переданный ID отсутствует или не совпадает.")
    }
    return app
}

private func appearanceOptions(_ args: Arguments) throws -> DesktopAppearance {
    var appearance = DesktopAppearance()
    if let mode = try args.one("--mode") {
        guard let parsed = DesktopAppearanceMode(rawValue: mode.lowercased()) else {
            throw CLIError.usage("--mode принимает unchanged, automatic, light или dark.")
        }
        appearance.mode = parsed
    }
    appearance.wallpaperPath = try args.one("--wallpaper")
    if let position = try args.one("--dock-position") {
        guard let parsed = DockPosition(rawValue: position.lowercased()) else { throw CLIError.usage("Недопустимое --dock-position.") }
        appearance.dockPosition = parsed
    }
    if let size = try args.one("--dock-size") {
        guard let value = Int(size), (16...128).contains(value) else { throw CLIError.usage("--dock-size должен быть числом 16...128.") }
        appearance.dockTileSize = value
    }
    if let magnification = try args.one("--dock-magnification") {
        guard let value = Bool(magnification.lowercased()) else { throw CLIError.usage("--dock-magnification принимает true или false.") }
        appearance.dockMagnification = value
    }
    if let size = try args.one("--magnification-size") {
        guard let value = Int(size), (16...128).contains(value) else { throw CLIError.usage("--magnification-size должен быть числом 16...128.") }
        appearance.dockMagnificationSize = value
    }
    if let accent = try args.one("--accent") {
        guard let value = Int(accent), (-1...6).contains(value) else { throw CLIError.usage("--accent принимает значение от -1 до 6.") }
        appearance.accentColor = value
    }
    appearance.alertSoundName = try args.one("--sound")
    if let font = try args.one("--dock-font") {
        guard let parsed = DockLabelStyle(rawValue: font.lowercased()) else {
            throw CLIError.usage("Укажи один из стилей Dock, перечисленных в --help.")
        }
        appearance.dockLabelStyle = parsed == .unchanged ? nil : parsed
    }
    if let size = try args.one("--pointer-size") {
        guard let value = Double(size), (1.0...4.0).contains(value) else {
            throw CLIError.usage("--pointer-size должен быть числом от 1.0 до 4.0.")
        }
        appearance.pointerSize = value
    }
    if let fill = try args.one("--pointer-fill") {
        guard fill.range(of: "^#?[0-9A-Fa-f]{6}$", options: .regularExpression) != nil else {
            throw CLIError.usage("--pointer-fill должен быть цветом #RRGGBB.")
        }
        appearance.pointerFillColorHex = fill.hasPrefix("#") ? fill.uppercased() : "#\(fill.uppercased())"
        appearance.pointerColorsEnabled = true
    }
    if let outline = try args.one("--pointer-outline") {
        guard outline.range(of: "^#?[0-9A-Fa-f]{6}$", options: .regularExpression) != nil else {
            throw CLIError.usage("--pointer-outline должен быть цветом #RRGGBB.")
        }
        appearance.pointerOutlineColorHex = outline.hasPrefix("#") ? outline.uppercased() : "#\(outline.uppercased())"
        appearance.pointerColorsEnabled = true
    }
    if let colors = try args.one("--pointer-colors") {
        switch colors.lowercased() {
        case "default":
            appearance.pointerColorsEnabled = false
            appearance.pointerFillColorHex = nil
            appearance.pointerOutlineColorHex = nil
        case "custom": appearance.pointerColorsEnabled = true
        default: throw CLIError.usage("--pointer-colors принимает default или custom.")
        }
    }
    return appearance
}

private func run(_ tokens: [String]) throws -> Int32 {
    guard let command = tokens.first else { print(helpText); return 0 }
    if command == "--version" || command == "version" { print("1.0.0-alpha.1"); return 0 }
    if tokens.contains("--help") || tokens.contains("-h") || command == "--help" {
        print(helpText)
        return 0
    }
    jsonOutput = tokens.contains("--json")
    let args = try Arguments(Array(tokens.dropFirst(1)).filter { $0 != "--json" })
    let subcommand = args.positionals.first
    let rest = Array(args.positionals.dropFirst())

    switch command {
    case "snapshots":
        let store = NativeSnapshotStore()
        func uuid(_ value: String?) throws -> UUID {
            guard let value, let result = UUID(uuidString: value) else { throw CLIError.usage("Укажите UUID.") }
            return result
        }
        let operation: NativeOperation
        switch subcommand {
        case "status":
            try output(store.status())
            return 0
        case "verify":
            let status = try store.verify()
            try output(status)
            return status.operations.first(where: { $0.snapshot != nil }).map {
                [.conflict, .interrupted].contains($0.state) ? 1 : 0
            } ?? 0
        case "plan":
            operation = try store.plan(profile: args.one("--profile", required: true)!)
        case "stage":
            guard rest.count == 1 else { throw CLIError.usage("Использование: snapshots stage PLAN_ID.") }
            operation = try store.stage(uuid(rest.first), helperURL: NativeSnapshotStore.helperURL())
        case "rollback":
            let plan = try store.planRollback(to: uuid(args.one("--snapshot", required: true)))
            operation = try store.stage(plan.id, helperURL: NativeSnapshotStore.helperURL())
        case "restore":
            operation = try store.planRestore(paths: args.many("--target"))
        case "repair":
            operation = try store.planRepair()
        default:
            throw CLIError.usage("Использование: snapshots status|plan|stage|verify|rollback|restore|repair.")
        }
        try output(operation)
        return [.denied, .interrupted, .conflict, .failed].contains(operation.state) ? 1 : 0

    case "capabilities":
        guard args.positionals.isEmpty else { throw CLIError.usage("Использование: capabilities.") }
        let pointerColorsAvailable = PointerColorStore().isAvailable
        try output([
            CapabilitySummary(id: "app-icons", status: "conditional", detail: "Прямая смена на записываемых пакетах, системный снимок с оригиналами на Intel Ventura 13.7.8, серая копия Safari."),
            CapabilitySummary(id: "file-folder-volume-icons", status: "conditional", detail: "Поддерживается NSWorkspace.setIcon для существующего пользовательского объекта с доступом на запись."),
            CapabilitySummary(id: "icon-library-and-profiles", status: "supported", detail: "Импорт, несколько вариантов, профильные назначения, применение и откат."),
            CapabilitySummary(id: "desktop-appearance", status: "conditional", detail: "Обои, режим, цвет акцента, звук и часть настроек Dock; применение Dock требует отдельной команды dock-reload."),
            CapabilitySummary(id: "finder-dock-icon", status: "conditional", detail: "Finder и две плитки Dock входят в системный снимок."),
            CapabilitySummary(id: "dock-launchpad-font", status: "conditional", detail: "Смена Latin-подписей Dock/Launchpad через Unicode стили с журналом и откатом; кириллица сохраняется без преобразования."),
            CapabilitySummary(id: "cursor", status: "conditional", detail: "Размер указателя доступен через Универсальный доступ; цвета через Ventura SPI: \(pointerColorsAvailable ? "доступны" : "недоступны"). Форму курсора изменить нельзя."),
        ])
        return 0

    case "targets":
        guard let subcommand else { throw CLIError.usage("Использование: targets list|inspect.") }
        if subcommand == "list" {
            var targets = ApplicationCatalog.scan().compactMap { CustomizationTarget(url: $0.resolvedURL) }
            if let query = try args.one("--query") {
                targets = targets.filter { $0.name.localizedCaseInsensitiveContains(query) || ($0.bundleID?.localizedCaseInsensitiveContains(query) ?? false) }
            }
            let summaries = try targets.map { try targetSummary($0.path) }
            try output(summaries)
            return 0
        }
        if subcommand == "inspect" {
            guard rest.isEmpty, let path = try args.one("--path", required: true) else { throw CLIError.usage("Использование: targets inspect --path PATH.") }
            try output(targetSummary(path))
            return 0
        }
        throw CLIError.usage("Неизвестная команда targets: \(subcommand).")

    case "icons":
        guard let subcommand else { throw CLIError.usage("Использование: icons import|list|apply|set|restore.") }
        if subcommand == "import" {
            guard rest.count == 1 else { throw CLIError.usage("Использование: icons import IMAGE [--target PATH].") }
            let target = try args.one("--target").flatMap { path -> CustomizationTarget? in
                guard let found = CustomizationTarget(url: URL(fileURLWithPath: path)) else { throw CLIError.failed("Цель не найдена: \(path)") }
                return found
            }
            let asset = try library.importImage(URL(fileURLWithPath: rest[0]), for: target)
            try output(ImportSummary(asset: asset, associatedTarget: target?.path))
            return 0
        }
        if subcommand == "list" {
            guard rest.isEmpty else { throw CLIError.usage("Использование: icons list [--target PATH].") }
            let assets: [IconAsset]
            if let path = try args.one("--target") {
                guard let target = CustomizationTarget(url: URL(fileURLWithPath: path)) else { throw CLIError.failed("Цель не найдена: \(path)") }
                assets = library.assets(for: target)
            } else { assets = library.assets }
            try output(assets)
            return 0
        }
        if subcommand == "apply" || subcommand == "set" {
            guard rest.isEmpty, let path = try args.one("--target", required: true) else { throw CLIError.usage("Использование: icons \(subcommand) --target PATH --asset ID|--image IMAGE.") }
            let url = URL(fileURLWithPath: path)
            guard let target = CustomizationTarget(url: url), target.path == url.standardizedFileURL.resolvingSymlinksInPath().path else {
                throw CLIError.failed("Цель не найдена или путь не разрешается однозначно: \(path)")
            }
            let asset: IconAsset
            if subcommand == "apply" {
                guard let id = try args.one("--asset", required: true), let found = library.asset(id: id) else { throw CLIError.failed("Укажи существующий ID из icons list.") }
                asset = found
            } else {
                guard let image = try args.one("--image", required: true) else { throw CLIError.usage("Укажи --image IMAGE.") }
                asset = try library.importImage(URL(fileURLWithPath: image), for: target)
            }
            let app = try validateBundleID(path: target.path, expected: try args.one("--bundle-id"))
            if let app, let native = NativeTarget(app: app) {
                try output(NativeSnapshotStore().plan(images: [native: asset.url]))
                return 0
            }
            if let app, NativeIconMethod.method(for: app) == .mirror { _ = try systemApps.apply(asset.url, to: app) }
            else if let app { try store.apply(asset.url, to: app) }
            else { try store.apply(asset.url, to: target.url) }
            let message = app?.availability == .system
                ? "Иконка \(asset.id) назначена Dock/Launchpad; выполни appearance dock-reload."
                : "Иконка \(asset.id) применена."
            try output(TargetOperationResult(path: target.path, success: true, message: message))
            return 0
        }
        if subcommand == "restore" {
            guard rest.isEmpty, let path = try args.one("--target", required: true) else { throw CLIError.usage("Использование: icons restore --target PATH [--bundle-id ID].") }
            let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            let app = try validateBundleID(path: url.path, expected: try args.one("--bundle-id"))
            if let app, let native = NativeTarget(app: app), !systemApps.hasOverride(for: app) {
                try output(NativeSnapshotStore().planRestore(paths: [native.id]))
                return 0
            }
            if let app, app.availability == .system { try systemApps.restore(app) }
            else if let app { try store.restore(app) }
            else { try store.restore(itemURL: url) }
            let message = app?.availability == .system
                ? "Системный значок восстановлен; выполни appearance dock-reload."
                : "Исходный значок восстановлен."
            try output(TargetOperationResult(path: url.path, success: true, message: message))
            return 0
        }
        throw CLIError.usage("Неизвестная команда icons: \(subcommand).")

    case "themes":
        guard subcommand == "import", rest.count == 1 else { throw CLIError.usage("Использование: themes import FOLDER [--name PROFILE].") }
        let apps = ApplicationCatalog.scan()
        let assignments = try Theme.importFolder(URL(fileURLWithPath: rest[0]), apps: apps)
        var iconIDs: [String: String] = [:]
        var bundleIDs: [String: String] = [:]
        var imported = 0
        for row in assignments {
            guard let target = CustomizationTarget(url: row.app.resolvedURL) else { continue }
            for candidate in row.candidates {
                if let asset = try? library.importImage(candidate, for: target) {
                    imported += 1
                    if candidate == row.image { iconIDs[target.path] = asset.id; bundleIDs[target.path] = row.app.bundleID }
                }
            }
        }
        let name = try args.one("--name") ?? URL(fileURLWithPath: rest[0]).lastPathComponent
        var profile = library.profile(matching: name) ?? CustomizationProfile(name: name)
        profile.iconsByTarget = iconIDs
        profile.bundleIDsByTarget = bundleIDs
        profile.appearance = DesktopAppearance()
        profile.lastAppliedTargets = nil
        profile.lastAppliedAppearance = false
        try library.save(profile)
        let result = ThemeImportSummary(profile: profile, importedAssets: imported,
                                        assignedTargets: iconIDs.count, needsChoice: assignments.filter(\.requiresChoice).count)
        try output(result)
        return 0

    case "profiles":
        guard let subcommand else { throw CLIError.usage("Использование: profiles list|show|create|apply|restore|delete.") }
        if subcommand == "list" {
            guard rest.isEmpty else { throw CLIError.usage("Использование: profiles list.") }
            try output(library.profiles)
            return 0
        }
        if subcommand == "create" {
            let name = try args.one("--name", required: true)!
            guard library.profile(matching: name) == nil else { throw CLIError.failed("Профиль с таким именем уже есть; используй profiles show/apply или выбери другое имя.") }
            var icons: [String: String] = [:]
            for raw in args.many("--icon") {
                let (path, assetID) = try splitPair(raw, option: "--icon")
                guard let target = CustomizationTarget(url: URL(fileURLWithPath: path)),
                      library.asset(id: assetID) != nil else { throw CLIError.failed("Для --icon не найдена каноническая цель или библиотечный ID: \(raw)") }
                icons[target.path] = assetID
            }
            var bundleIDs: [String: String] = [:]
            for raw in args.many("--bundle") {
                let (path, id) = try splitPair(raw, option: "--bundle")
                guard let target = CustomizationTarget(url: URL(fileURLWithPath: path)) else {
                    throw CLIError.failed("Для --bundle не найдена цель: \(path)")
                }
                bundleIDs[target.path] = id
            }
            for path in icons.keys {
                if let app = InstalledApp(url: URL(fileURLWithPath: path)), bundleIDs[path] != app.bundleID {
                    throw CLIError.failed("Для \(path) добавь точный --bundle \(path)=\(app.bundleID).")
                }
            }
            let appearance = try appearanceOptions(args)
            let profile = CustomizationProfile(name: name, iconsByTarget: icons,
                                               bundleIDsByTarget: bundleIDs, appearance: appearance)
            try library.save(profile)
            try output(profile)
            return 0
        }
        let profileKey: String
        if subcommand == "show" || subcommand == "apply" || subcommand == "restore" || subcommand == "delete" {
            profileKey = try args.one("--name") ?? rest.first ?? ""
            guard !profileKey.isEmpty, rest.count <= 1 else { throw CLIError.usage("Укажи один профиль: profiles \(subcommand) NAME_OR_ID.") }
        } else { throw CLIError.usage("Неизвестная команда profiles: \(subcommand).") }
        guard let profile = library.profile(matching: profileKey) else { throw CLIError.failed("Профиль не найден: \(profileKey)") }
        if subcommand == "show" { try output(profile); return 0 }
        if subcommand == "delete" { try library.deleteProfile(profile); try output(TargetOperationResult(path: profile.id.uuidString, success: true, message: "Профиль удалён.")); return 0 }
        let report = subcommand == "apply" ? manager.apply(profile) : manager.restore(profile)
        try output(report)
        return report.failed == 0 ? 0 : 3

    case "appearance":
        guard let subcommand else { throw CLIError.usage("Использование: appearance show|apply|restore|dock-reload.") }
        if subcommand == "show" { try output(appearanceStore.current()); return 0 }
        if subcommand == "apply" {
            let appearance = try appearanceOptions(args)
            try appearanceStore.apply(appearance)
            try output(TargetOperationResult(path: "appearance", success: true, message: "Параметры сохранены; для Dock доступна отдельная перезагрузка."))
            return 0
        }
        if subcommand == "restore" {
            try appearanceStore.restoreLast()
            try output(TargetOperationResult(path: "appearance", success: true, message: "Предыдущие параметры восстановлены."))
            return 0
        }
        if subcommand == "dock-reload" {
            try systemApps.refreshDockAndLaunchpad()
            try output(TargetOperationResult(path: "Dock/Launchpad", success: true, message: "Dock и Launchpad перечитали пользовательские значки."))
            return 0
        }
        throw CLIError.usage("Неизвестная команда appearance: \(subcommand).")

    default:
        throw CLIError.usage("Неизвестная команда: \(command). Запусти --help.")
    }
}

let commandLine = Array(CommandLine.arguments.dropFirst())
do {
    let code = try run(commandLine)
    exit(code)
} catch {
    if jsonOutput {
        let payload = ["error": error.localizedDescription]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            FileHandle.standardError.write(data)
            FileHandle.standardError.write(Data([0x0a]))
        }
    } else {
        fputs("Ошибка: \(error.localizedDescription)\n", stderr)
        if let cliError = error as? CLIError, case .usage = cliError { fputs("\(helpText)\n", stderr) }
    }
    exit(error is CLIError ? 2 : 1)
}
