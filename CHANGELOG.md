# Changelog

## Unreleased

- Upgrade to Swift tools 6.4 and Petrel 3.x (from `3.1.0`), pinned to a compatible `PetrelBluemoji` revision until a matching versioned release is published.
- Add `BluemojiCatalog` for browsing, searching, verifying, and publishing Bluemoji emoji and standalone sticker embeds, with structured upload errors and `adultOnly` support.
- Fit detailed photos within the sticker PNG byte budget by stepping down dimensions while preserving aspect ratio and transparency, with pre-decode image bounds, codec allowlisting, and alt text limits.
- Add synchronous cache lookup and prefetch to `BluemojiRenderer`, merge base text attributes into spliced glyph runs, and enforce CID multihash, media format, URL path, and transport isolation bounds.
- Preserve literal plus signs in searches, cursors, and inline aliases, distinguish alternate text in glyph identifiers, and validate uploads and Unicode references.
- Publish static DocC documentation to GitHub Pages and add CI, formatting, security, and Dependabot workflows.
- Dual-license the package under MIT OR Apache-2.0.
- Add Swift Package Index configuration (`.spi.yml`) and tag-triggered release verification workflow.

## 1.0.1 - 2026-07-19

- Match both `.unknownType` and `.knownType` container shapes in `BluemojiFacet`.

## 1.0.0 - 2026-07-18

- Initial `BluemojiKit` Swift package for verified inline custom emoji rendering using `Petrel`, `PetrelBluemoji`, and `AdaptiveGlyphKit`.
