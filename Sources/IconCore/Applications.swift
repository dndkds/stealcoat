import Foundation
import Darwin

public struct InstalledApp: Identifiable, Hashable {
    public let name: String
    public let bundleID: String
    public let url: URL
    public let resolvedURL: URL
    public var id: String { resolvedURL.path }

    public init?(url: URL) {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        guard let bundle = Bundle(url: resolved), let identifier = bundle.bundleIdentifier else { return nil }
        self.url = url
        resolvedURL = resolved
        bundleID = identifier
        name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
    }

    public var availability: Availability {
        let path = resolvedURL.path
        if path.hasPrefix("/System/") {
            return .system
        }
        var volume = statfs()
        let hasVolume = path.withCString { statfs($0, &volume) } == 0
        if hasVolume && (UInt64(volume.f_flags) & UInt64(MNT_RDONLY)) != 0 {
            return .readOnly
        }
        return FileManager.default.isWritableFile(atPath: path) ? .direct : .needsPermission
    }
}

public enum Availability: String {
    case direct = "Прямая замена"
    case system = "Системное приложение · Dock/Launchpad"
    case readOnly = "Том только для чтения"
    case needsPermission = "Нет доступа на запись"
}

public enum ApplicationCatalog {
    public static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [InstalledApp] {
        let roots = [
            URL(fileURLWithPath: "/Applications"),
            home.appendingPathComponent("Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Library/CoreServices/Applications"),
        ]
        let fm = FileManager.default
        var results: [String: InstalledApp] = [:]
        let excludedPackages: Set<String> = ["agysignbak", "bundle", "framework", "xpc", "pkg", "appex"]
        var directories = Array(roots.reversed())
        while let root = directories.popLast() {
            guard let children = try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            ) else { continue }
            for url in children where !url.lastPathComponent.hasPrefix(".") {
                if url.pathExtension.lowercased() == "app" {
                    if let app = InstalledApp(url: url), results[app.id] == nil { results[app.id] = app }
                    continue
                }
                guard !excludedPackages.contains(url.pathExtension.lowercased()),
                      let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink != true else { continue }
                directories.append(url)
            }
        }
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        if let app = InstalledApp(url: finder), results[app.id] == nil { results[app.id] = app }
        return results.values.sorted { ($0.name.localizedStandardCompare($1.name) == .orderedSame)
            ? $0.url.path < $1.url.path : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
