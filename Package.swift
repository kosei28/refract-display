// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RefractDisplay",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "RefractDisplay", targets: ["RefractDisplay"])
    ],
    targets: [
        .target(
            name: "CGVirtualDisplayBridge",
            path: "Sources/CGVirtualDisplayBridge",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "RefractDisplay",
            dependencies: ["CGVirtualDisplayBridge"],
            path: "Sources/RefractDisplay",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ApplicationServices")
            ]
        )
    ]
)
