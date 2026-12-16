# BluemojiKit

Use BluemojiKit to display verified custom emoji in a post’s attributed text. This revision requires Swift 6.4, Petrel 3.1.0 or later in the 3.x series, and PetrelBluemoji 0.2.x. It supports iOS 18 and macOS 15 or later.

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

Run `Scripts/build-docs-site.sh` on macOS with Xcode to build the reference in `_site/`, or read the [published API reference](https://joshlacal.github.io/BluemojiKit/).
