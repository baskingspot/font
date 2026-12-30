//! Borrowed OpenType ItemVariationStores. Compute region weights once per
//! instance, then decode only the rows selected by HVAR, MVAR and GPOS.

const std = @import("std");
const testing = std.testing;

const layout = @import("layout.zig");
const read = layout.read;

fn child(bytes: []const u8, field: usize, minimum: usize) ![]const u8 {
    const offset = try read(u32, bytes, field);
    if (offset < minimum or offset >= bytes.len) return error.InvalidFont;
    return bytes[offset..];
}

// Resolve the first regions once. Few fonts have more, and those can
// compute the rest on demand instead of growing every store.
const cached_max = 128;
// Axes in all regions of one store. Google Sans Flex uses 218 regions of 6.
const work_max = 1 << 14;
const axes_max = 64;

pub const Store = struct {
    bytes: []const u8,
    count: usize,
    regions: usize,
    weights: [cached_max]f32 = undefined,
    coords: [axes_max]i16 = undefined,
    axes: usize,

    pub fn gdef(table: []const u8, coords: []const i16) !?Store {
        if (try read(u32, table, 0) != 0x10003) return null;
        if (try read(u32, table, 14) == 0) return null;
        const store = try init(try child(table, 14, 18), coords);
        return store;
    }

    pub fn init(bytes: []const u8, coords: []const i16) !Store {
        if (try read(u16, bytes, 0) != 1) return error.UnsupportedLayout;
        const count: usize = try read(u16, bytes, 6);
        const list = try child(bytes, 2, 8 + count * 4);
        if (try read(u16, list, 0) != coords.len) return error.InvalidFont;
        const regions = try read(u16, list, 2);
        if (regions * coords.len > work_max or coords.len > axes_max) return error.LayoutTooComplex;
        var store: Store = .{
            .bytes = bytes,
            .count = count,
            .regions = regions,
            .axes = coords.len,
        };
        @memcpy(store.coords[0..coords.len], coords);
        // Validate every region now, including those left for later.
        for (0..regions) |i| {
            const weight = try store.resolve(list, i);
            if (i < cached_max) store.weights[i] = weight;
        }
        return store;
    }

    fn resolve(self: *const Store, list: []const u8, region: usize) !f32 {
        var weight: f32 = 1;
        var cursor = 4 + region * self.axes * 6;
        for (self.coords[0..self.axes]) |coord| {
            const start = try read(i16, list, cursor);
            const peak = try read(i16, list, cursor + 2);
            const end = try read(i16, list, cursor + 4);
            cursor += 6;
            if (start > peak or peak > end or start < -16384 or end > 16384)
                return error.InvalidFont;
            if (peak == 0) continue;
            if (start < 0 and end > 0) return error.InvalidFont;
            if (coord == peak) continue;
            if (coord <= start or coord >= end) {
                weight = 0;
                continue;
            }
            const distance: f32 = @floatFromInt(if (coord < peak) coord - start else end - coord);
            const span: f32 = @floatFromInt(if (coord < peak) peak - start else end - peak);
            weight *= distance / span;
        }
        return weight;
    }

    /// Layout and metrics. Positioning accumulates 16-bit deltas only.
    pub fn delta(self: *const Store, index: u32) !f32 {
        return self.sum(index, .short);
    }

    /// COLR also varies 16.16 values, which need 32-bit deltas.
    pub fn wideDelta(self: *const Store, index: u32) !f32 {
        return self.sum(index, .wide);
    }

    fn sum(self: *const Store, index: u32, width: enum { short, wide }) !f32 {
        if (index == 0xffffffff) return 0;
        const outer: usize = index >> 16;
        const inner: usize = index & 0xffff;
        if (outer >= self.count) return error.InvalidFont;
        const data = try child(self.bytes, 8 + 4 * outer, 8 + 4 * self.count);
        const rows = try read(u16, data, 0);
        const format = try read(u16, data, 2);
        const words: usize = format & 0x7fff;
        const columns: usize = try read(u16, data, 4);
        const long = format & 0x8000 != 0;
        if (long and width == .short) return error.UnsupportedLayout;
        // A row names each region at most once, which also bounds its cost.
        if (inner >= rows or words > columns or columns > self.regions) return error.InvalidFont;
        // Words are twice as wide as the rest: 2 and 1 bytes, or 4 and 2.
        const small: usize = if (long) 2 else 1;
        const stride = (words + columns) * small;
        const start = 6 + 2 * columns;
        if (start + stride * rows > data.len) return error.InvalidFont;
        var cursor = start + stride * inner;
        var total: f32 = 0;
        for (0..columns) |i| {
            const region = try read(u16, data, 6 + 2 * i);
            if (region >= self.regions) return error.InvalidFont;
            const size = if (i < words) 2 * small else small;
            const value: i32 = switch (size) {
                1 => @as(i8, @bitCast(data[cursor])),
                2 => try read(i16, data, cursor),
                else => try read(i32, data, cursor),
            };
            cursor += size;
            if (value == 0) continue;
            const weight = if (region < cached_max)
                self.weights[region]
            else
                try self.resolve(try child(self.bytes, 2, 8 + self.count * 4), region);
            total += weight * @as(f32, @floatFromInt(value));
        }
        return total;
    }
};

/// Metric deltas in fractional font units, including at implicit defaults.
pub const Mvar = struct {
    ascender: f32,
    descender: f32,
    line_gap: f32,
    underline_position: f32,
    underline_thickness: f32,
    strikeout_position: f32,
    strikeout_thickness: f32,
    x_height: f32,
    cap_height: f32,
    subscript_x: f32,
    subscript_y: f32,
    superscript_x: f32,
    superscript_y: f32,

    pub const zero: Mvar = .{
        .ascender = 0,
        .descender = 0,
        .line_gap = 0,
        .underline_position = 0,
        .underline_thickness = 0,
        .strikeout_position = 0,
        .strikeout_thickness = 0,
        .x_height = 0,
        .cap_height = 0,
        .subscript_x = 0,
        .subscript_y = 0,
        .superscript_x = 0,
        .superscript_y = 0,
    };

    /// Resolve the first three only, so that damage to the others can't matter.
    pub fn init(bytes: []const u8, coords: []const i16) !Mvar {
        return select(bytes, coords, .line);
    }

    pub fn initAll(bytes: []const u8, coords: []const i16) !Mvar {
        return select(bytes, coords, .all);
    }

    fn select(bytes: []const u8, coords: []const i16, scope: enum { line, all }) !Mvar {
        if (try read(u32, bytes, 0) != 0x10000) return error.UnsupportedLayout;
        if (try read(u16, bytes, 4) != 0) return error.InvalidFont;
        const stride: usize = try read(u16, bytes, 6);
        const count: usize = try read(u16, bytes, 8);
        const offset = try read(u16, bytes, 10);
        if (count > 256) return error.LayoutTooComplex;
        const end = 12 + stride * count;
        if (stride < 8 or end > bytes.len) return error.InvalidFont;
        if (count == 0) return .zero;
        if (offset < end or offset >= bytes.len) return error.InvalidFont;

        // Many fonts vary only unrelated metrics. Don't evaluate their stores.
        var store: ?Store = null;
        var result: Mvar = .zero;
        var previous: u32 = 0;
        for (0..count) |i| {
            const record = bytes[12 + i * stride ..];
            const tag = try read(u32, record, 0);
            if (tag <= previous) return error.InvalidFont;
            previous = tag;
            const metric = switch (tag) {
                number("hasc") => &result.ascender,
                number("hdsc") => &result.descender,
                number("hlgp") => &result.line_gap,
                else => if (scope == .line) continue else switch (tag) {
                    number("undo") => &result.underline_position,
                    number("unds") => &result.underline_thickness,
                    number("stro") => &result.strikeout_position,
                    number("strs") => &result.strikeout_thickness,
                    number("xhgt") => &result.x_height,
                    number("cpht") => &result.cap_height,
                    number("sbxo") => &result.subscript_x,
                    number("sbyo") => &result.subscript_y,
                    number("spxo") => &result.superscript_x,
                    number("spyo") => &result.superscript_y,
                    else => continue,
                },
            };
            if (store == null) store = try .init(bytes[offset..], coords);
            const change = try store.?.delta(try read(u32, record, 4));
            // Like anchors in gpos.zig, so that a scaled metric fits an i32.
            if (@abs(change) > 32000) return error.UnsupportedLayout;
            metric.* = change;
        }
        return result;
    }

    fn number(comptime tag: *const [4]u8) u32 {
        return comptime std.mem.readInt(u32, tag, .big);
    }
};

/// DeltaSetIndexMap: packed outer and inner indices into a store.
pub const IndexMap = struct {
    entries: []const u8,
    width: usize,
    shift: u5,

    pub fn init(map: []const u8) !IndexMap {
        const format = try read(u16, map, 0);
        if (format & 0xfec0 != 0) return error.UnsupportedLayout;
        const wide = format & 0x100 != 0;
        const header: usize = if (wide) 6 else 4;
        const count: usize = if (wide) try read(u32, map, 2) else try read(u16, map, 2);
        const width: usize = 1 + ((format >> 4) & 3);
        const shift: u5 = @intCast(1 + (format & 15));
        if (shift > width * 8 or count == 0 or count > (map.len - header) / width)
            return error.InvalidFont;
        return .{ .entries = map[header..][0 .. count * width], .width = width, .shift = shift };
    }

    pub fn lookup(self: *const IndexMap, index: usize) !u32 {
        // The last mapping repeats for every index past the end.
        const count = self.entries.len / self.width;
        var bits: u32 = 0;
        for (self.entries[@min(
            index,
            count - 1,
        ) * self.width ..][0..self.width]) |byte| bits = bits << 8 | byte;
        const outer = bits >> self.shift;
        if (outer > 0xffff) return error.InvalidFont;
        return outer << 16 | (bits & ((@as(u32, 1) << self.shift) - 1));
    }
};

pub const Hvar = struct {
    store: Store,
    map: ?IndexMap,

    pub fn init(bytes: []const u8, coords: []const i16) !Hvar {
        if (try read(u32, bytes, 0) != 0x10000) return error.UnsupportedLayout;
        return .{
            .store = try .init(try child(bytes, 4, 20), coords),
            .map = if (try read(u32, bytes, 8) == 0) null else try .init(try child(bytes, 8, 20)),
        };
    }

    pub fn advance(self: *const Hvar, glyph: u16, nominal: u16) !u16 {
        const index = if (self.map) |map| try map.lookup(glyph) else glyph;
        const change: i32 = @intFromFloat(@floor(try self.store.delta(index) + 0.5));
        return std.math.cast(u16, @as(i32, nominal) + change) orelse error.UnsupportedLayout;
    }
};

test "MVAR selects horizontal rows by tag, skips extensions and preserves fractions" {
    // Padded records, two data offsets aliasing the same three rows.
    const fields = [_]u16{ 1, 0, 0, 10, 4, 52 } ++
        [_]u16{ 0x6861, 0x7363, 1, 2, 0 } ++ // hasc
        [_]u16{ 0x6864, 0x7363, 0, 0, 0 } ++ // hdsc
        [_]u16{ 0x686c, 0x6770, 0, 1, 0 } ++ // hlgp
        [_]u16{ 0x7868, 0x6774, 0, 2, 0 } ++ // xhgt
        [_]u16{ 1, 0, 16, 2, 0, 26, 0, 26, 1, 1, 0, 16384, 16384 } ++
        [_]u16{ 3, 1, 1, 0, 0xfffb, 3, 201 };
    var bytes: [fields.len * 2]u8 = undefined;
    for (fields, 0..) |value, i| std.mem.writeInt(u16, bytes[2 * i ..][0..2], value, .big);
    const coords = &[_]i16{8192};
    for (0..bytes.len) |n| try testing.expectError(
        error.InvalidFont,
        Mvar.init(bytes[0..n], coords),
    );
    try testing.expectEqual(Mvar.zero, try Mvar.init(&bytes, &.{0}));
    var expected: Mvar = .zero;
    expected.ascender = 100.5;
    expected.descender = -2.5;
    expected.line_gap = 1.5;
    try testing.expectEqual(expected, try Mvar.init(&bytes, coords));
    try testing.expectError(error.InvalidFont, Mvar.init(&bytes, &.{}));
    for ([_]usize{ 7, 11, 17, 19, 23 }, [_]u8{ 7, 51, 2, 3, 'a' }) |field, value| {
        const original = bytes[field];
        bytes[field] = value;
        try testing.expectError(error.InvalidFont, Mvar.init(&bytes, coords));
        bytes[field] = original;
    }
    bytes[70] = 0x40; // One more region than the work limit allows.
    try testing.expectError(error.LayoutTooComplex, Mvar.init(&bytes, coords));
    bytes[70] = 0;
    bytes[8] = 1;
    try testing.expectError(error.LayoutTooComplex, Mvar.init(&bytes, coords));
}

test "MVAR changes stay within the scaled metric range" {
    var fields = [_]u16{
        1,      0,      0,     8,  1, 20,
        0x6861, 0x7363, 0,     0,  1, 0,
        12,     1,      0,     22, 1, 1,
        0,      16384,  16384, 1,  1, 1,
        0,      32000,
    };
    var bytes: [fields.len * 2]u8 = undefined;
    for (fields, 0..) |value, i| std.mem.writeInt(u16, bytes[2 * i ..][0..2], value, .big);
    const coords = &[_]i16{16384};
    const line: Mvar = try .init(&bytes, coords);
    try testing.expectEqual(@as(f32, 32000), line.ascender);
    const all: Mvar = try .initAll(&bytes, coords);
    try testing.expectEqual(@as(f32, 32000), all.ascender);

    fields[fields.len - 1] = 32001;
    for (fields, 0..) |value, i| std.mem.writeInt(u16, bytes[2 * i ..][0..2], value, .big);
    try testing.expectError(error.UnsupportedLayout, Mvar.init(&bytes, coords));
    try testing.expectError(error.UnsupportedLayout, Mvar.initAll(&bytes, coords));

    fields[fields.len - 1] = @bitCast(@as(i16, -32001));
    for (fields, 0..) |value, i| std.mem.writeInt(u16, bytes[2 * i ..][0..2], value, .big);
    try testing.expectError(error.UnsupportedLayout, Mvar.init(&bytes, coords));
    try testing.expectError(error.UnsupportedLayout, Mvar.initAll(&bytes, coords));

    // A non-line metric is only read by initAll, which bounds it too.
    fields[fields.len - 1] = 32001;
    fields[6] = 0x7868;
    fields[7] = 0x6774; // xhgt
    for (fields, 0..) |value, i| std.mem.writeInt(u16, bytes[2 * i ..][0..2], value, .big);
    try testing.expectEqual(Mvar.zero, try Mvar.init(&bytes, coords));
    try testing.expectError(error.UnsupportedLayout, Mvar.initAll(&bytes, coords));
    fields[fields.len - 1] = 32000;
    for (fields, 0..) |value, i| std.mem.writeInt(u16, bytes[2 * i ..][0..2], value, .big);
    try testing.expectEqual(@as(f32, 32000), (try Mvar.initAll(&bytes, coords)).x_height);
}

test "HVAR maps outer and inner indices, repeats the last entry and bounds selected rows" {
    // Both data offsets alias one block, with a signed word and byte per row.
    const fields = [_]u16{ 1, 0, 0, 20, 0, 68, 0, 0, 0, 0 } ++
        [_]u16{ 1, 0, 16, 2, 0, 32, 0, 32, 1, 2, 0, 16384, 16384, 0, 8192, 16384 } ++
        [_]u16{ 2, 1, 2, 0, 1, 100, 0xfeff, 0x3806, 0x100, 0, 2, 0x0003 };
    var bytes: [fields.len * 2]u8 = undefined;
    for (fields, 0..) |value, i| std.mem.writeInt(u16, bytes[2 * i ..][0..2], value, .big);
    const coords = &[_]i16{8192};
    for (0..bytes.len) |n| try testing.expectError(
        error.InvalidFont,
        Hvar.init(bytes[0..n], coords),
    );
    const mapped: Hvar = try .init(&bytes, coords);
    try testing.expectEqual(548, try mapped.advance(0, 500));
    try testing.expectEqual(406, try mapped.advance(65535, 500));
    try testing.expectError(error.UnsupportedLayout, mapped.advance(1, 0));
    bytes[11] = 0;
    const direct: Hvar = try .init(bytes[0..68], &.{12288});
    try testing.expectEqual(353, try direct.advance(1, 500));
    try testing.expectError(error.InvalidFont, direct.advance(2, 500));
    const short: Hvar = try .init(bytes[0..67], coords);
    try testing.expectError(error.InvalidFont, short.advance(1, 500));
    bytes[54] = 0x80;
    const long: Hvar = try .init(&bytes, coords);
    try testing.expectError(error.UnsupportedLayout, long.advance(1, 500));
}

test "regions past the cache keep their own weights" {
    const regions = 200;
    var fields: [10 + 3 * regions + 6]u16 = undefined;
    // One axis. Offsets lead to the region list, then to one data block.
    @memcpy(fields[0..8], &[_]u16{ 1, 0, 12, 1, 0, 16 + 6 * regions, 1, regions });
    for (0..regions) |i| fields[8 + 3 * i ..][0..3].* = .{ 0, 16384, 16384 };
    fields[8 + 3 * 150 + 1] = 8192;
    // The row moves by 10 in a cached region, 20 in 150 and 40 in 199.
    @memcpy(fields[8 + 3 * regions ..][0..8], &[_]u16{ 1, 0, 3, 127, 150, 199, 0x0a14, 0x2800 });
    var bytes: [fields.len * 2]u8 = undefined;
    for (fields, 0..) |value, i| std.mem.writeInt(u16, bytes[2 * i ..][0..2], value, .big);
    const store: Store = try .init(&bytes, &.{8192});
    try testing.expectEqual(45, try store.delta(0));
}
