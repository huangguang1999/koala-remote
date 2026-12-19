// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Koala",
    platforms: [
        .macOS("26.0"),
        .iOS("18.0")
    ],
    products: [
        .library(
            name: "KoalaShared",
            targets: ["KoalaShared"]
        ),
        .library(
            name: "KoalaMacKit",
            targets: ["KoalaMacKit"]
        ),
        .executable(
            name: "koala-mac",
            targets: ["KoalaMacCLI"]
        )
    ],
    targets: [
        .target(
            name: "KoalaShared",
            path: "Sources/KoalaShared",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "CVirtualDisplay",
            path: "Sources/CVirtualDisplay",
            publicHeadersPath: "include"
        ),
        .target(
            name: "KoalaMacKit",
            dependencies: [
                "KoalaShared",
                "CVirtualDisplay"
            ],
            path: "Sources/KoalaMacKit",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "KoalaMacCLI",
            dependencies: [
                "KoalaShared",
                "KoalaMacKit"
            ],
            path: "Sources/KoalaMacCLI",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "KoalaSharedTests",
            dependencies: ["KoalaShared"],
            path: "Tests/KoalaSharedTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "KoalaMacTests",
            dependencies: [
                "KoalaShared",
                "KoalaMacKit"
            ],
            path: "Tests/KoalaMacTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
