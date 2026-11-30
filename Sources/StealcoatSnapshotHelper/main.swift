import Foundation
import IconCore

do {
    let args = CommandLine.arguments
    guard args.count == 3, let caller = UInt32(args[2]) else { throw IconError.unsafeResource }
    FileHandle.standardOutput.write(try NativeSnapshotHelper.run(path: args[1], caller: caller))
} catch {
    FileHandle.standardError.write(Data(error.localizedDescription.utf8))
    exit(1)
}
