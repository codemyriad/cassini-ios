# iOS token usage

Pinned source: cassini-ux ccae1d24579680fada07497f77f8017c1a8d01f0, version 2026-12-16.2.
All 54 token roles and the separate decided derived `card-rest` are generated and tested in both appearances.

The desktop roles `sidebar-mac` and `field-line` are unused on iOS/iPadOS. They remain in the generated table and sync test by name; iOS retains its native navigation chrome. No wildcard exemption applies.

Resting meeting cards use `card-rest`. Neutral pills and secondary controls use `ink` at 10% over their actual background, rather than `neutral-tint`. Error washes use `error-tint`, which matches the Record wash. Speaker names and avatars read the stored meeting slot; naming reveals that slot. Saved voices read their immutable save sequence. No token remains provisional.

The Saturn nav source is vendored byte-for-byte at `mark/saturn-nav.svg` and generated into `SaturnNav.imageset`.
Its original multicolour gradients are preserved, with vector representation enabled and original rendering intent.
The pin records the source SVG hash; offline generation and upstream checks reject changes to either copy.
