import AppKit
import Darwin
import Foundation

private let liveRoot = URL(fileURLWithPath: "/", isDirectory: true)

func nativeProcess(_ executable: String, _ arguments: [String]) throws -> (Int32, Data) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, data)
}

private func command(_ executable: String, _ arguments: [String]) throws -> Data {
    let (status, data) = try nativeProcess(executable, arguments)
    guard status == 0 else {
        throw IconError.unavailable("\(URL(fileURLWithPath: executable).lastPathComponent) (\(status)): \(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))")
    }
    return data
}

private func dictionary(_ data: Data) throws -> [String: Any] {
    guard let result = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { throw IconError.unsafeResource }
    return result
}

extension NativeBoot {
    static func read() throws -> Self {
        #if arch(x86_64)
        var translated: Int32 = 0
        var size = MemoryLayout.size(ofValue: translated)
        _ = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0)
        let intel = translated == 0
        #else
        let intel = false
        #endif
        let version = try String(decoding: command("/usr/bin/sw_vers", ["-productVersion"]), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = try String(decoding: command("/usr/bin/sw_vers", ["-buildVersion"]), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let root = try dictionary(command("/usr/sbin/diskutil", ["info", "-plist", "/"]))
        guard let active = (root["APFSSnapshotUUID"] as? String).flatMap(UUID.init(uuidString:)),
              let rootDevice = root["DeviceIdentifier"] as? String,
              let match = rootDevice.range(of: #"^disk[0-9]+s[0-9]+(?=s[0-9]+$)"#, options: .regularExpression),
              let group = root["APFSVolumeGroupID"] as? String else {
            throw IconError.unavailable("Загрузка выполнена без поддерживаемого системного снимка APFS.")
        }
        let device = String(rootDevice[match])
        let volumeInfo = try dictionary(command("/usr/sbin/diskutil", ["info", "-plist", device]))
        let apfs = try dictionary(command("/usr/sbin/diskutil", ["apfs", "list", "-plist"]))
        let volumes = (apfs["Containers"] as? [[String: Any]] ?? []).flatMap { $0["Volumes"] as? [[String: Any]] ?? [] }
        guard volumeInfo["APFSVolumeGroupID"] as? String == group,
              volumes.contains(where: {
                  $0["DeviceIdentifier"] as? String == device && ($0["Roles"] as? [String]) == ["System"]
              }),
              let volume = (volumeInfo["VolumeUUID"] as? String).flatMap(UUID.init(uuidString:))
        else { throw IconError.unavailable("Системный том текущей группы APFS не найден.") }
        let snapshotInfo = try dictionary(command("/usr/sbin/diskutil", ["apfs", "listSnapshots", "/", "-plist"]))
        let snapshots = (snapshotInfo["Snapshots"] as? [[String: Any]] ?? []).compactMap { row -> Snapshot? in
            guard let uuid = (row["SnapshotUUID"] as? String).flatMap(UUID.init(uuidString:)),
                  let name = row["SnapshotName"] as? String else { return nil }
            return Snapshot(uuid: uuid, name: name, selected: row["RootTo"] as? Bool == true)
        }
        guard snapshots.contains(where: { $0.uuid == active }) else { throw IconError.changed }
        let selected = snapshots.filter(\.selected)
        let updates = snapshots.filter { $0.name.hasPrefix("com.apple.os.update-") }
        let sip = try nativeProcess("/usr/bin/csrutil", ["status"]).1
        let rootProtection = try nativeProcess("/usr/bin/csrutil", ["authenticated-root", "status"]).1
        return Self(build: build, version: version, intel: intel, volume: volume, device: device, active: active,
                    next: selected.count == 1 ? selected.first?.uuid : nil,
                    stock: updates.count == 1 ? updates.first?.uuid : nil, snapshots: snapshots,
                    sipDisabled: String(decoding: sip, as: UTF8.self).contains("status: disabled"),
                    authenticatedRootDisabled: String(decoding: rootProtection, as: UTF8.self).contains("status: disabled"))
    }
}

private struct PackageIntegrity: Equatable {
    let plist: String
    let executable: String
    let signature: Int32

    init(_ url: URL) throws {
        guard let executable = Bundle(url: url)?.executableURL,
              executable.path.hasPrefix(url.path + "/Contents/MacOS/"),
              executable.path == executable.resolvingSymlinksInPath().path else { throw IconError.unsafeResource }
        plist = nativeHash(try Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")))
        self.executable = nativeHash(try Data(contentsOf: executable, options: .mappedIfSafe))
        signature = try nativeProcess("/usr/bin/codesign", ["--verify", url.path]).0
    }
}

enum NativeSnapshotSystem {
    static func authorize(_ payload: URL, helper: URL) throws -> NativeReceipt {
        let bundle = helper.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard Bundle(url: bundle)?.bundleIdentifier == "local.stealcoat" else {
            throw IconError.unavailable("Установите подписанный Stealcoat.app, чтобы открыть системное окно авторизации.")
        }
        _ = try command("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path])
        let digest = nativeHash(try Data(contentsOf: helper))
        func quote(_ string: String) -> String { "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let shell = """
        set -eu
        umask 077
        task=$(/usr/bin/mktemp -d /private/var/tmp/stealcoat-admin.XXXXXXXX)
        trap '/bin/rm -rf "$task"' EXIT
        /bin/cp \(quote(helper.path)) "$task/helper"
        actual=$(/usr/bin/shasum -a 256 "$task/helper")
        [ "${actual%% *}" = \(quote(digest)) ]
        /bin/chmod 500 "$task/helper"
        "$task/helper" \(quote(payload.path)) \(getuid())
        """
        let script = """
        on run argv
            do shell script (item 1 of argv) with prompt "Stealcoat: подготовить подтверждённое изменение системных иконок" with administrator privileges
        end run
        """
        let (exitCode, data) = try nativeProcess("/usr/bin/osascript", ["-e", script, shell])
        if exitCode == 0 { return try JSONDecoder().decode(NativeReceipt.self, from: data) }
        let message = String(decoding: data, as: UTF8.self)
        if message.contains("(-128)") { throw NativeAuthorizationDenied() }
        throw IconError.unavailable(message.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func runPrivileged(_ payloadURL: URL, caller: uid_t) throws -> Data {
        guard geteuid() == 0, caller > 0 else { throw IconError.unsafeResource }
        // Open as the invoking user so the broker cannot read privileged files on their behalf.
        guard seteuid(caller) == 0 else { throw IconError.unsafeResource }
        let result = Result { try FileHandle(forReadingFrom: payloadURL) }
        guard seteuid(0) == 0 else { throw IconError.unsafeResource }
        let file = try result.get()
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(file.fileDescriptor, &metadata) == 0, metadata.st_uid == caller,
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size > 0,
              metadata.st_size < 384 * 1024 * 1024,
              let data = try file.read(upToCount: 384 * 1024 * 1024) else { throw IconError.unsafeResource }
        let payload = try JSONDecoder().decode(NativePayload.self, from: data)
        let receipt: NativeReceipt
        do {
            receipt = try perform(payload)
        } catch {
            receipt = NativeReceipt(operation: payload.operation.id, selected: nil, replacements: [:],
                                    error: error.localizedDescription)
        }
        return try JSONEncoder().encode(receipt)
    }

    private static func perform(_ payload: NativePayload) throws -> NativeReceipt {
        let lock = open("/private/var/run/local.stealcoat.snapshot.lock", O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw IconError.busy }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw IconError.busy }
        let boot = try NativeBoot.read()
        let plan = payload.operation
        guard boot.canStage, boot.build == plan.build, boot.volume == plan.volume, boot.active == plan.base,
              (plan.selectedBefore ?? plan.base) == boot.next,
              payload.witnesses.count <= 256, payload.items.count <= 128 else { throw IconError.changed }
        guard try payload.witnesses.allSatisfy({
            try NativeIconValue.read($0.target, from: liveRoot).fingerprint == $0.fingerprint
        }) else { throw IconError.changed }
        let mount = try nativeTemporaryDirectory()
        defer { _ = rmdir(mount.path) }
        _ = try command("/sbin/mount", ["-t", "apfs", "-o", "nobrowse,nosuid,nodev",
                                       "/dev/" + boot.device, mount.path])
        defer { _ = try? command("/sbin/umount", [mount.path]) }
        try checkMount(mount, boot: boot)
        guard let selected = try blessed(at: mount), selected == boot.next else { throw IconError.changed }

        if let rollback = plan.rollbackSnapshot {
            guard payload.items.isEmpty, let target = boot.snapshots.first(where: { $0.uuid == rollback }) else {
                throw IconError.unavailable("Снимок для отката отсутствует.")
            }
            let fingerprints = try readSnapshot(target, base: mount) { root in
                var observed: [String: String] = [:]
                for witness in payload.witnesses {
                    observed[witness.target.id] = try NativeIconValue.read(witness.target, from: root).fingerprint
                }
                return observed
            }
            _ = try command("/usr/sbin/bless", ["--mount", mount.path, "--bootefi", "--snapshot", rollback.uuidString])
            guard try blessed(at: mount) == rollback, try NativeBoot.read().next == rollback
            else { throw IconError.writeNotConfirmed }
            return NativeReceipt(operation: plan.id, selected: rollback, replacements: fingerprints, error: nil)
        }

        guard selected == boot.active, !payload.items.isEmpty,
              Set(payload.items.map(\.target.id)).count == payload.items.count,
              Set(plan.changes.filter { !$0.unchanged }.map(\.target.id)) == Set(payload.items.map(\.target.id))
        else { throw IconError.changed }
        for witness in payload.witnesses {
            guard try NativeIconValue.read(witness.target, from: mount).fingerprint == witness.fingerprint else {
                throw IconError.unavailable("Записываемый том расходится с загруженным снимком: \(witness.target.name).")
            }
        }

        var replacements: [String: NativeIconValue] = [:]
        let stockItems = payload.items.filter { $0.stock != nil }
        if !stockItems.isEmpty {
            guard let stock = boot.stock, stockItems.allSatisfy({ $0.stock == stock }),
                  let item = boot.snapshots.first(where: { $0.uuid == stock }) else {
                throw IconError.unavailable("Исходный снимок отсутствует.")
            }
            replacements = try readSnapshot(item, base: mount) { root in
                var result: [String: NativeIconValue] = [:]
                for row in stockItems { result[row.target.id] = try NativeIconValue.read(row.target, from: root) }
                return result
            }
        }

        var before: [String: PackageIntegrity] = [:]
        let changesFinder = payload.items.contains(where: { $0.target.isFinder })
        let dockRelative = "System/Library/CoreServices/Dock.app"
        let mountedDock = mount.appendingPathComponent(dockRelative)
        let dockBefore = changesFinder ? try PackageIntegrity(mountedDock) : nil
        if let dockBefore {
            guard try dockBefore == PackageIntegrity(liveRoot.appendingPathComponent(dockRelative)),
                  dockBefore.signature == 0 else { throw IconError.changed }
        }
        for item in payload.items {
            let target = item.target
            guard let row = plan.changes.first(where: { $0.target == target }),
                  row.expected == item.expected.fingerprint,
                  try NativeIconValue.read(target, from: liveRoot) == item.expected,
                  try NativeIconValue.read(target, from: mount) == item.expected,
                  let replacement = item.replacement ?? replacements[target.id],
                  row.replacement == nil || row.replacement == replacement.fingerprint else { throw IconError.changed }
            try replacement.validate(for: target, before: item.expected, restoring: row.restoring)
            replacements[target.id] = replacement
            let integrity = try PackageIntegrity(target.checkedURL(in: mount))
            guard try integrity == PackageIntegrity(target.checkedURL(in: liveRoot)), integrity.signature == 0
            else { throw IconError.unavailable("Проверка подписи \(target.name) не прошла до изменения.") }
            before[target.id] = integrity
        }

        var touched: [NativePayload.Item] = []
        do {
            for item in payload.items {
                guard let replacement = replacements[item.target.id] else { throw IconError.changed }
                touched.append(item)
                try replacement.write(item.target, at: mount)
                guard try PackageIntegrity(item.target.checkedURL(in: mount)) == before[item.target.id]
                else { throw IconError.changed }
            }
            if let dockBefore {
                guard try dockBefore == PackageIntegrity(mountedDock) else { throw IconError.changed }
            }
            _ = try command("/usr/sbin/bless", ["--folder", mount.appendingPathComponent("System/Library/CoreServices").path,
                                               "--bootefi", "--create-snapshot"])
            guard let created = try blessed(at: mount), !boot.snapshots.contains(where: { $0.uuid == created }),
                  try NativeBoot.read().next == created else { throw IconError.writeNotConfirmed }
            return NativeReceipt(operation: plan.id, selected: created,
                                 replacements: replacements.mapValues(\.fingerprint), error: nil)
        } catch {
            let original = error
            do {
                if try blessed(at: mount) != selected {
                    _ = try command("/usr/sbin/bless", ["--mount", mount.path, "--bootefi", "--snapshot", selected.uuidString])
                    guard try blessed(at: mount) == selected else { throw IconError.writeNotConfirmed }
                }
                for item in touched.reversed() { try item.expected.write(item.target, at: mount) }
            } catch {
                throw IconError.rollbackFailed(original.localizedDescription, error.localizedDescription)
            }
            throw original
        }
    }

    private static func checkMount(_ mount: URL, boot: NativeBoot) throws {
        let info = try dictionary(command("/usr/sbin/diskutil", ["info", "-plist", mount.path]))
        let version = try dictionary(Data(contentsOf: mount.appendingPathComponent(
            "System/Library/CoreServices/SystemVersion.plist")))
        guard info["DeviceIdentifier"] as? String == boot.device,
              (info["VolumeUUID"] as? String).flatMap(UUID.init(uuidString:)) == boot.volume,
              version["ProductBuildVersion"] as? String == boot.build else { throw IconError.changed }
    }

    private static func readSnapshot<T>(_ snapshot: NativeBoot.Snapshot, base: URL,
                                        _ read: (URL) throws -> T) throws -> T {
        let folder = try nativeTemporaryDirectory()
        defer { _ = rmdir(folder.path) }
        _ = try command("/sbin/mount_apfs", ["-o", "rdonly,nobrowse,nosuid,nodev", "-s", snapshot.name, base.path, folder.path])
        defer { _ = try? command("/sbin/umount", [folder.path]) }
        let info = try dictionary(command("/usr/sbin/diskutil", ["info", "-plist", folder.path]))
        guard (info["APFSSnapshotUUID"] as? String).flatMap(UUID.init(uuidString:)) == snapshot.uuid else {
            throw IconError.changed
        }
        return try read(folder)
    }

    private static func blessed(at mount: URL) throws -> UUID? {
        let data = try command("/usr/sbin/bless", ["--info", mount.path])
        let pattern = #"(?i)blessed APFS snapshot for this volume is ([0-9a-f-]{36})"#
        let text = String(decoding: data, as: UTF8.self)
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        return UUID(uuidString: String(text[range].suffix(36)))
    }
}

struct NativeAuthorizationDenied: LocalizedError {
    var errorDescription: String? { "Системная авторизация отменена." }
}

public enum NativeSnapshotHelper {
    public static func run(path: String, caller: UInt32) throws -> Data {
        try NativeSnapshotSystem.runPrivileged(URL(fileURLWithPath: path), caller: caller)
    }
}
