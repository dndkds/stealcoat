import AppKit
import CryptoKit
import Darwin
import Foundation
import ImageIO

public enum NativeIconMethod: String, Encodable {
    case direct, snapshot, mirror, unavailable

    public var title: String {
        switch self {
        case .direct: return "Прямая замена"
        case .snapshot: return "Замена через снимок"
        case .mirror: return "Серая копия"
        case .unavailable: return "Недоступно"
        }
    }

    public static func method(for app: InstalledApp) -> Self {
        if app.availability == .direct { return .direct }
        if NativeTarget(app: app) != nil { return .snapshot }
        if app.bundleID == "com.apple.Safari", app.availability == .system { return .mirror }
        return .unavailable
    }
}

public struct NativeTarget: Codable, Hashable, Identifiable {
    public static let finderPath = "/System/Library/CoreServices/Finder.app"
    static let dockResources = "System/Library/CoreServices/Dock.app/Contents/Resources"
    static let finderFiles = ["finder.png", "finder@2x.png"]
    public static let finderDockImage = URL(fileURLWithPath: "/" + dockResources).appendingPathComponent("finder@2x.png")
    public let path: String
    public let bundleID: String
    public var id: String { path }
    public var isFinder: Bool { path == Self.finderPath }
    public var name: String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }

    public init?(app: InstalledApp) {
        guard Self.allows(app.id), app.availability == .system else { return nil }
        path = app.id
        bundleID = app.bundleID
    }

    static func allows(_ path: String) -> Bool {
        if path == finderPath { return true }
        let components = path.split(separator: "/").map(String.init)
        guard URL(fileURLWithPath: path).standardizedFileURL.path == path,
              components.last?.hasSuffix(".app") == true,
              !components.contains(where: { $0.hasPrefix(".") }),
              !path.contains("/Safari.app") else { return false }
        let parent = components.dropLast().joined(separator: "/")
        return ["System/Applications", "System/Applications/Utilities",
                "System/Library/CoreServices/Applications"].contains(parent)
    }

    func checkedURL(in root: URL) throws -> URL {
        guard Self.allows(path) else { throw IconError.unsafeResource }
        let url = root.appendingPathComponent(String(path.dropFirst()))
        guard url.resolvingSymlinksInPath().path == url.path,
              let app = InstalledApp(url: url), app.bundleID == bundleID else { throw IconError.changed }
        return url
    }
}

enum NativeIconValue: Codable, Equatable {
    case app(IconSnapshot)
    case finder(IconSnapshot, [Data])

    var fingerprint: String {
        // Canonical encoding is required for the xattr dictionary.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return nativeHash((try? encoder.encode(self)) ?? Data())
    }

    static func read(_ target: NativeTarget, from root: URL) throws -> Self {
        let app = try target.checkedURL(in: root)
        if target.isFinder {
            return .finder(try IconSnapshot.read(in: app), try NativeTarget.finderFiles.map {
                let url = root.appendingPathComponent(NativeTarget.dockResources).appendingPathComponent($0)
                guard url.resolvingSymlinksInPath().path == url.path else { throw IconError.unsafeResource }
                return try Data(contentsOf: url)
            })
        }
        return .app(try IconSnapshot.read(in: app))
    }

    static func render(_ image: URL, for target: NativeTarget, preserving before: Self) throws -> Self {
        guard let source = AppIconImageRenderer.image(at: image) else { throw IconError.invalidImage }
        let old: IconSnapshot
        switch before {
        case .app(let icon), .finder(let icon, _): old = icon
        }
        let updated = try renderApp(source, preserving: old)
        if target.isFinder {
            return .finder(updated, try [128, 256].map { size in
                let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: 0, bitsPerPixel: 0)
                guard let bitmap, let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw IconError.invalidImage }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                context.imageInterpolation = .high
                source.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: .zero,
                            operation: .copy, fraction: 1)
                NSGraphicsContext.restoreGraphicsState()
                guard let data = bitmap.representation(using: .png, properties: [:]) else { throw IconError.invalidImage }
                return data
            })
        }
        return .app(updated)
    }

    private static func renderApp(_ source: NSImage, preserving before: IconSnapshot) throws -> IconSnapshot {
        let temp = try nativeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        guard NSWorkspace.shared.setIcon(source, forFile: temp.path, options: []),
              let file = try IconSnapshot.read(in: temp).file else { throw IconError.writeNotConfirmed }
        var finder = before.finder ?? Data(repeating: 0, count: 32)
        guard finder.count == 32 else { throw IconError.unsafeResource }
        finder[8] |= 4
        return IconSnapshot(finder: finder, file: file)
    }

    func validate(for target: NativeTarget, before: Self, restoring: Bool) throws {
        switch (self, before) {
        case (.app(let icon), .app(let old)) where !target.isFinder:
            try Self.validateApp(icon, before: old, restoring: restoring)
        case (.finder(let icon, let files), .finder(let old, _)) where target.isFinder:
            try Self.validateApp(icon, before: old, restoring: restoring)
            guard files.count == 2 else { throw IconError.invalidImage }
            for (file, size) in zip(files, [128, 256]) {
                guard file.count < 1024 * 1024, file.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
                      let image = CGImageSourceCreateWithData(file as CFData, nil),
                      let props = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
                      props[kCGImagePropertyPixelWidth] as? Int == size,
                      props[kCGImagePropertyPixelHeight] as? Int == size else { throw IconError.invalidImage }
            }
        default: throw IconError.unsafeResource
        }
    }

    private static func validateApp(_ icon: IconSnapshot, before old: IconSnapshot, restoring: Bool) throws {
        let empty = Data(repeating: 0, count: 32)
        var other = icon.finder ?? empty
        var previous = old.finder ?? empty
        guard other.count == 32, previous.count == 32 else { throw IconError.unsafeResource }
        other[8] &= ~4
        previous[8] &= ~4
        guard other == previous else { throw IconError.unsafeResource }
        if let file = icon.file {
            guard icon.hasCustomIcon, file.content.isEmpty, [0o600, 0o644, 0o664].contains(file.mode),
                  Set(file.attributes.keys).isSubset(of: ["com.apple.FinderInfo", "com.apple.ResourceFork"]),
                  let fork = file.attributes["com.apple.ResourceFork"], fork.count <= 8 * 1024 * 1024,
                  file.attributes["com.apple.FinderInfo"].map({ $0.count == 32 }) ?? true
            else { throw IconError.unsafeResource }
        } else {
            guard restoring, (icon.finder ?? empty)[8] & 4 == 0 else { throw IconError.unsafeResource }
        }
    }

    func write(_ target: NativeTarget, at root: URL) throws {
        switch self {
        case .app(let snapshot):
            try snapshot.restore(in: target.checkedURL(in: root))
        case .finder(let snapshot, let files):
            try snapshot.restore(in: target.checkedURL(in: root))
            let folder = root.appendingPathComponent(NativeTarget.dockResources)
            for (name, data) in zip(NativeTarget.finderFiles, files) {
                let url = folder.appendingPathComponent(name)
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.write(contentsOf: data)
                try handle.truncate(atOffset: UInt64(data.count))
                try handle.synchronize()
            }
        }
        guard try Self.read(target, from: root) == self else { throw IconError.writeNotConfirmed }
    }
}

func nativeHash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func nativeTemporaryDirectory() throws -> URL {
    let path = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("stealcoat.XXXXXXXX").path
    var buffer = Array(path.utf8CString)
    guard mkdtemp(&buffer) != nil else { throw IconError.operation("Временная папка", errno) }
    return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
}

public struct NativeBoot: Codable, Equatable {
    public struct Snapshot: Codable, Equatable {
        public let uuid: UUID
        public let name: String
        public let selected: Bool
    }

    public let build: String
    public let version: String
    public let intel: Bool
    public let volume: UUID
    public let device: String
    public let active: UUID
    public let next: UUID?
    public let stock: UUID?
    public let snapshots: [Snapshot]
    public let sipDisabled: Bool
    public let authenticatedRootDisabled: Bool

    public var supported: Bool { intel && version == "13.7.8" && build == "22H730" }
    public var canStage: Bool { supported && sipDisabled && authenticatedRootDisabled && next != nil }
    public var previous: UUID? {
        guard let index = snapshots.firstIndex(where: { $0.uuid == active }) else { return nil }
        return snapshots[..<index].last?.uuid
    }
}

public struct NativeIconStatus: Codable, Identifiable {
    public enum State: String, Codable { case applied, original, reset, conflict, unavailable }
    public let target: NativeTarget
    public let assetID: String?
    public let state: State
    public let canRestore: Bool
    public var id: String { target.id }
}

public struct NativeSnapshotStatus: Codable {
    public let boot: NativeBoot
    public let icons: [NativeIconStatus]
    public let operations: [NativeOperation]
    public let adoptedProfile: UUID?
    public let adoptionSkipped: [String]
    public let presentationIssues: [String]
}

public struct NativeOperation: Codable, Identifiable {
    public enum State: String, Codable {
        case prepared, authorizing, denied, interrupted, staged, applied, conflict, noChanges, failed
    }
    public let id: UUID
    public let createdAt: Date
    public let profile: String?
    public let base: UUID
    public let volume: UUID
    public let build: String
    public let changes: [Change]
    public let rollbackSnapshot: UUID?
    public var selectedBefore: UUID?
    public var snapshot: UUID?
    public var state: State
    public var detail: String?
    public var requiresRestart: Bool { state == .staged }

    public struct Change: Codable, Identifiable {
        public let target: NativeTarget
        public let expected: String
        public let replacement: String?
        public let restoring: Bool
        public let unchanged: Bool
        public let assetID: String?
        public var id: String { target.id }
    }
}

struct NativePayload: Codable {
    let operation: NativeOperation
    let items: [Item]
    let witnesses: [Witness]

    struct Item: Codable {
        let target: NativeTarget
        let expected: NativeIconValue
        let replacement: NativeIconValue?
        let stock: UUID?
    }
    struct Witness: Codable {
        let target: NativeTarget
        let fingerprint: String
    }
}

struct NativeReceipt: Codable {
    let operation: UUID
    let selected: UUID?
    let replacements: [String: String]
    let error: String?
}

struct NativeTrackedIcon: Codable {
    let target: NativeTarget
    var originalDigest: String?
    let originalSnapshot: UUID?
    var desiredDigest: String
    var assetID: String?
    var intentionallyRestored: Bool?
    var previousAssets: [String: String]?
    var originalCandidate: String?
}
