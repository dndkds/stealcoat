import Foundation

@_spi(SnapshotChecks)
public enum NativeSnapshotChecks {
    public static func run(root: URL, image: URL) throws {
        let path = "/System/Applications/Calculator.app"
        guard let app = InstalledApp(url: URL(fileURLWithPath: path)), let target = NativeTarget(app: app) else {
            throw IconError.unavailable("Проверка рассчитана на каталог Ventura.")
        }
        let libraryRoot = root.appendingPathComponent("Library")
        let legacyRoot = root.appendingPathComponent("Legacy")
        let active = UUID()
        let prepared = UUID()
        let stock = UUID()
        let volume = UUID()
        var before = NativeIconValue.app(IconSnapshot(finder: nil, file: nil))
        var current = before
        var build = "22H730"
        var next = active
        var loaded = active
        var hasStock = true
        var attempt = 0
        var written: NativeIconValue?
        var adopted: NativeIconValue?
        var denying = true
        var interrupting = false
        let boot: () throws -> NativeBoot = {
            let snapshots = [active, prepared] + (hasStock ? [stock] : [])
            return NativeBoot(build: build, version: "13.7.8", intel: true, volume: volume, device: "disk0s1",
                active: loaded, next: next, stock: hasStock ? stock : nil,
                snapshots: snapshots.map { .init(uuid: $0, name: "fixture", selected: $0 == next) },
                sipDisabled: true, authenticatedRootDisabled: true)
        }
        let store = NativeSnapshotStore(directory: root.appendingPathComponent("Snapshots"), libraryRoot: libraryRoot,
            legacy: legacyRoot, readBoot: boot, loadIcon: { _ in current }) { url, _ in
            attempt += 1
            if denying { throw NativeAuthorizationDenied() }
            if interrupting { throw IconError.busy }
            let payload = try JSONDecoder().decode(NativePayload.self, from: Data(contentsOf: url))
            guard let item = payload.items.first else { throw IconError.writeNotConfirmed }
            written = item.replacement ?? before
            next = prepared
            return NativeReceipt(operation: payload.operation.id, selected: prepared,
                                 replacements: [item.target.id: written!.fingerprint], error: nil)
        }
        let helper = root.appendingPathComponent("fake-helper")
        let library = IconAssetLibrary(root: libraryRoot)
        let profile = CustomizationProfile(name: "Профиль до импорта")
        try library.save(profile)

        func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            guard try condition() else { throw IconError.unavailable(message) }
        }
        func mustFail<T>(_ message: String, _ block: () throws -> T) throws {
            do {
                _ = try block()
            } catch {
                return
            }
            throw IconError.unavailable(message)
        }

        let plan = try store.plan(images: [target: image])
        try require(plan.state == .prepared, "План не подготовлен")
        try require(try store.stage(plan.id, helperURL: helper).state == .denied && next == active, "Отмена поменяла загрузку")
        denying = false
        interrupting = true
        try require(try store.stage(plan.id, helperURL: helper).state == .interrupted, "Прерывание не зафиксировано")
        try require(try store.status().boot.next == active, "После прерывания потерян выбранный снимок")
        interrupting = false
        let retry = try store.plan(images: [target: image])
        build = "99Z99"
        try mustFail("План пережил замену сборки macOS") { try store.stage(retry.id, helperURL: helper) }
        build = "22H730"
        try require(try store.stage(retry.id, helperURL: helper).state == .staged, "Помощник не подготовил снимок")
        let calls = attempt
        try require(try store.stage(retry.id, helperURL: helper).state == .staged && calls == attempt,
                    "Повторная команда создала второй снимок")
        try require(try store.verify().operations.first?.state == .staged, "Журнал выставил успех до перезагрузки")
        loaded = prepared
        current = written!
        try require(try store.verify().operations.first?.state == .applied, "Загруженное изменение не подтверждено")
        try require(try store.plan(images: [target: image]).state == .noChanges, "Идемпотентный план требует снимка")
        let restore = try store.planRestore(paths: [target.id])
        try require(restore.changes.first?.replacement == before.fingerprint, "Не сохранено исходное состояние")
        hasStock = false
        try mustFail("Исчезнувший снимок принят для отката") { try store.planRollback(to: stock) }
        try require(IconAssetLibrary(root: libraryRoot).profile(matching: profile.id.uuidString) != nil,
                    "Потерян прежний профиль")

        adopted = current
        guard case .app(let actual)? = adopted, let resource = actual.file,
              let fork = resource.attributes["com.apple.ResourceFork"],
              let info = resource.attributes["com.apple.FinderInfo"] else { throw IconError.writeNotConfirmed }
        hasStock = true
        let base = legacyRoot.appendingPathComponent("Native System Icons")
        let payload = base.appendingPathComponent("Payload")
        let catalog = legacyRoot.appendingPathComponent("Gray Catalog")
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
        let digest = nativeHash(fork)
        try fork.write(to: payload.appendingPathComponent(digest + ".rsrc"))
        try JSONSerialization.data(withJSONObject: ["snapshot": loaded.uuidString, "installed": [target.id]])
            .write(to: base.appendingPathComponent("Commit Result.json"))
        try JSONSerialization.data(withJSONObject: [["path": target.id, "bundleID": target.bundleID,
            "payload": digest + ".rsrc", "forkSHA256": digest,
            "finderInfo": info.map { String(format: "%02x", $0) }.joined()]])
            .write(to: payload.appendingPathComponent("manifest.json"))
        try JSONSerialization.data(withJSONObject: [["target": ["path": target.path], "image": image.path]])
            .write(to: catalog.appendingPathComponent("catalog.json"))
        let migrated = NativeSnapshotStore(directory: root.appendingPathComponent("Migrated"), libraryRoot: libraryRoot,
            legacy: legacyRoot, readBoot: boot, loadIcon: { _ in current }) { _, _ in
            throw IconError.unsafeResource
        }
        let verified = try migrated.status()
        try require(verified.adoptedProfile != nil && verified.icons.first?.state == .applied
                    && verified.icons.first?.canRestore == true, "Ручная тема не принята")
        current = before
        try require(try migrated.status().icons.first?.state == .reset, "Сброшенный значок пропущен")
        try require(try migrated.planRepair().changes.first?.replacement == adopted?.fingerprint,
                    "Восстановление темы не использует принятый вариант")
        before = .app(IconSnapshot(finder: Data(repeating: 1, count: 32), file: nil))
        current = before
        try require(try migrated.status().icons.first?.state == .conflict, "Внешнее изменение не распознано")
        try require(IconAssetLibrary(root: libraryRoot).profiles.count == 2, "Миграция потеряла существующий профиль")
    }
}
