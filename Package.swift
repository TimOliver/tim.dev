// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "IgniteStarter",
    platforms: [.macOS(.v13)],
    products: [
        // `swift run IgniteStarter` generates the site; `swift run site <command>`
        // is everything around it (images, minifying, checks, deploys, preview).
        .executable(name: "IgniteStarter", targets: ["IgniteStarter"]),
        .executable(name: "site", targets: ["site"]),
    ],
    dependencies: [
        .package(url: "https://github.com/Ignite-Swift/Ignite.git", .upToNextMinor(from: "0.7.2")),
        // Imported directly by ArticleMarkdownRenderer (Ignite also uses it).
        .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.7.3"),
        // Imported directly by ArticleImages and ArticleContent (Ignite also uses it),
        // and by the site checker for HTML entities.
        .package(url: "https://github.com/scinfu/SwiftSoup.git", from: "2.14.4"),
        // The `site` command line (Ignite also uses it).
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        // Minifies the deployed CSS and JS.
        .package(url: "https://github.com/TimOliver/swift-minifier.git", from: "1.0.0"),
        // Encodes the JPEG image variants (ImageIO's encoder can't set quality
        // tables or chroma subsampling).
        .package(url: "https://github.com/tayloraswift/swift-jpeg.git", from: "2.1.0"),
        // Decodes PNGs to their exact pixels and colour profile.
        .package(url: "https://github.com/tayloraswift/swift-png.git", from: "4.5.2"),
    ],
    targets: [
        .executableTarget(
            name: "IgniteStarter",
            dependencies: [
                "Ignite",
                .product(name: "Markdown", package: "swift-markdown"),
                .product(name: "SwiftSoup", package: "SwiftSoup"),
            ],
            path: "Sources"),
        .target(
            name: "SiteTools",
            dependencies: [
                .product(name: "Minifier", package: "swift-minifier"),
                .product(name: "JPEG", package: "swift-jpeg"),
                .product(name: "PNG", package: "swift-png"),
                .product(name: "SwiftSoup", package: "SwiftSoup"),
            ],
            path: "Tools/SiteTools"),
        .executableTarget(
            name: "site",
            dependencies: [
                "SiteTools",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Tools/site"),
        .testTarget(
            name: "Tests",
            dependencies: ["IgniteStarter", "SiteTools"],
            path: "Tests"),
    ]
)
