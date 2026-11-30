import AppKit
import CryptoKit
import Foundation

public enum CustomizationTargetKind: String, Codable, CaseIterable {
    case application, file, folder, volume, system

    public static func classify(_ url: URL) -> Self {
        if let bundle = Bundle(url: url), bundle.bundleIdentifier != nil { return .application }
        if url.path == "/" || url.path == "/Volumes" || url.path.hasPrefix("/Volumes/") { return .volume }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return .folder
        }
        return .file
    }
}

public struct CustomizationTarget: Identifiable, Codable, Hashable {
    public let path: String
    public let name: String
    public let kind: CustomizationTargetKind
    public let bundleID: String?

    public var id: String { path }
    public var url: URL { URL(fileURLWithPath: path) }

    public init?(url: URL) {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolved.path) else { return nil }
        path = resolved.path
        name = resolved.lastPathComponent.isEmpty ? resolved.path : resolved.lastPathComponent
        kind = Self.kind(for: resolved)
        bundleID = Bundle(url: resolved)?.bundleIdentifier
    }

    private static func kind(for url: URL) -> CustomizationTargetKind {
        if url.path.hasPrefix("/System/") || url.path == "/System" { return .system }
        return CustomizationTargetKind.classify(url)
    }

    public var canSetIconDirectly: Bool {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        if path == temporary || path.hasPrefix(temporary + "/") { return true }
        let protected = ["/System", "/usr", "/bin", "/sbin", "/private/var", "/private/etc"]
        guard !protected.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { return false }
        return FileManager.default.isWritableFile(atPath: path)
            || FileManager.default.isWritableFile(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path)
    }
}

public struct IconAsset: Codable, Identifiable, Hashable {
    public let id: String
    public let filename: String
    public let path: String
    public let importedAt: Date
    public var url: URL { URL(fileURLWithPath: path) }
}

public enum DesktopAppearanceMode: String, Codable, CaseIterable, Identifiable {
    case unchanged, automatic, light, dark
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .unchanged: return "Не менять"
        case .automatic: return "Автоматически"
        case .light: return "Светлая"
        case .dark: return "Тёмная"
        }
    }
}

public enum DockPosition: String, Codable, CaseIterable, Identifiable {
    case unchanged, bottom, left, right
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .unchanged: return "Не менять"
        case .bottom: return "Снизу"
        case .left: return "Слева"
        case .right: return "Справа"
        }
    }
}

public struct DesktopAppearance: Codable, Equatable {
    public var mode: DesktopAppearanceMode = .unchanged
    public var wallpaperPath: String?
    public var dockPosition: DockPosition = .unchanged
    public var dockTileSize: Int?
    public var dockMagnification: Bool?
    public var dockMagnificationSize: Int?
    public var accentColor: Int?
    public var alertSoundName: String?
    public var dockLabelStyle: DockLabelStyle?
    public var pointerSize: Double?
    public var pointerColorsEnabled: Bool?
    public var pointerFillColorHex: String?
    public var pointerOutlineColorHex: String?

    public init() {}

    public var hasChanges: Bool {
        mode != .unchanged || wallpaperPath != nil || dockPosition != .unchanged || dockTileSize != nil
            || dockMagnification != nil || dockMagnificationSize != nil || accentColor != nil || alertSoundName != nil
            || dockLabelStyle != nil
            || pointerSize != nil || pointerColorsEnabled != nil
            || pointerFillColorHex != nil || pointerOutlineColorHex != nil
    }
}

public struct CustomizationProfile: Codable, Identifiable {
    public var id: UUID
    public var name: String
    public var iconsByTarget: [String: String]
    public var bundleIDsByTarget: [String: String]?
    public var appearance: DesktopAppearance
    public var modifiedAt: Date
    public var lastAppliedTargets: [String]?
    public var lastAppliedAppearance: Bool?

    public init(name: String, iconsByTarget: [String: String] = [:], bundleIDsByTarget: [String: String] = [:], appearance: DesktopAppearance = .init()) {
        id = UUID()
        self.name = name
        self.iconsByTarget = iconsByTarget
        self.bundleIDsByTarget = bundleIDsByTarget
        self.appearance = appearance
        modifiedAt = Date()
        lastAppliedTargets = nil
        lastAppliedAppearance = nil
    }
}

public final class IconAssetLibrary {
    private struct Catalog: Codable {
        var schemaVersion: Int = 1
        var assets: [IconAsset] = []
        var targetAssets: [String: [String]] = [:]
        var profiles: [CustomizationProfile] = []

        private enum CodingKeys: String, CodingKey { case schemaVersion, assets, targetAssets, profiles }

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
            assets = try container.decodeIfPresent([IconAsset].self, forKey: .assets) ?? []
            targetAssets = try container.decodeIfPresent([String: [String]].self, forKey: .targetAssets) ?? [:]
            profiles = try container.decodeIfPresent([CustomizationProfile].self, forKey: .profiles) ?? []
        }
    }

    public static var root: URL {
        if let override = ProcessInfo.processInfo.environment["VENTURA_ICON_STUDIO_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Ventura Icon Studio", isDirectory: true)
    }
    private let root: URL
    private let assetsDirectory: URL
    private let catalogURL: URL
    private var catalog: Catalog

    public init(root: URL = IconAssetLibrary.root) {
        self.root = root
        assetsDirectory = root.appendingPathComponent("Icon Library", isDirectory: true)
        catalogURL = root.appendingPathComponent("Customization.json")
        try? FileManager.default.createDirectory(at: assetsDirectory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        if let data = try? Data(contentsOf: catalogURL), let decoded = try? JSONDecoder().decode(Catalog.self, from: data) {
            catalog = decoded
        } else {
            catalog = Catalog()
        }
    }

    public func reload() {
        if let data = try? Data(contentsOf: catalogURL),
           let current = try? JSONDecoder().decode(Catalog.self, from: data) {
            catalog = current
        }
    }

    public var assets: [IconAsset] { catalog.assets.sorted { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending } }
    public var profiles: [CustomizationProfile] { catalog.profiles.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }

    @discardableResult
    public func importImage(_ source: URL, for target: CustomizationTarget? = nil) throws -> IconAsset {
        guard Theme.isImage(source), let data = try? Data(contentsOf: source) else { throw IconError.invalidImage }
        let id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let ext = source.pathExtension.lowercased()
        let filename = "\(id).\(ext)"
        let destination = assetsDirectory.appendingPathComponent(filename)
        if !FileManager.default.fileExists(atPath: destination.path) {
            try data.write(to: destination, options: .atomic)
        }
        let asset = catalog.assets.first(where: { $0.id == id }) ?? IconAsset(id: id, filename: filename, path: destination.path, importedAt: Date())
        if !catalog.assets.contains(where: { $0.id == id }) { catalog.assets.append(asset) }
        if let target {
            var entries = catalog.targetAssets[target.path, default: []]
            if !entries.contains(id) { entries.append(id) }
            catalog.targetAssets[target.path] = entries
        }
        try save()
        return asset
    }

    public func assets(for target: CustomizationTarget) -> [IconAsset] {
        let ids = catalog.targetAssets[target.path] ?? []
        return ids.compactMap { id in catalog.assets.first { $0.id == id } }
    }

    public func asset(id: String) -> IconAsset? { catalog.assets.first { $0.id == id } }
    public func profile(matching nameOrID: String) -> CustomizationProfile? {
        catalog.profiles.first { $0.id.uuidString.caseInsensitiveCompare(nameOrID) == .orderedSame }
            ?? catalog.profiles.first { $0.name.localizedCaseInsensitiveCompare(nameOrID) == .orderedSame }
    }

    public func save(_ profile: CustomizationProfile) throws {
        var copy = profile
        copy.modifiedAt = Date()
        if let index = catalog.profiles.firstIndex(where: { $0.id == profile.id }) { catalog.profiles[index] = copy }
        else { catalog.profiles.append(copy) }
        try save()
    }

    public func deleteProfile(_ profile: CustomizationProfile) throws {
        catalog.profiles.removeAll { $0.id == profile.id }
        try save()
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(catalog).write(to: catalogURL, options: .atomic)
    }
}

public struct DesktopAppearanceStore {
    private struct Backup: Codable {
        let appearance: DesktopAppearance
        let wallpapersByScreen: [String: String]
    }

    private let globalDefaults = UserDefaults.standard
    private let dockDefaults = UserDefaults(suiteName: "com.apple.dock") ?? .standard
    private let accessibilityDefaults: UserDefaults
    private let pointerColors = PointerColorStore()
    private let root: URL
    private var backupURL: URL { root.appendingPathComponent("AppearanceBackup.json") }

    public init(root: URL = IconAssetLibrary.root, accessibilityDefaults: UserDefaults? = nil) {
        self.root = root
        self.accessibilityDefaults = accessibilityDefaults ?? UserDefaults(suiteName: "com.apple.universalaccess") ?? .standard
    }

    public func current() -> DesktopAppearance {
        var value = DesktopAppearance()
        let global = globalDefaults.persistentDomain(forName: UserDefaults.globalDomain) ?? [:]
        if global["AppleInterfaceStyleSwitchesAutomatically"] as? Bool == true { value.mode = .automatic }
        else if global["AppleInterfaceStyle"] as? String == "Dark" { value.mode = .dark }
        else { value.mode = .light }
        if let screen = NSScreen.main, let wallpaper = NSWorkspace.shared.desktopImageURL(for: screen) {
            value.wallpaperPath = wallpaper.path
        }
        if let position = dockDefaults.string(forKey: "orientation") {
            value.dockPosition = DockPosition(rawValue: position) ?? .bottom
        }
        if dockDefaults.object(forKey: "tilesize") != nil { value.dockTileSize = dockDefaults.integer(forKey: "tilesize") }
        if dockDefaults.object(forKey: "magnification") != nil { value.dockMagnification = dockDefaults.bool(forKey: "magnification") }
        if dockDefaults.object(forKey: "largesize") != nil { value.dockMagnificationSize = dockDefaults.integer(forKey: "largesize") }
        value.accentColor = global["AppleAccentColor"] as? Int
        value.alertSoundName = global["com.apple.sound.beep.sound"] as? String
        value.dockLabelStyle = DockLabelStyleStore(root: root).currentStyle()
        if let pointerSize = accessibilityDefaults.object(forKey: "mouseDriverCursorSize") as? NSNumber {
            value.pointerSize = pointerSize.doubleValue
        }
        if let colors = pointerColors.current() {
            value.pointerColorsEnabled = colors.isOverridden
            value.pointerFillColorHex = colors.fillHex
            value.pointerOutlineColorHex = colors.outlineHex
        }
        return value
    }

    public func apply(_ appearance: DesktopAppearance) throws {
        try apply(appearance, savingBackup: true)
    }

    private func apply(_ appearance: DesktopAppearance, savingBackup: Bool) throws {
        let previousAppearance = current()
        let previousWallpapers = currentWallpapersByScreen()
        let wallpaper = appearance.wallpaperPath.map { URL(fileURLWithPath: $0) }
        if let wallpaper {
            guard FileManager.default.fileExists(atPath: wallpaper.path), !NSScreen.screens.isEmpty else {
                throw IconError.unavailable("Не удалось найти изображение обоев или экран.")
            }
        }
        if savingBackup {
            let backup = Backup(appearance: previousAppearance, wallpapersByScreen: previousWallpapers)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(backup).write(to: backupURL, options: .atomic)
        }
        if let style = appearance.dockLabelStyle {
            try DockLabelStyleStore(root: root).apply(style)
        }
        if let pointerSize = appearance.pointerSize {
            accessibilityDefaults.set(min(4.0, max(1.0, pointerSize)), forKey: "mouseDriverCursorSize")
            accessibilityDefaults.synchronize()
        }
        let changesPointerColors = appearance.pointerColorsEnabled != nil
            || appearance.pointerFillColorHex != nil || appearance.pointerOutlineColorHex != nil
        if changesPointerColors {
            do {
                try pointerColors.apply(enabled: appearance.pointerColorsEnabled ?? true,
                                        fillHex: appearance.pointerFillColorHex,
                                        outlineHex: appearance.pointerOutlineColorHex)
            } catch {
                if appearance.dockLabelStyle != nil {
                    if let previousStyle = previousAppearance.dockLabelStyle { try? DockLabelStyleStore(root: root).apply(previousStyle) }
                    else { try? DockLabelStyleStore(root: root).restore() }
                }
                if appearance.pointerSize != nil {
                    if let previousSize = previousAppearance.pointerSize {
                        accessibilityDefaults.set(previousSize, forKey: "mouseDriverCursorSize")
                    } else {
                        accessibilityDefaults.removeObject(forKey: "mouseDriverCursorSize")
                    }
                    accessibilityDefaults.synchronize()
                }
                throw error
            }
        }
        if let wallpaper {
            do {
                for screen in NSScreen.screens {
                    try NSWorkspace.shared.setDesktopImageURL(wallpaper, for: screen, options: [:])
                }
            } catch {
                for screen in NSScreen.screens {
                    guard let previous = previousWallpapers[screenID(screen)] else { continue }
                    try? NSWorkspace.shared.setDesktopImageURL(URL(fileURLWithPath: previous), for: screen, options: [:])
                }
                if appearance.dockLabelStyle != nil {
                    if let previousStyle = previousAppearance.dockLabelStyle { try? DockLabelStyleStore(root: root).apply(previousStyle) }
                    else { try? DockLabelStyleStore(root: root).restore() }
                }
                if appearance.pointerSize != nil {
                    if let previousSize = previousAppearance.pointerSize {
                        accessibilityDefaults.set(previousSize, forKey: "mouseDriverCursorSize")
                    } else {
                        accessibilityDefaults.removeObject(forKey: "mouseDriverCursorSize")
                    }
                    accessibilityDefaults.synchronize()
                }
                if changesPointerColors, let enabled = previousAppearance.pointerColorsEnabled {
                    try? pointerColors.apply(enabled: enabled,
                                             fillHex: previousAppearance.pointerFillColorHex,
                                             outlineHex: previousAppearance.pointerOutlineColorHex)
                }
                throw error
            }
        }
        if appearance.mode != .unchanged {
            let value: String?
            let followsSchedule: Bool
            switch appearance.mode {
            case .unchanged: value = nil; followsSchedule = false
            case .automatic: value = nil; followsSchedule = true
            case .light: value = nil; followsSchedule = false
            case .dark: value = "Dark"; followsSchedule = false
            }
            setGlobal("AppleInterfaceStyle", value: value)
            setGlobal("AppleInterfaceStyleSwitchesAutomatically", value: followsSchedule)
        }
        if appearance.dockPosition != .unchanged {
            let position: String
            switch appearance.dockPosition {
            case .unchanged: position = "bottom"
            case .bottom: position = "bottom"
            case .left: position = "left"
            case .right: position = "right"
            }
            dockDefaults.set(position, forKey: "orientation")
        }
        if let size = appearance.dockTileSize { dockDefaults.set(min(128, max(16, size)), forKey: "tilesize") }
        if let accent = appearance.accentColor { setGlobal("AppleAccentColor", value: accent) }
        if let sound = appearance.alertSoundName { setGlobal("com.apple.sound.beep.sound", value: sound) }
        if let magnification = appearance.dockMagnification { dockDefaults.set(magnification, forKey: "magnification") }
        if let size = appearance.dockMagnificationSize { dockDefaults.set(min(128, max(16, size)), forKey: "largesize") }
        globalDefaults.synchronize()
        dockDefaults.synchronize()
    }

    public func applyDockChangesNow() throws {
        try SystemAppPresentationStore().refreshDockAndLaunchpad()
    }

    public func restoreLast() throws {
        guard let data = try? Data(contentsOf: backupURL), let backup = try? JSONDecoder().decode(Backup.self, from: data) else {
            throw IconError.noBackup
        }
        if backup.appearance.dockLabelStyle == nil,
           DockLabelStyleStore(root: root).currentStyle() != nil {
            try DockLabelStyleStore(root: root).restore()
        }
        if backup.appearance.pointerSize == nil {
            accessibilityDefaults.removeObject(forKey: "mouseDriverCursorSize")
            accessibilityDefaults.synchronize()
        }
        if backup.appearance.pointerColorsEnabled == nil,
           pointerColors.current()?.isOverridden == true {
            try pointerColors.apply(enabled: false)
        }
        try apply(backup.appearance, savingBackup: false)
        for screen in NSScreen.screens {
            guard let previous = backup.wallpapersByScreen[screenID(screen)] else { continue }
            try NSWorkspace.shared.setDesktopImageURL(URL(fileURLWithPath: previous), for: screen, options: [:])
        }
        try FileManager.default.removeItem(at: backupURL)
    }

    private func currentWallpapersByScreen() -> [String: String] {
        Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { screen in
            guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
            return (screenID(screen), url.path)
        })
    }

    private func screenID(_ screen: NSScreen) -> String {
        if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return number.stringValue
        }
        return screen.localizedName
    }

    private func setGlobal(_ key: String, value: Any?) {
        var domain = globalDefaults.persistentDomain(forName: UserDefaults.globalDomain) ?? [:]
        if let value { domain[key] = value } else { domain.removeValue(forKey: key) }
        globalDefaults.setPersistentDomain(domain, forName: UserDefaults.globalDomain)
    }
}

public struct TargetOperationResult: Codable {
    public let path: String
    public let success: Bool
    public let message: String

    public init(path: String, success: Bool, message: String) {
        self.path = path
        self.success = success
        self.message = message
    }
}

public struct ProfileOperationReport: Codable {
    public let operation: String
    public let icons: [TargetOperationResult]
    public let appearance: TargetOperationResult?

    public init(operation: String, icons: [TargetOperationResult], appearance: TargetOperationResult?) {
        self.operation = operation
        self.icons = icons
        self.appearance = appearance
    }

    public var succeeded: Int { icons.filter(\.success).count + (appearance?.success == true ? 1 : 0) }
    public var failed: Int { icons.filter { !$0.success }.count + (appearance?.success == false ? 1 : 0) }
}

/// Shared profile engine used by both the GUI and the command-line client.
public struct CustomizationManager {
    public let library: IconAssetLibrary
    public let icons: IconStore
    public let appearance: DesktopAppearanceStore
    public let systemApps: SystemAppPresentationStore

    public init(library: IconAssetLibrary = IconAssetLibrary(),
                icons: IconStore = IconStore(), appearance: DesktopAppearanceStore = DesktopAppearanceStore(),
                systemApps: SystemAppPresentationStore = SystemAppPresentationStore()) {
        self.library = library
        self.icons = icons
        self.appearance = appearance
        self.systemApps = systemApps
    }

    public func apply(_ profile: CustomizationProfile) -> ProfileOperationReport {
        var results: [TargetOperationResult] = []
        var appliedPaths: [String] = []
        for (path, assetID) in profile.iconsByTarget.sorted(by: { $0.key < $1.key }) {
            do {
                guard let asset = library.asset(id: assetID), FileManager.default.fileExists(atPath: asset.url.path) else {
                    throw IconError.unavailable("Значок профиля \(assetID) отсутствует в библиотеке.")
                }
                guard let target = CustomizationTarget(url: URL(fileURLWithPath: path)), target.path == path else {
                    throw IconError.changed
                }
                if let app = InstalledApp(url: target.url) {
                    guard let expectedID = profile.bundleIDsByTarget?[path], expectedID == app.bundleID else {
                        throw IconError.unavailable("Bundle ID приложения не совпадает с профилем или отсутствует в нём.")
                    }
                    if NativeIconMethod.method(for: app) == .snapshot {
                        throw IconError.unavailable("Для оригинала подготовьте системный снимок профиля.")
                    }
                    if app.availability == .system { try systemApps.apply(asset.url, to: app) }
                    else { try icons.apply(asset.url, to: app) }
                } else {
                    try icons.apply(asset.url, to: target.url)
                }
                appliedPaths.append(path)
                results.append(TargetOperationResult(path: path, success: true, message: "Иконка применена."))
            } catch {
                results.append(TargetOperationResult(path: path, success: false, message: error.localizedDescription))
            }
        }

        var appearanceResult: TargetOperationResult?
        var appearanceApplied = false
        if profile.appearance.hasChanges {
            do {
                try appearance.apply(profile.appearance)
                appearanceApplied = true
                appearanceResult = TargetOperationResult(path: "appearance", success: true, message: "Настройки оформления применены.")
            } catch {
                appearanceResult = TargetOperationResult(path: "appearance", success: false, message: error.localizedDescription)
            }
        }

        var updated = profile
        updated.lastAppliedTargets = appliedPaths
        updated.lastAppliedAppearance = appearanceApplied
        do { try library.save(updated) }
        catch {
            results.append(TargetOperationResult(path: "profile", success: false,
                                                 message: "Не удалось сохранить состояние профиля: \(error.localizedDescription)"))
        }
        return ProfileOperationReport(operation: "apply", icons: results, appearance: appearanceResult)
    }

    public func restore(_ profile: CustomizationProfile) -> ProfileOperationReport {
        var results: [TargetOperationResult] = []
        for path in profile.lastAppliedTargets ?? [] {
            do {
                guard let target = CustomizationTarget(url: URL(fileURLWithPath: path)), target.path == path else {
                    throw IconError.changed
                }
                if let app = InstalledApp(url: target.url) {
                    guard let expectedID = profile.bundleIDsByTarget?[path], expectedID == app.bundleID else {
                        throw IconError.unavailable("Bundle ID приложения не совпадает с профилем.")
                    }
                    if app.availability == .system { try systemApps.restore(app) }
                    else { try icons.restore(app) }
                } else {
                    try icons.restore(itemURL: target.url)
                }
                results.append(TargetOperationResult(path: path, success: true, message: "Исходный значок восстановлен."))
            } catch {
                results.append(TargetOperationResult(path: path, success: false, message: error.localizedDescription))
            }
        }

        var appearanceResult: TargetOperationResult?
        if profile.lastAppliedAppearance == true {
            do {
                try appearance.restoreLast()
                appearanceResult = TargetOperationResult(path: "appearance", success: true, message: "Настройки оформления восстановлены.")
            } catch {
                appearanceResult = TargetOperationResult(path: "appearance", success: false, message: error.localizedDescription)
            }
        }

        var updated = profile
        updated.lastAppliedTargets = []
        updated.lastAppliedAppearance = false
        do { try library.save(updated) }
        catch {
            results.append(TargetOperationResult(path: "profile", success: false,
                                                 message: "Не удалось сохранить состояние отката: \(error.localizedDescription)"))
        }
        return ProfileOperationReport(operation: "restore", icons: results, appearance: appearanceResult)
    }
}
