import AppKit
import CryptoKit
@_spi(SnapshotChecks) import IconCore
import SQLite3

final class CoreChecks {
    private var root: URL!
    private var alpha: URL!
    private var beta: URL!

    func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        alpha = try makeImage("Alpha", rgb: (230, 36, 67))
        beta = try makeImage("Beta", rgb: (54, 90, 230))
    }

    func testNativeSnapshotTransactions() throws {
        try NativeSnapshotChecks.run(root: root, image: alpha)
    }

    func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testInstallAndRestoreAcrossInstances() throws {
        let app = try fixture("Fixture", id: "local.fixture.roundtrip")
        let directory = root.appendingPathComponent("Backups")
        let install = IconStore(directory: directory)
        let initial = try iconFork(app)
        checkNil(initial)
        try install.apply(alpha, to: app)
        checkNotNil(try iconFork(app))
        checkEqual(install.currentImageURL(for: app), alpha.standardizedFileURL)
        let fresh = IconStore(directory: directory)
        checkTrue(fresh.hasBackup(for: app))
        checkEqual(fresh.currentImageURL(for: app), alpha.standardizedFileURL)
        try fresh.restore(app)
        checkEqual(try iconFork(app), initial)
        checkNil(fresh.currentImageURL(for: app))
        checkFalse(fresh.hasBackup(for: app))
    }

    func testRepeatedInstallPreservesPreviouslyCustomizedIcon() throws {
        let app = try fixture("Fixture", id: "local.fixture.custom")
        checkTrue(NSWorkspace.shared.setIcon(try unwrap(NSImage(contentsOf: alpha)), forFile: app.id, options: []))
        let before = try unwrap(iconFork(app))
        let store = IconStore(directory: root.appendingPathComponent("Backups"))
        try store.apply(beta, to: app)
        checkNotEqual(try iconFork(app), before)
        try store.apply(beta, to: app)
        try store.restore(app)
        checkEqual(try iconFork(app), before)
    }

    func testExternalChangesArePreserved() throws {
        let app = try fixture("Fixture", id: "local.fixture.conflict")
        let store = IconStore(directory: root.appendingPathComponent("Backups"))
        try store.apply(alpha, to: app)
        checkTrue(NSWorkspace.shared.setIcon(try unwrap(NSImage(contentsOf: beta)), forFile: app.id, options: []))
        let external = try iconFork(app)
        checkThrows(try store.restore(app))
        checkTrue(store.hasBackup(for: app))
        checkEqual(try iconFork(app), external)
        checkNil(store.currentImageURL(for: app))
    }

    func testAmbiguousNameNeedsApprovalAndBundleIDResolvesIt() throws {
        let first = try fixture("Sample", id: "local.fixture.one", subfolder: "One")
        let second = try fixture("Sample", id: "local.fixture.two", subfolder: "Two")
        let theme = root.appendingPathComponent("Theme")
        try FileManager.default.createDirectory(at: theme, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: alpha, to: theme.appendingPathComponent("Sample.png"))
        let ambiguous = try Theme.importFolder(theme, apps: [first, second])
        checkTrue(ambiguous.allSatisfy(\.requiresChoice))
        try FileManager.default.removeItem(at: theme.appendingPathComponent("Sample.png"))
        try FileManager.default.copyItem(at: alpha, to: theme.appendingPathComponent("local.fixture.one.png"))
        let byID = try Theme.importFolder(theme, apps: [first, second])
        checkEqual(byID.map(\.enabled), [true, false])
    }

    func testManifestDoesNotImportEscapingAssetOrDockEntry() throws {
        let app = try fixture("Fixture", id: "local.fixture.manifest")
        let folder = root.appendingPathComponent("Theme")
        let manifest = folder.appendingPathComponent(".installer")
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: beta, to: folder.appendingPathComponent("Beta.png"))
        let entries = [
            ["path": app.id, "asset": "../Alpha.png", "section": "Программы"],
            ["path": app.id, "asset": "Beta.png", "section": "Dock"],
        ]
        try JSONSerialization.data(withJSONObject: entries).write(to: manifest.appendingPathComponent("plan.json"))
        checkFalse(try unwrap(Theme.importFolder(folder, apps: [app]).first).enabled)
    }

    func testBatchContinuesAfterInvalidInputAndRestoresEachApp() throws {
        let first = try fixture("One", id: "local.fixture.batch.one")
        let invalid = try fixture("Two", id: "local.fixture.batch.two")
        let last = try fixture("Three", id: "local.fixture.batch.three")
        let store = IconStore(directory: root.appendingPathComponent("Backups"))
        let rows = [
            assignment(first, image: alpha),
            assignment(invalid, image: root.appendingPathComponent("Missing.png")),
            assignment(last, image: beta),
        ]
        var visited: [String] = []
        let install = store.applyBatch(rows) { visited.append($0.id) }
        checkEqual(install.map(\.id), rows.map(\.id))
        checkEqual(visited, rows.map(\.id))
        if case .success = install[1].result { checkTrue(false) }
        checkNotNil(try iconFork(first))
        checkNil(try iconFork(invalid))
        checkNotNil(try iconFork(last))
        let restored = store.restoreBatch([first, invalid, last])
        checkEqual(restored.map(\.id), rows.map(\.id))
        if case .success = restored[1].result { checkTrue(false) }
        checkNil(try iconFork(first))
        checkNil(try iconFork(last))
    }

    private func assignment(_ app: InstalledApp, image: URL) -> Assignment {
        var row = Assignment(app: app)
        row.image = image
        row.enabled = true
        return row
    }

    func testProtectedSafariGetsShortcutWithSeparateIdentity() throws {
        let system = try unwrap(InstalledApp(url: URL(fileURLWithPath: "/Applications/Safari.app")))
        checkEqual(system.availability, .system)
        let store = IconStore(directory: root.appendingPathComponent("Backups"))
        checkThrows(try store.apply(alpha, to: system))
        checkFalse(store.hasBackup(for: system))
        let directory = root.appendingPathComponent("Shortcuts")
        let shortcuts = DockShortcut(directory: directory)
        checkNil(shortcuts.existing(for: system))
        let result = try shortcuts.create(for: system, image: alpha, executable: URL(fileURLWithPath: "/usr/bin/true"))
        let shortcut = try unwrap(Bundle(url: result))
        checkNotEqual(shortcut.bundleIdentifier, system.bundleID)
        checkEqual(shortcut.object(forInfoDictionaryKey: "TargetAppPath") as? String, system.id)
        checkEqual(shortcut.object(forInfoDictionaryKey: "TargetAppBundleID") as? String, system.bundleID)
        let data = try Data(contentsOf: result.appendingPathComponent("Icon\r/..namedfork/rsrc"))
        checkGreaterThan(data.count, 0)
        let updated = try shortcuts.create(for: system, image: beta, executable: URL(fileURLWithPath: "/usr/bin/true"))
        checkEqual(updated, result)
        checkNotEqual(try Data(contentsOf: result.appendingPathComponent("Icon\r/..namedfork/rsrc")), data)
        checkEqual(DockShortcut(directory: directory).existing(for: system), result)
    }

    func testSystemAppMirrorUsesOriginalExecutableWithoutChangingSourcePackage() throws {
        let appFolder = root.appendingPathComponent("MirrorSource.app", isDirectory: true)
        let contents = appFolder.appendingPathComponent("Contents", isDirectory: true)
        let binaries = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
        let executable = binaries.appendingPathComponent("MirrorSource")
        try FileManager.default.createSymbolicLink(at: executable, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        let info: [String: Any] = [
            "CFBundleIdentifier": "local.fixture.system-mirror",
            "CFBundlePackageType": "APPL",
            "CFBundleName": "MirrorSource",
            "CFBundleExecutable": "MirrorSource",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let app = try unwrap(InstalledApp(url: appFolder))
        let originalIcon = try iconFork(app)
        let mirror = SystemAppIconMirror(directory: root.appendingPathComponent("SystemMirrors"),
                                         requireProtectedTarget: false)

        let mirrorURL = try mirror.apply(alpha, to: app)
        checkEqual(Bundle(url: mirrorURL)?.bundleIdentifier, app.bundleID)
        checkEqual(Bundle(url: mirrorURL)?.executableURL?.path,
                    mirrorURL.appendingPathComponent("Contents/MacOS/MirrorSource").path)
        let linkDestination = try FileManager.default.destinationOfSymbolicLink(
            atPath: mirrorURL.appendingPathComponent("Contents/MacOS/MirrorSource").path)
        checkEqual(URL(fileURLWithPath: linkDestination).resolvingSymlinksInPath().path,
                    executable.resolvingSymlinksInPath().path)
        checkEqual(try iconFork(app), originalIcon)
        checkNotNil(try iconFork(mirrorURL))
        checkTrue(mirror.hasMirror(for: app))
        let firstMirrorIcon = try iconFork(mirrorURL)
        try mirror.apply(beta, to: app)
        checkNotEqual(try iconFork(mirrorURL), firstMirrorIcon)
        let changedMirrorIcon = try iconFork(mirrorURL)
        var invalidReapplyFailed = false
        do { _ = try mirror.apply(root.appendingPathComponent("missing.png"), to: app) }
        catch { invalidReapplyFailed = true }
        checkTrue(invalidReapplyFailed)
        checkEqual(try iconFork(mirrorURL), changedMirrorIcon)

        try mirror.restore(app)
        checkFalse(mirror.hasMirror(for: app))
        checkFalse(FileManager.default.fileExists(atPath: mirrorURL.path))
        checkEqual(try iconFork(app), originalIcon)
    }

    func testSystemAppPresentationSwapAndRestoreOnIsolatedDatabases() throws {
        let appFolder = root.appendingPathComponent("PresentationSource.app", isDirectory: true)
        let contents = appFolder.appendingPathComponent("Contents", isDirectory: true)
        let binaries = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: binaries.appendingPathComponent("PresentationSource"),
                                                   withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        let info: [String: Any] = [
            "CFBundleIdentifier": "local.fixture.presentation-swap",
            "CFBundlePackageType": "APPL",
            "CFBundleName": "PresentationSource",
            "CFBundleExecutable": "PresentationSource",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let app = try unwrap(InstalledApp(url: appFolder))
        let mirrorDirectory = root.appendingPathComponent("PresentationMirrors", isDirectory: true)
        let mirrorStore = SystemAppIconMirror(directory: mirrorDirectory, requireProtectedTarget: false)
        let mirrorURL = try mirrorStore.apply(alpha, to: app)

        let launchpad = root.appendingPathComponent("Launchpad.db")
        var database: OpaquePointer?
        checkEqual(sqlite3_open(launchpad.path, &database), SQLITE_OK)
        let schema = """
        CREATE TABLE items (rowid INTEGER PRIMARY KEY ASC, uuid VARCHAR, flags INTEGER, type INTEGER, parent_id INTEGER NOT NULL, ordering INTEGER);
        CREATE TABLE apps (item_id INTEGER PRIMARY KEY, title VARCHAR, bundleid VARCHAR, storeid VARCHAR, category_id INTEGER, moddate REAL, bookmark BLOB);
        CREATE TRIGGER item_deleted AFTER DELETE ON items BEGIN DELETE FROM apps WHERE rowid=old.rowid; END;
        """
        checkEqual(sqlite3_exec(database, schema, nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        database = nil
        try addLaunchpadRow(databaseAt: launchpad, rowID: 11, app: app, title: app.name, flags: 0, ordering: 3)
        try addLaunchpadRow(databaseAt: launchpad, rowID: 12, app: app, title: app.name, flags: 0, ordering: 8,
                            pathOverride: mirrorURL)

        let dockPlist = root.appendingPathComponent("com.apple.dock.plist")
        let tile: [String: Any] = [
            "GUID": 77,
            "tile-data": [
                "bundle-identifier": app.bundleID,
                "file-label": app.name,
                "file-data": ["_CFURLString": app.resolvedURL.absoluteString, "_CFURLStringType": 15],
            ],
            "tile-type": "file-tile",
        ]
        try PropertyListSerialization.data(fromPropertyList: ["persistent-apps": [tile]], format: .xml, options: 0)
            .write(to: dockPlist)
        let manager = SystemAppPresentationStore(
            directory: root.appendingPathComponent("PresentationState"), dockPlistURL: dockPlist,
            launchpadDatabaseURL: launchpad, mirrorDirectory: mirrorDirectory, requireProtectedTarget: false)

        checkEqual(try manager.apply(beta, to: app), mirrorURL)
        checkTrue(manager.hasOverride(for: app))
        let activeStatus = try manager.inspect(app)
        checkTrue(activeStatus.hasOverride)
        checkFalse(activeStatus.orphanedMirror)
        checkEqual(activeStatus.dockMirrorReferences, 1)
        checkTrue(activeStatus.launchpadMirrorReference)
        let appliedDock = try PropertyListSerialization.propertyList(from: Data(contentsOf: dockPlist), options: [], format: nil)
        let appliedTiles = (appliedDock as? [String: Any])?["persistent-apps"] as? [[String: Any]] ?? []
        let appliedFileData = appliedTiles.first?["tile-data"] as? [String: Any]
        checkEqual((appliedFileData?["file-data"] as? [String: Any])?["_CFURLString"] as? String,
                   mirrorURL.absoluteString)
        checkEqual(manager.currentImageURL(for: app), beta.standardizedFileURL)
        checkTrue(NSWorkspace.shared.setIcon(try unwrap(NSImage(contentsOf: alpha)),
                                             forFile: mirrorURL.path, options: []))
        checkEqual(manager.currentImageURL(for: app), nil)
        checkEqual(try manager.apply(beta, to: app), mirrorURL)
        checkEqual(manager.currentImageURL(for: app), beta.standardizedFileURL)
        let appliedOriginalState = try unwrap(launchpadValues(databaseAt: launchpad, rowID: 11))
        let appliedMirrorState = try unwrap(launchpadValues(databaseAt: launchpad, rowID: 12))
        checkEqual(appliedOriginalState.0, 128)
        checkEqual(appliedOriginalState.1, 67)
        checkEqual(appliedOriginalState.2, 3)
        checkEqual(appliedMirrorState.0, 0)
        checkEqual(appliedMirrorState.1, 67)
        checkEqual(appliedMirrorState.2, 3)

        let archivePage = UUID().uuidString
        try archivePage.write(to: manager.directory.appendingPathComponent("Launchpad Originals Pages"),
                              atomically: true, encoding: .utf8)
        checkEqual(sqlite3_open(launchpad.path, &database), SQLITE_OK)
        let archiveSQL = """
        INSERT INTO items(rowid,uuid,flags,type,parent_id,ordering) VALUES(90,'\(archivePage)',0,3,89,0);
        UPDATE items SET parent_id=90, ordering=4 WHERE rowid=11;
        """
        checkEqual(sqlite3_exec(database, archiveSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        database = nil

        var changedDock = try PropertyListSerialization.propertyList(from: Data(contentsOf: dockPlist), options: [], format: nil) as! [String: Any]
        var changedTiles = changedDock["persistent-apps"] as! [[String: Any]]
        changedTiles.append([
            "GUID": 78,
            "tile-data": [
                "bundle-identifier": app.bundleID,
                "file-label": "Newly pinned \(app.name)",
                "file-data": ["_CFURLString": app.resolvedURL.absoluteString, "_CFURLStringType": 15],
            ],
            "tile-type": "file-tile",
        ])
        changedDock["persistent-apps"] = changedTiles
        try PropertyListSerialization.data(fromPropertyList: changedDock, format: .xml, options: 0).write(to: dockPlist)
        checkEqual(try manager.apply(alpha, to: app), mirrorURL)
        checkEqual(manager.currentImageURL(for: app), alpha.standardizedFileURL)
        let archivedOriginal = try unwrap(launchpadValues(databaseAt: launchpad, rowID: 11))
        checkEqual(archivedOriginal.1, 90)
        checkEqual(archivedOriginal.2, 4)
        let synchronizedDock = try PropertyListSerialization.propertyList(from: Data(contentsOf: dockPlist), options: [], format: nil)
        let synchronizedTiles = (synchronizedDock as? [String: Any])?["persistent-apps"] as? [[String: Any]] ?? []
        checkEqual(synchronizedTiles.count, 2)
        for tile in synchronizedTiles {
            let data = tile["tile-data"] as? [String: Any]
            checkEqual((data?["file-data"] as? [String: Any])?["_CFURLString"] as? String, mirrorURL.absoluteString)
        }

        var withExternalMirror = synchronizedDock as! [String: Any]
        var tilesWithExternalMirror = synchronizedTiles
        tilesWithExternalMirror.append([
            "GUID": 79,
            "tile-data": [
                "bundle-identifier": app.bundleID,
                "file-label": "External mirror tile",
                "file-data": ["_CFURLString": mirrorURL.absoluteString, "_CFURLStringType": 15],
            ],
            "tile-type": "file-tile",
        ])
        withExternalMirror["persistent-apps"] = tilesWithExternalMirror
        try PropertyListSerialization.data(fromPropertyList: withExternalMirror, format: .xml, options: 0).write(to: dockPlist)
        checkThrows(try manager.restore(app))
        checkTrue(manager.hasOverride(for: app))
        let afterConflict = try PropertyListSerialization.propertyList(from: Data(contentsOf: dockPlist), options: [], format: nil) as! [String: Any]
        checkEqual((afterConflict["persistent-apps"] as? [[String: Any]])?.count, 3)

        withExternalMirror["persistent-apps"] = synchronizedTiles
        try PropertyListSerialization.data(fromPropertyList: withExternalMirror, format: .xml, options: 0).write(to: dockPlist)

        try manager.restore(app)
        checkFalse(manager.hasOverride(for: app))
        let restoredDock = try PropertyListSerialization.propertyList(from: Data(contentsOf: dockPlist), options: [], format: nil)
        let restoredTiles = (restoredDock as? [String: Any])?["persistent-apps"] as? [[String: Any]] ?? []
        let restoredFileData = restoredTiles.first?["tile-data"] as? [String: Any]
        checkEqual((restoredFileData?["file-data"] as? [String: Any])?["_CFURLString"] as? String,
                   app.resolvedURL.absoluteString)
        let restoredAllTiles = (restoredDock as? [String: Any])?["persistent-apps"] as? [[String: Any]] ?? []
        checkEqual(restoredAllTiles.count, 2)
        checkEqual(manager.currentImageURL(for: app), nil)
        let restoredOriginalState = try unwrap(launchpadValues(databaseAt: launchpad, rowID: 11))
        checkEqual(restoredOriginalState.0, 0)
        checkEqual(restoredOriginalState.1, 67)
        checkEqual(restoredOriginalState.2, 3)
        checkNil(try launchpadValues(databaseAt: launchpad, rowID: 12))
        checkFalse(FileManager.default.fileExists(atPath: mirrorURL.path))

        let orphanMirror = try mirrorStore.apply(alpha, to: app)
        try addLaunchpadRow(databaseAt: launchpad, rowID: 13, app: app, title: "Orphan mirror",
                            flags: 0, ordering: 10, pathOverride: orphanMirror)
        let orphanStatus = try manager.inspect(app)
        checkFalse(orphanStatus.hasOverride)
        checkTrue(orphanStatus.orphanedMirror)
        checkEqual(orphanStatus.dockMirrorReferences, 0)
        checkTrue(orphanStatus.launchpadMirrorReference)
    }

    func testDockLabelStylesJournalReapplyAndRestore() throws {
        for style in DockLabelStyle.allCases where style != .unchanged && style != .original {
            checkNotEqual(style.transform("Safari 123"), "Safari 123")
        }
        checkEqual(DockLabelStyle.circled.transform("A0"), "Ⓐ⓪")
        checkEqual(DockLabelStyle.italic.transform("h"), "ℎ")
        checkEqual(DockLabelStyle.bold.transform("Книги"), "Книги")
        let launchpad = root.appendingPathComponent("FontLaunchpad.db")
        var database: OpaquePointer?
        checkEqual(sqlite3_open(launchpad.path, &database), SQLITE_OK)
        let schema = """
        CREATE TABLE items (rowid INTEGER PRIMARY KEY, flags INTEGER, parent_id INTEGER NOT NULL, ordering INTEGER);
        CREATE TABLE apps (item_id INTEGER PRIMARY KEY, title TEXT, bundleid TEXT);
        CREATE TABLE groups (item_id INTEGER PRIMARY KEY, title TEXT);
        INSERT INTO items VALUES (11,0,2,0),(12,128,2,1);
        INSERT INTO apps VALUES (11,'Safari','com.apple.Safari'),(12,'Books','com.apple.iBooksX');
        INSERT INTO groups VALUES (21,'Utilities');
        """
        checkEqual(sqlite3_exec(database, schema, nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        database = nil
        let dock = root.appendingPathComponent("FontDock.plist")
        let tile: [String: Any] = [
            "GUID": 42,
            "tile-data": ["bundle-identifier": "com.apple.Safari", "file-label": "Safari"],
        ]
        try PropertyListSerialization.data(fromPropertyList: ["persistent-apps": [tile]], format: .xml, options: 0).write(to: dock)
        let store = DockLabelStyleStore(root: root, dockPlistURL: dock, launchpadDatabaseURL: launchpad)
        try store.apply(.bold)
        let styledSafari = DockLabelStyle.bold.transform("Safari")
        checkEqual(try sqliteText(at: launchpad, sql: "SELECT title FROM apps WHERE item_id=11"), styledSafari)
        checkEqual(try sqliteText(at: launchpad, sql: "SELECT title FROM apps WHERE item_id=12"), DockLabelStyle.bold.transform("Books"))
        checkEqual(try sqliteText(at: launchpad, sql: "SELECT title FROM groups WHERE item_id=21"), DockLabelStyle.bold.transform("Utilities"))
        checkEqual(try dockLabel(at: dock, index: 0), styledSafari)
        checkEqual(store.currentStyle(), .bold)

        database = nil
        checkEqual(sqlite3_open(launchpad.path, &database), SQLITE_OK)
        checkEqual(sqlite3_exec(database, "UPDATE apps SET title='Safari' WHERE item_id=11", nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        try store.reapply()
        checkEqual(try sqliteText(at: launchpad, sql: "SELECT title FROM apps WHERE item_id=11"), styledSafari)
        database = nil
        checkEqual(sqlite3_open(launchpad.path, &database), SQLITE_OK)
        checkEqual(sqlite3_exec(database, "UPDATE apps SET title='External' WHERE item_id=11", nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        checkThrows(try store.restore())
        checkEqual(try sqliteText(at: launchpad, sql: "SELECT title FROM apps WHERE item_id=11"), "External")
        try store.reapply()
        try store.restore()
        checkEqual(try sqliteText(at: launchpad, sql: "SELECT title FROM apps WHERE item_id=11"), "Safari")
        checkEqual(try sqliteText(at: launchpad, sql: "SELECT title FROM apps WHERE item_id=12"), "Books")
        checkEqual(try sqliteText(at: launchpad, sql: "SELECT title FROM groups WHERE item_id=21"), "Utilities")
        checkEqual(try dockLabel(at: dock, index: 0), "Safari")
        checkNil(store.currentStyle())
        checkEqual(DockLabelStyle.bold.transform("Книги"), "Книги")
    }

    func testPointerSizeSettingUsesTheIsolatedAccessibilityPreference() throws {
        let suiteName = "local.ventura-icon-studio.pointer-test.\(UUID().uuidString)"
        let defaults = try unwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(1.4, forKey: "mouseDriverCursorSize")
        let store = DesktopAppearanceStore(root: root.appendingPathComponent("PointerAppearance"),
                                           accessibilityDefaults: defaults)
        checkEqual(store.current().pointerSize, 1.4)
        var appearance = DesktopAppearance()
        appearance.pointerSize = 2.6
        try store.apply(appearance)
        checkEqual(store.current().pointerSize, 2.6)
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testPointerColorsRoundTripThroughVenturaAccessibilityAPI() throws {
        let store = PointerColorStore()
        checkTrue(store.isAvailable)
        let original = try unwrap(store.current())
        defer { try? store.restore(original) }
        try store.apply(enabled: true, fillHex: "#D33682", outlineHex: "#35A9E8")
        let changed = try unwrap(store.current())
        checkTrue(changed.isOverridden)
        checkEqual(changed.fillHex, "#D33682")
        checkEqual(changed.outlineHex, "#35A9E8")
        checkThrows(try store.apply(enabled: true, fillHex: "not-a-color"))
        checkEqual(store.current(), changed)
        try store.restore(original)
        checkEqual(store.current(), original)
    }

    private func sqliteText(at path: URL, sql: String) throws -> String? {
        var database: OpaquePointer?
        guard sqlite3_open(path.path, &database) == SQLITE_OK, let database else { throw IconError.changed }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw IconError.changed }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    private func dockLabel(at path: URL, index: Int) throws -> String? {
        let data = try Data(contentsOf: path)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        let tiles = plist?["persistent-apps"] as? [[String: Any]] ?? []
        guard tiles.indices.contains(index) else { return nil }
        return (tiles[index]["tile-data"] as? [String: Any])?["file-label"] as? String
    }

    private func addLaunchpadRow(databaseAt path: URL, rowID: Int64, app: InstalledApp, title: String,
                                 flags: Int64, ordering: Int64, pathOverride: URL? = nil) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path.path, &db) == SQLITE_OK, let db else { throw IconError.changed }
        defer { sqlite3_close(db) }
        let rowSQL = "INSERT INTO items(rowid,uuid,flags,type,parent_id,ordering) VALUES(?,?,?,?,?,?)"
        var row: OpaquePointer?
        guard sqlite3_prepare_v2(db, rowSQL, -1, &row, nil) == SQLITE_OK, let row else { throw IconError.changed }
        sqlite3_bind_int64(row, 1, rowID)
        sqlite3_bind_text(row, 2, UUID().uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_int64(row, 3, flags)
        sqlite3_bind_int64(row, 4, 4)
        sqlite3_bind_int64(row, 5, 67)
        sqlite3_bind_int64(row, 6, ordering)
        let rowStatus = sqlite3_step(row)
        sqlite3_finalize(row)
        guard rowStatus == SQLITE_DONE else { throw IconError.changed }

        let target = pathOverride ?? app.resolvedURL
        let bookmark = try target.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let appSQL = "INSERT INTO apps(item_id,title,bundleid,bookmark) VALUES(?,?,?,?)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, appSQL, -1, &statement, nil) == SQLITE_OK, let statement else { throw IconError.changed }
        sqlite3_bind_int64(statement, 1, rowID)
        sqlite3_bind_text(statement, 2, title, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(statement, 3, app.bundleID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        _ = bookmark.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, 4, bytes.baseAddress, Int32(bookmark.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        let appStatus = sqlite3_step(statement)
        sqlite3_finalize(statement)
        guard appStatus == SQLITE_DONE else { throw IconError.changed }
    }

    private func launchpadValues(databaseAt path: URL, rowID: Int64) throws -> (Int64, Int64, Int64)? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { throw IconError.changed }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT flags,parent_id,ordering FROM items WHERE rowid=?", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw IconError.changed }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, rowID)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return (sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 1), sqlite3_column_int64(statement, 2))
    }

    func testFolderIconCanBeAppliedAndRestored() throws {
        let folder = root.appendingPathComponent("Custom Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = IconStore(directory: root.appendingPathComponent("FolderBackups"))
        let before = try iconFork(folder)
        try store.apply(alpha, to: folder)
        checkNotNil(try iconFork(folder))
        checkEqual(try unwrap(store.currentImageURL(for: folder)), alpha.standardizedFileURL)
        checkTrue(store.hasBackup(for: folder))
        try store.restore(itemURL: folder)
        checkEqual(try iconFork(folder), before)
        checkNil(store.currentImageURL(for: folder))
        checkFalse(store.hasBackup(for: folder))
    }

    func testIconLibraryStoresMultipleVariantsAndProfiles() throws {
        let app = try fixture("LibraryFixture", id: "local.fixture.library")
        let target = try unwrap(CustomizationTarget(url: app.url))
        let libraryRoot = root.appendingPathComponent("UserData", isDirectory: true)
        let library = IconAssetLibrary(root: libraryRoot)
        let first = try library.importImage(alpha, for: target)
        let second = try library.importImage(beta, for: target)
        checkNotEqual(first.id, second.id)
        checkEqual(library.assets(for: target).count, 2)
        let profile = CustomizationProfile(name: "Тестовая тема", iconsByTarget: [target.path: second.id])
        try library.save(profile)
        let restored = IconAssetLibrary(root: libraryRoot)
        checkEqual(restored.profiles.first?.name, "Тестовая тема")
        checkEqual(restored.asset(id: second.id)?.url, second.url)
    }

    func testProfileAssetCanSwitchAndRestoreApplicationIcon() throws {
        let app = try fixture("ProfileFixture", id: "local.fixture.profile")
        let target = try unwrap(CustomizationTarget(url: app.url))
        let library = IconAssetLibrary(root: root.appendingPathComponent("ProfileData"))
        let first = try library.importImage(alpha, for: target)
        let second = try library.importImage(beta, for: target)
        let store = IconStore(directory: root.appendingPathComponent("ProfileBackups"))
        let original = try iconFork(app)
        try store.apply(first.url, to: app)
        try store.apply(second.url, to: app)
        checkNotEqual(try iconFork(app), original)
        try store.restore(app)
        checkEqual(try iconFork(app), original)
    }

    func testLibraryCatalogMigratesMissingVersionAndCollections() throws {
        let dataRoot = root.appendingPathComponent("LegacyData", isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["assets": [], "targetAssets": [:], "profiles": []])
            .write(to: dataRoot.appendingPathComponent("Customization.json"))
        let library = IconAssetLibrary(root: dataRoot)
        checkEqual(library.assets.count, 0)
        checkEqual(library.profiles.count, 0)
        try library.save(CustomizationProfile(name: "После миграции"))
        checkEqual(IconAssetLibrary(root: dataRoot).profiles.count, 1)
    }

    func testBackupJournalMigratesMissingVersion() throws {
        let app = try fixture("LegacyBackup", id: "local.fixture.legacy-backup")
        let backupDirectory = root.appendingPathComponent("LegacyBackups")
        let store = IconStore(directory: backupDirectory)
        try store.apply(alpha, to: app)
        let journal = try unwrap(FileManager.default.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "json" }))
        var record = try unwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        record.removeValue(forKey: "schemaVersion")
        try JSONSerialization.data(withJSONObject: record).write(to: journal)
        try IconStore(directory: backupDirectory).restore(app)
        checkNil(try iconFork(app))
    }

    func testAppearanceProfileCodableRoundTrip() throws {
        var appearance = DesktopAppearance()
        appearance.mode = .dark
        appearance.wallpaperPath = root.appendingPathComponent("wallpaper.jpg").path
        appearance.dockPosition = .left
        appearance.dockTileSize = 52
        appearance.dockMagnification = true
        appearance.dockMagnificationSize = 72
        appearance.pointerSize = 2.1
        appearance.accentColor = 4
        appearance.alertSoundName = "Basso"
        appearance.dockLabelStyle = .monospace
        appearance.pointerColorsEnabled = true
        appearance.pointerFillColorHex = "#D33682"
        appearance.pointerOutlineColorHex = "#35A9E8"
        let profile = CustomizationProfile(name: "Полная тема", appearance: appearance)
        let decoded = try JSONDecoder().decode(CustomizationProfile.self, from: JSONEncoder().encode(profile))
        checkEqual(decoded.name, profile.name)
        checkEqual(decoded.appearance, appearance)
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as! [String: Any]
        var legacyAppearance = legacy["appearance"] as! [String: Any]
        legacyAppearance.removeValue(forKey: "dockLabelStyle")
        legacyAppearance.removeValue(forKey: "pointerSize")
        legacyAppearance.removeValue(forKey: "pointerColorsEnabled")
        legacyAppearance.removeValue(forKey: "pointerFillColorHex")
        legacyAppearance.removeValue(forKey: "pointerOutlineColorHex")
        legacy["appearance"] = legacyAppearance
        let migrated = try JSONDecoder().decode(CustomizationProfile.self,
            from: JSONSerialization.data(withJSONObject: legacy))
        checkNil(migrated.appearance.dockLabelStyle)
        checkNil(migrated.appearance.pointerSize)
        checkNil(migrated.appearance.pointerColorsEnabled)
        checkNil(migrated.appearance.pointerFillColorHex)
        checkNil(migrated.appearance.pointerOutlineColorHex)
    }

    func testSharedProfileManagerAppliesAndRestoresWithBundleValidation() throws {
        let app = try fixture("ManagerFixture", id: "local.fixture.manager")
        let target = try unwrap(CustomizationTarget(url: app.url))
        let dataRoot = root.appendingPathComponent("ManagerData", isDirectory: true)
        let library = IconAssetLibrary(root: dataRoot)
        let asset = try library.importImage(alpha, for: target)
        let profile = CustomizationProfile(name: "Менеджер", iconsByTarget: [target.path: asset.id],
                                           bundleIDsByTarget: [target.path: app.bundleID])
        try library.save(profile)
        let manager = CustomizationManager(library: library,
            icons: IconStore(directory: dataRoot.appendingPathComponent("Backups")),
            appearance: DesktopAppearanceStore(root: dataRoot))
        let applied = manager.apply(profile)
        checkEqual(applied.failed, 0)
        checkEqual(applied.succeeded, 1)
        checkNotNil(try iconFork(app))
        let persisted = try unwrap(library.profile(matching: "Менеджер"))
        checkEqual(persisted.lastAppliedTargets, [target.path])
        let restored = manager.restore(persisted)
        checkEqual(restored.failed, 0)
        checkEqual(restored.succeeded, 1)
        checkNil(try iconFork(app))

        var invalid = profile
        invalid.name = "Wrong Bundle"
        invalid.bundleIDsByTarget = [target.path: "wrong.bundle.id"]
        let rejected = manager.apply(invalid)
        checkEqual(rejected.failed, 1)
        checkNil(try iconFork(app))
    }

    private func fixture(_ name: String, id: String, subfolder: String = "Apps") throws -> InstalledApp {
        let app = root.appendingPathComponent(subfolder).appendingPathComponent(name + ".app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleName": name]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return try unwrap(InstalledApp(url: app))
    }

    private func iconFork(_ app: InstalledApp) throws -> Data? {
        try iconFork(app.resolvedURL)
    }

    private func iconFork(_ target: URL) throws -> Data? {
        let icon = target.appendingPathComponent("Icon\r")
        guard FileManager.default.fileExists(atPath: icon.path) else { return nil }
        return try Data(contentsOf: icon.appendingPathComponent("..namedfork/rsrc"))
    }

    private func makeImage(_ name: String, rgb: (UInt8, UInt8, UInt8)) throws -> URL {
        let bitmap = try unwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let data = try unwrap(bitmap.bitmapData)
        for y in 0..<32 {
            for x in 0..<32 {
                let p = data.advanced(by: y * bitmap.bytesPerRow + x * 4)
                p[0] = rgb.0; p[1] = rgb.1; p[2] = rgb.2; p[3] = 255
            }
        }
        let url = root.appendingPathComponent(name + ".png")
        try unwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        return url
    }
}

struct CheckFailure: LocalizedError {
    var errorDescription: String? { "Ожидалось непустое значение" }
}

var failures = 0

func verify(_ result: @autoclosure () throws -> Bool, line: UInt) {
    do {
        if try result() { return }
        print("  Строка \(line): условие не выполнено")
    } catch { print("  Строка \(line): \(error.localizedDescription)") }
    failures += 1
}

func unwrap<T>(_ value: @autoclosure () throws -> T?) throws -> T {
    guard let result = try value() else { throw CheckFailure() }
    return result
}

func checkEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: T, line: UInt = #line) {
    verify(try a() == b, line: line)
}
func checkNotEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: T, line: UInt = #line) {
    verify(try a() != b, line: line)
}
func checkNil<T>(_ a: @autoclosure () throws -> T?, line: UInt = #line) {
    verify(try a() == nil, line: line)
}
func checkNotNil<T>(_ a: @autoclosure () throws -> T?, line: UInt = #line) {
    verify(try a() != nil, line: line)
}
func checkTrue(_ a: @autoclosure () throws -> Bool, line: UInt = #line) {
    verify(try a(), line: line)
}
func checkFalse(_ a: @autoclosure () throws -> Bool, line: UInt = #line) {
    verify(try !a(), line: line)
}
func checkThrows(_ a: @autoclosure () throws -> Void, line: UInt = #line) {
    do { try a(); verify(false, line: line) } catch {}
}
func checkGreaterThan(_ a: Int, _ b: Int, line: UInt = #line) {
    verify(a > b, line: line)
}

let suite = CoreChecks()
let cases: [(String, () throws -> Void)] = [
    ("Снимки: повтор, отказ, прерывание, загрузка, откат, версия и миграция", suite.testNativeSnapshotTransactions),
    ("Запись и откат после создания нового экземпляра журнала", suite.testInstallAndRestoreAcrossInstances),
    ("Повторная установка и откат прежней пользовательской иконки", suite.testRepeatedInstallPreservesPreviouslyCustomizedIcon),
    ("Сохранение иконки, изменённой внешним приложением", suite.testExternalChangesArePreserved),
    ("Неоднозначное имя и сопоставление по ID", suite.testAmbiguousNameNeedsApprovalAndBundleIDResolvesIt),
    ("Проверка границ папки темы и раздела Dock", suite.testManifestDoesNotImportEscapingAssetOrDockEntry),
    ("Пакет продолжает установку и откат после ошибки", suite.testBatchContinuesAfterInvalidInputAndRestoresEachApp),
    ("Иконка папки применяется и восстанавливается", suite.testFolderIconCanBeAppliedAndRestored),
    ("Библиотека хранит несколько вариантов и профиль", suite.testIconLibraryStoresMultipleVariantsAndProfiles),
    ("Варианты из библиотеки переключаются с откатом к исходному значку", suite.testProfileAssetCanSwitchAndRestoreApplicationIcon),
    ("Каталог библиотеки мигрирует без версии схемы", suite.testLibraryCatalogMigratesMissingVersionAndCollections),
    ("Журнал отката читает старую запись без версии схемы", suite.testBackupJournalMigratesMissingVersion),
    ("Профиль оформления сохраняет и восстанавливает настройки", suite.testAppearanceProfileCodableRoundTrip),
    ("Общий менеджер профилей проверяет Bundle ID и откатывает иконку", suite.testSharedProfileManagerAppliesAndRestoresWithBundleValidation),
    ("Значок системного приложения отображается через зеркало с исходным бинарником и откатывается", suite.testSystemAppMirrorUsesOriginalExecutableWithoutChangingSourcePackage),
    ("Системная иконка переключается в Dock/Launchpad и откатывается на изолированных базах", suite.testSystemAppPresentationSwapAndRestoreOnIsolatedDatabases),
    ("Шрифт подписей Dock/Launchpad сохраняется, повторно применяется и откатывается", suite.testDockLabelStylesJournalReapplyAndRestore),
    ("Размер указателя записывается в изолированную настройку Универсального доступа", suite.testPointerSizeSettingUsesTheIsolatedAccessibilityPreference),
    ("Цвета курсора применяются и возвращаются через API Ventura", suite.testPointerColorsRoundTripThroughVenturaAccessibilityAPI),
    ("Защита Safari и создание отдельного ярлыка", suite.testProtectedSafariGetsShortcutWithSeparateIdentity),
]
for (name, run) in cases {
    let before = failures
    do {
        try suite.setUpWithError()
        defer { try? suite.tearDownWithError() }
        try run()
    } catch {
        print("  \(error.localizedDescription)")
        failures += 1
    }
    print("\(before == failures ? "OK" : "FAIL")  \(name)")
}
exit(failures == 0 ? 0 : 1)
