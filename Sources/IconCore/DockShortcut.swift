import AppKit
import CryptoKit

public struct DockShortcut {
    private struct Location {
        let url: URL
        let bundleID: String
        var name: String { url.deletingPathExtension().lastPathComponent }

        init(directory: URL, app: InstalledApp) {
            let tag = SHA256.hash(data: Data(app.id.utf8)).prefix(6)
                .map { String(format: "%02x", $0) }.joined()
            let name = app.name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
            let appFolder = directory.appendingPathComponent(tag, isDirectory: true)
            url = appFolder.appendingPathComponent("\(name) — тема.app", isDirectory: true)
            bundleID = "local.venturaiconstudio.shortcut.\(tag)"
        }

        func matches(_ app: InstalledApp) -> Bool {
            guard url.resolvingSymlinksInPath().path == url.path,
                  let bundle = Bundle(url: url), bundle.bundleIdentifier == bundleID,
                  let binary = bundle.executableURL,
                  FileManager.default.isExecutableFile(atPath: binary.path) else { return false }
            return bundle.object(forInfoDictionaryKey: "TargetAppPath") as? String == app.id
                && bundle.object(forInfoDictionaryKey: "TargetAppBundleID") as? String == app.bundleID
        }
    }

    public let directory: URL
    public init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Ventura Icon Studio/Dock Shortcuts")) {
        self.directory = directory
    }

    public func existing(for app: InstalledApp) -> URL? {
        guard app.availability == .system else { return nil }
        let location = Location(directory: directory, app: app)
        return location.matches(app) ? location.url : nil
    }

    public func create(for app: InstalledApp, image: URL, executable: URL) throws -> URL {
        guard app.availability == .system,
              let current = InstalledApp(url: app.url), current.id == app.id, current.bundleID == app.bundleID else {
            throw IconError.unavailable("Ярлык предназначен для найденных системных приложений.")
        }
        guard Theme.isImage(image), let icon = NSImage(contentsOf: image) else { throw IconError.invalidImage }
        let fm = FileManager.default
        let location = Location(directory: directory, app: app)
        let final = location.url
        if fm.fileExists(atPath: final.path) {
            guard location.matches(app) else { throw IconError.changed }
            guard NSWorkspace.shared.setIcon(icon, forFile: final.path, options: []) else {
                throw IconError.writeNotConfirmed
            }
        } else {
            let staging = final.deletingLastPathComponent()
                .appendingPathComponent(".\(UUID().uuidString).app", isDirectory: true)
            try install(in: staging, to: location, app: app, icon: icon, executable: executable)
        }
        NSWorkspace.shared.noteFileSystemChanged(final.path)
        return final
    }

    private func install(in staging: URL, to location: Location, app: InstalledApp, icon: NSImage, executable: URL) throws {
        let fm = FileManager.default
        let contents = staging.appendingPathComponent("Contents", isDirectory: true)
        let binaries = contents.appendingPathComponent("MacOS", isDirectory: true)
        try fm.createDirectory(at: binaries, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.copyItem(at: executable, to: binaries.appendingPathComponent("IconStudioShortcut"))
        let properties: [String: Any] = [
            "CFBundleIdentifier": location.bundleID,
            "CFBundleName": location.name,
            "CFBundleDisplayName": location.name,
            "CFBundleExecutable": "IconStudioShortcut",
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1",
            "LSUIElement": true,
            "TargetAppPath": app.id,
            "TargetAppBundleID": app.bundleID,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: properties, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        guard NSWorkspace.shared.setIcon(icon, forFile: staging.path, options: []) else {
            throw IconError.writeNotConfirmed
        }
        try fm.moveItem(at: staging, to: location.url)
    }
}
