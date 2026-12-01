// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "inzone-mac",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "InzoneMac", targets: ["InzoneMac"]),
        .executable(name: "inzone", targets: ["InzoneCLI"]),
    ],
    targets: [
        // Protocol, firmware feed, firmware file formats, HID transport and the flasher.
        .target(name: "InzoneKit", linkerSettings: [.linkedFramework("IOKit")]),
        // The menu bar app, "Inzone Mac".
        .executableTarget(
            name: "InzoneMac",
            dependencies: ["InzoneKit"],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("AppKit")]
        ),
        .executableTarget(
            name: "InzoneCLI",
            dependencies: ["InzoneKit"],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("AppKit")]
        ),
        .testTarget(name: "InzoneKitTests", dependencies: ["InzoneKit"]),
    ]
)
