<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="font" height="48">
  </picture>
</h1>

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

Advances and offsets are in 26.6 pixels, and outlines are in font units with y up. Keep the font bytes alive and unchanged. Pass the same allocator to every call of one shaper. `shape` handles one script run. The guide shows how to split mixed text into runs and set a style per run.

## What is in it

- [Shaping text](https://baskingspot.dev/font/#shaping-text): `Shaper.shape` shapes one horizontal script run with one face, and `Shaper.Run` splits mixed text into runs. The unit tests compare glyphs, clusters, advances, and offsets with HarfBuzz 15.2.0.
- [Styles and languages](https://baskingspot.dev/font/#styles-and-languages): `Shaper.Style` sets feature tags and a language for one run, and `Language.parse` maps BCP 47 and POSIX names.
- [Line metrics](https://baskingspot.dev/font/#line-metrics): `Shaper.metrics` returns the line in 26.6 pixels, and `Shaper.unitMetrics` returns unrounded font units with null for values the font lacks.
- [Glyph outlines](https://baskingspot.dev/font/#glyph-outlines): `Outlines` reads `glyf` with `gvar`, CFF, and CFF2, and returns points and segments in font units with y up.
- [Variable fonts](https://baskingspot.dev/font/#variable-fonts): `Shaper.initWithAxes` and `Outlines.init` apply named instances and `variation.Axis` values to advances, metrics, and outlines.
- [Faces and tables](https://baskingspot.dev/font/#faces-and-tables): `Face` parses character maps, advances, bearings, and tables without allocating, and `shapeSimple` maps a nominal run.
- [Color glyphs](https://baskingspot.dev/font/#color-glyphs): `color.Strike` and `sbix.Strikes` decode bitmap emoji, and `colr.Table` reads COLR versions 0 and 1.

Not implemented:

- Font fallback, line breaking, and mixed directions. A caller splits text into runs. A missing character can map to glyph 0 or return `error.UnsupportedShaping` for the run, so a fallback path must handle both.
- Rasterizing. [raster](https://github.com/baskingspot/raster) fills outlines.
- Hinting, vertical text, and Graphite or Apple layout tables.
- Finding installed fonts, or reading files.
- `VARC` variable composites, the `SVG ` table, and some rules and rare scripts. `Shaper` returns `error.UnsupportedShaping` instead of wrong glyphs.
- `Outlines.init` refuses a CFF2 font without variation axes with `error.MissingTable`, and refuses CFF accents using the old four-operand `endchar` with `error.UnsupportedCff`. `Shaper` needs `HVAR` for a non-default instance (`error.UnsupportedFont`) and refuses `avar` version 2 (`error.UnsupportedVariation`).
- Character maps must include a format 4 or 12 subtable under a Unicode encoding. Symbol fonts such as Wingdings return `error.UnsupportedCmap`.

## Install

```sh
zig fetch --save https://baskingspot.dev/font/v0.1.0.tar.gz
```

```zig
const font = b.dependency("font", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("font", font.module("font"));
```

font builds with Zig 0.17.1 and depends on [text](https://github.com/baskingspot/text) for Unicode data.

## Documentation

- The [guide](https://baskingspot.dev/font/) covers shaping, styles, metrics, outlines, variable fonts, faces, color glyphs, and limits.
- The [API reference](https://baskingspot.dev/font/api/) documents every public symbol.
- [`docs/examples/`](docs/examples/) is a separate consumer of the package. `just doc-examples` compiles and runs the guide's examples.

## Work on it

```sh
just ci
```

Direnv loads the dev shell from `.envrc`, which provides Zig, `ziglint`, HarfBuzz 15.2.0, and the test fonts. `just` lists the recipes, and `just ci` runs what CI runs.

The tests compare glyphs, clusters, advances, and offsets with HarfBuzz 15.2.0 on fonts from Debian 13 and two from resvg. They cover 24 of the 66 scripts in the universal engine, and a variable advance can differ by one font unit at some axis positions. `tools/generate_syllables.py` rebuilds the syllable tables from Unicode and HarfBuzz data. `just doc-examples` runs the guide examples as a separate consumer, and `just doc` builds the site.

## License

MIT. See [`LICENSE`](LICENSE). The syllable tables come from Unicode data under [`UNICODE-LICENSE`](UNICODE-LICENSE) and Microsoft data under [`SYLLABLES-LICENSE`](SYLLABLES-LICENSE). The logo files in `docs/static/` are baskingspot marks and are not covered by the MIT license. See [`docs/static/LICENSE`](docs/static/LICENSE).

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
