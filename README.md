# font

OpenType fonts in Zig: parsing, shaping, and glyph outlines, with no C.

Pass in the bytes of a font. `Shaper` turns text into positioned glyphs, and `Outlines` returns each glyph as lines and curves, so a program needs neither HarfBuzz nor FreeType to lay out text. [Framezero](https://tangled.org/rockorager.dev/framezero) shapes all its text with it.

```zig
const font = @import("font");

var shaper: font.Shaper = try .init(bytes, 0);
defer shaper.deinit(gpa);
var storage: [16]font.Shaper.Glyph = undefined;
const glyphs = try shaper.shape(gpa, "Hello", 16, &storage);

const outlines: font.Outlines = try .init(bytes, 0, &.{});
var points: std.ArrayList(font.Point) = .empty;
defer points.deinit(gpa);
const outline = try outlines.load(gpa, @intCast(glyphs[0].id), &points);
var segments = outline.segments();
while (segments.next()) |segment| try draw(segment);
```

Advances and offsets are in 26.6 pixels, and outlines in font units with y up. Keep the font bytes alive and unchanged. Pass the same allocator to every call of one shaper.

This project is incubating. It is unstable and its API will change, so pin a commit.

## What is in it

- `Shaper` shapes a run of one script with one face. It covers Latin, Greek and Cyrillic, Arabic, Hebrew, Thai, Lao, nine Indian scripts, Khmer, Burmese, about 60 scripts from Sinhala to Tibetan, and about 70 that need no reordering. The glyphs match HarfBuzz 15.2.0.
- `Shaper.Style` turns features on or off and names a language. Kerning, ligatures, marks, and variable advances work.
- `Shaper.metrics` gives the line in pixels. `Shaper.unitMetrics` gives it in font units, with the underline, strikeout, letter heights and script offsets.
- `Outlines` reads `glyf` with `gvar`, CFF and CFF2, and applies variation axes.
- `Face` parses character maps, metrics and tables from a font or a collection.
- `color` and `sbix` decode bitmap emoji, and `colr` reads layered color glyphs.
- Damaged fonts fail with an error in bounded time and memory. Only `Shaper` and `Outlines` allocate.

Not implemented:

- Font fallback, line breaking and mixed directions. A caller splits text into runs, and glyph 0 marks what a face lacks.
- Rasterizing. [raster](https://github.com/baskingspot/raster) fills outlines.
- Hinting, vertical text, and Graphite or Apple layout tables.
- Finding installed fonts, or reading files.
- Some rules and rare scripts. `Shaper` returns `error.UnsupportedShaping` instead of wrong glyphs.

## Install

```sh
zig fetch --save git+https://github.com/baskingspot/font
```

```zig
const font = b.dependency("font", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("font", font.module("font"));
```

font builds with Zig 0.17. It depends on [text](https://github.com/baskingspot/text) for Unicode data.

## Work on it

Direnv loads the dev shell, and `just ci` runs what CI runs.

The tests link HarfBuzz and shape fonts from Debian 13, and one from resvg. The dev shell provides both. `tools/generate_syllables.py` rebuilds the syllable tables from Unicode and HarfBuzz data.

## License

MIT. See `LICENSE`. The syllable tables come from Unicode data under `UNICODE-LICENSE` and Microsoft data under `SYLLABLES-LICENSE`.
