# Changelog

All notable changes to font are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `Shaper`, `Outlines`, `Face` and the OpenType table readers, moved from Framezero.

### Fixed

- `Shaper` shapes characters that Unicode only decomposes, such as U+0340, U+1F71, the ohm sign and Hebrew letters with points, instead of returning `error.UnsupportedShaping`.
- `Shaper` draws a missing character with a variation selector as glyph 0, like HarfBuzz, instead of respelling it or returning `error.UnsupportedShaping`.
