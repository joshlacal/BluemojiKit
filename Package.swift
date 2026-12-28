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
      revision: "8c342feebfa3b2559879835938715ecea2409718"),
    .package(url: "https://github.com/joshlacal/AdaptiveGlyphKit.git", from: "0.1.0"),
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
