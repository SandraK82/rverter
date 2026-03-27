// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "rverter",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "rverter",
            path: "Sources/rverter",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-sectcreate",
                              "-Xlinker", "__TEXT",
                              "-Xlinker", "__info_plist",
                              "-Xlinker", "Info.plist"])
            ]
        )
    ]
)
