import AppKit

public struct Assignment: Identifiable {
    public let app: InstalledApp
    public var image: URL?
    public var candidates: [URL]
    public var enabled: Bool
    public var id: String { app.id }
    public var requiresChoice: Bool { image == nil && !candidates.isEmpty }

    public init(app: InstalledApp) {
        self.app = app
        image = nil
        candidates = []
        enabled = false
    }
}

public enum Theme {
    private struct Entry: Decodable {
        let path: String
        let asset: String
        let section: String?
        let bundleID: String?
    }

    public static let allowed = ["png", "icns"]

    public static func isImage(_ url: URL) -> Bool {
        guard allowed.contains(url.pathExtension.lowercased()),
              let image = NSImage(contentsOf: url), image.isValid,
              image.size.width > 0, image.size.height > 0 else { return false }
        return true
    }

    public static func importFolder(_ folder: URL, apps: [InstalledApp]) throws -> [Assignment] {
        let fm = FileManager.default
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        let manifest = root.appendingPathComponent(".installer/plan.json")
        var indexed: [String: Set<URL>] = [:]
        if fm.fileExists(atPath: manifest.path) {
            let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: manifest))
            let paths = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
            for entry in entries where !entry.path.isEmpty && entry.section != "Dock" {
                let target = URL(fileURLWithPath: entry.path).resolvingSymlinksInPath().standardizedFileURL
                guard let app = paths[target.path],
                      entry.bundleID == nil || app.bundleID == entry.bundleID else { continue }
                let asset = root.appendingPathComponent(entry.asset).resolvingSymlinksInPath().standardizedFileURL
                guard asset.path.hasPrefix(root.path + "/"), isImage(asset) else { continue }
                indexed[app.id, default: []].insert(asset)
            }
        } else if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            let byName = Dictionary(grouping: apps, by: { normalized($0.name) })
            let byID = Dictionary(grouping: apps, by: { $0.bundleID.lowercased() })
            for case let url as URL in enumerator {
                let asset = url.resolvingSymlinksInPath().standardizedFileURL
                guard asset.path.hasPrefix(root.path + "/"), allowed.contains(asset.pathExtension.lowercased()),
                      (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let name = asset.deletingPathExtension().lastPathComponent
                let matched = byID[name.lowercased()] ?? byName[normalized(name)] ?? []
                guard !matched.isEmpty, isImage(asset) else { continue }
                for app in matched { indexed[app.id, default: []].insert(asset) }
            }
        }
        let counts = Dictionary(grouping: apps, by: { normalized($0.name) })
        return apps.map { app in
            var row = Assignment(app: app)
            row.candidates = (indexed[app.id] ?? []).sorted { $0.path < $1.path }
            if row.candidates.count == 1 {
                let explicit = fm.fileExists(atPath: manifest.path)
                    || row.candidates[0].deletingPathExtension().lastPathComponent.lowercased() == app.bundleID.lowercased()
                if explicit || counts[normalized(app.name)]?.count == 1 {
                    row.image = row.candidates[0]
                    row.enabled = true
                }
            }
            return row
        }
    }

    private static func normalized(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }
}
