import Foundation
import SQLite3

private let labelSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum DockLabelStyle: String, Codable, CaseIterable, Identifiable {
    case unchanged
    case original
    case bold
    case italic
    case boldItalic = "bold-italic"
    case boldScript = "bold-script"
    case boldFraktur = "bold-fraktur"
    case script
    case fraktur
    case doubleStruck = "double-struck"
    case sansSerif = "sans-serif"
    case sansSerifBold = "sans-serif-bold"
    case sansSerifItalic = "sans-serif-italic"
    case sansSerifBoldItalic = "sans-serif-bold-italic"
    case monospace
    case circled
    case negativeCircled = "negative-circled"
    case fullWidth = "full-width"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .unchanged: return "Не менять"
        case .original: return "Обычный"
        case .bold: return "Mathematical Bold"
        case .italic: return "Mathematical Italic"
        case .boldItalic: return "Mathematical Bold Italic"
        case .boldScript: return "Mathematical Bold Script"
        case .boldFraktur: return "Mathematical Bold Fraktur"
        case .script: return "Mathematical Script"
        case .fraktur: return "Mathematical Fraktur"
        case .doubleStruck: return "Mathematical Double-Struck"
        case .sansSerif: return "Mathematical Sans-Serif"
        case .sansSerifBold: return "Mathematical Sans-Serif Bold"
        case .sansSerifItalic: return "Mathematical Sans-Serif Italic"
        case .sansSerifBoldItalic: return "Mathematical Sans-Serif Bold Italic"
        case .monospace: return "Monospace"
        case .circled: return "Circled"
        case .negativeCircled: return "Negative Circled"
        case .fullWidth: return "Fullwidth"
        }
    }

    public func transform(_ text: String) -> String {
        guard self != .unchanged && self != .original else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            let value = scalar.value
            if self == .fullWidth {
                if value == 0x20 { return UnicodeScalar(0x3000)! }
                if (0x21...0x7E).contains(value) { return UnicodeScalar(value + 0xFEE0)! }
                return scalar
            }
            if (0x41...0x5A).contains(value), let mapped = mappedLetter(value, uppercase: true) { return mapped }
            if (0x61...0x7A).contains(value), let mapped = mappedLetter(value, uppercase: false) { return mapped }
            if (0x30...0x39).contains(value), let mapped = mappedDigit(value) { return mapped }
            return scalar
        }))
    }

    private func mappedLetter(_ value: UInt32, uppercase: Bool) -> Unicode.Scalar? {
        let index = value - (uppercase ? 0x41 : 0x61)
        let base: UInt32
        var exceptions: [UInt32: UInt32] = [:]
        switch self {
        case .bold: base = uppercase ? 0x1D400 : 0x1D41A
        case .italic:
            base = uppercase ? 0x1D434 : 0x1D44E
            if !uppercase { exceptions[0x68] = 0x210E }
        case .boldItalic: base = uppercase ? 0x1D468 : 0x1D482
        case .boldScript: base = uppercase ? 0x1D4D0 : 0x1D4EA
        case .boldFraktur: base = uppercase ? 0x1D56C : 0x1D586
        case .script:
            base = uppercase ? 0x1D49C : 0x1D4B6
            exceptions = uppercase
                ? [0x42: 0x212C, 0x45: 0x2130, 0x46: 0x2131, 0x48: 0x210B, 0x49: 0x2110,
                   0x4C: 0x2112, 0x4D: 0x2133, 0x52: 0x211B]
                : [0x65: 0x212F, 0x67: 0x210A, 0x6F: 0x2134]
        case .fraktur:
            base = uppercase ? 0x1D504 : 0x1D51E
            if uppercase { exceptions = [0x43: 0x212D, 0x48: 0x210C, 0x49: 0x2111, 0x52: 0x211C, 0x5A: 0x2128] }
        case .doubleStruck:
            base = uppercase ? 0x1D538 : 0x1D552
            if uppercase { exceptions = [0x43: 0x2102, 0x48: 0x210D, 0x4E: 0x2115, 0x50: 0x2119,
                                         0x51: 0x211A, 0x52: 0x211D, 0x5A: 0x2124] }
        case .sansSerif: base = uppercase ? 0x1D5A0 : 0x1D5BA
        case .sansSerifBold: base = uppercase ? 0x1D5D4 : 0x1D5EE
        case .sansSerifItalic: base = uppercase ? 0x1D608 : 0x1D622
        case .sansSerifBoldItalic: base = uppercase ? 0x1D63C : 0x1D656
        case .monospace: base = uppercase ? 0x1D670 : 0x1D68A
        case .circled: base = uppercase ? 0x24B6 : 0x24D0
        case .negativeCircled:
            guard uppercase else { return nil }
            base = 0x1F150
        case .fullWidth, .unchanged, .original: return nil
        }
        if let exceptional = exceptions[value] { return Unicode.Scalar(exceptional) }
        return Unicode.Scalar(base + index)
    }

    private func mappedDigit(_ value: UInt32) -> Unicode.Scalar? {
        let index = value - 0x30
        switch self {
        case .bold: return Unicode.Scalar(0x1D7CE + index)
        case .doubleStruck: return Unicode.Scalar(0x1D7D8 + index)
        case .sansSerif: return Unicode.Scalar(0x1D7E2 + index)
        case .sansSerifBold: return Unicode.Scalar(0x1D7EC + index)
        case .monospace: return Unicode.Scalar(0x1D7F6 + index)
        case .circled:
            return Unicode.Scalar(value == 0x30 ? 0x24EA : 0x245F + index)
        case .unchanged, .original, .italic, .boldItalic, .boldScript, .boldFraktur, .script,
             .fraktur, .sansSerifItalic, .sansSerifBoldItalic, .negativeCircled, .fullWidth:
            return nil
        }
    }
}

/// Reversible title styling for app and folder labels in Dock and Launchpad.
/// The original strings are journaled before either database is changed.
public struct DockLabelStyleStore {
    private struct AppTitle: Codable {
        let itemID: Int64
        let original: String
        let styled: String
    }
    private struct GroupTitle: Codable {
        let itemID: Int64
        let original: String
        let styled: String
    }
    private struct DockTitle: Codable {
        let guid: Int64?
        let bundleID: String?
        let url: String?
        let original: String
        let styled: String
    }
    private struct State: Codable {
        var schemaVersion = 1
        let style: DockLabelStyle
        let apps: [AppTitle]
        let groups: [GroupTitle]
        let dock: [DockTitle]
    }
    private struct CurrentTitle {
        let itemID: Int64
        let title: String
        let flags: Int64
    }

    public let stateURL: URL
    public let dockPlistURL: URL
    public let launchpadDatabaseURL: URL

    public init(
        root: URL = IconAssetLibrary.root,
        dockPlistURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.dock.plist"),
        launchpadDatabaseURL: URL = FileManager.default.temporaryDirectory
            .deletingLastPathComponent().appendingPathComponent("0/com.apple.dock.launchpad/db/db")
    ) {
        stateURL = root.appendingPathComponent("Dock Label Style.json")
        self.dockPlistURL = dockPlistURL
        self.launchpadDatabaseURL = launchpadDatabaseURL
    }

    public func currentStyle() -> DockLabelStyle? { loadState()?.style }

    public func apply(_ style: DockLabelStyle) throws {
        if style == .unchanged { return }
        if style == .original {
            if loadState() != nil { try restore() }
            return
        }
        let oldStateData = try? Data(contentsOf: stateURL)
        let previous = loadState()
        let database = try openDatabase()
        defer { sqlite3_close(database) }
        let oldDock = try Data(contentsOf: dockPlistURL)
        guard var plist = try PropertyListSerialization.propertyList(from: oldDock, options: [], format: nil) as? [String: Any] else {
            throw IconError.changed
        }
        let oldAppByID = Dictionary(uniqueKeysWithValues: (previous?.apps ?? []).map { ($0.itemID, $0) })
        let appRows = try appTitles(database)
        var nextApps: [AppTitle] = []
        for row in appRows {
            if let old = oldAppByID[row.itemID], row.title != old.styled { throw IconError.changed }
            let original = oldAppByID[row.itemID]?.original ?? row.title
            let styled = style.transform(original)
            if styled != original { nextApps.append(AppTitle(itemID: row.itemID, original: original, styled: styled)) }
        }
        let oldGroupByID = Dictionary(uniqueKeysWithValues: (previous?.groups ?? []).map { ($0.itemID, $0) })
        var nextGroups: [GroupTitle] = []
        for (itemID, title) in try groupTitles(database) {
            if let old = oldGroupByID[itemID], title != old.styled { throw IconError.changed }
            let original = oldGroupByID[itemID]?.original ?? title
            let styled = style.transform(original)
            if styled != original { nextGroups.append(GroupTitle(itemID: itemID, original: original, styled: styled)) }
        }

        var tiles = plist["persistent-apps"] as? [[String: Any]] ?? []
        let oldDockByKey = Dictionary((previous?.dock ?? []).map { (dockKey($0.guid, $0.bundleID, $0.url), $0) },
                                      uniquingKeysWith: { first, _ in first })
        var nextDock: [DockTitle] = []
        for index in tiles.indices {
            guard var data = tiles[index]["tile-data"] as? [String: Any],
                  let label = data["file-label"] as? String else { continue }
            let guid = (tiles[index]["GUID"] as? NSNumber)?.int64Value
            let bundleID = data["bundle-identifier"] as? String
            let url = ((data["file-data"] as? [String: Any])?["_CFURLString"] as? String)
            let key = dockKey(guid, bundleID, url)
            let old = oldDockByKey[key]
            if let old, label != old.styled { throw IconError.changed }
            let original = old?.original ?? label
            let styled = style.transform(original)
            if styled != original {
                data["file-label"] = styled
                tiles[index]["tile-data"] = data
                nextDock.append(DockTitle(guid: guid, bundleID: bundleID, url: url, original: original, styled: styled))
            }
        }
        plist["persistent-apps"] = tiles
        let newDock = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let state = State(style: style, apps: nextApps, groups: nextGroups, dock: nextDock)
        try save(state)
        do {
            try updateDatabase(database, apps: nextApps, groups: nextGroups, useOriginal: false)
            try writeDock(newDock)
        } catch {
            if let previous {
                try? updateDatabase(database, apps: previous.apps, groups: previous.groups, useOriginal: false)
            } else {
                try? updateDatabase(database, apps: nextApps, groups: nextGroups, useOriginal: true)
            }
            try? oldDock.write(to: dockPlistURL, options: .atomic)
            restoreStateData(oldStateData)
            throw error
        }
    }

    public func restore() throws {
        guard let state = loadState() else { throw IconError.noBackup }
        let database = try openDatabase()
        defer { sqlite3_close(database) }
        let currentApps = Dictionary(uniqueKeysWithValues: try appTitles(database).map { ($0.itemID, $0.title) })
        let currentGroups = Dictionary(uniqueKeysWithValues: try groupTitles(database).map { ($0.0, $0.1) })
        for item in state.apps where currentApps[item.itemID] != item.styled { throw IconError.changed }
        for item in state.groups where currentGroups[item.itemID] != item.styled { throw IconError.changed }
        try validateDockTitles(state)
        let oldDock = try Data(contentsOf: dockPlistURL)
        let newDock = try dockData(restoring: state)
        try updateDatabase(database, apps: state.apps, groups: state.groups, useOriginal: true)
        do { try writeDock(newDock) }
        catch {
            try? updateDatabase(database, apps: state.apps, groups: state.groups, useOriginal: false)
            try? oldDock.write(to: dockPlistURL, options: .atomic)
            throw error
        }
        try FileManager.default.removeItem(at: stateURL)
    }

    /// Reapply journaled labels after Dock/Launchpad rebuilds their caches.
    public func reapply() throws {
        guard let state = loadState() else { return }
        let database = try openDatabase()
        defer { sqlite3_close(database) }
        try updateDatabase(database, apps: state.apps, groups: state.groups, useOriginal: false)
        let data = try dockData(restoring: state, useStyled: true)
        try writeDock(data)
    }

    private func dockData(restoring state: State, useStyled: Bool = false) throws -> Data {
        let data = try Data(contentsOf: dockPlistURL)
        guard var plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            throw IconError.changed
        }
        let changes = Dictionary(state.dock.map { (dockKey($0.guid, $0.bundleID, $0.url), $0) },
                                 uniquingKeysWith: { first, _ in first })
        var tiles = plist["persistent-apps"] as? [[String: Any]] ?? []
        for index in tiles.indices {
            guard var tileData = tiles[index]["tile-data"] as? [String: Any] else { continue }
            let guid = (tiles[index]["GUID"] as? NSNumber)?.int64Value
            let bundleID = tileData["bundle-identifier"] as? String
            let url = ((tileData["file-data"] as? [String: Any])?["_CFURLString"] as? String)
            guard let change = changes[dockKey(guid, bundleID, url)] else { continue }
            tileData["file-label"] = useStyled ? change.styled : change.original
            tiles[index]["tile-data"] = tileData
        }
        plist["persistent-apps"] = tiles
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
    }

    private func validateDockTitles(_ state: State) throws {
        let data = try Data(contentsOf: dockPlistURL)
        guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            throw IconError.changed
        }
        let changes = Dictionary(state.dock.map { (dockKey($0.guid, $0.bundleID, $0.url), $0) },
                                 uniquingKeysWith: { first, _ in first })
        let tiles = plist["persistent-apps"] as? [[String: Any]] ?? []
        for tile in tiles {
            guard let tileData = tile["tile-data"] as? [String: Any],
                  let label = tileData["file-label"] as? String else { continue }
            let guid = (tile["GUID"] as? NSNumber)?.int64Value
            let bundleID = tileData["bundle-identifier"] as? String
            let url = ((tileData["file-data"] as? [String: Any])?["_CFURLString"] as? String)
            guard let change = changes[dockKey(guid, bundleID, url)] else { continue }
            if label != change.styled { throw IconError.changed }
        }
    }

    private func dockKey(_ guid: Int64?, _ bundleID: String?, _ url: String?) -> String {
        if let guid { return "guid:\(guid)" }
        return "\(bundleID ?? "")|\(url ?? "")"
    }

    private func appTitles(_ database: OpaquePointer) throws -> [CurrentTitle] {
        var statement: OpaquePointer?
        let sql = "SELECT i.rowid,i.flags,a.title FROM items i JOIN apps a ON a.item_id=i.rowid WHERE a.title IS NOT NULL"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw sqliteError(database) }
        defer { sqlite3_finalize(statement) }
        var result: [CurrentTitle] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let title = sqlite3_column_text(statement, 2) else { continue }
            result.append(CurrentTitle(itemID: sqlite3_column_int64(statement, 0),
                                       title: String(cString: title), flags: sqlite3_column_int64(statement, 1)))
        }
        return result
    }

    private func groupTitles(_ database: OpaquePointer) throws -> [(Int64, String)] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT item_id,title FROM groups WHERE title IS NOT NULL", -1, &statement, nil) == SQLITE_OK else {
            throw sqliteError(database)
        }
        defer { sqlite3_finalize(statement) }
        var result: [(Int64, String)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let title = sqlite3_column_text(statement, 1) else { continue }
            result.append((sqlite3_column_int64(statement, 0), String(cString: title)))
        }
        return result
    }

    private func updateDatabase(_ database: OpaquePointer, apps: [AppTitle], groups: [GroupTitle], useOriginal: Bool) throws {
        try execute(database, "BEGIN EXCLUSIVE TRANSACTION")
        do {
            for item in apps {
                try updateTitle(database, sql: "UPDATE apps SET title=? WHERE item_id=?", title: useOriginal ? item.original : item.styled, id: item.itemID)
            }
            for item in groups {
                try updateTitle(database, sql: "UPDATE groups SET title=? WHERE item_id=?", title: useOriginal ? item.original : item.styled, id: item.itemID)
            }
            try execute(database, "COMMIT")
        } catch {
            try? execute(database, "ROLLBACK")
            throw error
        }
    }

    private func updateTitle(_ database: OpaquePointer, sql: String, title: String, id: Int64) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw sqliteError(database) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, title, -1, labelSQLiteTransient)
        sqlite3_bind_int64(statement, 2, id)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw sqliteError(database) }
    }

    private func writeDock(_ data: Data) throws {
        let stage = dockPlistURL.deletingLastPathComponent().appendingPathComponent(".dock-label-style-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: stage) }
        try data.write(to: stage, options: .atomic)
        let attributes = try? FileManager.default.attributesOfItem(atPath: dockPlistURL.path)
        let permissions = (attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        guard chmod(stage.path, mode_t(permissions)) == 0,
              rename(stage.path, dockPlistURL.path) == 0 else { throw IconError.operation("Запись подписей Dock", errno) }
    }

    private func openDatabase() throws -> OpaquePointer {
        var database: OpaquePointer?
        let result = sqlite3_open_v2(launchpadDatabaseURL.path, &database,
                                     SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let database else { throw IconError.unavailable("Не удалось открыть Launchpad для стиля подписей (\(result)).") }
        sqlite3_busy_timeout(database, 5000)
        return database
    }

    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw sqliteError(database) }
    }

    private func sqliteError(_ database: OpaquePointer) -> IconError {
        IconError.unavailable("Ошибка базы Launchpad: \(String(cString: sqlite3_errmsg(database)))")
    }

    private func loadState() -> State? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    private func save(_ state: State) throws {
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: stateURL, options: .atomic)
    }

    private func restoreStateData(_ data: Data?) {
        if let data { try? data.write(to: stateURL, options: .atomic) }
        else { try? FileManager.default.removeItem(at: stateURL) }
    }
}
