// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "VenturaIconStudio",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "VenturaIconStudio", targets: ["VenturaIconStudio"]),
        .executable(name: "IconStudioProbe", targets: ["IconStudioProbe"]),
        .executable(name: "VenturaIconStudioCLI", targets: ["VenturaIconStudioCLI"]),
        .executable(name: "IconStudioShortcut", targets: ["IconStudioShortcut"]),
        .executable(name: "StealcoatSnapshotHelper", targets: ["StealcoatSnapshotHelper"]),
        .executable(name: "IconCoreChecks", targets: ["IconCoreChecks"]),
    ],
    targets: [
        .target(name: "IconCore"),
        .executableTarget(name: "VenturaIconStudio", dependencies: ["IconCore"]),
        .executableTarget(name: "IconStudioProbe", dependencies: ["IconCore"]),
        .executableTarget(name: "VenturaIconStudioCLI", dependencies: ["IconCore"]),
        .executableTarget(name: "IconStudioShortcut"),
        .executableTarget(name: "StealcoatSnapshotHelper", dependencies: ["IconCore"]),
        .executableTarget(name: "IconCoreChecks", dependencies: ["IconCore"]),
    ]
)
