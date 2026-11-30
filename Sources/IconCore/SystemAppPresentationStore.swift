import AppKit
import CryptoKit
import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct SystemAppMirrorStatus: Encodable {
    public let hasOverride: Bool
    public let orphanedMirror: Bool
    public let dockMirrorReferences: Int
    public let launchpadMirrorReference: Bool
}

/// Mirrors Recoat's user-level presentation route: keep the signed system
/// bundle intact, register a same-identity user copy, and replace the user's
/// Launchpad/Dock references with that copy.
public struct SystemAppPresentationStore {
    private struct LaunchpadState: Codable, Equatable {
        let itemID: Int64
        let flags: Int64
        let parentID: Int64
        let ordering: Int64
        let title: String?
    }

    private struct DockTileState: Codable, Equatable {
        let guid: Int64?
        let propertyList: Data
    }

    private struct Record: Codable {
        var schemaVersion = 1
        let targetPath: String
        let bundleID: String
        let mirrorPath: String
        var imagePath: String
        var appliedIcon: IconSnapshot? = nil
        let originalLaunchpad: LaunchpadState
        let mirrorLaunchpad: LaunchpadState
        var dockTiles: [DockTileState]
    }

    public let directory: URL
    public let dockPlistURL: URL
    public let launchpadDatabaseURL: URL
    private let mirrors: SystemAppIconMirror
    private let requireProtectedTarget: Bool

    public init(
        directory: URL = IconAssetLibrary.root.appendingPathComponent("System App Overrides", isDirectory: true),
        dockPlistURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.dock.plist"),
        launchpadDatabaseURL: URL = FileManager.default.temporaryDirectory
            .deletingLastPathComponent().appendingPathComponent("0/com.apple.dock.launchpad/db/db"),
        mirrorDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Ventura Icon Studio", isDirectory: true),
        requireProtectedTarget: Bool = true
    ) {
        self.directory = directory
        self.dockPlistURL = dockPlistURL
        self.launchpadDatabaseURL = launchpadDatabaseURL
        self.requireProtectedTarget = requireProtectedTarget
        mirrors = SystemAppIconMirror(directory: mirrorDirectory, requireProtectedTarget: requireProtectedTarget)
    }

    public func hasOverride(for app: InstalledApp) -> Bool {
        guard let record = loadRecord(for: app),
              record.targetPath == app.id, record.bundleID == app.bundleID,
              record.mirrorPath == mirrors.mirrorURL(for: app).path else { return false }
        return mirrors.hasMirror(for: app)
    }

    public func mirrorURL(for app: InstalledApp) -> URL { mirrors.mirrorURL(for: app) }

    public func hasOrphanedMirror(for app: InstalledApp) -> Bool {
        FileManager.default.fileExists(atPath: mirrors.mirrorURL(for: app).path)
            && mirrors.hasMirror(for: app) && !hasOverride(for: app)
    }

    public func inspect(_ app: InstalledApp) throws -> SystemAppMirrorStatus {
        let mirror = mirrors.mirrorURL(for: app)
        let hasOverride = hasOverride(for: app)
        let orphaned = FileManager.default.fileExists(atPath: mirror.path)
            && mirrors.hasMirror(for: app) && !hasOverride
        let root = try dockPropertyList() as? [String: Any] ?? [:]
        let tiles = root["persistent-apps"] as? [[String: Any]] ?? []
        let dockReferences = tiles.reduce(into: 0) { count, tile in
            guard let data = tile["tile-data"] as? [String: Any],
                  dockTile(data, pointsTo: mirror.path, bundleID: app.bundleID) else { return }
            count += 1
        }
        let launchpadReference = try launchpadRow(bundleID: app.bundleID, path: mirror.path) != nil
        return SystemAppMirrorStatus(hasOverride: hasOverride, orphanedMirror: orphaned,
                                     dockMirrorReferences: dockReferences,
                                     launchpadMirrorReference: launchpadReference)
    }

    public func currentImageURL(for app: InstalledApp) -> URL? {
        guard hasOverride(for: app), let record = loadRecord(for: app) else { return nil }
        let url = URL(fileURLWithPath: record.imagePath)
        guard let applied = record.appliedIcon,
              (try? IconSnapshot.read(in: mirrors.mirrorURL(for: app))) == applied,
              Theme.isImage(url) else { return nil }
        return url
    }

    @discardableResult
    public func apply(_ image: URL, to app: InstalledApp) throws -> URL {
        guard (!requireProtectedTarget || app.availability == .system),
              let live = InstalledApp(url: app.url), live.id == app.id, live.bundleID == app.bundleID else {
            throw IconError.changed
        }
        if hasOverride(for: live) {
            guard let oldRecord = loadRecord(for: live),
                  oldRecord.targetPath == live.id, oldRecord.bundleID == live.bundleID else {
                throw IconError.changed
            }
            let mirror = mirrors.mirrorURL(for: live)
            let previousIcon = try IconSnapshot.read(in: mirror)
            var record = oldRecord
            do {
                _ = try mirrors.apply(image, to: live)
                record.imagePath = image.standardizedFileURL.path
                record.appliedIcon = try IconSnapshot.read(in: mirror)
                try save(record, for: live)
                try updateLaunchpad(record, restore: false)
                record = try synchronizePresentationNames(record, for: live)
                return mirror
            } catch {
                let operationError = error
                var rollbackErrors: [String] = []
                do { try save(oldRecord, for: live) }
                catch { rollbackErrors.append(error.localizedDescription) }
                do { try previousIcon.restore(in: mirror) }
                catch { rollbackErrors.append(error.localizedDescription) }
                if !rollbackErrors.isEmpty {
                    throw IconError.rollbackFailed(operationError.localizedDescription, rollbackErrors.joined(separator: "; "))
                }
                throw operationError
            }
        }
        guard FileManager.default.fileExists(atPath: launchpadDatabaseURL.path),
              FileManager.default.fileExists(atPath: dockPlistURL.path) else {
            throw IconError.unavailable("Не найдены пользовательские базы Dock и Launchpad.")
        }

        let mirror = try mirrors.apply(image, to: live)
        var recoveryRecord: Record?
        do {
            try register(mirror)
            guard let originalRow = try waitForRow(bundleID: live.bundleID, path: live.id),
                  let mirrorRow = try waitForRow(bundleID: live.bundleID, path: mirror.path) else {
                throw IconError.unavailable("Launchpad не зарегистрировал пользовательскую копию. Исходное приложение не изменено.")
            }
            let dockPlan = try prepareDockReplacement(for: live, mirror: mirror)
            var record = Record(targetPath: live.id, bundleID: live.bundleID, mirrorPath: mirror.path,
                                imagePath: image.standardizedFileURL.path,
                                originalLaunchpad: originalRow, mirrorLaunchpad: mirrorRow,
                                dockTiles: dockPlan.backups)
            record.appliedIcon = try IconSnapshot.read(in: mirror)
            recoveryRecord = record
            try save(record, for: live)
            try updateLaunchpad(record, restore: false)
            try writeDock(dockPlan.replacement)
            return mirror
        } catch {
            let operationError = error
            var rollbackErrors: [String] = []
            if let recoveryRecord {
                do { try updateLaunchpad(recoveryRecord, restore: true) }
                catch { rollbackErrors.append(error.localizedDescription) }
            }
            do { try unregister(mirror) }
            catch { rollbackErrors.append(error.localizedDescription) }
            do { try mirrors.restore(live) }
            catch { rollbackErrors.append(error.localizedDescription) }
            do { try removeRecord(for: live) }
            catch { rollbackErrors.append(error.localizedDescription) }
            if !rollbackErrors.isEmpty {
                throw IconError.rollbackFailed(operationError.localizedDescription, rollbackErrors.joined(separator: "; "))
            }
            throw operationError
        }
    }

    public func restore(_ app: InstalledApp) throws {
        guard (!requireProtectedTarget || app.availability == .system),
              let live = InstalledApp(url: app.url), live.id == app.id, live.bundleID == app.bundleID,
              let record = loadRecord(for: live), record.targetPath == live.id,
              record.bundleID == live.bundleID else { throw IconError.noBackup }
        let mirror = mirrors.mirrorURL(for: live)
        let mirrorExists = FileManager.default.fileExists(atPath: mirror.path)
        guard !mirrorExists || mirrors.hasMirror(for: live) else { throw IconError.changed }
        let dockReplacement = try prepareDockRestore(record)
        try updateLaunchpad(record, restore: true)
        do {
            try writeDock(dockReplacement)
        } catch {
            try? updateLaunchpad(record, restore: false)
            throw error
        }
        if mirrorExists {
            try? unregister(mirror)
            try mirrors.restore(live)
        } else {
            try mirrors.removeIdentity(for: live)
        }
        try removeRecord(for: live)
    }

    func retireForNativeIcon(_ app: InstalledApp) throws {
        guard NativeIconMethod.method(for: app) == .snapshot, hasOverride(for: app),
              let record = loadRecord(for: app) else { throw IconError.noBackup }
        let mirror = mirrors.mirrorURL(for: app)
        guard let original = try launchpadRow(bundleID: app.bundleID, path: app.id),
              let copy = try launchpadRow(bundleID: app.bundleID, path: mirror.path),
              original.itemID == record.originalLaunchpad.itemID,
              copy.itemID == record.mirrorLaunchpad.itemID,
              original.flags & 128 != 0, copy.flags & 128 == 0 else { throw IconError.presentationChanged }

        let savedDock = try Data(contentsOf: dockPlistURL)
        let updatedDock = try prepareDockRestore(record)
        let archive = directory.appendingPathComponent("Retired Mirrors.noindex", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: archive, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try savedDock.write(to: archive.appendingPathComponent("Dock.plist"), options: .atomic)
        try fm.copyItem(at: recordURL(for: app), to: archive.appendingPathComponent("Presentation.json"))
        let encoder = JSONEncoder()
        try encoder.encode([original, copy]).write(to: archive.appendingPathComponent("Launchpad.json"), options: .atomic)

        let database = try openLaunchpad()
        defer { sqlite3_close(database) }
        let archivedMirror = archive.appendingPathComponent(mirror.lastPathComponent + ".backup")
        var moved = false
        var dockWritten = false
        try execute(database, "BEGIN IMMEDIATE TRANSACTION")
        do {
            guard try launchpadRow(database, id: original.itemID) == original,
                  try launchpadRow(database, id: copy.itemID) == copy,
                  try Data(contentsOf: dockPlistURL) == savedDock else { throw IconError.presentationChanged }
            try setLaunchpadState(database, original, flags: original.flags & ~128,
                                  parentID: copy.parentID, ordering: copy.ordering)
            // Remove the cached rendition for the uncustomized native tile. Dock can repopulate it from the original.
            try execute(database, "DELETE FROM image_cache WHERE item_id IN (\(original.itemID), \(copy.itemID))")
            try execute(database, "DELETE FROM items WHERE rowid = \(copy.itemID)")
            try writeDock(updatedDock)
            dockWritten = true
            try unregister(mirror)
            try fm.moveItem(at: mirror, to: archivedMirror)
            moved = true
            try register(app.resolvedURL)
            try execute(database, "COMMIT")
        } catch {
            try? execute(database, "ROLLBACK")
            if moved { try? fm.moveItem(at: archivedMirror, to: mirror) }
            try? register(mirror)
            if dockWritten { try? writeDock(savedDock) }
            throw error
        }
        try mirrors.removeIdentity(for: app)
        try removeRecord(for: app)
    }

    /// Dock and Launchpad reload only after this explicit action.
    public func refreshDockAndLaunchpad() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = ["Dock"]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw IconError.unavailable("Dock не перезапустился. Изменения сохранены; можно повторить обновление.")
        }

        // Dock rebuilds some Launchpad fields from Launch Services at startup.
        // Wait for that pass to finish, then restore the user's title and placement.
        var restarted = false
        for attempt in 0..<80 {
            if isDockRunning() {
                restarted = true
                if attempt > 3 { break }
            } else {
                restarted = false
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard restarted else {
            throw IconError.unavailable("Dock завершился, но не запустился повторно.")
        }
        // Give Launch Services time to repopulate the Launchpad database after
        // Dock starts; otherwise it can overwrite our rows immediately after.
        Thread.sleep(forTimeInterval: 2.0)
        for record in try allRecords() {
            guard let app = InstalledApp(url: URL(fileURLWithPath: record.targetPath)),
                  app.bundleID == record.bundleID else { throw IconError.changed }
            try updateLaunchpad(record, restore: false)
            _ = try synchronizePresentationNames(record, for: app)
        }
        try DockLabelStyleStore().reapply()
    }

    private func isDockRunning() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "Dock"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch { return false }
    }

    private func allRecords() throws -> [Record] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(Record.self, from: Data(contentsOf: $0)) }
    }

    private func register(_ appURL: URL) throws {
        try runLSRegister(["-f", appURL.path])
    }

    private func unregister(_ appURL: URL) throws {
        try runLSRegister(["-u", appURL.path])
    }

    private func runLSRegister(_ arguments: [String]) throws {
        let executable = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = errors.fileHandleForReading.readDataToEndOfFile()
            throw IconError.unavailable(String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                .nonEmpty ?? "Launch Services не принял пользовательскую копию.")
        }
    }

    private func waitForRow(bundleID: String, path: String) throws -> LaunchpadState? {
        for attempt in 0..<40 {
            if let row = try launchpadRow(bundleID: bundleID, path: path) { return row }
            if attempt < 39 { Thread.sleep(forTimeInterval: 0.25) }
        }
        return nil
    }

    private func launchpadRow(bundleID: String, path: String) throws -> LaunchpadState? {
        let database = try openLaunchpad()
        defer { sqlite3_close(database) }
        let sql = """
        SELECT i.rowid, i.flags, i.parent_id, i.ordering, a.bookmark, a.title
        FROM apps a JOIN items i ON a.item_id = i.rowid
        WHERE a.bundleid = ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw sqliteError(database, "Чтение Launchpad")
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, bundleID, -1, sqliteTransient)
        while sqlite3_step(statement) == SQLITE_ROW {
            let data: Data? = {
                guard let bytes = sqlite3_column_blob(statement, 4) else { return nil }
                return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 4)))
            }()
            guard let data, bookmark(data, resolvesTo: path) else { continue }
            return LaunchpadState(itemID: sqlite3_column_int64(statement, 0),
                                  flags: sqlite3_column_int64(statement, 1),
                                  parentID: sqlite3_column_int64(statement, 2),
                                  ordering: sqlite3_column_int64(statement, 3),
                                  title: sqlite3_column_text(statement, 5).map { String(cString: $0) })
        }
        return nil
    }

    private func bookmark(_ data: Data, resolvesTo path: String) -> Bool {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return false }
        return url.standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private func updateLaunchpad(_ record: Record, restore: Bool) throws {
        let database = try openLaunchpad()
        defer { sqlite3_close(database) }
        try execute(database, "BEGIN EXCLUSIVE TRANSACTION")
        do {
            let original = try launchpadRow(database, id: record.originalLaunchpad.itemID)
            let mirror = try launchpadRow(database, id: record.mirrorLaunchpad.itemID)
            guard original != nil else { throw IconError.changed }
            if restore {
                if original == record.originalLaunchpad {
                    // A retry after the database transaction already committed is safe.
                    if mirror != nil { try execute(database, "DELETE FROM items WHERE rowid = \(record.mirrorLaunchpad.itemID)") }
                } else {
                    guard let original,
                          original.flags == (record.originalLaunchpad.flags | 128) else {
                        throw IconError.changed
                    }
                    try setLaunchpadState(database, record.originalLaunchpad)
                    if mirror != nil { try execute(database, "DELETE FROM items WHERE rowid = \(record.mirrorLaunchpad.itemID)") }
                }
            } else {
                guard let mirror else { throw IconError.changed }
                let archived = try original.map {
                    try isManagedPage(database, pageID: $0.parentID, markerName: "Launchpad Originals Pages")
                } ?? false
                let organized = try isManagedPage(database, pageID: mirror.parentID,
                                                  markerName: "Launchpad Category Pages")
                if archived, let original {
                    let flags = record.originalLaunchpad.flags | 128
                    if original.flags != flags {
                        try setFlags(database, itemID: original.itemID, flags: flags)
                    }
                } else {
                    try setLaunchpadState(database, record.originalLaunchpad,
                                          flags: record.originalLaunchpad.flags | 128,
                                          parentID: record.originalLaunchpad.parentID,
                                          ordering: record.originalLaunchpad.ordering)
                }
                if archived || organized {
                    if mirror.flags & 128 != 0 {
                        try setFlags(database, itemID: mirror.itemID, flags: mirror.flags & ~128)
                    }
                } else {
                    try setLaunchpadState(database, mirror, flags: mirror.flags & ~128,
                                          parentID: record.originalLaunchpad.parentID,
                                          ordering: record.originalLaunchpad.ordering)
                }
                if let title = record.originalLaunchpad.title {
                    try setTitle(database, itemID: mirror.itemID, title: title)
                }
            }
            try execute(database, "COMMIT")
        } catch {
            try? execute(database, "ROLLBACK")
            throw error
        }
    }

    private func isManagedPage(_ database: OpaquePointer, pageID: Int64, markerName: String) throws -> Bool {
        let marker = directory.appendingPathComponent(markerName)
        guard let text = try? String(contentsOf: marker, encoding: .utf8) else { return false }
        let uuids = Set(text.split(whereSeparator: \.isNewline).compactMap { UUID(uuidString: String($0)) })
        guard !uuids.isEmpty else { return false }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT uuid FROM items WHERE rowid=? AND type=3", -1,
                                 &statement, nil) == SQLITE_OK, let statement else {
            throw sqliteError(database, "Проверка папки оригиналов")
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, pageID)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            guard let value = sqlite3_column_text(statement, 0),
                  let uuid = UUID(uuidString: String(cString: value)) else { return false }
            return uuids.contains(uuid)
        case SQLITE_DONE: return false
        default: throw sqliteError(database, "Чтение папки оригиналов")
        }
    }

    private func launchpadRow(_ database: OpaquePointer, id: Int64) throws -> LaunchpadState? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database,
                                 "SELECT i.rowid,i.flags,i.parent_id,i.ordering,a.title FROM items i LEFT JOIN apps a ON a.item_id=i.rowid WHERE i.rowid=?",
                                 -1,
                                 &statement, nil) == SQLITE_OK else { throw sqliteError(database, "Чтение элемента Launchpad") }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return LaunchpadState(itemID: sqlite3_column_int64(statement, 0),
                              flags: sqlite3_column_int64(statement, 1),
                              parentID: sqlite3_column_int64(statement, 2),
                              ordering: sqlite3_column_int64(statement, 3),
                              title: sqlite3_column_text(statement, 4).map { String(cString: $0) })
    }

    private func setFlags(_ database: OpaquePointer, itemID: Int64, flags: Int64) throws {
        try withStatement(database, "UPDATE items SET flags=? WHERE rowid=?") { statement in
            sqlite3_bind_int64(statement, 1, flags)
            sqlite3_bind_int64(statement, 2, itemID)
        }
    }

    private func setLaunchpadState(_ database: OpaquePointer, _ state: LaunchpadState,
                                   flags: Int64? = nil, parentID: Int64? = nil, ordering: Int64? = nil) throws {
        try withStatement(database, "UPDATE items SET flags=?, parent_id=?, ordering=? WHERE rowid=?") { statement in
            sqlite3_bind_int64(statement, 1, flags ?? state.flags)
            sqlite3_bind_int64(statement, 2, parentID ?? state.parentID)
            sqlite3_bind_int64(statement, 3, ordering ?? state.ordering)
            sqlite3_bind_int64(statement, 4, state.itemID)
        }
    }

    private func setTitle(_ database: OpaquePointer, itemID: Int64, title: String) throws {
        try withStatement(database, "UPDATE apps SET title=? WHERE item_id=?") { statement in
            sqlite3_bind_text(statement, 1, title, -1, sqliteTransient)
            sqlite3_bind_int64(statement, 2, itemID)
        }
    }

    private func prepareDockReplacement(for app: InstalledApp, mirror: URL) throws -> (replacement: Data, backups: [DockTileState]) {
        var plist = try dockPropertyList()
        guard var root = plist as? [String: Any] else { throw IconError.changed }
        var tiles = root["persistent-apps"] as? [[String: Any]] ?? []
        var backups: [DockTileState] = []
        for index in tiles.indices {
            guard var tileData = tiles[index]["tile-data"] as? [String: Any],
                  dockTile(tileData, pointsTo: app.id, bundleID: app.bundleID) else { continue }
            backups.append(try encodeDockTile(tiles[index]))
            var fileData = tileData["file-data"] as? [String: Any] ?? [:]
            fileData["_CFURLString"] = mirror.absoluteString
            fileData["_CFURLStringType"] = 15
            tileData["file-data"] = fileData
            tileData["file-label"] = tileData["file-label"] as? String ?? app.name
            tileData["bundle-identifier"] = app.bundleID
            if let bookmark = try? mirror.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                tileData["book"] = bookmark
            }
            tiles[index]["tile-data"] = tileData
        }
        root["persistent-apps"] = tiles
        plist = root
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        return (data, backups)
    }

    @discardableResult
    private func synchronizePresentationNames(_ record: Record, for app: InstalledApp) throws -> Record {
        let database = try openLaunchpad()
        defer { sqlite3_close(database) }
        guard let original = try launchpadRow(database, id: record.originalLaunchpad.itemID),
              let mirror = try launchpadRow(database, id: record.mirrorLaunchpad.itemID),
              let title = original.title else { throw IconError.changed }
        try setTitle(database, itemID: mirror.itemID, title: title)

        var root = try dockPropertyList() as? [String: Any] ?? [:]
        var tiles = root["persistent-apps"] as? [[String: Any]] ?? []
        var updatedRecord = record
        var backupByGUID = Dictionary(record.dockTiles.compactMap { state in
            state.guid.map { ($0, state.propertyList) }
        }, uniquingKeysWith: { first, _ in first })
        var changed = false
        for index in tiles.indices {
            guard var tileData = tiles[index]["tile-data"] as? [String: Any] else { continue }
            let guid = (tiles[index]["GUID"] as? NSNumber)?.int64Value

            if dockTile(tileData, pointsTo: app.id, bundleID: app.bundleID) {
                let backup = try encodeDockTile(tiles[index])
                guard let guid = backup.guid else { throw IconError.presentationChanged }
                if let existingIndex = updatedRecord.dockTiles.firstIndex(where: { $0.guid == guid }) {
                    updatedRecord.dockTiles[existingIndex] = backup
                } else if !updatedRecord.dockTiles.contains(where: { $0.guid == nil && $0.propertyList == backup.propertyList }) {
                    updatedRecord.dockTiles.append(backup)
                }
                backupByGUID[guid] = backup.propertyList
                var fileData = tileData["file-data"] as? [String: Any] ?? [:]
                fileData["_CFURLString"] = URL(fileURLWithPath: record.mirrorPath).absoluteString
                fileData["_CFURLStringType"] = 15
                tileData["file-data"] = fileData
                tileData["bundle-identifier"] = app.bundleID
                if let bookmark = try? URL(fileURLWithPath: record.mirrorPath)
                    .bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                    tileData["book"] = bookmark
                }
                tiles[index]["tile-data"] = tileData
                changed = true
                continue
            }

            guard dockTile(tileData, pointsTo: record.mirrorPath, bundleID: record.bundleID) else { continue }
            if let saved = guid.flatMap({ backupByGUID[$0] }),
               let originalTile = try? PropertyListSerialization.propertyList(from: saved, options: [], format: nil) as? [String: Any],
               let originalData = originalTile["tile-data"] as? [String: Any],
               let originalLabel = originalData["file-label"] {
                if (tileData["file-label"] as? String) != (originalLabel as? String) {
                    tileData["file-label"] = originalLabel
                    changed = true
                }
            }
            tiles[index]["tile-data"] = tileData
        }
        if changed {
            root["persistent-apps"] = tiles
            if updatedRecord.dockTiles != record.dockTiles { try save(updatedRecord, for: app) }
            try writeDock(PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0))
        }
        return updatedRecord
    }

    private func prepareDockRestore(_ record: Record) throws -> Data {
        var root = try dockPropertyList() as? [String: Any] ?? [:]
        let tiles = root["persistent-apps"] as? [[String: Any]] ?? []
        let backupsByGUID = Dictionary(record.dockTiles.compactMap { backup in
            backup.guid.map { ($0, backup.propertyList) }
        }, uniquingKeysWith: { first, _ in first })
        var restoredTiles: [[String: Any]] = []
        for tile in tiles {
            guard let tileData = tile["tile-data"] as? [String: Any],
                  dockTile(tileData, pointsTo: record.mirrorPath, bundleID: record.bundleID) else {
                restoredTiles.append(tile)
                continue
            }
            guard let guid = (tile["GUID"] as? NSNumber)?.int64Value,
                  let saved = backupsByGUID[guid],
                  let original = try PropertyListSerialization.propertyList(from: saved, options: [], format: nil) as? [String: Any],
                  let originalData = original["tile-data"] as? [String: Any],
                  dockTile(originalData, pointsTo: record.targetPath, bundleID: record.bundleID) else {
                throw IconError.presentationChanged
            }
            restoredTiles.append(original)
        }
        root["persistent-apps"] = restoredTiles
        return try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
    }

    private func dockTile(_ tile: [String: Any], pointsTo path: String, bundleID: String) -> Bool {
        let idMatches = tile["bundle-identifier"] as? String == bundleID
        guard let fileData = tile["file-data"] as? [String: Any],
              let value = fileData["_CFURLString"] as? String,
              let url = URL(string: value) else { return false }
        return url.standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path
            && idMatches
    }

    private func encodeDockTile(_ tile: [String: Any]) throws -> DockTileState {
        let data = try PropertyListSerialization.data(fromPropertyList: tile, format: .binary, options: 0)
        return DockTileState(guid: (tile["GUID"] as? NSNumber)?.int64Value, propertyList: data)
    }

    private func dockPropertyList() throws -> Any {
        let data = try Data(contentsOf: dockPlistURL)
        return try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
    }

    private func writeDock(_ data: Data) throws {
        let attributes = try? FileManager.default.attributesOfItem(atPath: dockPlistURL.path)
        let permissions = (attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        let stage = dockPlistURL.deletingLastPathComponent().appendingPathComponent(".com.apple.dock.\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: stage) }
        try data.write(to: stage, options: .atomic)
        guard chmod(stage.path, mode_t(permissions)) == 0 else { throw IconError.operation("Права файла Dock", errno) }
        guard rename(stage.path, dockPlistURL.path) == 0 else { throw IconError.operation("Запись настроек Dock", errno) }
    }

    private func openLaunchpad() throws -> OpaquePointer {
        var database: OpaquePointer?
        let result = sqlite3_open_v2(launchpadDatabaseURL.path, &database,
                                     SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let database else {
            throw IconError.unavailable("Не удалось открыть базу Launchpad: \(result)")
        }
        sqlite3_busy_timeout(database, 5000)
        return database
    }

    private func withStatement(_ database: OpaquePointer, _ sql: String,
                               bind: (OpaquePointer) -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw sqliteError(database, "Подготовка записи Launchpad") }
        defer { sqlite3_finalize(statement) }
        bind(statement)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw sqliteError(database, "Запись Launchpad") }
    }

    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw sqliteError(database, "Обновление Launchpad")
        }
    }

    private func sqliteError(_ database: OpaquePointer, _ operation: String) -> IconError {
        IconError.unavailable("\(operation): \(String(cString: sqlite3_errmsg(database)))")
    }

    private func recordURL(for app: InstalledApp) -> URL {
        let name = SHA256.hash(data: Data(app.id.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(name).json")
    }

    private func loadRecord(for app: InstalledApp) -> Record? {
        guard let data = try? Data(contentsOf: recordURL(for: app)) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    private func save(_ record: Record, for app: InstalledApp) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(record).write(to: recordURL(for: app), options: .atomic)
    }

    private func removeRecord(for app: InstalledApp) throws {
        let url = recordURL(for: app)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
