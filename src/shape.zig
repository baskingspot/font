//! Experimental nominal shaping for one horizontal left-to-right run in one font.
//! The caller must choose text that needs only one independent glyph per scalar.
//! No script or direction detection, normalization, substitutions, kerning, mark
//! placement or fallback. Even controls and variation selectors map literally.
//! Scalar clusters are not grapheme boundaries or caret stops.

const std = @import("std");
const maxInt = std.math.maxInt;
const testing = std.testing;
const unicode = std.unicode;

pub const Glyph = struct {
    id: u16,
    /// Byte offset of the scalar in the supplied UTF-8 slice.
    cluster: u32,
    x_advance: u16,
};

/// Both per-glyph and total advances are unscaled font design units.
pub const Run = struct {
    glyphs: []const Glyph,
    x_advance: u64,
};

/// `font` supplies glyphIndex(scalar: u21) !u16 and advance(glyph: u16) !u16.
/// Missing characters retain glyph zero and its advance. The result borrows
/// the prefix of `scratch`, which must not overlap the text or font data.
/// Invalid UTF-8 and insufficient capacity leave scratch untouched. Font
/// errors propagate and may leave a written prefix; discard it on failure.
pub fn shapeSimple(font: anytype, text: []const u8, scratch: []Glyph) !Run {
    // With at most u32 scalars, the sum of u16 advances fits in u64.
    if (text.len > maxInt(u32)) return error.TextTooLong;
    const count = unicode.utf8CountCodepoints(text) catch return error.InvalidUtf8;
    if (count > scratch.len) return error.OutputTooSmall;

    // Counting validated every sequence, including the last one.
    var it = unicode.Utf8View.initUnchecked(text).iterator();
    var total: u64 = 0;
    for (scratch[0..count]) |*glyph| {
        const cluster: u32 = @intCast(it.i);
        const id = try font.glyphIndex(it.nextCodepoint().?);
        const advance = try font.advance(id);
        glyph.* = .{ .id = id, .cluster = cluster, .x_advance = advance };
        total += advance;
    }
    return .{ .glyphs = scratch[0..count], .x_advance = total };
}

const Fixture = struct {
    pub fn glyphIndex(_: Fixture, scalar: u21) !u16 {
        return switch (scalar) {
            'A' => 7,
            'é' => 3,
            '€' => 42,
            '𝄞' => 500,
            '?' => error.BadCmap,
            '!' => 9,
            else => 0,
        };
    }

    pub fn advance(_: Fixture, glyph: u16) !u16 {
        return switch (glyph) {
            0 => 250,
            7 => 600,
            3 => 450,
            42 => 0,
            500 => 65535,
            else => error.BadMetrics,
        };
    }
};

test "nominal glyphs retain UTF-8 offsets, zero advances and missing glyphs" {
    var scratch: [5]Glyph = undefined;
    const run = try shapeSimple(Fixture{}, "Aé€𝄞x", &scratch);
    try testing.expectEqualSlices(Glyph, &.{
        .{ .id = 7, .cluster = 0, .x_advance = 600 },
        .{ .id = 3, .cluster = 1, .x_advance = 450 },
        .{ .id = 42, .cluster = 3, .x_advance = 0 },
        .{ .id = 500, .cluster = 6, .x_advance = 65535 },
        .{ .id = 0, .cluster = 10, .x_advance = 250 },
    }, run.glyphs);
    try testing.expectEqual(66835, run.x_advance);
}

test "empty run requires no storage" {
    const run = try shapeSimple(Fixture{}, "", &.{});
    try testing.expectEqual(0, run.glyphs.len);
    try testing.expectEqual(0, run.x_advance);
}

test "validate text and capacity before writing glyphs" {
    const sentinel: Glyph = .{ .id = 8, .cluster = 12, .x_advance = 101 };
    var scratch = [_]Glyph{sentinel};
    for ([_][]const u8{ "A\x80", "A\xc0\x80", "A\xed\xa0\x80", "A\xf0\x90" }) |bad| {
        try testing.expectError(error.InvalidUtf8, shapeSimple(Fixture{}, bad, &scratch));
        try testing.expectEqual(sentinel, scratch[0]);
    }
    try testing.expectError(error.OutputTooSmall, shapeSimple(Fixture{}, "Aé", &scratch));
    try testing.expectEqual(sentinel, scratch[0]);
}

test "font errors propagate and scratch can be reused for a shorter run" {
    var scratch: [2]Glyph = undefined;
    try testing.expectError(error.BadCmap, shapeSimple(Fixture{}, "A?", &scratch));
    try testing.expectError(error.BadMetrics, shapeSimple(Fixture{}, "A!", &scratch));
    const run = try shapeSimple(Fixture{}, "é", &scratch);
    try testing.expectEqual(1, run.glyphs.len);
    try testing.expectEqual(3, run.glyphs[0].id);
    try testing.expectEqual(450, run.x_advance);
}
