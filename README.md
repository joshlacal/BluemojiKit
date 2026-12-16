# BluemojiKit

Use BluemojiKit to display verified custom emoji in a post’s attributed text. The package requires Swift 6 and supports iOS 18 and macOS 15 or later.

## Add BluemojiKit to your app

Add `https://github.com/joshlacal/BluemojiKit.git` (from `1.0.1`) as a Swift package dependency and link the `BluemojiKit` product to your target:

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

## API reference

Run `Scripts/build-docs-site.sh` on macOS with Xcode 26 or later to build the reference in `_site/` (Xcode 16.4 DocC crashes on a transitive `jose-swift` CryptoKit extension symbol), or read the [published API reference](https://joshlacal.github.io/BluemojiKit/).

## License

Licensed under either the [MIT license](LICENSE-MIT) or the [Apache License 2.0](LICENSE-APACHE), at your option.
