# iOS token usage

Pinned source: cassini-ux 05e4681ce97847acadee9af256edca8b8d791a09, version 2026-12-17.1.
All 55 token roles and the separate decided derived `card-rest` are generated and tested in both appearances.

The desktop roles `sidebar-mac` and `field-line` are unused on iOS/iPadOS. They remain in the generated table and sync test by name; iOS retains its native navigation chrome. No wildcard exemption applies.

Resting meeting cards use `card-rest`. Dark sheets use `sidebar-gnome` (`#1B1612`) for the sheet ground and `raised` (`#27211C`) for cards, fields and rows inside sheets; light mode keeps its existing sheet surfaces. Neutral pills and secondary controls use `ink` at 10% over their actual background, rather than `neutral-tint`. Error washes use `error-tint`, which matches the Record wash. Speaker names and avatars read the stored meeting slot; naming reveals that slot. Saved voices read their immutable save sequence. No token remains provisional.

The Saturn nav source is vendored byte-for-byte at `mark/saturn-nav.svg` and generated into `SaturnNav.imageset`.
Its original multicolour gradients are preserved, with vector representation enabled and original rendering intent.
The pin records the source SVG hash; offline generation and upstream checks reject changes to either copy.
