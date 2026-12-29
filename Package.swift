// swift-tools-version: 6.4
import PackageDescription

let package = Package(
  name: "BluemojiKit",
  platforms: [.iOS(.v18), .macOS(.v15)],
  products: [.library(name: "BluemojiKit", targets: ["BluemojiKit"])],
  dependencies: [
    .package(url: "https://github.com/joshlacal/Petrel.git", from: "3.1.0"),
    // Use the tested Petrel 3 overlay until its 0.2.0 release. Replace the
    // revision with a version requirement before tagging BluemojiKit.
    .package(
      url: "https://github.com/joshlacal/PetrelBluemoji.git",
      revision: "3f4b3127f8406ede1409c88b81d7675d1940a2de"),
    // Use the tested AdaptiveGlyphKit revision with default description-scoped
    // identifier isolation until its next release. Replace the revision with a
    // version requirement before tagging BluemojiKit.
    .package(
      url: "https://github.com/joshlacal/AdaptiveGlyphKit.git",
      revision: "6db2c51d60210375ed9839bcaa96b70308530f46"),
  ],
  targets: [
    .target(
      name: "BluemojiKit",
      dependencies: [
        .product(name: "Petrel", package: "Petrel"),
        .product(name: "PetrelBluemoji", package: "PetrelBluemoji"),
        .product(name: "AdaptiveGlyphKit", package: "AdaptiveGlyphKit"),
      ]),
    .testTarget(
      name: "BluemojiKitTests",
      dependencies: [
        "BluemojiKit",
        .product(name: "Petrel", package: "Petrel"),
        .product(name: "PetrelBluemoji", package: "PetrelBluemoji"),
      ]),
  ]
)
