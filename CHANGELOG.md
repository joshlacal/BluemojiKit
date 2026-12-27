# Changelog

## Unreleased

- Upgrade to Swift tools 6.4, Petrel 3.x (from `3.1.0`), and `PetrelBluemoji` (from `0.2.0`).
- Add `BluemojiCatalog` for browsing, searching, verifying, and publishing Bluemoji emoji and standalone sticker embeds.
- Fit detailed photos within the sticker PNG byte budget by stepping down dimensions while preserving aspect ratio and transparency.
- Preserve literal plus signs in searches, cursors, and inline aliases, distinguish alternate text in glyph identifiers, and validate uploads and Unicode references.
- Publish static DocC documentation to GitHub Pages.
- Dual-license the package under MIT OR Apache-2.0.
- Add Swift Package Index configuration (`.spi.yml`) and automated GitHub Release publishing.

## 1.0.1 - 2026-07-19

- Match both `.unknownType` and `.knownType` container shapes in `BluemojiFacet`.

## 1.0.0 - 2026-07-18

- Initial `BluemojiKit` Swift package for verified inline custom emoji rendering using `Petrel`, `PetrelBluemoji`, and `AdaptiveGlyphKit`.
