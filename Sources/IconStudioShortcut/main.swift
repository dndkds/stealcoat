import AppKit

let bundle = Bundle.main
guard let path = bundle.object(forInfoDictionaryKey: "TargetAppPath") as? String,
      path.hasPrefix("/System/"),
      let id = bundle.object(forInfoDictionaryKey: "TargetAppBundleID") as? String else {
    exit(2)
}
let target = URL(fileURLWithPath: path)
guard Bundle(url: target)?.bundleIdentifier == id else { exit(3) }
if CommandLine.arguments == [CommandLine.arguments[0], "--verify-target"] {
    print(id)
    exit(0)
}
let configuration = NSWorkspace.OpenConfiguration()
NSWorkspace.shared.openApplication(at: target, configuration: configuration) { app, error in
    if let error { fputs(error.localizedDescription + "\n", stderr) }
    exit(app == nil ? 1 : 0)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 20) { exit(4) }
RunLoop.main.run()
