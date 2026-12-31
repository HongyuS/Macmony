// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Macmony",
    defaultLocalization: "en",
    platforms: [
        .macOS("27.0")
    ],
    products: [
        .library(name: "MacmonyVirgl", targets: ["MacmonyVirgl"]),
        .library(name: "MacmonyVMM", targets: ["MacmonyVMM"]),
        .library(name: "MacmonyDisplay", targets: ["MacmonyDisplay"]),
        .library(name: "MacmonyGPU", targets: ["MacmonyGPU"]),
        .library(name: "MacmonyVideo", targets: ["MacmonyVideo"]),
        .library(name: "MacmonySideload", targets: ["MacmonySideload"]),
        .executable(name: "macmony-cli", targets: ["macmony-cli"]),
        .executable(name: "MacmonyApp", targets: ["MacmonyApp"]),
    ],
    targets: [
        .target(
            name: "MacmonyVirgl",
            dependencies: [],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("Metal"),
            ]
        ),
        .target(
            name: "MacmonyDisplay",
            dependencies: [],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
        .target(
            name: "MacmonyGPU",
            dependencies: ["MacmonyDisplay", "MacmonyVirgl"],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("Virtualization"),
            ]
        ),
        .target(
            name: "MacmonyVideo",
            dependencies: [],
            linkerSettings: [
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("Virtualization"),
            ]
        ),
        .target(
            name: "MacmonySideload",
            dependencies: [],
            linkerSettings: [
                .linkedFramework("CryptoKit"),
                .linkedFramework("Foundation"),
                .linkedLibrary("compression"),
            ]
        ),
        .target(
            name: "MacmonyImageUnpacker",
            dependencies: [],
            publicHeadersPath: "include"
        ),
        .target(
            name: "MacmonyVMM",
            dependencies: [
                "MacmonyDisplay",
                "MacmonyGPU",
                "MacmonyVideo",
                "MacmonySideload",
                "MacmonyImageUnpacker",
            ],
            resources: [
                .copy("Resources/preload.json"),
            ],
            linkerSettings: [
                .linkedFramework("AccessoryAccess"),
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreLocation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreWLAN"),
                .linkedFramework("IOKit"),
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("Virtualization"),
                .linkedLibrary("z"),
            ]
        ),
        .executableTarget(
            name: "macmony-cli",
            dependencies: ["MacmonyVMM", "MacmonyDisplay", "MacmonyGPU", "MacmonyVideo", "MacmonySideload"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Metal"),
                .linkedFramework("Virtualization"),
            ]
        ),
        .executableTarget(
            name: "MacmonyApp",
            dependencies: ["MacmonyVMM", "MacmonyDisplay", "MacmonyGPU", "MacmonyVideo", "MacmonySideload"],
            resources: [
                .process("Resources"),
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreLocation"),
                .linkedFramework("Metal"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Virtualization"),
            ]
        ),
        .testTarget(
            name: "MacmonyDisplayTests",
            dependencies: ["MacmonyDisplay"]
        ),
        .testTarget(
            name: "MacmonyGPUTests",
            dependencies: ["MacmonyGPU", "MacmonyDisplay"]
        ),
        .testTarget(
            name: "MacmonyVideoTests",
            dependencies: ["MacmonyVideo"]
        ),
        .testTarget(
            name: "MacmonySideloadTests",
            dependencies: ["MacmonySideload", "MacmonyImageUnpacker"]
        ),
        .testTarget(
            name: "MacmonyVMMTests",
            dependencies: ["MacmonyVMM"]
        ),
    ],
    cxxLanguageStandard: .cxx17
)
