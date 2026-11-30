import AppKit
import CryptoKit
import Foundation

/// Creates a user-writable app bundle that points at the original system app's
/// Contents and executable. The system app bundle itself is never modified.
public struct SystemAppIconMirror {
    private struct Identity: Codable, Equatable {
        var schemaVersion = 1
        let targetPath: String
        let bundleID: String
        let executableName: String
    }

    public let directory: URL
    private let requireProtectedTarget: Bool

    public init(
        directory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Ventura Icon Studio", isDirectory: true),
        requireProtectedTarget: Bool = true
    ) {
        self.directory = directory.standardizedFileURL
        self.requireProtectedTarget = requireProtectedTarget
    }

    public func mirrorURL(for app: InstalledApp) -> URL {
        let digest = SHA256.hash(data: Data(app.id.utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        let name = app.name.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return directory.appendingPathComponent("\(name) — тема-\(digest).app", isDirectory: true)
    }

    @discardableResult
    public func apply(_ imageURL: URL, to app: InstalledApp) throws -> URL {
        let live = try validated(app)
        guard Theme.isImage(imageURL), let image = NSImage(contentsOf: imageURL) else {
            throw IconError.invalidImage
        }
        let dockImage = AppIconImageRenderer.render(image)
        let final = mirrorURL(for: live)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if FileManager.default.fileExists(atPath: final.path) {
            guard matches(final, app: live) else { throw IconError.changed }
            let previous = try IconSnapshot.read(in: final)
            do {
                guard NSWorkspace.shared.setIcon(dockImage, forFile: final.path, options: []) else {
                    throw IconError.writeNotConfirmed
                }
                let updated = try IconSnapshot.read(in: final)
                guard updated.hasCustomIcon else { throw IconError.writeNotConfirmed }
            } catch {
                let operationError = error
                do { try previous.restore(in: final) }
                catch { throw IconError.rollbackFailed(operationError.localizedDescription, error.localizedDescription) }
                throw operationError
            }
        } else {
            let stage = directory.appendingPathComponent(".stage-\(UUID().uuidString).app", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: stage) }
            do {
                try build(stage, for: live, image: dockImage)
                try FileManager.default.moveItem(at: stage, to: final)
                try saveIdentity(for: live)
                guard matches(final, app: live), hasCustomIcon(final) else {
                    throw IconError.writeNotConfirmed
                }
            } catch {
                let operationError = error
                try? FileManager.default.removeItem(at: final)
                try? FileManager.default.removeItem(at: identityURL(for: live))
                throw operationError
            }
        }
        NSWorkspace.shared.noteFileSystemChanged(final.path)
        return final
    }

    public func restore(_ app: InstalledApp) throws {
        let live = try validated(app)
        let mirror = mirrorURL(for: live)
        guard FileManager.default.fileExists(atPath: mirror.path) else { throw IconError.noBackup }
        guard matches(mirror, app: live) else { throw IconError.changed }
        try FileManager.default.removeItem(at: mirror)
        try? FileManager.default.removeItem(at: identityURL(for: live))
        NSWorkspace.shared.noteFileSystemChanged(mirror.path)
    }

    public func hasMirror(for app: InstalledApp) -> Bool {
        matches(mirrorURL(for: app), app: app)
    }

    func removeIdentity(for app: InstalledApp) throws {
        let identity = identityURL(for: app)
        if FileManager.default.fileExists(atPath: identity.path) {
            try FileManager.default.removeItem(at: identity)
        }
    }

    private func validated(_ app: InstalledApp) throws -> InstalledApp {
        guard let live = InstalledApp(url: app.url), live.id == app.id, live.bundleID == app.bundleID else {
            throw IconError.changed
        }
        if requireProtectedTarget && live.availability != .system {
            throw IconError.unavailable("Пользовательская копия предназначена только для защищённых системных приложений.")
        }
        guard let contents = Bundle(url: live.resolvedURL)?.executableURL,
              FileManager.default.isExecutableFile(atPath: contents.path) else {
            throw IconError.unavailable("У приложения не найден запускаемый файл.")
        }
        return live
    }

    private func build(_ stage: URL, for app: InstalledApp, image: NSImage) throws {
        let fm = FileManager.default
        let sourceBundle = app.resolvedURL
        let sourceContents = sourceBundle.appendingPathComponent("Contents", isDirectory: true)
        let mirrorContents = stage.appendingPathComponent("Contents", isDirectory: true)
        try fm.createDirectory(at: mirrorContents, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o755])

        let sourceInfo = sourceContents.appendingPathComponent("Info.plist")
        let mirrorInfo = mirrorContents.appendingPathComponent("Info.plist")
        try fm.copyItem(at: sourceInfo, to: mirrorInfo)
        let sourceEntries = try fm.contentsOfDirectory(at: sourceContents, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles])
        for entry in sourceEntries where entry.lastPathComponent != "Info.plist" {
            let destination = mirrorContents.appendingPathComponent(entry.lastPathComponent)
            try fm.createSymbolicLink(at: destination, withDestinationURL: entry)
        }
        guard NSWorkspace.shared.setIcon(image, forFile: stage.path, options: []) else {
            throw IconError.writeNotConfirmed
        }
    }

    private func matches(_ mirror: URL, app: InstalledApp) -> Bool {
        guard mirror.resolvingSymlinksInPath().path == mirror.standardizedFileURL.path,
              let data = try? Data(contentsOf: identityURL(for: app)),
              let identity = try? JSONDecoder().decode(Identity.self, from: data),
              identity.targetPath == app.id, identity.bundleID == app.bundleID,
              let bundle = Bundle(url: mirror), bundle.bundleIdentifier == app.bundleID,
              let executable = bundle.executableURL,
              executable.lastPathComponent == identity.executableName,
              FileManager.default.isExecutableFile(atPath: executable.path) else { return false }
        let sourceContents = URL(fileURLWithPath: app.id, isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: sourceContents, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return false }
        return entries.filter { $0.lastPathComponent != "Info.plist" }
            .allSatisfy { source in
                let link = mirror.appendingPathComponent("Contents", isDirectory: true)
                    .appendingPathComponent(source.lastPathComponent)
                return (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == source.path
            }
    }

    private func identityURL(for app: InstalledApp) -> URL {
        let digest = SHA256.hash(data: Data(app.id.utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("Manifests", isDirectory: true)
            .appendingPathComponent("\(digest).json")
    }

    private func saveIdentity(for app: InstalledApp) throws {
        let url = identityURL(for: app)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let identity = Identity(targetPath: app.id, bundleID: app.bundleID,
                                executableName: Bundle(url: app.resolvedURL)?.executableURL?.lastPathComponent ?? "")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(identity).write(to: url, options: .atomic)
    }

    private func hasCustomIcon(_ mirror: URL) -> Bool {
        let icon = mirror.appendingPathComponent("Icon\r")
        return FileManager.default.fileExists(atPath: icon.path)
            && (try? Data(contentsOf: icon.appendingPathComponent("..namedfork/rsrc")))?.isEmpty == false
    }
}
