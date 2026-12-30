+++
title = "font"
+++

OpenType fonts in Zig: parsing, shaping, and glyph outlines, with no C.

Pass in the bytes of a font. `Shaper` turns text into positioned glyphs, and `Outlines` returns each glyph as lines and curves, so a program needs neither HarfBuzz nor FreeType to lay out text. [Framezero](https://tangled.org/rockorager.dev/framezero) shapes all its text with it.

`Shaper` shapes one horizontal run of one script with one face. Advances and offsets are in 26.6 pixels, clusters are UTF-8 byte offsets, and outlines are in font units with y up. `Shaper` and `Outlines` allocate, and `layout.Plan.init` allocates for callers that build layout plans directly.

- [Shaping text](#shaping-text): `Shaper.shape` shapes one horizontal script run with one face, and `Shaper.Run` splits mixed text into runs. The unit tests compare glyphs, clusters, advances, and offsets with HarfBuzz 15.2.0.
- [Styles and languages](#styles-and-languages): `Shaper.Style` sets feature tags and a language for one run, and `Language.parse` maps BCP 47 and POSIX names.
- [Line metrics](#line-metrics): `Shaper.metrics` returns the line in 26.6 pixels, and `Shaper.unitMetrics` returns unrounded font units with null for values the font lacks.
- [Glyph outlines](#glyph-outlines): `Outlines` reads `glyf` with `gvar`, CFF, and CFF2, and returns points and segments in font units with y up.
- [Variable fonts](#variable-fonts): `Shaper.initWithAxes` and `Outlines.init` apply named instances and `variation.Axis` values to advances, metrics, and outlines.
- [Faces and tables](#faces-and-tables): `Face` parses character maps, advances, bearings, and tables without allocating, and `shapeSimple` maps a nominal run.
- [Color glyphs](#color-glyphs): `color.Strike` and `sbix.Strikes` decode bitmap emoji, and `colr.Table` reads COLR versions 0 and 1.
- [Limits](#limits): the scripts, layout rules, tables, and features that font refuses.

The [API reference](api/) documents every public symbol.

# Getting started

## Install

Add the package to `build.zig.zon`:

```sh
zig fetch --save git+https://github.com/baskingspot/font
```

Add the module in `build.zig`:

```zig
const font = b.dependency("font", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("font", font.module("font"));
```

font builds with Zig 0.17.1 and depends on [text](https://github.com/baskingspot/text) for Unicode data.

## Import it

```zig
const font = @import("font");
```

`std` has no `font` namespace, so the import name does not collide. The `text` package is part of the `font` module, so a consumer resolves it through the module.

## Read the examples

`docs/examples/` is a separate package with a path dependency on this one. Run `just doc-examples` to compile and run the guide's examples through that consumer boundary. The examples read fonts from `TEST_FONTS`, which the dev shell provides.

# Shaping text

`Shaper` shapes one horizontal run of one script with one face. It applies the font's default OpenType features, kerning, mark positioning, and script rules. The unit tests compare glyphs, clusters, advances, and offsets with HarfBuzz 15.2.0 on the test fonts. The caller owns line breaking, bidi ordering, and font fallback.

## Create a shaper

`Shaper.init(bytes, face_index)` opens a face from the font bytes. Keep `bytes` alive and unchanged for the lifetime of the shaper. `face_index` uses the low 16 bits for a face in a collection and the bits above for a named instance; see [Pick an instance](#pick-an-instance). Call `deinit(gpa)` when finished.

```zig
var shaper: font.Shaper = try .init(bytes, 0);
defer shaper.deinit(gpa);
```

Shaping allocates scratch space on the first call and reuses it. Pass the same allocator to every call of one shaper. An arena grows because shaping frees and replaces its scratch, so use a general-purpose allocator. A shaper can move to another thread only when the allocator is thread-safe.

Malformed tables return an error such as `error.InvalidFont` or `error.InvalidFaceIndex`. Some damage stays unread until shaping reaches it, and fails only the run that uses it.

## Shape a run

`shape(gpa, text, ppem, out)` shapes valid UTF-8 that forms one script run. `ppem` is the size in pixels per em. The result is the visual-order prefix of `out`. `out` must hold every output glyph. A short slice returns `error.OutputTooSmall` and leaves `out` untouched.

```zig
var storage: [16]font.Shaper.Glyph = undefined;
const glyphs = try shaper.shape(gpa, "Hello", 16, &storage);
```

`Glyph.id` is the glyph index. `Glyph.cluster` is the UTF-8 byte offset of the first character in the cluster. `x_advance` and `y_advance` move the pen, and `x_offset` and `y_offset` move the glyph from the pen position. All four positions are signed 26.6 pixels with y up.

Output glyphs are in visual order. For a right-to-left run, the first output glyph is the last character in the text, and clusters decrease across the run.

`shape` returns `error.InvalidUtf8` for bad bytes, `error.InvalidPpem` for zero, `error.MixedScripts` for text with more than one script run, and `error.UnsupportedShaping` for a run that the face or the shaper cannot draw. Printable ASCII that exhausts a work limit falls back to nominal glyphs without ligatures and kerning.

## Split a line into runs

`shape` handles one script run and returns `error.MixedScripts` for text with more than one. Split a line with `Shaper.Run.next` over a UTF-8 iterator, and pass each byte range to `shapeRange`. `shapeRange` reads the surrounding text for joining and keeps clusters relative to the full text.

```zig
var glyphs: std.ArrayList(font.Shaper.Glyph) = .empty;
defer glyphs.deinit(gpa);
var it = (try std.unicode.Utf8View.init(text)).iterator();
var storage: [64]font.Shaper.Glyph = undefined;
while (it.i < text.len) {
    const start = it.i;
    var run: font.Shaper.Run = .next(&it, ppem);
    run.style.features = &.{.{ .tag = "liga".*, .value = 0 }};
    const shaped = try shaper.shapeRange(
        gpa,
        text,
        .{ .start = start, .end = it.i },
        run,
        &storage,
    );
    try glyphs.appendSlice(gpa, shaped);
}
```

`Shaper.Run.next` attaches leading neutrals to the first strong script and later neutrals to the run before them. The run's `direction` starts as its script's direction. A caller that applies bidi levels sets `run.direction = .rtl` or `.ltr` before `shapeRange`. `font.script.Iterator` gives the same logical boundaries before shaping, with `start`, `end`, `script`, and `complex` fields. `font.script.tag` returns the OpenType script tag, and `font.script.isPlain` reports scripts that need no reordering.

The shaper does not reorder mixed directions or break lines. Order the runs and lines the way the caller draws them.

## Handle missing glyphs

`Face.glyphIndex` returns 0 for a character the face lacks, and `shape` draws that character with glyph 0 and its advance. A missing character keeps the advance of `.notdef` or a named space, so the pen still moves. A glyph with id 0 can also mark a cluster that the shaper refused.

Some missing characters are refused for the whole run. A missing symbol from U+219A to U+22ED, such as ⇒ or ∈, returns `error.UnsupportedShaping`. A fallback path handles both glyph 0 and `error.UnsupportedShaping`.

```zig
const missing = try shaper.missingGlyph(0, 16);
```

`missingGlyph(cluster, ppem)` builds a glyph with id 0, the given cluster offset, and the `.notdef` advance for a cluster that no face can shape. Use it when a caller marks a fallback or an elision.

A refused run returns `error.UnsupportedShaping` instead of wrong glyphs. The caller can try another face, retry in ASCII, or mark the fallback.

# Styles and languages

`Shaper.Style` changes a font's optional features and language for one run. The default style uses the font's default language and features. Kerning, ligatures, marks, and variable advances work without a style.

## Set features

`Setting` has a four-byte OpenType tag and a value. A value of 0 turns a feature off, and a value above 0 turns it on. For a feature with alternate forms, the value chooses the form. The last setting for a tag wins.

Set at most `Style.features_max` settings on one run. The limit is 16, and more settings return `error.TooManyFeatures`. A setting covers the whole run. The shaper keeps its own copy of the settings, so the caller's slice can go away after shaping.

```zig
var it = (try std.unicode.Utf8View.init("fi != 0")).iterator();
var run: font.Shaper.Run = .next(&it, 20);
run.style.features = &.{
    .{ .tag = "liga".*, .value = 0 },
    .{ .tag = "calt".*, .value = 0 },
    .{ .tag = "zero".* },
};
run.style.language = font.Language.parse("sr");
const glyphs = try shaper.shapeRun(gpa, "fi != 0", run, &storage);
```

Setting `zero` selects the slashed zero in fonts that have one. Setting `liga` to 0 keeps letters apart. Features apply to every glyph in the run.

## Name a language

`Language.parse` takes a BCP 47 or POSIX name such as `"sr"`, `"zh-Hant-HK"`, or `"pt_BR.UTF-8"`. Unknown names use the font's default language. The language belongs to the style and applies to the whole run.

Fonts use the language to choose localized forms, such as Romanian comma below in place of cedilla or Serbian Cyrillic letters. `Language.slice()` returns the font language system tags in the order the shaper checks them.

# Line metrics

Metrics come in two forms. `Shaper.metrics(ppem)` returns the line scaled and rounded to 26.6 pixels for layout. `Shaper.unitMetrics()` returns the font's own values without rounding, with `null` for a value the font does not provide.

## Scale the line

`metrics(ppem)` returns `Metrics` with `ascender`, `descender`, and `line_gap` in signed 26.6 pixels. The baseline spacing is `ascender - descender + line_gap`. A zero `ppem` returns `error.InvalidPpem`. A `ppem` that overflows the 26.6 scale returns `error.UnsupportedPpem`.

```zig
const metrics = try shaper.metrics(16);
const line_height = metrics.ascender - metrics.descender + metrics.line_gap;
```

## Read font-unit metrics

`unitMetrics()` returns `UnitMetrics` in font units with y up at the shaper's variation axes. `line` has `ascender`, `descender`, and `line_gap`. `underline` and `strikeout` are optional `Rule` values with `position` and `thickness`. `x_height` and `cap_height` are optional. `subscript` and `superscript` are optional `Offset` values with `x` and `y`.

```zig
const face: font.Face = try .init(bytes);
const units = try shaper.unitMetrics();
if (units.x_height) |height| {
    const em_fraction = height / @as(f32, @floatFromInt(face.units_per_em));
    _ = em_fraction;
}
```

Rule positions are the top edge above the baseline, negative below it. A subscript offset moves down for a positive `y`, and a superscript offset moves up for a positive `y`, as in OS/2. A value the font lacks is `null`. A zero value comes from the font. `Shaper.init` returns `error.UnsupportedFont` for an OS/2 table shorter than 64 bytes, or for a typographic OS/2 table with a truncated versioned tail. Other damaged OS/2 or post data counts as missing, and damaged variations return an error.

## Scale font units

Divide font-unit values by `units_per_em` from `Face` or `Outlines` for a fraction of the em. Apply the requested pixel size and output transform to that fraction. `unitMetrics` does not round, so it works for SVG that scales and transforms text after layout.

# Glyph outlines

`Outlines` reads glyph outlines from the same font bytes as `Shaper`. TrueType `glyf` faces return quadratic contours, and CFF and CFF2 faces return cubic contours. Coordinates are in font units with y up.

## Load a glyph

`Outlines.init(bytes, index, axes)` borrows the font bytes and opens `glyf`, CFF, or CFF2. Keep `bytes` alive and unchanged. `glyphCount()` and `unitsPerEm()` report the face. `load(gpa, glyph, &points)` fills the caller's `std.ArrayList(Point)` and returns an `Outline` that borrows its points until the next load.

```zig
const face: font.Face = try .init(bytes);
var outlines: font.Outlines = try .init(bytes, 0, &.{});
var points: std.ArrayList(font.Point) = .empty;
defer points.deinit(gpa);
const glyph = try face.glyphIndex('A');
const outline = try outlines.load(gpa, glyph, &points);
```

`load` grows the point list as needed and reuses its capacity. It returns `error.InvalidGlyph` for a glyph past `glyphCount()`, and `error.OutlineTooComplex` when a damaged glyph exceeds 262,144 points. After an error the list contents are undefined, but the list stays usable.

## Walk segments

`Outline.segments()` returns `Segments`, and `next()` yields a `Segment` until it returns `null`. Every contour starts with `.move`, ends with `.close`, and holds `.line`, `.quad`, or `.cubic` segments between them. A `.quad` has `control` and `to` points. A `.cubic` has `control1`, `control2`, and `to` points.

```zig
var segments = outline.segments();
while (segments.next()) |segment| {
    switch (segment) {
        .move => |to| moveTo(to),
        .line => |to| lineTo(to),
        .quad => |q| quadTo(q.control, q.to),
        .cubic => |c| cubicTo(c.control1, c.control2, c.to),
        .close => closePath(),
    }
}
```

Quadratic contours can start off the curve and omit points between controls. The iterator supplies the implied on-curve midpoints, including at the closing edge. `Outline.Curves` is `.quadratic` for `glyf` and `.cubic` for CFF and CFF2.

Closed contours fill by the nonzero rule. Move the points in place to transform a glyph, but keep their order and flags.

# Variable fonts

Variable fonts expose named instances and continuous axes. `Shaper.initWithAxes` and `Outlines.init` resolve the same coordinates, so advances, metrics, and outlines agree.

## Pick an instance

The low 16 bits of `index` select a collection member. Bits 16 to 30 select a named instance, where 0 is the font's default instance and 1 is the first named instance. Pass `1 << 16` for that first named instance. `error.InvalidFaceIndex` marks an index or instance that the face does not have.

## Override an axis

Pass `variation.Axis` values with a four-byte `tag` and an `f32` value. Values clamp to the face's axis range. Unknown tags have no effect. A later entry overrides an earlier entry on the same axis. A non-finite value returns `error.InvalidAxis`.

```zig
const axes = [_]font.variation.Axis{
    .{ .tag = "wght".*, .value = 700 },
};
var shaper: font.Shaper = try .initWithAxes(bytes, 0, &axes);
defer shaper.deinit(gpa);
const outlines: font.Outlines = try .init(bytes, 0, &axes);
```

Shaping uses HVAR advances for non-default coordinates, MVAR metrics, and feature variations resolved at open. A variable face without HVAR returns `error.UnsupportedFont` for a non-default instance. `Outlines` applies `gvar` deltas for `glyf` faces and CFF2 blends for CFF2 faces.

# Faces and tables

`Face` reads the sfnt tables of a TrueType face without allocating. Use it for character maps, advances, bearings, or raw table bytes. Use `Shaper` or `Outlines` for shaping and curves.

## Map characters and advances

`Face.init(bytes)` opens the first face. `Face.initIndex(bytes, index)` opens a collection member below 65536. `glyphIndex(scalar)` returns glyph 0 for a missing character and `error.InvalidScalar` for a bad codepoint. `variationGlyph(scalar, selector)` returns a variation glyph for a selector sequence, or `null` when the font has none.

`advance(glyph)` returns the horizontal advance in font units, and `rawBearing(glyph)` returns the signed left side bearing. `units_per_em`, `glyph_count`, `ascender`, `descender`, and `line_gap` are fields on `Face`. `table(tag)` borrows a table slice, returning `error.MissingTable` when the font has none.

```zig
const face: font.Face = try .init(bytes);
const glyph = try face.glyphIndex('A');
const advance = try face.advance(glyph);
const bearing = try face.rawBearing(glyph);
```

`Face.init` opens TrueType `glyf` faces and collections. A named instance returns `error.UnsupportedNamedInstance`. A CFF or CFF2 face returns `error.UnsupportedCff` or `error.UnsupportedCff2`; `Outlines` and `Shaper` open those faces.

## Read an outline directly

`Face.outline(glyph, scratch)` fills the caller's `Point` slice from the front and returns the used prefix. It reads unhinted quadratic `glyf` contours of the default instance and needs no allocator. It returns `error.BufferTooSmall` when the scratch slice is short and `error.OutlineTooComplex` for a damaged composite.

```zig
var scratch: [128]font.Point = undefined;
const points = try face.outline(glyph, &scratch);
```

Use `Outlines` for variations, CFF, CFF2, and automatic growth of the point list.

## Shape nominal glyphs

`shapeSimple(&face, text, scratch)` maps one horizontal left-to-right run with one independent glyph per scalar. It uses `glyphIndex` and `advance` and applies no substitutions, kerning, mark placement, or normalization. It returns `font.Run` with `glyphs` (`font.Glyph`: `id`, `cluster`, and `x_advance`) and total `x_advance` in unscaled font units.

```zig
var simple: [8]font.Glyph = undefined;
const run = try font.shapeSimple(&face, "A", &simple);
```

Missing characters keep glyph 0 and its advance. Invalid UTF-8 and a short output slice return `error.InvalidUtf8` and `error.OutputTooSmall`.

# Color glyphs

Bitmap and layered color glyphs come from three tables. Each reader borrows the font bytes, decodes into caller memory, and returns an error instead of partial output. The caller handles fallback to outlines when a color lookup fails.

## Decode a CBLC strike

`color.Strike.init(bytes, face_index)` opens a single horizontal CBLC strike with index format 1 and CBDT format 17, as in Noto Color Emoji. `Strike.ppem` is the native strike size. `render(glyph, &scratch, out)` decodes one glyph into `out` and returns a `Bitmap` with `pixels` as top-down premultiplied sRGB BGRA8, `width`, `height`, `stride`, `left`, and `top`.

```zig
const strike: font.color.Strike = try .init(bytes, 0);
var scratch: font.color.Scratch = undefined;
const out = try gpa.alloc(u8, font.color.pixels_max);
defer gpa.free(out);
const bitmap = try strike.render(glyph_id, &scratch, out);
```

`out` must hold `width * height * 4` bytes, or `render` returns `error.BufferTooSmall`. `color.Scratch` is the fixed buffer sized by `color.side_max`. Scale bearings and dimensions by the requested ppem over `Strike.ppem`. The shaper owns the pen advance.

A lookup or decode error returns an error such as `error.InvalidGlyph` or `error.InvalidFont`. The font bytes stay usable for outline fallback.

## Decode an sbix strike

`sbix.Strikes.init(bytes, face_index)` opens Apple's `sbix` table, as in Apple Color Emoji. `pick(glyph, ppem)` returns the smallest strike that has the glyph at or above `ppem`, and otherwise the largest strike that has it. `render(picked, &scratch, out)` decodes the PNG record into a `color.Bitmap` with the same layout as `color.Strike.render`.

PNG images must be non-interlaced with at most 8 bits per channel and at most `color.side_max` pixels on a side. `Strikes.outlines` is the optional outline face that sets bearings for images.

## Read COLR layers

`colr.Table.open(bytes, face_index, glyph_count, coords)` opens COLR versions 0 and 1 with the first CPAL palette. `glyph_count` comes from the face. `coords` are normalized F2DOT14 axis coordinates from `variation.resolve`, or an empty slice at the default instance. `root(glyph)` returns the root `Node`: an `outline` for a glyph without colors, `records` for version 0 layers, or a `reference` to a version 1 paint.

`node(at, foreground, stops)` decodes one paint node at offset `at` and fills the caller's `stops` slice for gradient color lines. `listed(index)` returns the offset of an entry in the version 1 layer list. `layer(index, foreground)` decodes a version 0 layer. `clip(glyph)` returns the optional `Box` that limits the glyph.

`colr.Color` is straight sRGB as blue, green, red, and alpha from 0 to 1. `Foreground` carries the text color and sets `used` when a paint references the foreground palette index. `Affine` applies, composes, and inverts transform matrices.

Decode one paint at a time. The caller owns recursion, cycle checks, and the cost of each glyph.

# Limits

The package refuses input it cannot draw instead of approximating. Shaping errors are `error.UnsupportedShaping`, and opening errors come from `font.Error`.

- Script support covers Latin, Greek, Cyrillic, Arabic, Hebrew, Thai, Lao, nine Indian scripts, Khmer, Burmese, about 60 scripts from Sinhala to Tibetan, and about 70 plain scripts that need no reordering.
- The unit tests compare glyphs, clusters, advances, and offsets with HarfBuzz 15.2.0. They cover 24 of the 66 scripts in the universal engine. A variable advance can differ by one font unit at some axis positions.
- A missing character maps to glyph 0. A missing symbol from U+219A to U+22ED, such as ⇒ or ∈, returns `error.UnsupportedShaping` for the run.
- Unsupported scripts and scripts whose only layout rules are Graphite or Apple tables return `error.UnsupportedShaping`. Rare script rules that were not compared with HarfBuzz are refused.
- Shaping bounds substitution and positioning work per run. A run that exceeds the work budget, nested lookup depth, or rule length returns `error.UnsupportedShaping`. Printable ASCII retries nominal glyphs without ligatures and kerning.
- Font fallback, line breaking, mixed directions, rasterizing, hinting, vertical text, and font discovery are the caller's job. No function reads a font file.
- `VARC` variable composites are refused. `Shaper.initWithAxes` returns `error.UnsupportedFont`, and `Outlines.load` returns `error.UnsupportedVariation`. Non-finite axis values return `error.InvalidAxis`.
- `Shaper` needs `HVAR` for an instance other than the default (`error.UnsupportedFont`). It refuses `avar` version 2 even at the default instance (`error.UnsupportedVariation`).
- `Outlines.init` returns `error.MissingTable` for a CFF2 font without variation axes; `Shaper` opens it at the default instance. `Outlines.load` returns `error.UnsupportedCff` for CFF accents that use the old four-operand `endchar`.
- `Face.init` opens TrueType `glyf` faces only. It returns `error.UnsupportedCff` or `error.UnsupportedCff2` for other outlines and `error.UnsupportedNamedInstance` for a named instance index.
- Character maps must include a format 4 or 12 subtable under a Unicode encoding. Symbol fonts such as Wingdings return `error.UnsupportedCmap`.
- `color.Strike` reads one horizontal CBLC strike with index format 1 and CBDT format 17. `sbix.Strikes` reads PNG records only. `colr.Table` reads COLR versions 0 and 1 with the first CPAL palette. The `SVG ` table has no reader.
- PNG decoding covers non-interlaced images up to 8 bits per channel and `color.side_max` pixels per side.
- `Shaper` and `Outlines` allocate. `layout.Plan.init` also allocates for callers that use the layout tables directly. `Face`, `color`, `sbix`, and `colr` decode into caller buffers, and `shapeSimple` allocates nothing.
- A style accepts at most 16 settings. An outline holds at most 262,144 points.
