//! Single horizontal CBLC strike, index format 1, CBDT format 17.
//! Bitmap-only faces need no glyf or loca. Fall back on any lookup or decode error.

const std = @import("std");
const testing = std.testing;

const ot = @import("opentype.zig");
const Error = ot.Error;
const range = ot.range;
const read = ot.read;
const png = @import("png.zig");

pub const pixels_max = png.pixels_max;
pub const Scratch = png.Scratch;
pub const side_max = png.side_max;

/// Native strike pixels, top down, premultiplied sRGB BGRA8. Scale bearings
/// and dimensions by requested ppem / strike ppem. Shaping owns pen advance.
pub const Bitmap = struct {
    pixels: []const u8,
    width: u16,
    height: u16,
    stride: usize,
    left: i32,
    top: i32,
};

pub const Strike = struct {
    ppem: u8,
    index: []const u8,
    count: usize,
    data: []const u8,

    /// Borrows immutable font bytes, using the same collection index as shaping.
    pub fn init(bytes: []const u8, face_index: u32) Error!Strike {
        if (face_index > 0xffff) return error.UnsupportedNamedInstance;
        const directory = try ot.faceDirectory(bytes, @intCast(face_index), .truetype);
        const locations = try ot.find(bytes, directory, "CBLC");
        const data = try ot.find(bytes, directory, "CBDT");
        const glyphs = try read(u16, try ot.find(bytes, directory, "maxp"), 4);
        return open(locations, data, glyphs);
    }

    fn open(locations: []const u8, data: []const u8, glyphs: u16) Error!Strike {
        if (try read(u32, locations, 0) != 0x30000 or try read(u32, data, 0) != 0x30000)
            return error.UnsupportedFont;
        if (try read(u32, locations, 4) != 1) return error.UnsupportedFont;
        const size = try range(locations, 8, 48);
        if (size[44] == 0 or size[44] != size[45] or size[46] != 32 or size[47] != 1)
            return error.UnsupportedFont;
        const start = try read(u32, size, 0);
        const count: usize = try read(u32, size, 8);
        if (start < 56 or count == 0 or count > glyphs) return error.InvalidFont;
        const index = try range(locations, start, try read(u32, size, 4));
        var next: usize = try read(u16, size, 40);
        for (0..count) |i| {
            const first = try read(u16, index, 8 * i);
            const last = try read(u16, index, 8 * i + 2);
            if (i == 0 and first != next) return error.InvalidFont;
            if (first < next or last < first or last >= glyphs) return error.InvalidFont;
            const offset = try read(u32, index, 8 * i + 4);
            if (offset < count * 8) return error.InvalidFont;
            next = @as(usize, last) + 1;
            const table = try range(index, offset, 8 + (next - first + 1) * 4);
            if (try read(u16, table, 0) != 1 or try read(u16, table, 2) != 17)
                return error.UnsupportedFont;
        }
        if (next - 1 != try read(u16, size, 42)) return error.InvalidFont;
        return .{ .ppem = size[44], .index = index, .count = count, .data = data };
    }

    /// Returns a view into out. Discard its contents on error. Neither buffer
    /// may overlap the other or the borrowed font bytes.
    pub fn render(self: *const Strike, glyph: u32, scratch: *Scratch, out: []u8) Error!Bitmap {
        for (0..self.count) |i| {
            const first = try read(u16, self.index, i * 8);
            if (glyph < first) break;
            if (glyph > try read(u16, self.index, i * 8 + 2)) continue;
            const offset = try read(u32, self.index, i * 8 + 4);
            const table = self.index[offset..];
            const base = try read(u32, table, 4);
            if (base < 4 or base > self.data.len) return error.InvalidFont;
            const slot = 8 + (glyph - first) * 4;
            const start = try read(u32, table, slot);
            const end = try read(u32, table, slot + 4);
            if (end == start) break;
            if (end < start) return error.InvalidFont;
            const record = try range(self.data[base..], start, end - start);
            const len = try read(u32, record, 5);
            if (len > 65536 or len != record.len - 9) return error.InvalidFont;
            const image = try png.decode(record[9..], scratch, out);
            if (image.width != record[1] or image.height != record[0]) return error.InvalidFont;
            return .{
                .pixels = image.pixels,
                .width = image.width,
                .height = image.height,
                .stride = @as(usize, image.width) * 4,
                .left = @as(i8, @bitCast(record[2])),
                .top = @as(i8, @bitCast(record[3])),
            };
        }
        return error.InvalidGlyph;
    }
};

// Bitmap-only sfnt. Glyph 5 has no data; glyph 6 is a three-pixel, 4-bit
// Sub-filtered row with a padding nibble and an implicit opaque palette entry.
const fixture = "000100000003002000010010" ++
    "43424c43000000000000004400000054" ++
    "43424454000000000000009800000074" ++
    "6d617870000000000000003c00000006" ++
    "0000500000070000" ++
    "0003000000000001000000380000001c0000000100000000" ++
    "000000000000000000000000000000000000000000000000" ++
    "000500066d6d200100050006000000080001001100000004000000000000000000000070" ++
    "000300000103fe040500000067" ++
    "89504e470d0a1a0a0000000d4948445200000003000000010403000000e9ce0987" ++
    "00000009504c5445ff05090121fe63584d768e85b10000000274524e5300809b2b4e18" ++
    "0000000b49444154789c6364940700002700222cf085a50000000049454e44ae426082";

test "select the bitmap by shaped ID and return native bearings and premultiplied BGRA" {
    var bytes: [fixture.len / 2]u8 = undefined;
    const strike: Strike = try .init(try std.fmt.hexToBytes(&bytes, fixture), 0);
    var scratch: Scratch = undefined;
    var out: [12]u8 = undefined;
    for ([_]u32{ 4, 5, 7, 0x10006 }) |id|
        try testing.expectError(error.InvalidGlyph, strike.render(id, &scratch, &out));
    try testing.expectError(error.BufferTooSmall, strike.render(6, &scratch, out[0..11]));
    const bitmap = try strike.render(6, &scratch, &out);
    try testing.expectEqual(109, strike.ppem);
    try testing.expectEqual(-2, bitmap.left);
    try testing.expectEqual(4, bitmap.top);
    try testing.expectEqual(12, bitmap.stride);
    try testing.expectEqualSlices(
        u8,
        &.{ 0, 0, 0, 0, 127, 17, 1, 128, 77, 88, 99, 255 },
        bitmap.pixels,
    );
}

test "unsupported strikes, bad extents and corrupted pixels leave fallback available" {
    var bytes: [fixture.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, fixture);
    try testing.expectError(error.InvalidFaceIndex, Strike.init(&bytes, 1));
    try testing.expectError(error.InvalidFont, Strike.init(bytes[0 .. bytes.len - 1], 0));
    bytes[75] = 2;
    try testing.expectError(error.UnsupportedFont, Strike.init(&bytes, 0));
    bytes[75] = 1;
    bytes[135] = 18;
    try testing.expectError(error.UnsupportedFont, Strike.init(&bytes, 0));
    bytes[135] = 17;
    var scratch: Scratch = undefined;
    var out: [12]u8 = undefined;
    bytes[148] = 255;
    try testing.expectError(
        error.InvalidFont,
        (try Strike.init(&bytes, 0)).render(6, &scratch, &out),
    );
    bytes[148] = 0;
    bytes[bytes.len - 13] ^= 1;
    try testing.expectError(
        error.InvalidFont,
        (try Strike.init(&bytes, 0)).render(6, &scratch, &out),
    );
}
