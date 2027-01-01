//! Apple's sbix strikes, as in Apple Color Emoji. PNG images at several sizes
//! for the same glyphs. A glyph without an image has no color here.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const color = @import("color.zig");
const ot = @import("opentype.zig");
const Error = ot.Error;
const range = ot.range;
const read = ot.read;
const png = @import("png.zig");

// Apple stops at 160.
const ppem_max = 1024;
const strikes_max = 64;
// Apple's duplicates are one step.
const duplicates_max = 8;

pub const Strikes = struct {
    table: []const u8,
    count: usize,
    glyph_count: u16,
    /// Images sit relative to the outline when a font has both.
    outlines: ?ot.Font,

    /// Borrows immutable font bytes, using the same collection index as shaping.
    pub fn init(bytes: []const u8, face_index: u32) Error!Strikes {
        const index: u16 = @truncate(face_index);
        const directory = ot.faceDirectory(bytes, index, .truetype) catch |err| try switch (err) {
            error.UnsupportedCff => ot.faceDirectory(bytes, index, .cff),
            error.UnsupportedCff2 => ot.faceDirectory(bytes, index, .cff2),
            else => err,
        };
        const table = try ot.find(bytes, directory, "sbix");
        const count = try read(u32, table, 4);
        if (count == 0) return error.InvalidFont;
        if (count > strikes_max) return error.UnsupportedFont;
        const glyphs = try read(u16, try ot.find(bytes, directory, "maxp"), 4);
        const result: Strikes = .{
            .table = table,
            .count = count,
            .glyph_count = glyphs,
            .outlines = ot.Font.initIndex(bytes, index) catch null,
        };
        for (0..count) |i| {
            const strike = try result.at(i);
            if (strike.ppem == 0) return error.InvalidFont;
            if (strike.ppem > ppem_max) return error.UnsupportedFont;
        }
        return result;
    }

    const Strike = struct { ppem: u16, bytes: []const u8 };

    fn at(self: *const Strikes, index: usize) Error!Strike {
        const offset = try read(u32, self.table, 8 + index * 4);
        if (offset > self.table.len) return error.InvalidFont;
        const bytes = self.table[offset..];
        _ = try range(bytes, 4, (@as(usize, self.glyph_count) + 1) * 4);
        return .{ .ppem = try read(u16, bytes, 0), .bytes = bytes };
    }

    /// An image, still encoded, and the size it was drawn for.
    pub const Picked = struct { glyph: u16, ppem: u16, record: []const u8 };

    /// The smallest strike with this glyph that is at least ppem, else the largest.
    pub fn pick(self: *const Strikes, glyph: u16, ppem: u16) Error!Picked {
        if (glyph >= self.glyph_count) return error.InvalidGlyph;
        var best: ?Picked = null;
        for (0..self.count) |i| {
            const strike = try self.at(i);
            if (best) |b| {
                // Strikes come in any order.
                const better = if (strike.ppem < ppem)
                    strike.ppem > b.ppem
                else
                    b.ppem < ppem or strike.ppem < b.ppem;
                if (!better) continue;
            }
            const record = try find(strike, glyph, self.glyph_count) orelse continue;
            best = .{ .glyph = glyph, .ppem = strike.ppem, .record = record };
        }
        return best orelse error.InvalidGlyph;
    }

    /// Buffers work like color.Strike.render.
    pub fn render(
        self: *const Strikes,
        picked: Picked,
        scratch: *png.Scratch,
        out: []u8,
    ) Error!color.Bitmap {
        const record = picked.record;
        if (!mem.eql(u8, record[4..8], "png ")) return error.UnsupportedFont;
        const image = try png.decode(record[8..], scratch, out);
        const shift = try self.shifted(picked.glyph, picked.ppem);
        return .{
            .pixels = image.pixels,
            .width = image.width,
            .height = image.height,
            .stride = @as(usize, image.width) * 4,
            .left = try read(i16, record, 0) + shift[0],
            .top = try read(i16, record, 2) + shift[1] + image.height,
        };
    }

    // Images start at the corner of a simple outline, not at the pen.
    fn shifted(self: *const Strikes, glyph: u16, ppem: u16) Error![2]i32 {
        const font = if (self.outlines) |*font| font else return .{ 0, 0 };
        const data = try font.glyphData(glyph);
        if (data.len == 0 or try read(i16, data, 0) <= 0) return .{ 0, 0 };
        const units: i32 = font.units_per_em;
        const left = @as(i32, try font.rawBearing(glyph)) * ppem;
        const bottom = @as(i32, try read(i16, data, 4)) * ppem;
        return .{
            @divFloor(left + @divFloor(units, 2), units),
            @divFloor(bottom + @divFloor(units, 2), units),
        };
    }
};

fn find(strike: Strikes.Strike, glyph: u32, glyph_count: u16) Error!?[]const u8 {
    var current = glyph;
    for (0..duplicates_max) |_| {
        if (current >= glyph_count) return error.InvalidFont;
        const start = try read(u32, strike.bytes, 4 + current * 4);
        const end = try read(u32, strike.bytes, 8 + current * 4);
        if (start == end) return null;
        if (end < start) return error.InvalidFont;
        const record = try range(strike.bytes, start, end - start);
        if (record.len < 8) return error.InvalidFont;
        if (!mem.eql(u8, record[4..8], "dupe")) return record;
        current = try read(u16, record, 8);
    }
    return error.InvalidFont;
}

const TestStrike = struct { ppem: u16, records: [3][]const u8 };

fn build(storage: []u8, strikes: []const TestStrike) []u8 {
    const put = mem.writeInt;
    @memset(storage, 0);
    storage[1] = 1;
    storage[7] = @intCast(strikes.len);
    var end = 8 + 4 * strikes.len;
    for (strikes, 0..) |strike, i| {
        const bytes = storage[end..];
        put(u32, storage[8 + 4 * i ..][0..4], @intCast(end), .big);
        put(u16, bytes[0..2], strike.ppem, .big);
        var used: usize = 20;
        for (strike.records, 0..) |record, glyph| {
            put(u32, bytes[4 + 4 * glyph ..][0..4], @intCast(used), .big);
            @memcpy(bytes[used..][0..record.len], record);
            used += record.len;
        }
        put(u32, bytes[16..20], @intCast(used), .big);
        end += used;
    }
    return storage[0..end];
}

test "a glyph uses the nearest larger strike that has it and follows duplicates" {
    // One row of five pixels, then of two.
    const wide = "\x00\x05\xff\xfepng " ++
        "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x05\x00\x00\x00\x01\x02\x03\x00" ++
        "\x00\x00\x6b\x90\x8c\x60" ++
        "\x00\x00\x00\x0cPLTE\x01\x02\x03\x0a\x14\x1e\x28\x32\x3c\xff\x00\x00\x73\x52\x34\xae" ++
        "\x00\x00\x00\x0bIDAT\x78\xda\x63\x38\x76\x00\x00\x02\x4f\x01\x87\x67\x8d\xa7\x78" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    const narrow = "\x00\x01\x00\x03png " ++
        "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x02\x00\x00\x00\x01\x08\x04\x00" ++
        "\x00\x00\x5e\x2b\xb7\x01" ++
        "\x00\x00\x00\x0dIDAT\x78\xda\x63\x3e\xf1\x9f\x61\x0b\x00\x06\xe5\x02\x7f\xe3\x62\xfb" ++
        "\x82" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    const same = "\x00\x00\x00\x00dupe\x00\x01";
    const loop = "\x00\x00\x00\x00dupe\x00\x02";
    var storage: [1024]u8 = undefined;
    const table = build(&storage, &.{
        .{ .ppem = 16, .records = .{ narrow, narrow, "" } },
        .{ .ppem = 40, .records = .{ "", wide, same } },
        .{ .ppem = 24, .records = .{ "", narrow, loop } },
    });
    var strikes: Strikes = .{ .table = table, .count = 3, .glyph_count = 3, .outlines = null };
    var scratch: png.Scratch = undefined;
    var out: [64]u8 = undefined;
    // Glyph, requested size and strike.
    const cases = [_][3]u16{
        .{ 1, 10, 16 }, .{ 1, 17, 24 }, .{ 1, 25, 40 },
        .{ 1, 90, 40 }, .{ 0, 30, 16 }, .{ 2, 30, 40 },
    };
    for (cases) |case| {
        const picked = try strikes.pick(case[0], case[1]);
        try testing.expectEqual(case[2], picked.ppem);
        const image = try strikes.render(picked, &scratch, &out);
        try testing.expectEqual(@as(u16, if (case[2] == 40) 5 else 2), image.width);
    }
    try testing.expectError(error.InvalidFont, strikes.pick(2, 20));
    try testing.expectError(error.InvalidGlyph, strikes.pick(3, 20));

    const plain = try strikes.render(try strikes.pick(1, 40), &scratch, &out);
    try testing.expectEqual(5, plain.left);
    try testing.expectEqual(-2 + 1, plain.top);
    // Glyph 1 is an outline with a bearing of 3. Raise its bottom to 2.
    var bytes = ot.Fixture.make();
    strikes.outlines = try .init(&bytes);
    strikes.outlines.?.units_per_em = 80;
    const data = try strikes.outlines.?.glyphData(1);
    bytes[@intFromPtr(data.ptr) - @intFromPtr(&bytes) + 5] = 2;
    const moved = try strikes.render(try strikes.pick(1, 40), &scratch, &out);
    try testing.expectEqual(5 + 2, moved.left);
    try testing.expectEqual(-1 + 1, moved.top);
}

fn testFont(tags: []const *const [4]u8, tables: []const []const u8) ![]u8 {
    const plain = ot.Fixture.make();
    const count = mem.readInt(u16, plain[4..6], .big);
    const shift: u32 = @intCast(12 + 16 * (count + tables.len));
    var out: Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll(plain[0..4]);
    try w.writeInt(u16, @intCast(count + tables.len), .big);
    try w.writeAll(plain[6..12]);
    for (0..count) |i| {
        const record = plain[12 + 16 * i ..][0..16];
        try w.writeAll(record[0..8]);
        try w.writeInt(u32, shift + mem.readInt(u32, record[8..12], .big), .big);
        try w.writeAll(record[12..16]);
    }
    var start = shift + @as(u32, plain.len);
    for (tags, tables) |tag, table| {
        try w.writeAll(tag);
        try w.writeAll("\x00\x00\x00\x00");
        try w.writeInt(u32, start, .big);
        try w.writeInt(u32, @intCast(table.len), .big);
        start += @intCast(table.len);
    }
    try w.writeAll(&plain);
    for (tables) |table| try w.writeAll(table);
    return out.toOwnedSlice();
}

test "Strikes.init opens sbix from an sfnt and reports a missing table" {
    const record = "\x00\x00\x00\x00png \x00";
    var storage: [128]u8 = undefined;
    const table = build(&storage, &.{
        .{ .ppem = 16, .records = .{ record, record, record } },
    });
    const sbix_bytes: []const u8 = table;
    const tables = [_][]const u8{sbix_bytes};
    const bytes = try testFont(&.{"sbix"}, &tables);
    defer testing.allocator.free(bytes);
    const strikes: Strikes = try .init(bytes, 0);
    try testing.expectEqual(@as(usize, 1), strikes.count);
    try testing.expectEqual(@as(u16, 3), strikes.glyph_count);
    const picked = try strikes.pick(1, 10);
    try testing.expectEqual(@as(u16, 16), picked.ppem);
    try testing.expectEqual(@as(u16, 1), picked.glyph);

    const plain = ot.Fixture.make();
    try testing.expectError(error.MissingTable, Strikes.init(&plain, 0));
}
