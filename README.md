# BluemojiKit

Use BluemojiKit to display verified custom emoji in a post’s attributed text. The package supports iOS 18 and macOS 15 or later.

## Install BluemojiKit 1.0.1 with Petrel 1

The published 1.0.1 release uses Swift tools 6.0. Add the package to your dependencies and link the `BluemojiKit` product to your target.

```swift
dependencies: [
  .package(url: "https://github.com/joshlacal/BluemojiKit.git", from: "1.0.1"),
]
```

The [1.0.1 manifest](https://github.com/joshlacal/BluemojiKit/blob/1.0.1/Package.swift) requires `Petrel` 1.x (starting at `1.0.1`), `PetrelBluemoji` (from `0.1.0`), and `AdaptiveGlyphKit` (from `0.1.0`). If your app also declares `Petrel`, its version requirement must overlap that range. If your app decodes generic repository responses that may contain `blue.moji.*` records directly, call `PetrelBluemojiLexicons.register()` once at startup.

## Render a post

Keep a `BluemojiRenderer` for the lifetime of your feed so posts can reuse verified items and glyphs. Pass the original post text and its Petrel facets (annotations with UTF-8 byte offsets). Build the attributed string from the same text so those offsets still select the right characters.

```swift
import BluemojiKit
import Foundation
import Petrel

func renderPost(
  text: String,
  facets: [AppBskyRichtextFacet],
  renderer: BluemojiRenderer
) async -> AttributedString {
  await renderer.enrich(
    AttributedString(text),
    text: text,
    facets: facets,
    allowAdult: false
  )
}
```

The renderer looks up each emoji claim on the configured AppView (the service that indexes emoji records). The default host is `https://moji.blue`. When an item verifies and its image can be rendered, the renderer replaces the alias with an adaptive image glyph. Unresolved and filtered items keep their original text. Set `allowAdult` from your app’s content preference.

## Discover and publish emoji with the development version

The catalog uses public reads from [moji.blue](https://moji.blue). Search by alias or description, pass a repository identifier to narrow the results, or use an empty query for weekly trends. Continue with the returned cursor when present. Adult items are excluded by default.

```swift
let catalog = BluemojiCatalog()
let results = try await catalog.search(query: "heart")
if let item = results.items.first {
  let prefix = "Hello "
  let text = prefix + item.name
  let facet = item.facet(byteStart: prefix.utf8.count)
  // Publish text and facet together. Recompute offsets after editing.
}
```

An item with a `stickerURL` also supports [standalone sticker embeds](https://github.com/aendra-rininsland/bluemoji/blob/main/rfcs/0003-stickers.md). Use `item.stickerEmbed` as the post's sole embed. Keep the alias in the text for readers without sticker support. For incoming records, call `try await catalog.sticker(from: embed)` before displaying any asset. Local Codable drafts retain the selected record and its media identifiers.

```swift
let item = try await catalog.upload(
  client: client, did: did, name: "blue_dot", alt: "A blue dot",
  imageData: imageData, sticker: true)
```

Uploading **publishes a public record** in the signed-in account's repository. Obtain consent to publish first. The account needs permission to upload PNG blobs and create `blue.moji.collection.item` records. An existing alias is never replaced. The writer accepts the ASCII subset of [RFC 0005](https://github.com/aendra-rininsland/bluemoji/blob/main/rfcs/0005-internationalised-aliases.md) and exports static, metadata-free PNGs up to 128 pixels and optionally up to 512 pixels on the longest edge without upscaling smaller artwork. Wide-gamut Display P3 color is preserved, opaque images drop unused alpha channels, and detailed images step down in size to fit the 128,000-byte inline and 512,000-byte sticker limits while preserving aspect ratio and transparency. The original stays on the device. The AppView may need time to index a new upload.

Run `swift test` for fixtures, or `BLUEMOJI_LIVE=1 swift test` to include public AppView and image reads. Neither mode publishes data.

## Develop with Petrel 3

The development version requires Xcode 27 or later, Swift 6.4 and Petrel 3.x starting at 3.1.0. Its [manifest](Package.swift) pins a [PetrelBluemoji revision](https://github.com/joshlacal/PetrelBluemoji/commit/3f4b3127f8406ede1409c88b81d7675d1940a2de) with matching emoji types. Use a revision requirement for BluemojiKit while testing this version. Once PetrelBluemoji 0.2.0 is published, switch to a version requirement and verify clean resolution before tagging BluemojiKit.

## API reference

Read the [published API reference](https://joshlacal.github.io/BluemojiKit/). To build documentation for the development version locally, run `Scripts/build-docs-site.sh` on macOS with Xcode 27 or later. The site is written to `_site/`.

## Formatting and git hooks

Install the repository-local pre-commit hook to run `swift format lint --strict` on staged Swift index content before committing:

```bash
bash Scripts/install-hooks.sh
```

The installer only creates `.git/hooks/pre-commit` when `core.hooksPath` is unset and no repository-local `pre-commit` hook exists (repeated runs after automatic installation are idempotent). If `core.hooksPath` is configured or a repository-local `pre-commit` hook already exists, the installer leaves existing hooks, their permissions, and Git configuration untouched and prints manual chaining instructions.

To auto-format files locally using `.swift-format`:

```bash
swift format format --in-place --configuration .swift-format Package.swift Sources Tests
```

## License

Licensed under either the [MIT license](LICENSE-MIT) or the [Apache License 2.0](LICENSE-APACHE), at your option.
