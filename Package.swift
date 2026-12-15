// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TreeSheetsSwift",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TreeSheetsCore", targets: ["TreeSheetsCore"]),
        .library(name: "TreeSheetsMetal", targets: ["TreeSheetsMetal"]),
        .executable(name: "TreeSheetsApp", targets: ["TreeSheetsApp"])
    ],
    targets: [
        .target(
            name: "CTreeSheetsCrypto",
            path: "Sources/CTreeSheetsCrypto",
            publicHeadersPath: "include"
        ),
        .target(
            name: "TreeSheetsCore",
            dependencies: ["CTreeSheetsCrypto"],
            path: "Sources/TreeSheetsCore",
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreText"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Accelerate")
            ]
        ),
        .target(
            name: "TreeSheetsMetal",
            dependencies: ["TreeSheetsCore"],
            path: "Sources/TreeSheetsMetal",
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreText"),
                .linkedFramework("ImageIO")
            ]
        ),
        .executableTarget(
            name: "TreeSheetsApp",
            dependencies: ["TreeSheetsCore", "TreeSheetsMetal"],
            path: "Sources/TreeSheetsApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .testTarget(
            name: "TreeSheetsCoreTests",
            dependencies: ["TreeSheetsCore"],
            path: "Tests/TreeSheetsCoreTests"
        ),
        .testTarget(
            name: "TreeSheetsMetalTests",
            dependencies: ["TreeSheetsCore", "TreeSheetsMetal"],
            path: "Tests/TreeSheetsMetalTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
