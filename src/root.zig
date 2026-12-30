//! OpenType fonts in Zig: parsing, shaping, and glyph outlines, with no C.
//!
//! Parse OpenType faces, and shape text with one of them. Only Shaper and Outlines
//! allocate.

const std = @import("std");
const testing = std.testing;

const opentype = @import("opentype.zig");
const shape = @import("shape.zig");

pub const arabic = @import("arabic.zig");
pub const buffer = @import("buffer.zig");
pub const cff = @import("cff.zig");
pub const color = @import("color.zig");
pub const colr = @import("colr.zig");
pub const gpos = @import("gpos.zig");
pub const gsub = @import("gsub.zig");
pub const indic = @import("indic.zig");
pub const kern = @import("kern.zig");
pub const Language = @import("language.zig").Language;
pub const layout = @import("layout.zig");
pub const mark_fallback = @import("mark_fallback.zig");
pub const normalize = @import("normalize.zig");
pub const Error = opentype.Error;
/// Keep the backing font bytes alive and immutable for the lifetime of the face.
pub const Face = opentype.Font;
pub const Point = opentype.Point;
pub const Outlines = @import("Outlines.zig");
pub const sbix = @import("sbix.zig");
pub const script = @import("script.zig");
pub const Glyph = shape.Glyph;
pub const Run = shape.Run;
pub const shapeSimple = shape.shapeSimple;
pub const Shaper = @import("Shaper.zig");
pub const syllable = @import("syllable.zig");
pub const variation = @import("variation.zig");

test {
    _ = arabic;
    _ = buffer;
    _ = cff;
    _ = color;
    _ = colr;
    _ = @import("deltas.zig");
    _ = gpos;
    _ = gsub;
    _ = @import("gvar.zig");
    _ = indic;
    _ = kern;
    _ = Language;
    _ = @import("layout.zig");
    _ = mark_fallback;
    _ = normalize;
    _ = opentype;
    _ = Outlines;
    _ = @import("png.zig");
    _ = sbix;
    _ = script;
    _ = shape;
    _ = Shaper;
    _ = syllable;
    _ = variation;
    _ = @import("variation_test.zig");
}

test "shape a parsed face with a shared advance and a missing glyph" {
    const bytes = opentype.Fixture.make();
    const face: Face = try .init(&bytes);
    var scratch: [3]Glyph = undefined;
    const run: Run = try shapeSimple(&face, "A\u{10ffff}?", &scratch);
    try testing.expectEqualSlices(Glyph, &.{
        .{ .id = 1, .cluster = 0, .x_advance = 600 },
        .{ .id = 2, .cluster = 1, .x_advance = 600 },
        .{ .id = 0, .cluster = 5, .x_advance = 400 },
    }, run.glyphs);
    try testing.expectEqual(1600, run.x_advance);
}
