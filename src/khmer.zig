//! Orders the glyphs of Khmer syllables. Follows HarfBuzz, which records what
//! Uniscribe did.

const std = @import("std");

const Buffer = @import("buffer.zig").Buffer;
const Glyph = @import("buffer.zig").Glyph;
const indic = @import("indic.zig");
const Mask = indic.Mask;
const Feature = @import("layout.zig").Feature;

pub const last_stage = 3;

// The basic forms run together, in the order of the font's lookups.
pub const features = [_]Feature{
    .{ .tag = "locl".*, .stage = 2, .past = indic.per_syllable },
    .{ .tag = "ccmp".*, .stage = 2, .past = indic.per_syllable },
    .{ .tag = "pref".*, .stage = 2, .mask = Mask.pref, .past = indic.manual },
    .{ .tag = "blwf".*, .stage = 2, .mask = Mask.blwf, .past = indic.manual },
    .{ .tag = "abvf".*, .stage = 2, .mask = Mask.abvf, .past = indic.manual },
    .{ .tag = "pstf".*, .stage = 2, .mask = Mask.pstf, .past = indic.manual },
    .{ .tag = "cfar".*, .stage = 2, .mask = Mask.cfar, .past = indic.manual },
    .{ .tag = "pres".*, .stage = last_stage, .past = .{ .nonjoiner = false, .joiner = false } },
    .{ .tag = "abvs".*, .stage = last_stage, .past = .{ .nonjoiner = false, .joiner = false } },
    .{ .tag = "blws".*, .stage = last_stage, .past = .{ .nonjoiner = false, .joiner = false } },
    .{ .tag = "psts".*, .stage = last_stage, .past = .{ .nonjoiner = false, .joiner = false } },
};

/// Move the signs that stand on the left of their letter in front of it.
pub fn reorder(run: *Buffer, start: usize, end: usize) void {
    const glyphs = run.items[start..end];
    for (glyphs[1..]) |*glyph| glyph.mask |= Mask.blwf | Mask.abvf | Mask.pstf;
    var below: usize = 0;
    for (1..glyphs.len) |i| {
        if (glyphs[i].category == .virama and below < 2 and i + 1 < glyphs.len) {
            below += 1;
            if (glyphs[i + 1].category != .ra) continue;
            // A ra below another letter wraps around its left side.
            for (glyphs[i..][0..2]) |*glyph| glyph.mask |= Mask.pref;
            run.merge(start, start + i + 2);
            std.mem.rotate(Glyph, glyphs[0 .. i + 2], i);
            // Tells the font that later letters below come after a ra.
            for (glyphs[i + 2 ..]) |*glyph| glyph.mask |= Mask.cfar;
            below = 2;
        } else if (glyphs[i].category == .vowel_before) {
            run.merge(start, start + i + 1);
            indic.move(glyphs, i, 0);
        }
    }
}
