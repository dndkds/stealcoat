import AppKit
import Darwin
import Foundation

private let systemRoot = URL(fileURLWithPath: "/", isDirectory: true)

public final class NativeSnapshotStore {
    private struct Journal: Codable {
        let version: Int
        var volume: UUID?
        var build: String?
        var adoptedProfile: UUID?
        var adoptionSkipped: [String]
        var icons: [String: NativeTrackedIcon]
        var operations: [NativeOperation]
        var receipts: [UUID: NativeReceipt]
        var presentationIssues: [String]?
        var completedPresentations: Set<String>?

        static var empty: Self {
            Self(version: 1, adoptionSkipped: [], icons: [:], operations: [], receipts: [:])
        }
    }

    private let directory: URL
    private let libraryRoot: URL
    private let legacy: URL
    private let readBoot: () throws -> NativeBoot
    private let loadIcon: (NativeTarget) throws -> NativeIconValue
    private let broker: (URL, URL) throws -> NativeReceipt
    private let migratePresentations: Bool

    public init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Stealcoat", isDirectory: true)
        libraryRoot = IconAssetLibrary.root
        let overridden = ProcessInfo.processInfo.environment["VENTURA_ICON_STUDIO_HOME"] != nil
        directory = (overridden ? libraryRoot : home).appendingPathComponent("Snapshots", isDirectory: true)
        legacy = overridden ? libraryRoot : home
        readBoot = NativeBoot.read
        loadIcon = { try NativeIconValue.read($0, from: systemRoot) }
        broker = NativeSnapshotSystem.authorize
        migratePresentations = !overridden
    }

    init(directory: URL, libraryRoot: URL, legacy: URL,
         readBoot: @escaping () throws -> NativeBoot, loadIcon: @escaping (NativeTarget) throws -> NativeIconValue,
         broker: @escaping (URL, URL) throws -> NativeReceipt) {
        self.directory = directory
        self.libraryRoot = libraryRoot
        self.legacy = legacy
        self.readBoot = readBoot
        self.loadIcon = loadIcon
        self.broker = broker
        migratePresentations = false
    }

    public func status() throws -> NativeSnapshotStatus {
        try locked { journal in
            let boot = try readBoot()
            try adopt(&journal, boot: boot)
            try reconcile(&journal, boot: boot)
            let icons = journal.icons.values.sorted { $0.target.path < $1.target.path }.map {
                describe($0, journal: journal, boot: boot)
            }
            return NativeSnapshotStatus(boot: boot, icons: icons, operations: Array(journal.operations.reversed()),
                                        adoptedProfile: journal.adoptedProfile, adoptionSkipped: journal.adoptionSkipped,
                                        presentationIssues: journal.presentationIssues ?? [])
        }
    }

    public func verify() throws -> NativeSnapshotStatus {
        if migratePresentations {
            _ = try status()
            try locked { journal in
                let boot = try readBoot()
                var done = journal.completedPresentations ?? []
                var issues: [String] = []
                let mirrors = SystemAppPresentationStore()
                for record in journal.icons.values where !record.target.isFinder && !done.contains(record.target.id) {
                    guard describe(record, journal: journal, boot: boot).state == .applied,
                          let app = InstalledApp(url: URL(fileURLWithPath: record.target.path)),
                          mirrors.hasOverride(for: app) else { continue }
                    do {
                        try mirrors.retireForNativeIcon(app)
                        done.insert(record.target.id)
                    } catch {
                        issues.append("\(record.target.name): \(error.localizedDescription)")
                    }
                }
                journal.completedPresentations = done
                journal.presentationIssues = issues
            }
        }
        return try status()
    }

    public func plan(profile name: String) throws -> NativeOperation {
        let library = IconAssetLibrary(root: libraryRoot)
        guard let profile = library.profile(matching: name) else {
            throw IconError.unavailable("Профиль \(name) не найден.")
        }
        var images: [NativeTarget: (URL, String?)] = [:]
        for (path, id) in profile.iconsByTarget where NativeTarget.allows(path) {
            guard let app = InstalledApp(url: URL(fileURLWithPath: path)), let target = NativeTarget(app: app),
                  profile.bundleIDsByTarget?[path].map({ $0 == target.bundleID }) ?? false,
                  let asset = library.asset(id: id) else {
                throw IconError.unavailable("Проверьте Bundle ID и файл значка для \(path).")
            }
            images[target] = (asset.url, asset.id)
        }
        return try prepare(label: profile.name, images: images, restore: [], repair: false)
    }

    public func plan(images: [NativeTarget: URL]) throws -> NativeOperation {
        let library = IconAssetLibrary(root: libraryRoot)
        var variants: [NativeTarget: (URL, String?)] = [:]
        for (target, url) in images {
            guard let customization = CustomizationTarget(url: URL(fileURLWithPath: target.path)) else {
                throw IconError.changed
            }
            let asset = try library.importImage(url, for: customization)
            variants[target] = (asset.url, asset.id)
        }
        return try prepare(label: nil, images: variants, restore: [], repair: false)
    }

    public func planRestore(paths: [String]) throws -> NativeOperation {
        try prepare(label: nil, images: [:], restore: Set(paths), repair: false)
    }

    public func planRepair() throws -> NativeOperation {
        try prepare(label: "Восстановление темы", images: [:], restore: [], repair: true)
    }

    private func prepare(label: String?, images: [NativeTarget: (URL, String?)],
                         restore: Set<String>, repair: Bool) throws -> NativeOperation {
        try locked { journal in
            let boot = try readBoot()
            try adopt(&journal, boot: boot)
            try reconcile(&journal, boot: boot)
            try checkPlanning(boot, journal: journal)
            var requests: [(target: NativeTarget, image: URL?, asset: String?, repair: Bool)] =
                images.map { ($0.key, $0.value.0, $0.value.1, false) }
            for path in restore.sorted() {
                guard let record = journal.icons[path] else { throw IconError.noBackup }
                requests.append((record.target, nil, nil, false))
            }
            if repair {
                requests += journal.icons.values.filter { describe($0, journal: journal, boot: boot).state == .reset }
                    .map { ($0.target, nil, $0.assetID, true) }
            }
            guard !requests.isEmpty else { throw IconError.unavailable("Подходящие системные цели отсутствуют.") }
            var items: [NativePayload.Item] = []
            var changes: [NativeOperation.Change] = []
            for request in requests.sorted(by: { $0.target.path < $1.target.path }) {
                let target = request.target
                let current = try loadIcon(target)
                let record = journal.icons[target.id]
                if let record {
                    let state = describe(record, journal: journal, boot: boot).state
                    guard state != .conflict && state != .unavailable else {
                        throw IconError.unavailable("\(target.name): обнаружено внешнее изменение, резервная запись сохранена.")
                    }
                }
                let restoring = request.image == nil && !request.repair
                let replacement: NativeIconValue?
                let stock: UUID?
                let unchanged: Bool
                if restoring {
                    guard let record,
                          record.originalDigest != nil || record.originalSnapshot == boot.stock && boot.stock != nil else {
                        throw IconError.noBackup
                    }
                    replacement = try record.originalDigest.map { try object($0) }
                    stock = replacement == nil ? record.originalSnapshot : nil
                    unchanged = replacement == current
                        || describe(record, journal: journal, boot: boot).state == .original
                } else if let record, record.assetID == request.asset, let desired = try? object(record.desiredDigest) {
                    replacement = desired
                    stock = nil
                    unchanged = current == desired
                } else if let image = request.image {
                    replacement = try NativeIconValue.render(image, for: target, preserving: current)
                    stock = nil
                    unchanged = current == replacement
                } else {
                    throw IconError.noBackup
                }
                if let replacement {
                    try replacement.validate(for: target, before: current, restoring: restoring)
                }
                changes.append(.init(target: target, expected: current.fingerprint, replacement: replacement?.fingerprint,
                                     restoring: restoring, unchanged: unchanged, assetID: request.asset))
                if !unchanged { items.append(.init(target: target, expected: current, replacement: replacement, stock: stock)) }
            }
            let plan = NativeOperation(id: UUID(), createdAt: Date(), profile: label, base: boot.active,
                                       volume: boot.volume, build: boot.build, changes: changes, rollbackSnapshot: nil,
                                       selectedBefore: boot.next, state: items.isEmpty ? .noChanges : .prepared)
            let witnesses = try journal.icons.values.map {
                NativePayload.Witness(target: $0.target, fingerprint: try loadIcon($0.target).fingerprint)
            }
            try save(NativePayload(operation: plan, items: items, witnesses: witnesses), at: payloadURL(plan.id))
            journal.operations.append(plan)
            return plan
        }
    }

    public func stage(_ id: UUID, helperURL: URL?) throws -> NativeOperation {
        try locked { journal in
            let boot = try readBoot()
            try reconcile(&journal, boot: boot)
            guard let index = journal.operations.firstIndex(where: { $0.id == id }) else {
                throw IconError.unavailable("План снимка не найден.")
            }
            let state = journal.operations[index].state
            if [.noChanges, .staged, .applied].contains(state) { return journal.operations[index] }
            guard [.prepared, .denied, .failed].contains(state) else {
                throw IconError.unavailable("Создайте новый план после проверки состояния снимка.")
            }
            let plan = journal.operations[index]
            guard boot.canStage, plan.base == boot.active, plan.volume == boot.volume, plan.build == boot.build,
                  (plan.selectedBefore ?? plan.base) == boot.next,
                  plan.rollbackSnapshot != nil || boot.next == boot.active else {
                throw IconError.unavailable("Состояние загрузки или настроек защиты изменилось. Нужен новый план.")
            }
            guard let helperURL else { throw IconError.unavailable("Помощник Stealcoat отсутствует в сборке.") }
            let payload = try load(NativePayload.self, at: payloadURL(id))
            guard payload.operation.id == id else { throw IconError.changed }
            journal.operations[index].state = .authorizing
            journal.operations[index].detail = nil
            try save(journal, at: journalURL)
            do {
                let receipt = try broker(payloadURL(id), helperURL)
                guard receipt.operation == id else { throw IconError.changed }
                if let error = receipt.error {
                    journal.operations[index].state = .failed
                    journal.operations[index].detail = error
                } else {
                    guard let selected = receipt.selected else { throw IconError.writeNotConfirmed }
                    journal.receipts[id] = receipt
                    journal.operations[index].snapshot = selected
                    journal.operations[index].state = .staged
                }
            } catch is NativeAuthorizationDenied {
                journal.operations[index].state = .denied
                journal.operations[index].detail = NativeAuthorizationDenied().localizedDescription
            } catch {
                journal.operations[index].state = .interrupted
                journal.operations[index].detail = error.localizedDescription
            }
            return journal.operations[index]
        }
    }

    public func planRollback(to uuid: UUID) throws -> NativeOperation {
        try locked { journal in
            let boot = try readBoot()
            try reconcile(&journal, boot: boot)
            guard boot.supported, boot.next != nil,
                  boot.snapshots.contains(where: { $0.uuid == uuid }) else {
                throw IconError.unavailable("Указанный снимок недоступен. Используйте восстановление отдельных значков, если исходные данные сохранены.")
            }
            guard boot.stock == uuid || boot.previous == uuid || journal.operations.contains(where: { $0.base == uuid })
                    || journal.operations.contains(where: { $0.snapshot == uuid && $0.state == .applied }) else {
                throw IconError.unavailable("Для отката выберите предыдущий рабочий или штатный снимок.")
            }
            let operation = NativeOperation(id: UUID(), createdAt: Date(), profile: nil, base: boot.active,
                                            volume: boot.volume, build: boot.build, changes: [], rollbackSnapshot: uuid,
                                            selectedBefore: boot.next, state: boot.next == uuid && boot.active == uuid ? .noChanges : .prepared)
            let witnesses = try journal.icons.values.map {
                NativePayload.Witness(target: $0.target, fingerprint: try loadIcon($0.target).fingerprint)
            }
            try save(NativePayload(operation: operation, items: [], witnesses: witnesses), at: payloadURL(operation.id))
            journal.operations.append(operation)
            return operation
        }
    }

    private func checkPlanning(_ boot: NativeBoot, journal: Journal) throws {
        guard boot.supported else { throw IconError.unavailable("Поддерживается Intel Ventura 13.7.8 (22H730).") }
        guard boot.next == boot.active else {
            throw IconError.unavailable("Загруженный и выбранный снимки различаются. Сначала завершите проверку или откат.")
        }
        guard journal.volume.map({ $0 == boot.volume }) ?? true, journal.build.map({ $0 == boot.build }) ?? true
        else { throw IconError.unavailable("Том или версия macOS изменились. Прежние резервные данные сохранены.") }
    }

    private func describe(_ item: NativeTrackedIcon, journal: Journal, boot: NativeBoot) -> NativeIconStatus {
        let state: NativeIconStatus.State
        if journal.build != boot.build || journal.volume != boot.volume {
            state = .unavailable
        } else if let value = try? loadIcon(item.target) {
            let hash = value.fingerprint
            if item.intentionallyRestored == true, item.originalDigest == hash { state = .original }
            else if hash == item.desiredDigest { state = .applied }
            else if item.originalDigest == hash { state = .reset }
            else if item.originalCandidate == hash { state = item.intentionallyRestored == true ? .original : .reset }
            else { state = .conflict }
        } else {
            state = .unavailable
        }
        return .init(target: item.target, assetID: item.assetID, state: state,
                     canRestore: state == .applied && (item.originalDigest != nil ||
                        (item.originalSnapshot != nil && item.originalSnapshot == boot.stock)))
    }

    private func reconcile(_ journal: inout Journal, boot: NativeBoot) throws {
        for index in journal.operations.indices {
            let plan = journal.operations[index]
            if plan.state == .authorizing {
                journal.operations[index].state = .interrupted
                journal.operations[index].detail = "Подтверждение помощника отсутствует. Проверьте снимок на следующую загрузку."
            }
            guard plan.state == .staged, let uuid = plan.snapshot else { continue }
            guard boot.build == plan.build, boot.volume == plan.volume,
                  boot.snapshots.contains(where: { $0.uuid == uuid }) else {
                journal.operations[index].state = .conflict
                journal.operations[index].detail = "Снимок, том или версия macOS изменились."
                continue
            }
            if boot.active != uuid {
                if boot.next != uuid {
                    journal.operations[index].state = .interrupted
                    journal.operations[index].detail = "Выбран другой снимок для загрузки."
                }
                continue
            }
            guard let receipt = journal.receipts[plan.id],
                  let payload = try? load(NativePayload.self, at: payloadURL(plan.id)) else {
                journal.operations[index].state = .conflict
                continue
            }
            let targets = plan.rollbackSnapshot == nil ? payload.items.map(\.target) : payload.witnesses.map(\.target)
            var values: [String: NativeIconValue] = [:]
            for target in targets { values[target.id] = try? loadIcon(target) }
            guard values.count == targets.count,
                  values.mapValues(\.fingerprint) == receipt.replacements else {
                journal.operations[index].state = .conflict
                journal.operations[index].detail = "Фактические иконки расходятся с файлом подтверждения."
                continue
            }
            journal.volume = boot.volume
            journal.build = boot.build
            if plan.rollbackSnapshot != nil {
                for (id, value) in values {
                    let hash = value.fingerprint
                    if journal.icons[id]?.originalDigest == hash || journal.icons[id]?.originalCandidate == hash {
                        journal.icons[id]?.originalDigest = try storeObject(value)
                        journal.icons[id]?.intentionallyRestored = true
                    } else if journal.icons[id]?.desiredDigest == hash {
                        journal.icons[id]?.intentionallyRestored = false
                    } else if var icon = journal.icons[id], let asset = icon.previousAssets?[hash] {
                        if let currentAsset = icon.assetID { icon.previousAssets?[icon.desiredDigest] = currentAsset }
                        icon.desiredDigest = hash
                        icon.assetID = asset
                        icon.intentionallyRestored = false
                        journal.icons[id] = icon
                    }
                }
            } else {
                for item in payload.items {
                    let id = item.target.id
                    guard let value = values[id], let row = plan.changes.first(where: { $0.id == id }) else { continue }
                    if row.restoring {
                        journal.icons[id]?.originalDigest = try storeObject(value)
                        journal.icons[id]?.intentionallyRestored = true
                    } else if var existing = journal.icons[id] {
                        if let asset = existing.assetID {
                            var previous = existing.previousAssets ?? [:]
                            previous[existing.desiredDigest] = asset
                            existing.previousAssets = previous
                        }
                        existing.desiredDigest = try storeObject(value)
                        existing.assetID = row.assetID
                        existing.intentionallyRestored = false
                        journal.icons[id] = existing
                    } else {
                        journal.icons[id] = NativeTrackedIcon(target: item.target,
                            originalDigest: try storeObject(item.expected), originalSnapshot: nil,
                            desiredDigest: try storeObject(value), assetID: row.assetID)
                    }
                }
            }
            journal.operations[index].state = .applied
        }
    }

    private struct LegacyCommit: Decodable { let snapshot: UUID; let installed: [String] }
    private struct LegacyIcon: Decodable { let path: String; let bundleID: String; let forkSHA256: String; let payload: String; let finderInfo: String }
    private struct LegacyCatalog: Decodable {
        struct Target: Decodable { let path: String }
        let target: Target
        let image: String
    }

    private func adopt(_ journal: inout Journal, boot: NativeBoot) throws {
        guard journal.adoptedProfile == nil, journal.icons.isEmpty, boot.supported else { return }
        let base = legacy.appendingPathComponent("Native System Icons")
        let commitURL = base.appendingPathComponent("Commit Result.json")
        guard FileManager.default.fileExists(atPath: commitURL.path) else { return }
        let commit = try load(LegacyCommit.self, at: commitURL)
        guard commit.snapshot == boot.active else {
            journal.adoptionSkipped = ["Снимок ручной установки сейчас не загружен."]
            return
        }
        let payload = base.appendingPathComponent("Payload")
        let manifest = try load([LegacyIcon].self, at: payload.appendingPathComponent("manifest.json"))
        let gray = legacy.appendingPathComponent("Gray Catalog")
        let catalog = try load([LegacyCatalog].self, at: gray.appendingPathComponent("catalog.json"))
        let library = IconAssetLibrary(root: libraryRoot)
        var name = "Серая системная тема"
        var suffix = 2
        while library.profile(matching: name) != nil {
            name = "Серая системная тема (\(suffix))"
            suffix += 1
        }
        var profile = CustomizationProfile(name: name)
        let installed = Set(commit.installed)
        var icons: [String: NativeTrackedIcon] = [:]
        var skipped = installed
        for row in manifest where installed.contains(row.path) {
            guard let app = InstalledApp(url: URL(fileURLWithPath: row.path)), let target = NativeTarget(app: app),
                  target.bundleID == row.bundleID, let value = try? loadIcon(target) else { continue }
            let snapshot: IconSnapshot
            let candidate: NativeIconValue?
            switch value {
            case .app(let icon):
                snapshot = icon
                candidate = .app(legacyOriginal(icon))
            case .finder(let icon, let installedFiles):
                snapshot = icon
                let base = legacy.appendingPathComponent("Finder Dock")
                let matching = try? NativeTarget.finderFiles.map {
                    try Data(contentsOf: base.appendingPathComponent("Gray").appendingPathComponent($0))
                }
                guard matching == installedFiles else { continue }
                let originals = try? NativeTarget.finderFiles.map {
                    try Data(contentsOf: base.appendingPathComponent("Original").appendingPathComponent($0))
                }
                candidate = originals.map { .finder(legacyOriginal(icon), $0) }
            }
            guard snapshot.hasCustomIcon, let resource = snapshot.file, let fork = resource.attributes["com.apple.ResourceFork"],
                  resource.attributes["com.apple.FinderInfo"]?.map({ String(format: "%02x", $0) }).joined() == row.finderInfo,
                  row.payload == row.forkSHA256 + ".rsrc", nativeHash(fork) == row.forkSHA256,
                  (try? Data(contentsOf: payload.appendingPathComponent(row.payload))) == fork else { continue }
            // The legacy commit rejected targets with existing custom icon metadata.
            // Keep the signed snapshot as the source for exact individual restoration.
            let asset = try adoptAsset(target, catalog: catalog, library: library)
            profile.iconsByTarget[target.id] = asset?.id
            profile.bundleIDsByTarget?[target.id] = target.bundleID
            let digest = try storeObject(value)
            icons[target.id] = NativeTrackedIcon(target: target, originalDigest: nil, originalSnapshot: boot.stock,
                desiredDigest: digest, assetID: asset?.id, originalCandidate: candidate?.fingerprint)
            skipped.remove(row.path)
        }
        journal.adoptionSkipped = skipped.sorted()
        guard !icons.isEmpty else { return }
        try library.save(profile)
        journal.adoptedProfile = profile.id
        journal.icons = icons
        journal.volume = boot.volume
        journal.build = boot.build
    }

    private func legacyOriginal(_ snapshot: IconSnapshot) -> IconSnapshot {
        var finder = snapshot.finder
        finder?[8] &= ~4
        if finder?.allSatisfy({ $0 == 0 }) == true { finder = nil }
        return IconSnapshot(finder: finder, file: nil)
    }

    private func adoptAsset(_ target: NativeTarget, catalog: [LegacyCatalog], library: IconAssetLibrary) throws -> IconAsset? {
        guard let artwork = catalog.first(where: { $0.target.path == target.path }),
              let customization = CustomizationTarget(url: URL(fileURLWithPath: target.path)),
              FileManager.default.isReadableFile(atPath: artwork.image) else { return nil }
        return try library.importImage(URL(fileURLWithPath: artwork.image), for: customization)
    }

    private func storeObject(_ value: NativeIconValue) throws -> String {
        let digest = value.fingerprint
        let folder = directory.appendingPathComponent("Objects", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(digest)
        if !FileManager.default.fileExists(atPath: url.path) { try save(value, at: url) }
        return digest
    }

    private func object(_ digest: String) throws -> NativeIconValue {
        guard digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            throw IconError.unsafeResource
        }
        let value = try load(NativeIconValue.self, at: directory.appendingPathComponent("Objects").appendingPathComponent(digest))
        guard value.fingerprint == digest else { throw IconError.changed }
        return value
    }

    private var journalURL: URL { directory.appendingPathComponent("Journal.json") }
    private func payloadURL(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    private func locked<T>(_ work: (inout Journal) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_NOFOLLOW | O_RDWR, 0o600)
        guard fd >= 0 else { throw IconError.busy }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw IconError.busy }
        var journal = try FileManager.default.fileExists(atPath: journalURL.path)
            ? load(Journal.self, at: journalURL) : Journal.empty
        guard journal.version == 1 else { throw IconError.unavailable("Версия журнала снимков не поддерживается.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let previous = try encoder.encode(journal)
        let result = try work(&journal)
        if try encoder.encode(journal) != previous { try save(journal, at: journalURL) }
        return result
    }

    private func load<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    private func save<T: Encodable>(_ value: T, at url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    public static func helperURL() -> URL? {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
        let sibling = executable.deletingLastPathComponent()
        let candidates = [Bundle.main.resourceURL, sibling, sibling.appendingPathComponent("Stealcoat.app/Contents/Resources"),
                          URL(fileURLWithPath: "/Applications/Stealcoat.app/Contents/Resources")]
        return candidates.compactMap { $0?.appendingPathComponent("StealcoatSnapshotHelper") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
