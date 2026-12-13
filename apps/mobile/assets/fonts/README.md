# Bundled Web fonts

The unmodified fonts come from Ubuntu packages `fonts-droid-fallback`
(`1:6.0.1r16-1.1build1`) and `fonts-dejavu-core`. Droid Sans Fallback provides
CJK glyphs, DejaVu Sans provides Latin and symbols, and DejaVu Sans Mono
provides code text. Native hosts keep their system UI font fallback.

`Roboto-Regular.ttf` is the unmodified font from the fixed Flutter SDK's
`bin/cache/artifacts/material_fonts` bundle. It satisfies the Flutter Web
engine's default Roboto lookup locally. Its Apache 2.0 notice is retained in
`ROBOTO-LICENSE` and included through Flutter's LicenseRegistry.

`DroidSansFallbackFull.ttf` SHA-256:
`acb6440a713d880a13a21b468ba7cd43f5a2b2934972e51be791c880730777b8`.

`COPYRIGHT` preserves the Droid attribution and `LICENSE` its Apache 2.0
license. `DEJAVU-LICENSE` preserves the Bitstream Vera/DejaVu terms.
Both are included through Flutter's LicenseRegistry.

Web engine fallbacks are vendored in `web/font-fallback/`: 232 fixed WOFF2
shards (8,311,760 bytes) for Noto Sans SC/HK, emoji, symbols, math, Latin
and Roboto. Both Chinese families are complete because CanvasKit can select
HK shards for mixed Chinese content regardless of the application locale.
The inventory comes from the pinned Flutter engine, with URLs and
per-file SHA-256 in `provenance.json`. `NOTO-LICENSE` retains each Noto family's
OFL notice and is registered in the application. The HK notice is identical
to the retained SC notice and is also supplied as `notosanshk-OFL.txt`.
The bootstrap points the
engine at the same-origin directory; shards load only when glyphs are missing.
`tool/vendor-font-fallbacks.mjs` is an explicit maintainer import, not a build
or application-time network download. `--extend` verifies and reuses existing
shards before atomically replacing the inventory. Rebuilding does not fetch fonts.
