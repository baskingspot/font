//! Applies the pairs of an old kern table, for fonts whose GPOS has no kerning.

const std = @import("std");
const testing = std.testing;

const Glyph = @import("buffer.zig").Glyph;
const gpos = @import("gpos.zig");
const layout = @import("layout.zig");
const read = layout.read;

/// Each one costs a pass over the run.
const subtable_max = 64;

/// Move every pair of neighbors closer or apart. The table names pairs in
/// visual order. Discard the positions on any error.
pub fn apply(
    bytes: []const u8,
    glyphs: []const Glyph,
    positions: []gpos.Position,
    factor: f32,
    direction: gpos.Direction,
) layout.Error!void {
    const count = try read(u16, bytes, 2);
    if (try read(u16, bytes, 0) != 0 or count > subtable_max) return error.UnsupportedLayout;
    var table = bytes[4..];
    for (0..count) |i| {
        const last = i + 1 == count;
        // Its 16-bit length wraps in fonts with more than 10,920 pairs, so
        // the count decides where the last subtable ends.
        const length = if (last) table.len else try read(u16, table, 2);
        const size = 14 + 6 * @as(usize, try read(u16, table, 6));
        if (size > length or length > table.len) return error.InvalidFont;
        const coverage: Coverage = @bitCast(try read(u16, table, 4));
        if (coverage.horizontal) {
            if (coverage.format != 0 or coverage.cross_stream) return error.UnsupportedLayout;
            try pairs(
                std.mem.bytesAsSlice([6]u8, table[14..size]),
                glyphs,
                positions,
                factor,
                direction,
            );
        }
        table = table[length..];
    }
}

const Coverage = packed struct(u16) {
    horizontal: bool,
    minimum: bool,
    cross_stream: bool,
    replaces: bool,
    reserved: u4,
    format: u8,
};

fn pairs(
    records: []const [6]u8,
    glyphs: []const Glyph,
    positions: []gpos.Position,
    factor: f32,
    direction: gpos.Direction,
) layout.Error!void {
    var before: ?usize = null;
    for (0..glyphs.len) |i| {
        const at = if (direction == .rtl) glyphs.len - 1 - i else i;
        // Like HarfBuzz, look past marks and hidden characters, but let even
        // one of those start the first pair.
        const left = before orelse {
            before = at;
            continue;
        };
        if (glyphs[at].props.mark or glyphs[at].kind.hidden()) continue;
        before = at;
        const units = find(records, glyphs[left].id, glyphs[at].id);
        if (units == 0) continue;
        // HarfBuzz splits it between the two glyphs.
        const value = gpos.scaled(units, factor);
        const half = value >> 1;
        positions[left].x_advance = try gpos.sum(positions[left].x_advance, half);
        positions[at].x_advance = try gpos.sum(positions[at].x_advance, value - half);
        positions[at].x_offset = try gpos.sum(positions[at].x_offset, value - half);
    }
}

fn find(records: []const [6]u8, left: u16, right: u16) i16 {
    const key = @as(u32, left) << 16 | right;
    const at = std.sort.binarySearch([6]u8, records, key, compare) orelse return 0;
    return std.mem.readInt(i16, records[at][4..6], .big);
}

fn compare(key: u32, record: [6]u8) std.math.Order {
    return std.math.order(key, std.mem.readInt(u32, record[0..4], .big));
}

fn expect(
    words: []const u8,
    ids: []const u16,
    direction: gpos.Direction,
    expected: []const [2]i32,
) !void {
    var glyphs: [4]Glyph = undefined;
    var positions: [4]gpos.Position = undefined;
    for (glyphs[0..ids.len], positions[0..ids.len], ids) |*glyph, *position, id| {
        glyph.* = .{ .id = id, .cluster = 0, .props = .{ .mark = id == 9 } };
        position.* = .{ .x_advance = 100 };
    }
    try apply(words, glyphs[0..ids.len], positions[0..ids.len], 1, direction);
    for (expected, positions[0..ids.len]) |want, position| {
        try testing.expectEqual(want, [2]i32{ position.x_advance, position.x_offset });
    }
}

test "pairs split their value, look past marks and read in visual order" {
    // 5 6 by -11, 6 7 by 4 and 9 7 by 2. The third subtable adds 20 to 5 6,
    // and the second is vertical.
    const first = [_]u16{ 0, 32, 1, 3, 0, 0, 0, 5, 6, 0xfff5, 6, 7, 4, 9, 7, 2 };
    const vertical = [_]u16{ 0, 20, 0, 1, 0, 0, 0, 5, 6, 1000 };
    // A length that wrapped, as in fonts with more pairs than it can count.
    const second = [_]u16{ 0, 7, 1, 1, 0, 0, 0, 5, 6, 20 };
    const table = comptime layout.testWords(&([_]u16{ 0, 3 } ++ first ++ vertical ++ second));
    try expect(
        table,
        &.{ 5, 9, 6, 7 },
        .ltr,
        &.{ .{ 104, 0 }, .{ 100, 0 }, .{ 107, 5 }, .{ 102, 2 } },
    );
    try expect(table, &.{ 6, 5 }, .rtl, &.{ .{ 105, 5 }, .{ 104, 0 } });
    try expect(table, &.{ 6, 5 }, .ltr, &.{ .{ 100, 0 }, .{ 100, 0 } });
    // Mark 9 pairs only at the start of a run.
    try expect(table, &.{ 9, 7 }, .ltr, &.{ .{ 101, 0 }, .{ 101, 1 } });
    try expect(table, &.{ 5, 9, 7 }, .ltr, &.{ .{ 100, 0 }, .{ 100, 0 }, .{ 100, 0 } });
    for (0..table.len) |len| {
        try testing.expectError(error.InvalidFont, expect(table[0..len], &.{ 5, 6 }, .ltr, &.{}));
    }
}
