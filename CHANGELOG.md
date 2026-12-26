# Changelog

All notable changes to font are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `Shaper`, `Outlines`, `Face` and the OpenType table readers, moved from Framezero.
- `Shaper.unitMetrics` returns the line, underline, strikeout, x-height, cap height, and subscript and superscript offsets in unrounded font units, with null for what the font lacks.

### Changed

- `font` needs `baskingspot/text` at da49cf1. If you also depend on `text`, pin that commit, so that you build only one version of it.

### Fixed

- `Shaper` shapes characters that Unicode only decomposes, such as U+0340, U+1F71, the ohm sign and Hebrew letters with points, instead of returning `error.UnsupportedShaping`.
- `Shaper` shapes symbols and punctuation with combining marks, such as Znamenny notation, and draws "=" with U+0338 as "≠" if the font has it.
- `Shaper` draws a missing character with a variation selector as glyph 0, like HarfBuzz, instead of respelling it or returning `error.UnsupportedShaping`.
