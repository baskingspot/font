//! PNG images inside fonts, to premultiplied sRGB BGRA8. Reads every
//! non-interlaced image of up to 8 bits per channel.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const ot = @import("opentype.zig");
const Error = ot.Error;
const range = ot.range;
const read = ot.read;

/// Apple draws emoji at up to 160 pixels per em, and Noto 3D at 192.
pub const side_max = 512;
pub const pixels_max = side_max * side_max * 4;
// One filter byte per row.
pub const Scratch = [side_max * (side_max * 4 + 1)]u8;

pub const Image = struct { pixels: []const u8, width: u16, height: u16 };

const Kind = enum(u8) { gray = 0, rgb = 2, palette = 3, gray_alpha = 4, rgba = 6 };

/// Returns a view into out. Discard its contents on error. Neither buffer
/// may overlap the other or the source.
pub fn decode(source: []const u8, scratch: *Scratch, out: []u8) Error!Image {
    if (!mem.startsWith(u8, source, "\x89PNG\r\n\x1a\n")) return error.InvalidFont;
    var bytes = source[8..];
    const header = try chunk(&bytes);
    if (header.tag != tagged("IHDR") or header.data.len != 13) return error.InvalidFont;
    const width = try read(u32, header.data, 0);
    const height = try read(u32, header.data, 4);
    if (width == 0 or height == 0) return error.InvalidFont;
    if (width > side_max or height > side_max) return error.UnsupportedFont;
    const depth = header.data[8];
    const kind = std.enums.fromInt(Kind, header.data[9]) orelse return error.InvalidFont;
    // Compression, filter and interlace methods.
    if (!mem.eql(u8, header.data[10..], "\x00\x00\x00")) return error.UnsupportedFont;
    const channels: usize = switch (kind) {
        .gray, .palette => 1,
        .gray_alpha => 2,
        .rgb => 3,
        .rgba => 4,
    };
    if (switch (depth) {
        8 => false,
        1, 2, 4 => channels != 1,
        else => true,
    }) return error.UnsupportedFont;
    const used = width * height * 4;
    if (used > out.len) return error.BufferTooSmall;
    const pixels = out[0..used];

    const body = try collect(&bytes, out);
    const palette = try colors(body, kind, depth);
    const stride = 1 + (width * depth * channels + 7) / 8;
    const rows = scratch[0 .. stride * height];
    try inflate(body.compressed, rows);
    var previous: ?[]const u8 = null;
    for (0..height) |y| {
        const line = rows[y * stride ..][0..stride];
        const row = line[1..];
        // Filters work on whole bytes, at least one apart.
        try unfilter(line[0], row, previous, @max(1, channels * depth / 8));
        previous = row;
        for (0..width) |x| {
            const pixel: [4]u8 = switch (kind) {
                .gray, .palette => blk: {
                    const index = sample(row, x, depth);
                    if (index >= palette.count) return error.InvalidFont;
                    break :blk palette.entries[index];
                },
                .gray_alpha => premultiply(@splat(row[2 * x]), row[2 * x + 1]),
                .rgb => .{ row[3 * x + 2], row[3 * x + 1], row[3 * x], 255 },
                .rgba => premultiply(
                    .{ row[4 * x + 2], row[4 * x + 1], row[4 * x] },
                    row[4 * x + 3],
                ),
            };
            pixels[(y * width + x) * 4 ..][0..4].* = pixel;
        }
    }
    return .{ .pixels = pixels, .width = @intCast(width), .height = @intCast(height) };
}

const Body = struct {
    colors: []const u8 = &.{},
    alpha: []const u8 = &.{},
    compressed: []const u8 = &.{},
};

// Join split image data in the buffer that the pixels fill afterwards. More
// data than that is not worth another buffer.
fn collect(bytes: *[]const u8, storage: []u8) Error!Body {
    var body: Body = .{};
    var joined: usize = 0;
    while (true) {
        const next = try chunk(bytes);
        switch (next.tag) {
            tagged("PLTE") => body.colors = next.data,
            tagged("tRNS") => body.alpha = next.data,
            tagged("IDAT") => if (body.compressed.len == 0) {
                body.compressed = next.data;
            } else {
                const first = if (joined == 0) body.compressed else &.{};
                const total = joined + first.len + next.data.len;
                if (total > storage.len) return error.UnsupportedFont;
                @memcpy(storage[0..first.len], first);
                @memcpy(storage[total - next.data.len .. total], next.data);
                joined = total;
                body.compressed = storage[0..total];
            },
            tagged("IEND") => return body,
            // An uppercase first letter marks a chunk that readers must know.
            else => if (next.tag >> 24 & 0x20 == 0) return error.UnsupportedFont,
        }
    }
}

const Palette = struct { entries: [256][4]u8, count: usize };

fn colors(body: Body, kind: Kind, depth: u8) Error!Palette {
    var palette: Palette = .{ .entries = undefined, .count = 0 };
    if (kind == .palette) {
        palette.count = body.colors.len / 3;
        if (body.colors.len % 3 != 0 or palette.count > @as(
            usize,
            1,
        ) << @intCast(depth)) return error.InvalidFont;
        if (body.alpha.len > palette.count) return error.InvalidFont;
        for (palette.entries[0..palette.count], 0..) |*entry, i| {
            const rgb = body.colors[3 * i ..][0..3];
            entry.* = premultiply(
                .{ rgb[2], rgb[1], rgb[0] },
                if (i < body.alpha.len) body.alpha[i] else 255,
            );
        }
        return palette;
    }
    // A color to treat as transparent. No font needs it.
    if (body.alpha.len != 0) return error.UnsupportedFont;
    if (kind == .gray) {
        palette.count = @as(usize, 1) << @intCast(depth);
        for (palette.entries[0..palette.count], 0..) |*entry, i| {
            entry.* = premultiply(@splat(@intCast(i * 255 / (palette.count - 1))), 255);
        }
    }
    return palette;
}

fn premultiply(bgr: [3]u8, alpha: u8) [4]u8 {
    var result: [4]u8 = .{ 0, 0, 0, alpha };
    for (result[0..3], bgr) |*out, channel|
        out.* = @intCast((@as(u16, channel) * alpha + 127) / 255);
    return result;
}

// Samples pack from the high bits down.
fn sample(row: []const u8, x: usize, depth: u8) u8 {
    if (depth == 8) return row[x];
    const count = 8 / @as(usize, depth);
    const shift: u3 = @intCast((count - 1 - x % count) * depth);
    return (row[x / count] >> shift) & ((@as(u8, 1) << @intCast(depth)) - 1);
}

fn tagged(name: *const [4]u8) u32 {
    return mem.readInt(u32, name, .big);
}

fn chunk(bytes: *[]const u8) Error!struct { tag: u32, data: []const u8 } {
    const len: usize = try read(u32, bytes.*, 0);
    if (len > bytes.len - 4) return error.InvalidFont;
    const payload = try range(bytes.*, 4, 4 + len);
    if (std.hash.Crc32.hash(payload) != try read(u32, bytes.*, 8 + len)) return error.InvalidFont;
    bytes.* = bytes.*[12 + len ..];
    return .{ .tag = tagged(payload[0..4]), .data = payload[4..] };
}

fn inflate(compressed: []const u8, rows: []u8) Error!void {
    const header = try read(u16, compressed, 0);
    if (header % 31 != 0 or header & 0x20 != 0) return error.InvalidFont;
    var source: Io.Reader = .fixed(compressed);
    var stream: std.compress.flate.Decompress = .init(&source, .zlib, &.{});
    var writer: Io.Writer = .fixed(rows);
    const n = stream.reader.streamRemaining(&writer) catch return error.InvalidFont;
    if (n != rows.len or source.bufferedLen() != 0) return error.InvalidFont;
    if (stream.container_metadata.zlib.adler != std.hash.Adler32.hash(rows))
        return error.InvalidFont;
}

fn unfilter(filter: u8, row: []u8, previous: ?[]const u8, step: usize) Error!void {
    if (filter == 0) return;
    for (row, 0..) |*byte, x| {
        const left = if (x >= step) row[x - step] else 0;
        const above = if (previous) |p| p[x] else 0;
        const corner = if (previous != null and x >= step) previous.?[x - step] else 0;
        const predictor = switch (filter) {
            1 => left,
            2 => above,
            3 => @as(u8, @intCast((@as(u16, left) + above) / 2)),
            4 => paeth(left, above, corner),
            else => return error.InvalidFont,
        };
        byte.* +%= predictor;
    }
}

fn paeth(left: u8, above: u8, corner: u8) u8 {
    const p = @as(i16, left) + above - corner;
    const a = @abs(p - left);
    const b = @abs(p - above);
    const c = @abs(p - corner);
    if (a <= b and a <= c) return left;
    return if (b <= c) above else corner;
}

test "8-bit Up and Paeth use the previous reconstructed row" {
    const encoded = "89504e470d0a1a0a0000000d49484452000000020000000308030000008e342eb3" ++
        "00000006504c5445ff00000000ff6ca1fd8e0000000174524e53ff6de437eb" ++
        "0000001149444154789c6360606462fccff29f11000628020832fb9b990000000049454e44ae426082";
    var bytes: [encoded.len / 2]u8 = undefined;
    var scratch: Scratch = undefined;
    var out: [24]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, encoded);
    const image = try decode(&bytes, &scratch, &out);
    try testing.expectEqual(2, image.width);
    try testing.expectEqual(3, image.height);
    const red = [_]u8{ 0, 0, 255, 255 };
    const blue = [_]u8{ 255, 0, 0, 255 };
    try testing.expectEqualSlices(u8, &(red ++ blue ++ blue ++ red ++ red ++ blue), &out);
}

test "zlib must produce exactly the declared rows with a valid checksum" {
    var compressed = "\x78\x9c\x63\x64\x94\x07\x00\x00\x27\x00\x22".*;
    var out: [4]u8 = undefined;
    try testing.expectError(error.InvalidFont, inflate(&compressed, out[0..2]));
    try testing.expectError(error.InvalidFont, inflate(&compressed, &out));
    compressed[10] ^= 1;
    try testing.expectError(error.InvalidFont, inflate(&compressed, out[0..3]));
}

test "RGB, palette and gray pixels survive filters, split data and unknown chunks" {
    // Encoded with zlib in Python. The first image has a gamma chunk, three
    // data chunks and rows filtered by average, Paeth and left.
    const cases = [_][2][]const u8{
        .{
            "89504e470d0a1a0a0000000d4948445200000002000000030806000000b9eade810000000467414d" ++
                "4100" ++
                "00b18f0bfc6105000000054944415478da633e91409b66ec000000044944415462f47fd99e69" ++
                "0cca0000" ++
                "001b49444154235646168b39e718ffffffefc0c8eebbf14430f3547300a8ba0bc3f9bcac4d00" ++
                "00000049" ++
                "454e44ae426082",
            "3264c8ff0f0a058000000000404040408b3c05c846505aff",
        },
        .{
            "89504e470d0a1a0a0000000d49484452000000050000000102030000006b908c600000000c504c54" ++
                "4501" ++
                "02030a141e28323cff0000735234ae0000000b4944415478da6338760000024f0187678da778" ++
                "00000000" ++
                "49454e44ae426082",
            "0000ffff030201ff1e140aff3c3228ff0000ffff",
        },
        .{
            "89504e470d0a1a0a0000000d49484452000000020000000108040000005e2bb7010000000d494441" ++
                "5478" ++
                "da633ef19f610b0006e5027fe362fb820000000049454e44ae426082",
            "c8c8c8ff14141433",
        },
        .{
            "89504e470d0a1a0a0000000d49484452000000020000000108020000007b40e8dd0000000f494441" ++
                "5478" ++
                "da63e01291fb35cd0800056b01ff7d7980850000000049454e44ae426082",
            "1e140aff3296faff",
        },
        .{
            "89504e470d0a1a0a0000000d494844520000000400000001020000000096e748b00000000a494441" ++
                "5478" ++
                "da63900600001d001c237c8fac0000000049454e44ae426082",
            "000000ff555555ffaaaaaaffffffffff",
        },
    };
    var scratch: Scratch = undefined;
    for (cases) |case| {
        var bytes: [256]u8 = undefined;
        var expected: [24]u8 = undefined;
        var out: [64]u8 = undefined;
        const image = try decode(try std.fmt.hexToBytes(&bytes, case[0]), &scratch, &out);
        try testing.expectEqualSlices(u8, try std.fmt.hexToBytes(&expected, case[1]), image.pixels);
    }
    // A pixel past the end of the palette.
    var bytes: [128]u8 = undefined;
    var out: [4]u8 = undefined;
    const missing = "89504e470d0a1a0a0000000d494844520000000100000001010300000025db56ca000000" ++
        "03504c544501" ++
        "02030d8764d50000000a4944415478da6368000000820081da45083b0000000049454e44ae426082";
    try testing.expectError(
        error.InvalidFont,
        decode(try std.fmt.hexToBytes(&bytes, missing), &scratch, &out),
    );
}
