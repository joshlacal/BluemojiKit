// swift-tools-version: 6.4
import PackageDescription

let sharedSwiftSettings: [SwiftSetting] = [
  .enableExperimentalFeature("StrictConcurrency"),
  .treatAllWarnings(as: .error),
]

let package = Package(
  name: "BluemojiKit",
  platforms: [.iOS(.v18), .macOS(.v15)],
  products: [.library(name: "BluemojiKit", targets: ["BluemojiKit"])],
  dependencies: [
    .package(url: "https://github.com/joshlacal/Petrel.git", from: "3.1.0"),
    .package(url: "https://github.com/joshlacal/PetrelBluemoji.git", from: "0.2.0"),
    // Pin landed AdaptiveGlyphKit main (contains #34 default description-scoped
    // identifier isolation) until its next tagged release.
    .package(
      url: "https://github.com/joshlacal/AdaptiveGlyphKit.git",
      revision: "19d71d9c28f893f89dd6e6ea71247aa6b7260173"),
  ],
  targets: [
    .target(
      name: "BluemojiKit",
      dependencies: [
        .product(name: "Petrel", package: "Petrel"),
        .product(name: "PetrelBluemoji", package: "PetrelBluemoji"),
        .product(name: "AdaptiveGlyphKit", package: "AdaptiveGlyphKit"),
      ],
      swiftSettings: sharedSwiftSettings),
    .testTarget(
      name: "BluemojiKitTests",
      dependencies: [
        "BluemojiKit",
        .product(name: "Petrel", package: "Petrel"),
        .product(name: "PetrelBluemoji", package: "PetrelBluemoji"),
      ],
      swiftSettings: sharedSwiftSettings),
  ]
)
