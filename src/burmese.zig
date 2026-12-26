//! Orders the glyphs of Burmese syllables. Follows HarfBuzz, which records what
//! Uniscribe did.

const Buffer = @import("buffer.zig").Buffer;
const indic = @import("indic.zig");
const Feature = @import("layout.zig").Feature;
const Place = @import("syllable.zig").Place;

pub const last_stage = 7;

pub const features = blk: {
    var list: []const Feature = &.{
        .{ .tag = "locl".*, .stage = 2, .past = indic.per_syllable },
        .{ .tag = "ccmp".*, .stage = 2, .past = indic.per_syllable },
    };
    for ([_]*const [4]u8{ "rphf", "pref", "blwf", "pstf" }, 3..) |tag, stage| {
        list = list ++ .{Feature{
            .tag = tag.*,
            .stage = stage,
            .past = .{ .joiner = false, .syllable = false },
        }};
    }
    for ([_]*const [4]u8{ "pres", "abvs", "blws", "psts" }) |tag| {
        list = list ++ .{Feature{
            .tag = tag.*,
            .stage = last_stage,
            .past = .{ .joiner = false },
        }};
    }
    break :blk list[0..list.len].*;
};

/// Put the signs around the first letter in the order that fonts expect.
pub fn reorder(run: *Buffer, start: usize, end: usize) void {
    const glyphs = run.items[start..end];
    // A small nga above the letter comes first in the text.
    const kinzi = glyphs.len >= 3 and glyphs[0].category == .ra and
        glyphs[1].category == .asat and glyphs[2].category == .virama;
    const first: usize = if (kinzi) 3 else 0;
    const base = for (glyphs[first..], first..) |*glyph, i| {
        if (indic.isLetter(glyph)) break i;
    } else first;
    var place: Place = .after_main;
    for (glyphs, 0..) |*glyph, i| {
        if (i < first) {
            glyph.place = .after_main;
            continue;
        }
        if (i <= base) {
            glyph.place = if (i < base) .pre_base else .base;
            continue;
        }
        glyph.place = switch (glyph.category) {
            .medial_ra => .pre_base,
            .vowel_before => .pre_matra,
            .selector => glyphs[i - 1].place,
            .vowel_below => below: {
                if (place == .after_main) place = .below;
                break :below place;
            },
            .accent => if (place == .below) .before_sub else place,
            else => after: {
                if (place == .below) place = .after_sub;
                break :after place;
            },
        };
    }
    for (1..glyphs.len) |i| {
        var to = i;
        while (to > 0 and @backingInt(glyphs[to - 1].place) > @backingInt(glyphs[i].place)) to -= 1;
        if (to == i) continue;
        run.merge(start + to, start + i + 1);
        indic.move(glyphs, i, to);
    }
    indic.flipMatras(glyphs);
}
