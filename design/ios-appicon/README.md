# iOS full-size app-icon design sources

These six `Icon-full*.png` files are the high-resolution design/export inputs
for the shipped iOS icons. They are **not** referenced by
`Assets.xcassets/AppIcon.appiconset/Contents.json`; only `Icon-1024*.png`
(including the dark and tinted variants) are asset-catalog inputs.

R19 moved them out of the asset catalog into this design archive so the app
source tree is smaller without deleting any design source. Keep provenance:
these files came from `src/ios/Assets.xcassets/AppIcon.appiconset/` at commit
`653e294` (R18.2), and total 17,698,081 bytes uncompressed.

Do not add them back to `Contents.json` as 1024pt universal icons: that would
make Xcode pick oversized 4096px sources instead of the curated exports.
