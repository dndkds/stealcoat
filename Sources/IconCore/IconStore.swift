import AppKit
import Darwin
import CryptoKit

public enum IconError: LocalizedError {
    case unavailable(String), unsafeResource, invalidImage, writeNotConfirmed, changed, presentationChanged, noBackup, busy
    case operation(String, Int32)
    case rollbackFailed(String, String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let why): return why
        case .unsafeResource: return "Пользовательская иконка имеет неподдерживаемый тип файла."
        case .invalidImage: return "Изображение должно быть читаемым PNG или ICNS."
        case .writeNotConfirmed: return "macOS не подтвердила запись иконки."
        case .changed: return "Иконка изменилась после установки. Резервная копия сохранена."
        case .presentationChanged: return "Системная плитка Dock/Launchpad изменилась вне редактора. Она сохранена; откат остановлен, чтобы не нарушить её состояние."
        case .noBackup: return "Резервная копия отсутствует."
        case .busy: return "В другом окне уже выполняется операция с иконками."
        case .operation(let name, let code): return "\(name): \(String(cString: strerror(code)))"
        case .rollbackFailed(let original, let rollback): return "\(original) Откат не завершён: \(rollback)"
        }
    }
}

private enum Attributes {
    static func read(_ name: String, at url: URL) throws -> Data? {
        let size = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
        if size < 0 {
            if errno == ENOATTR { return nil }
            throw IconError.operation("Чтение \(name)", errno)
        }
        var data = Data(count: size)
        let actual = data.withUnsafeMutableBytes { buffer in
            getxattr(url.path, name, buffer.baseAddress, size, 0, XATTR_NOFOLLOW)
        }
        guard actual == size else { throw IconError.operation("Чтение \(name)", actual < 0 ? errno : EAGAIN) }
        return data
    }

    static func list(at url: URL) throws -> [String: Data] {
        let size = listxattr(url.path, nil, 0, XATTR_NOFOLLOW)
        guard size >= 0 else { throw IconError.operation("Чтение атрибутов иконки", errno) }
        guard size > 0 else { return [:] }
        var names = [CChar](repeating: 0, count: size)
        let actual = listxattr(url.path, &names, size, XATTR_NOFOLLOW)
        guard actual == size else { throw IconError.operation("Чтение атрибутов иконки", actual < 0 ? errno : EAGAIN) }
        var result: [String: Data] = [:]
        for bytes in names.split(separator: 0) {
            let name = String(decoding: bytes.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard let value = try read(name, at: url) else { throw IconError.changed }
            result[name] = value
        }
        return result
    }

    static func write(_ data: Data?, name: String, at url: URL) throws {
        if let data {
            let rc = data.withUnsafeBytes { buffer in
                setxattr(url.path, name, buffer.baseAddress, data.count, 0, XATTR_NOFOLLOW)
            }
            guard rc == 0 else { throw IconError.operation("Запись \(name)", errno) }
        } else {
            let rc = removexattr(url.path, name, XATTR_NOFOLLOW)
            guard rc == 0 || errno == ENOATTR else { throw IconError.operation("Удаление \(name)", errno) }
        }
    }
}

struct IconSnapshot: Codable, Equatable {
    struct Resource: Codable, Equatable {
        let content: Data
        let mode: Int
        let attributes: [String: Data]
    }

    static let finderInfo = "com.apple.FinderInfo"
    let finder: Data?
    let file: Resource?

    var hasCustomIcon: Bool {
        guard let finder, finder.count == 32 else { return false }
        return finder[8] & 4 != 0 && file?.attributes["com.apple.ResourceFork"]?.isEmpty == false
    }

    static func read(in app: URL) throws -> Self {
        let icon = app.appendingPathComponent("Icon\r")
        let finder = try Attributes.read(finderInfo, at: app)
        var info = stat()
        guard lstat(icon.path, &info) == 0 else {
            if errno == ENOENT { return Self(finder: finder, file: nil) }
            throw IconError.operation("Проверка файла иконки", errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else { throw IconError.unsafeResource }
        let file = Resource(content: try Data(contentsOf: icon), mode: Int(info.st_mode & 0o7777),
                            attributes: try Attributes.list(at: icon))
        return Self(finder: finder, file: file)
    }

    func restore(in app: URL) throws {
        let current = try Self.read(in: app)
        guard current != self else { return }
        let icon = app.appendingPathComponent("Icon\r")
        if current.file != file {
            if let file {
                let stage = app.appendingPathComponent(".icon-studio-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: stage) }
                try file.content.write(to: stage, options: .withoutOverwriting)
                for (name, value) in file.attributes {
                    try Attributes.write(value, name: name, at: stage)
                }
                guard chmod(stage.path, mode_t(file.mode)) == 0 else { throw IconError.operation("Права файла иконки", errno) }
                guard rename(stage.path, icon.path) == 0 else { throw IconError.operation("Восстановление файла иконки", errno) }
            } else if current.file != nil {
                try FileManager.default.removeItem(at: icon)
            }
        }
        if current.finder != finder {
            try Attributes.write(finder, name: Self.finderInfo, at: app)
        }
        guard try Self.read(in: app) == self else { throw IconError.writeNotConfirmed }
    }
}

public struct IconStore {
    private struct Backup: Codable {
        let path: String
        let bundleID: String?
        let before: IconSnapshot
        var applied: IconSnapshot?
        var lastImagePath: String? = nil
        var restoring = false
        var schemaVersion: Int? = 2
    }

    public let directory: URL
    public init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Ventura Icon Studio/Backups")) {
        self.directory = directory
    }

    public func hasBackup(for app: InstalledApp) -> Bool {
        FileManager.default.fileExists(atPath: recordURL(path: app.id).path)
    }

    public func currentImageURL(for app: InstalledApp) -> URL? {
        currentImageURL(path: app.id, bundleID: app.bundleID)
    }

    public func currentImageURL(for itemURL: URL) -> URL? {
        let target = itemURL.standardizedFileURL.resolvingSymlinksInPath()
        return currentImageURL(path: target.path, bundleID: InstalledApp(url: target)?.bundleID)
    }

    private func currentImageURL(path: String, bundleID: String?) -> URL? {
        guard let record = try? load(recordURL(path: path), path: path, bundleID: bundleID),
              let imagePath = record.lastImagePath,
              let applied = record.applied,
              (try? IconSnapshot.read(in: URL(fileURLWithPath: path))) == applied,
              Theme.isImage(URL(fileURLWithPath: imagePath)) else { return nil }
        return URL(fileURLWithPath: imagePath)
    }

    public func hasBackup(for itemURL: URL) -> Bool {
        let path = itemURL.standardizedFileURL.resolvingSymlinksInPath().path
        return FileManager.default.fileExists(atPath: recordURL(path: path).path)
    }

    public func apply(_ imageURL: URL, to app: InstalledApp) throws {
        try validate(app)
        try apply(imageURL, to: app.resolvedURL, expectedBundleID: app.bundleID)
    }

    /// Applies a Finder custom icon to a user-selected file, folder, or volume.
    /// System-owned resources are intentionally excluded from this path.
    public func apply(_ imageURL: URL, to itemURL: URL) throws {
        let target = itemURL.standardizedFileURL.resolvingSymlinksInPath()
        if let app = InstalledApp(url: target) {
            try apply(imageURL, to: app)
            return
        }
        guard let item = CustomizationTarget(url: target), item.canSetIconDirectly else {
            throw IconError.unavailable("Объект недоступен для прямой записи. Системные ресурсы требуют отдельной процедуры.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory) else {
            throw IconError.unavailable("Объект больше не существует.")
        }
        try apply(imageURL, to: target, expectedBundleID: nil)
    }

    private func apply(_ imageURL: URL, to target: URL, expectedBundleID: String?) throws {
        guard Theme.isImage(imageURL), let source = NSImage(contentsOf: imageURL) else { throw IconError.invalidImage }
        let image = expectedBundleID == nil ? source : AppIconImageRenderer.render(source)
        try locked {
            let location = recordURL(path: target.path)
            let current = try IconSnapshot.read(in: target)
            let existing = try load(location, path: target.path, bundleID: expectedBundleID)
            if let existing, existing.applied != current || existing.restoring { throw IconError.changed }
            var record = Backup(path: target.path, bundleID: expectedBundleID, before: existing?.before ?? current,
                                lastImagePath: imageURL.standardizedFileURL.path)
            record.applied = existing?.applied
            try save(record, at: location)
            do {
                guard NSWorkspace.shared.setIcon(image, forFile: target.path, options: []) else { throw IconError.writeNotConfirmed }
                let applied = try IconSnapshot.read(in: target)
                guard applied.hasCustomIcon, applied != current else {
                    if current.hasCustomIcon && applied == current {
                        if existing != nil { try save(record, at: location) }
                        else { try FileManager.default.removeItem(at: location) }
                        return
                    }
                    throw IconError.writeNotConfirmed
                }
                record.applied = applied
                try save(record, at: location)
            } catch {
                let original = error
                do {
                    try current.restore(in: target)
                    if let existing { try save(existing, at: location) }
                    else { try FileManager.default.removeItem(at: location) }
                } catch {
                    throw IconError.rollbackFailed(original.localizedDescription, error.localizedDescription)
                }
                throw original
            }
        }
    }

    public func restore(_ app: InstalledApp) throws {
        try validate(app)
        try restore(path: app.resolvedURL.path, bundleID: app.bundleID)
    }

    public func restore(itemURL: URL) throws {
        let target = itemURL.standardizedFileURL.resolvingSymlinksInPath()
        if let app = InstalledApp(url: target) {
            try restore(app)
            return
        }
        guard let item = CustomizationTarget(url: target), item.canSetIconDirectly else {
            throw IconError.unavailable("Откат доступен только для сохранённых пользовательских объектов.")
        }
        try restore(path: target.path, bundleID: nil)
    }

    private func restore(path: String, bundleID: String?) throws {
        try locked {
            let location = recordURL(path: path)
            guard var record = try load(location, path: path, bundleID: bundleID) else { throw IconError.noBackup }
            let current = try IconSnapshot.read(in: URL(fileURLWithPath: path))
            if current != record.before {
                guard let applied = record.applied else { throw IconError.changed }
                let knownPartial = record.restoring
                    && (current.file == applied.file || current.file == record.before.file)
                    && (current.finder == applied.finder || current.finder == record.before.finder)
                guard applied == current || knownPartial else { throw IconError.changed }
                record.restoring = true
                try save(record, at: location)
                try record.before.restore(in: URL(fileURLWithPath: path))
            }
            try FileManager.default.removeItem(at: location)
            NSWorkspace.shared.noteFileSystemChanged(path)
        }
    }

    private func validate(_ app: InstalledApp) throws {
        guard let live = InstalledApp(url: app.url), live.id == app.id, live.bundleID == app.bundleID else {
            throw IconError.changed
        }
        guard live.availability == .direct else { throw IconError.unavailable(live.availability.rawValue) }
    }

    private func locked<T>(_ work: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lock = directory.appendingPathComponent(".lock")
        let fd = open(lock.path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw IconError.operation("Открытие журнала", errno) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw IconError.busy }
        return try work()
    }

    private func recordURL(path: String) -> URL {
        let key = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(key + ".json")
    }

    private func load(_ url: URL, path: String, bundleID: String?) throws -> Backup? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let backup = try JSONDecoder().decode(Backup.self, from: Data(contentsOf: url))
        guard backup.path == path, backup.bundleID == bundleID else { throw IconError.changed }
        return backup
    }

    private func save(_ backup: Backup, at url: URL) throws {
        try JSONEncoder().encode(backup).write(to: url, options: .atomic)
    }
}
