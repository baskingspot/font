//! COLR color glyphs, versions 0 and 1, colored by the first CPAL palette.
//! Decodes one paint node at a time. The painter owns traversal, so it also
//! owns cycles, nesting and the cost of a glyph.

const std = @import("std");
const Io = std.Io;
const math = std.math;
const testing = std.testing;

const deltas = @import("deltas.zig");
const ot = @import("opentype.zig");
const range = ot.range;
const read = ot.read;

pub const Error = ot.Error;

/// Straight sRGB as blue, green, red and alpha from 0 to 1.
pub const Color = @Vector(4, f32);
pub const Point = @Vector(2, f64);
pub const Extend = enum { pad, repeat, reflect };
pub const Stop = struct { offset: f32, color: Color };

/// Column-vector matrix: x' = xx x + xy y + dx, y' = yx x + yy y + dy.
pub const Affine = struct {
    xx: f64,
    yx: f64,
    xy: f64,
    yy: f64,
    dx: f64,
    dy: f64,

    pub const identity: Affine = .{
        .xx = 1,
        .yx = 0,
        .xy = 0,
        .yy = 1,
        .dx = 0,
        .dy = 0,
    };

    pub fn apply(m: Affine, p: Point) Point {
        return .{ m.xx * p[0] + m.xy * p[1] + m.dx, m.yx * p[0] + m.yy * p[1] + m.dy };
    }

    /// The child acts on a point first.
    pub fn compose(parent: Affine, child: Affine) Affine {
        const origin = parent.apply(.{ child.dx, child.dy });
        return .{
            .xx = parent.xx * child.xx + parent.xy * child.yx,
            .yx = parent.yx * child.xx + parent.yy * child.yx,
            .xy = parent.xx * child.xy + parent.xy * child.yy,
            .yy = parent.yx * child.xy + parent.yy * child.yy,
            .dx = origin[0],
            .dy = origin[1],
        };
    }

    /// Null when the matrix flattens the plane or leaves the finite numbers.
    pub fn inverse(m: Affine) ?Affine {
        const scale = 1 / (m.xx * m.yy - m.xy * m.yx);
        const linear: Affine = .{
            .xx = m.yy * scale,
            .yx = -m.yx * scale,
            .xy = -m.xy * scale,
            .yy = m.xx * scale,
            .dx = 0,
            .dy = 0,
        };
        const origin = linear.apply(.{ m.dx, m.dy });
        var result = linear;
        result.dx = -origin[0];
        result.dy = -origin[1];
        inline for (@typeInfo(Affine).@"struct".field_names) |name| {
            if (!math.isFinite(@field(result, name))) return null;
        }
        return result;
    }

    fn around(m: Affine, center: Point) Affine {
        var result = m;
        const moved = m.apply(center);
        result.dx = center[0] - moved[0];
        result.dy = center[1] - moved[1];
        return result;
    }
};

/// Values of CompositeMode. Anything past the last one clears.
pub const Mode = enum(u8) {
    clear,
    source,
    destination,
    source_over,
    destination_over,
    source_in,
    destination_in,
    source_out,
    destination_out,
    source_atop,
    destination_atop,
    xor,
    plus,
    screen,
    overlay,
    darken,
    lighten,
    color_dodge,
    color_burn,
    hard_light,
    soft_light,
    difference,
    exclusion,
    multiply,
    hue,
    saturation,
    color,
    luminosity,
};

/// A color line, still in table order.
pub const Line = struct { extend: Extend, stops: []Stop };

/// Design units, y up. Child nodes are offsets from the start of COLR.
pub const Node = union(enum) {
    /// A glyph without colors, to fill with the text color.
    outline: u16,
    /// Version 0 layers, for layer().
    records: struct { next: usize, end: usize },
    /// Paints in the layer list, for listed().
    layers: struct { next: u32, end: u32 },
    solid: Color,
    linear: struct { p0: Point, p1: Point, p2: Point, line: Line },
    radial: struct { c0: Point, r0: f64, c1: Point, r1: f64, line: Line },
    /// Counterclockwise turns from the x axis.
    sweep: struct { center: Point, start: f64, end: f64, line: Line },
    glyph: struct { id: u16, child: usize },
    /// Another color glyph and its paint. Its clip box still applies.
    reference: struct { id: u16, child: usize },
    transform: struct { matrix: Affine, child: usize },
    composite: struct { mode: Mode, source: usize, backdrop: usize },
};

pub const Box = struct { min: Point, max: Point };

pub const Table = struct {
    bytes: []const u8,
    palette: []const u8,
    glyph_count: u16,
    records: []const u8,
    layers: []const u8,
    /// Version 1 lists start at these offsets. Zero means absent.
    bases: usize,
    base_count: usize,
    list: usize,
    clips: usize,
    vary: ?struct { store: deltas.Store, map: ?deltas.IndexMap },

    /// Borrows immutable font bytes. Coordinates are normalized F2DOT14, or
    /// empty at the default instance.
    pub fn open(bytes: []const u8, face_index: u32, glyph_count: u16, coords: []const i16) !Table {
        const index: u16 = @truncate(face_index);
        const directory = ot.faceDirectory(bytes, index, .truetype) catch |err| try switch (err) {
            error.UnsupportedCff => ot.faceDirectory(bytes, index, .cff),
            error.UnsupportedCff2 => ot.faceDirectory(bytes, index, .cff2),
            else => err,
        };
        const colr = try ot.find(bytes, directory, "COLR");
        return init(colr, try ot.find(bytes, directory, "CPAL"), glyph_count, coords);
    }

    /// Tables already found, for a face that keeps them elsewhere.
    pub fn init(colr: []const u8, cpal: []const u8, glyph_count: u16, coords: []const i16) !Table {
        const version = try read(u16, colr, 0);
        var result: Table = .{
            .bytes = colr,
            .palette = try firstPalette(cpal),
            .glyph_count = glyph_count,
            .records = &.{},
            .layers = &.{},
            .bases = 0,
            .base_count = 0,
            .list = 0,
            .clips = 0,
            .vary = null,
        };
        const records: usize = try read(u16, colr, 2);
        if (records != 0) result.records = try range(colr, try read(u32, colr, 4), records * 6);
        const layers: usize = try read(u16, colr, 12);
        if (layers != 0) result.layers = try range(colr, try read(u32, colr, 8), layers * 4);
        if (version == 0) return result;
        // Later minor additions keep the version 1 header.
        _ = try range(colr, 0, 34);
        result.bases = try read(u32, colr, 14);
        if (result.bases != 0) {
            result.base_count = try read(u32, colr, result.bases);
            if (result.base_count > glyph_count) return error.InvalidFont;
            _ = try range(colr, result.bases + 4, result.base_count * 6);
        }
        result.list = try read(u32, colr, 18);
        result.clips = try read(u32, colr, 22);
        const store = try read(u32, colr, 30);
        if (coords.len == 0 or store == 0) return result;
        if (store >= colr.len) return error.InvalidFont;
        const map = try read(u32, colr, 26);
        if (map >= colr.len) return error.InvalidFont;
        result.vary = .{
            .store = try .init(colr[store..], coords),
            .map = if (map == 0) null else try .init(colr[map..]),
        };
        return result;
    }

    fn firstPalette(cpal: []const u8) Error![]const u8 {
        const entries: usize = try read(u16, cpal, 2);
        if (try read(u16, cpal, 4) == 0) return error.InvalidFont;
        const colors: usize = try read(u16, cpal, 6);
        const first: usize = try read(u16, cpal, 12);
        if (first + entries > colors) return error.InvalidFont;
        return range(cpal, @as(usize, try read(u32, cpal, 8)) + first * 4, entries * 4);
    }

    pub fn root(self: *const Table, glyph: u16) Error!Node {
        // A version 1 definition wins over its version 0 fallback.
        if (try self.base(glyph)) |offset| return .{ .reference = .{
            .id = glyph,
            .child = offset,
        } };
        const index = search(6, self.records, glyph) orelse return .{ .outline = glyph };
        const first: usize = try read(u16, self.records, index * 6 + 2);
        const count: usize = try read(u16, self.records, index * 6 + 4);
        if (first + count > self.layers.len / 4) return error.InvalidFont;
        return .{ .records = .{ .next = first, .end = first + count } };
    }

    fn base(self: *const Table, glyph: u16) Error!?usize {
        if (self.base_count == 0) return null;
        const records = self.bytes[self.bases + 4 ..][0 .. self.base_count * 6];
        const index = search(6, records, glyph) orelse return null;
        return math.add(usize, self.bases, try read(u32, records, index * 6 + 2)) catch
            return error.InvalidFont;
    }

    /// Content outside the box must not render. Null leaves the glyph unbounded.
    pub fn clip(self: *const Table, glyph: u16) !?Box {
        if (self.clips == 0) return null;
        if (try read(u8, self.bytes, self.clips) != 1) return error.UnsupportedFont;
        const count = try read(u32, self.bytes, self.clips + 1);
        if (count > self.glyph_count) return error.InvalidFont;
        const records = try range(self.bytes, self.clips + 5, count * 7);
        // Last range that starts at or before the glyph.
        var low: usize = 0;
        var high: usize = count;
        while (low < high) {
            const middle = (low + high) / 2;
            if (try read(u16, records, middle * 7) <= glyph) low = middle + 1 else high = middle;
        }
        if (low == 0) return null;
        const record = (low - 1) * 7;
        if (try read(u16, records, record + 2) < glyph) return null;
        const at = math.add(usize, self.clips, try offset24(records, record + 4)) catch
            return error.InvalidFont;
        const format = try read(u8, self.bytes, at);
        if (format != 1 and format != 2) return error.UnsupportedFont;
        const fields: Fields = try .init(self, at, 9, format == 2);
        const min = try fields.point(1, 0);
        const max = try fields.point(5, 2);
        return .{ .min = @floor(min), .max = @ceil(max) };
    }

    /// One version 0 layer.
    pub fn layer(
        self: *const Table,
        index: usize,
        foreground: Foreground,
    ) Error!struct { glyph: u16, color: Color } {
        return .{
            .glyph = try read(u16, self.layers, index * 4),
            .color = try self.color(try read(u16, self.layers, index * 4 + 2), 1, foreground),
        };
    }

    /// Offset of one paint in the layer list.
    pub fn listed(self: *const Table, index: u32) Error!usize {
        if (self.list == 0 or index >= try read(
            u32,
            self.bytes,
            self.list,
        )) return error.InvalidFont;
        return math.add(
            usize,
            self.list,
            try read(u32, self.bytes, self.list + 4 + 4 * @as(usize, index)),
        ) catch return error.InvalidFont;
    }

    fn color(self: *const Table, index: u16, alpha: f64, foreground: Foreground) Error!Color {
        var result = if (index == 0xffff) blk: {
            foreground.used.* = true;
            break :blk foreground.color;
        } else blk: {
            // CPAL already stores BGRA.
            const entry = try range(self.palette, @as(usize, index) * 4, 4);
            const channels: Color = @floatFromInt(@as(@Vector(4, u8), entry[0..4].*));
            break :blk channels / @as(Color, @splat(255));
        };
        result[3] *= @floatCast(math.clamp(alpha, 0, 1));
        return result;
    }

    /// Decode the paint at an offset. Its color line borrows stops.
    pub fn node(self: *const Table, at: usize, foreground: Foreground, stops: []Stop) !Node {
        const bytes = self.bytes;
        const format = try read(u8, bytes, at);
        switch (format) {
            1 => {
                const first = try read(u32, bytes, at + 2);
                const end = math.add(
                    u32,
                    first,
                    try read(u8, bytes, at + 1),
                ) catch return error.InvalidFont;
                return .{ .layers = .{ .next = first, .end = end } };
            },
            2, 3 => {
                const fields: Fields = try .init(self, at, 5, format == 3);
                return .{ .solid = try self.color(
                    try read(u16, bytes, at + 1),
                    try fields.unit(3, 0),
                    foreground,
                ) };
            },
            4...9 => return self.gradient(at, format, foreground, stops),
            10 => return .{ .glyph = .{
                .id = try read(u16, bytes, at + 4),
                .child = try self.child(at, 1),
            } },
            11 => {
                const glyph = try read(u16, bytes, at + 1);
                const paint = try self.base(glyph) orelse return error.InvalidFont;
                return .{ .reference = .{ .id = glyph, .child = paint } };
            },
            12...31 => return .{ .transform = .{
                .matrix = try self.transform(at, format),
                .child = try self.child(at, 1),
            } },
            32 => return .{ .composite = .{
                .source = try self.child(at, 1),
                .mode = std.enums.fromInt(Mode, try read(u8, bytes, at + 4)) orelse .clear,
                .backdrop = try self.child(at, 5),
            } },
            else => return error.UnsupportedFont,
        }
    }

    // Offsets only lead forward, so just layers and references can loop.
    fn child(self: *const Table, at: usize, field: usize) Error!usize {
        const offset = try offset24(self.bytes, at + field);
        if (offset == 0) return error.InvalidFont;
        return math.add(usize, at, offset) catch return error.InvalidFont;
    }

    fn gradient(
        self: *const Table,
        at: usize,
        format: u8,
        foreground: Foreground,
        stops: []Stop,
    ) !Node {
        const varied = format % 2 == 1;
        const line = try self.colorLine(try self.child(at, 1), varied, foreground, stops);
        const fields: Fields = try .init(self, at, if (format < 8) 16 else 12, varied);
        return switch (format) {
            4, 5 => .{ .linear = .{
                .p0 = try fields.point(4, 0),
                .p1 = try fields.point(8, 2),
                .p2 = try fields.point(12, 4),
                .line = line,
            } },
            6, 7 => .{ .radial = .{
                .c0 = try fields.point(4, 0),
                .r0 = try fields.get(u16, 8, 2),
                .c1 = try fields.point(10, 3),
                .r1 = try fields.get(u16, 14, 5),
                .line = line,
            } },
            else => .{ .sweep = .{
                .center = try fields.point(4, 0),
                .start = (try fields.unit(8, 2) + 1) / 2,
                .end = (try fields.unit(10, 3) + 1) / 2,
                .line = line,
            } },
        };
    }

    fn colorLine(
        self: *const Table,
        at: usize,
        varied: bool,
        foreground: Foreground,
        stops: []Stop,
    ) !Line {
        const count: usize = try read(u16, self.bytes, at + 1);
        if (count > stops.len) return error.OutlineTooComplex;
        const stride: usize = if (varied) 10 else 6;
        for (stops[0..count], 0..) |*stop, i| {
            const record = at + 3 + i * stride;
            const fields: Fields = try .init(self, record, 6, varied);
            stop.* = .{
                .offset = @floatCast(try fields.unit(0, 0)),
                .color = try self.color(
                    try read(u16, self.bytes, record + 2),
                    try fields.unit(4, 1),
                    foreground,
                ),
            };
        }
        return .{
            .extend = std.enums.fromInt(Extend, try read(u8, self.bytes, at)) orelse .pad,
            .stops = stops[0..count],
        };
    }

    fn transform(self: *const Table, at: usize, format: u8) !Affine {
        const varied = format % 2 == 1;
        if (format < 14) {
            const fields: Fields = try .init(self, try self.child(at, 4), 24, varied);
            var values: [6]f64 = undefined;
            for (&values, 0..) |*value, i|
                value.* = try fields.get(i32, i * 4, @intCast(i)) / 65536;
            return .{
                .xx = values[0],
                .yx = values[1],
                .xy = values[2],
                .yy = values[3],
                .dx = values[4],
                .dy = values[5],
            };
        }
        const kind = format & ~@as(u8, 1);
        const values: usize = switch (kind) {
            14, 16, 18, 28, 30 => 2,
            else => 1,
        };
        const centered = switch (kind) {
            18, 22, 26, 30 => true,
            else => false,
        };
        const end = 4 + 2 * values;
        const fields: Fields = try .init(
            self,
            at,
            end + @as(usize, if (centered) 4 else 0),
            varied,
        );
        if (kind == 14) {
            var result: Affine = .identity;
            result.dx = try fields.get(i16, 4, 0);
            result.dy = try fields.get(i16, 6, 1);
            return result;
        }
        const x = try fields.unit(4, 0);
        const y = if (values == 2) try fields.unit(6, 1) else x;
        var matrix: Affine = .identity;
        switch (kind) {
            16, 18, 20, 22 => {
                matrix.xx = x;
                matrix.yy = y;
            },
            24, 26 => {
                matrix.xx = @cos(x * math.pi);
                matrix.yx = @sin(x * math.pi);
                matrix.xy = -@sin(x * math.pi);
                matrix.yy = @cos(x * math.pi);
            },
            else => {
                matrix.xy = -@tan(x * math.pi);
                matrix.yx = @tan(y * math.pi);
            },
        }
        return if (centered) matrix.around(try fields.point(end, @intCast(values))) else matrix;
    }
};

/// The text color. Decoding it sets used, so a cache can share every other glyph.
pub const Foreground = struct { color: Color, used: *bool };

// Numbers in one record. Varied records end with the index of their first
// delta, and every number takes the next one.
const Fields = struct {
    table: *const Table,
    at: usize,
    first: ?u32,

    fn init(table: *const Table, at: usize, size: usize, varied: bool) !Fields {
        const first = if (varied) try read(u32, table.bytes, at + size) else 0xffffffff;
        return .{ .table = table, .at = at, .first = if (first == 0xffffffff) null else first };
    }

    // Deltas share the scale of the raw integer.
    fn get(self: Fields, comptime T: type, offset: usize, number: u32) !f64 {
        const value: f64 = @floatFromInt(try read(T, self.table.bytes, self.at + offset));
        const vary = if (self.table.vary) |*vary| vary else return value;
        const index = (self.first orelse return value) +| number;
        const at = if (vary.map) |map| try map.lookup(index) else index;
        return value + try vary.store.wideDelta(at);
    }

    fn unit(self: Fields, offset: usize, number: u32) !f64 {
        return try self.get(i16, offset, number) / 16384;
    }

    fn point(self: Fields, offset: usize, number: u32) !Point {
        return .{ try self.get(i16, offset, number), try self.get(i16, offset + 2, number + 1) };
    }
};

fn offset24(bytes: []const u8, at: usize) Error!usize {
    return std.mem.readInt(u24, (try range(bytes, at, 3))[0..3], .big);
}

// Records sorted by a leading glyph ID. The caller checked their length.
fn search(comptime size: usize, records: []const u8, glyph: u16) ?usize {
    var low: usize = 0;
    var high = records.len / size;
    while (low < high) {
        const middle = (low + high) / 2;
        const id = std.mem.readInt(u16, records[middle * size ..][0..2], .big);
        if (id == glyph) return middle;
        if (id < glyph) low = middle + 1 else high = middle;
    }
    return null;
}

fn testCpal() [22]u8 {
    var bytes: [22]u8 = @splat(0);
    put16(&bytes, 2, 2); // entries
    put16(&bytes, 4, 1); // palettes
    put16(&bytes, 6, 2); // color records
    put32(&bytes, 8, 14);
    put16(&bytes, 12, 0);
    @memcpy(bytes[14..18], &[_]u8{ 10, 20, 30, 255 });
    @memcpy(bytes[18..22], &[_]u8{ 40, 50, 60, 128 });
    return bytes;
}

fn put16(bytes: []u8, at: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[at..][0..2], value, .big);
}

fn put24(bytes: []u8, at: usize, value: u24) void {
    std.mem.writeInt(u24, bytes[at..][0..3], value, .big);
}

fn put32(bytes: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at..][0..4], value, .big);
}

fn testFont(tags: []const *const [4]u8, tables: []const []const u8) ![]u8 {
    const plain = ot.Fixture.make();
    const count = std.mem.readInt(u16, plain[4..6], .big);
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
        try w.writeInt(u32, shift + std.mem.readInt(u32, record[8..12], .big), .big);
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

fn expectColor(actual: Color, expected: [4]f32) !void {
    try testing.expectApproxEqAbs(expected[0], actual[0], 1e-5);
    try testing.expectApproxEqAbs(expected[1], actual[1], 1e-5);
    try testing.expectApproxEqAbs(expected[2], actual[2], 1e-5);
    try testing.expectApproxEqAbs(expected[3], actual[3], 1e-5);
}

fn expectPoint(actual: Point, expected: [2]f64) !void {
    try testing.expectApproxEqAbs(expected[0], actual[0], 1e-9);
    try testing.expectApproxEqAbs(expected[1], actual[1], 1e-9);
}

test "COLR version 0 layers, foreground, and Table.open" {
    var colr: [28]u8 = @splat(0);
    put16(&colr, 0, 0); // version
    put16(&colr, 2, 1); // base glyph records
    put32(&colr, 4, 14);
    put32(&colr, 8, 20);
    put16(&colr, 12, 2); // layer records
    put16(&colr, 14, 1); // glyph 1
    put16(&colr, 16, 0);
    put16(&colr, 18, 2);
    put16(&colr, 20, 2);
    put16(&colr, 22, 0);
    put16(&colr, 24, 3);
    put16(&colr, 26, 0xffff);

    const cpal = testCpal();
    var used = false;
    const foreground: Foreground = .{
        .color = .{ 0.25, 0.5, 0.75, 1.0 },
        .used = &used,
    };
    const table: Table = try .init(&colr, &cpal, 3, &.{});
    switch (try table.root(1)) {
        .records => |records| {
            try testing.expectEqual(@as(usize, 0), records.next);
            try testing.expectEqual(@as(usize, 2), records.end);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.root(9)) {
        .outline => |glyph| try testing.expectEqual(@as(u16, 9), glyph),
        else => return error.TestUnexpectedResult,
    }
    try testing.expect((try table.clip(1)) == null);
    try testing.expectError(error.InvalidFont, table.listed(0));
    const first = try table.layer(0, foreground);
    try testing.expectEqual(@as(u16, 2), first.glyph);
    try testing.expect(!used);
    try expectColor(first.color, .{ 10.0 / 255.0, 20.0 / 255.0, 30.0 / 255.0, 1.0 });
    const second = try table.layer(1, foreground);
    try testing.expectEqual(@as(u16, 3), second.glyph);
    try testing.expect(used);
    try expectColor(second.color, .{ 0.25, 0.5, 0.75, 1.0 });

    const colr_bytes: []const u8 = &colr;
    const cpal_bytes: []const u8 = &cpal;
    const tables = [_][]const u8{ colr_bytes, cpal_bytes };
    const bytes = try testFont(&.{ "COLR", "CPAL" }, &tables);
    defer testing.allocator.free(bytes);
    const opened: Table = try .open(bytes, 0, 3, &.{});
    try testing.expectEqual(@as(u16, 2), (try opened.layer(0, foreground)).glyph);
}

const colr1_len = 280;

fn testColr1() [colr1_len]u8 {
    var bytes: [colr1_len]u8 = @splat(0);
    // Version 1 header, with BaseGlyphList, LayerList, and ClipList.
    put16(&bytes, 0, 1);
    put16(&bytes, 2, 0);
    put32(&bytes, 4, 0);
    put32(&bytes, 8, 0);
    put16(&bytes, 12, 0);
    put32(&bytes, 14, 34);
    put32(&bytes, 18, 50);
    put32(&bytes, 22, 58);
    put32(&bytes, 26, 0);
    put32(&bytes, 30, 0);

    // BaseGlyphList: glyphs 1 and 2, sorted.
    put32(&bytes, 34, 2);
    put16(&bytes, 38, 1);
    put32(&bytes, 40, 36); // 70
    put16(&bytes, 44, 2);
    put32(&bytes, 46, 133); // 167

    // LayerList: one paint, the solid at 76.
    put32(&bytes, 50, 1);
    put32(&bytes, 54, 26);

    // ClipList: glyphs 1 through 3, box at 270.
    bytes[58] = 1;
    put32(&bytes, 59, 1);
    put16(&bytes, 63, 1);
    put16(&bytes, 65, 3);
    put24(&bytes, 67, 212);

    // PaintColrLayers at 70.
    bytes[70] = 1;
    bytes[71] = 2;
    put32(&bytes, 72, 0);
    // PaintSolid at 76.
    bytes[76] = 2;
    put16(&bytes, 77, 0);
    put16(&bytes, 79, 16384);
    // PaintVarSolid at 81, with no var index.
    bytes[81] = 3;
    put16(&bytes, 82, 1);
    put16(&bytes, 84, 8192);
    put32(&bytes, 86, 0xffffffff);
    // PaintLinearGradient at 90 and ColorLine at 106.
    bytes[90] = 4;
    put24(&bytes, 91, 16);
    put16(&bytes, 94, 0);
    put16(&bytes, 96, 0);
    put16(&bytes, 98, 10);
    put16(&bytes, 100, 0);
    put16(&bytes, 102, 10);
    put16(&bytes, 104, 20);
    bytes[106] = 0;
    put16(&bytes, 107, 1);
    put16(&bytes, 109, 8192);
    put16(&bytes, 111, 0);
    put16(&bytes, 113, 16384);
    // PaintRadialGradient at 115 and ColorLine at 131.
    bytes[115] = 6;
    put24(&bytes, 116, 16);
    put16(&bytes, 119, 1);
    put16(&bytes, 121, 2);
    put16(&bytes, 123, 100);
    put16(&bytes, 125, 3);
    put16(&bytes, 127, 4);
    put16(&bytes, 129, 200);
    bytes[131] = 0;
    put16(&bytes, 132, 1);
    put16(&bytes, 134, 0);
    put16(&bytes, 136, 0);
    put16(&bytes, 138, 16384);
    // PaintSweepGradient at 140 and ColorLine at 152.
    bytes[140] = 8;
    put24(&bytes, 141, 12);
    put16(&bytes, 144, 5);
    put16(&bytes, 146, 6);
    put16(&bytes, 148, 0);
    put16(&bytes, 150, 16384);
    bytes[152] = 1;
    put16(&bytes, 153, 1);
    put16(&bytes, 155, 0);
    put16(&bytes, 157, 0);
    put16(&bytes, 159, 16384);
    // PaintGlyph at 161, PaintColrGlyph at 167.
    bytes[161] = 10;
    put24(&bytes, 162, 1);
    put16(&bytes, 165, 2);
    bytes[167] = 11;
    put16(&bytes, 168, 1);
    // PaintTransform at 170, matrix at 177.
    bytes[170] = 12;
    put24(&bytes, 171, 1);
    put24(&bytes, 174, 7);
    put32(&bytes, 177, 65536);
    put32(&bytes, 181, 0);
    put32(&bytes, 185, 0);
    put32(&bytes, 189, 65536);
    put32(&bytes, 193, 65536);
    put32(&bytes, 197, 0);
    // PaintTranslate at 201, PaintScale at 209, PaintScaleAroundCenter at 217.
    bytes[201] = 14;
    put24(&bytes, 202, 1);
    put16(&bytes, 205, 10);
    put16(&bytes, 207, @bitCast(@as(i16, -20)));
    bytes[209] = 16;
    put24(&bytes, 210, 1);
    put16(&bytes, 213, 8192);
    put16(&bytes, 215, 24576);
    bytes[217] = 18;
    put24(&bytes, 218, 1);
    put16(&bytes, 221, 8192);
    put16(&bytes, 223, 16384);
    put16(&bytes, 225, 100);
    put16(&bytes, 227, 200);
    // PaintScaleUniform at 229, PaintRotate at 235, PaintSkew at 241.
    bytes[229] = 20;
    put24(&bytes, 230, 1);
    put16(&bytes, 233, 16384);
    bytes[235] = 24;
    put24(&bytes, 236, 1);
    put16(&bytes, 239, 4096);
    bytes[241] = 28;
    put24(&bytes, 242, 1);
    put16(&bytes, 245, 4096);
    put16(&bytes, 247, 0);
    // PaintSkewAroundCenter at 249, PaintComposite at 261.
    bytes[249] = 30;
    put24(&bytes, 250, 1);
    put16(&bytes, 253, 4096);
    put16(&bytes, 255, 0);
    put16(&bytes, 257, 100);
    put16(&bytes, 259, 200);
    bytes[261] = 32;
    put24(&bytes, 262, 1);
    bytes[265] = 3;
    put24(&bytes, 266, 7);
    // ClipBox format 1 at 270.
    bytes[270] = 1;
    put16(&bytes, 271, @bitCast(@as(i16, -10)));
    put16(&bytes, 273, @bitCast(@as(i16, -20)));
    put16(&bytes, 275, 30);
    put16(&bytes, 277, 40);
    return bytes;
}

test "COLR version 1 paints, clip boxes, and listing" {
    var colr = testColr1();
    const cpal = testCpal();
    var used = false;
    const foreground: Foreground = .{ .color = .{ 1, 1, 1, 1 }, .used = &used };
    const table: Table = try .init(&colr, &cpal, 4, &.{});
    var stops: [2]Stop = undefined;

    switch (try table.root(1)) {
        .reference => |ref| {
            try testing.expectEqual(@as(u16, 1), ref.id);
            try testing.expectEqual(@as(usize, 70), ref.child);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.root(9)) {
        .outline => |glyph| try testing.expectEqual(@as(u16, 9), glyph),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(usize, 76), try table.listed(0));
    try testing.expectError(error.InvalidFont, table.listed(1));
    try testing.expect((try table.clip(0)) == null);
    try testing.expect((try table.clip(4)) == null);
    const box = (try table.clip(1)).?;
    try expectPoint(box.min, .{ -10, -20 });
    try expectPoint(box.max, .{ 30, 40 });

    switch (try table.node(70, foreground, &stops)) {
        .layers => |layers| {
            try testing.expectEqual(@as(u32, 0), layers.next);
            try testing.expectEqual(@as(u32, 2), layers.end);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(76, foreground, &stops)) {
        .solid => |color| try expectColor(
            color,
            .{ 10.0 / 255.0, 20.0 / 255.0, 30.0 / 255.0, 1.0 },
        ),
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(81, foreground, &stops)) {
        .solid => |color| try expectColor(color, .{
            40.0 / 255.0,
            50.0 / 255.0,
            60.0 / 255.0,
            128.0 / 255.0 * 0.5,
        }),
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(90, foreground, &stops)) {
        .linear => |paint| {
            try expectPoint(paint.p0, .{ 0, 0 });
            try expectPoint(paint.p1, .{ 10, 0 });
            try expectPoint(paint.p2, .{ 10, 20 });
            try testing.expectEqual(Extend.pad, paint.line.extend);
            try testing.expectEqual(@as(usize, 1), paint.line.stops.len);
            try testing.expectApproxEqAbs(@as(f32, 0.5), paint.line.stops[0].offset, 1e-6);
            try expectColor(
                paint.line.stops[0].color,
                .{ 10.0 / 255.0, 20.0 / 255.0, 30.0 / 255.0, 1.0 },
            );
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(115, foreground, &stops)) {
        .radial => |paint| {
            try expectPoint(paint.c0, .{ 1, 2 });
            try testing.expectEqual(@as(f64, 100), paint.r0);
            try expectPoint(paint.c1, .{ 3, 4 });
            try testing.expectEqual(@as(f64, 200), paint.r1);
            try testing.expectEqual(@as(usize, 1), paint.line.stops.len);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(140, foreground, &stops)) {
        .sweep => |paint| {
            try expectPoint(paint.center, .{ 5, 6 });
            try testing.expectApproxEqAbs(@as(f64, 0.5), paint.start, 1e-6);
            try testing.expectApproxEqAbs(@as(f64, 1), paint.end, 1e-6);
            try testing.expectEqual(Extend.repeat, paint.line.extend);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(161, foreground, &stops)) {
        .glyph => |glyph| {
            try testing.expectEqual(@as(u16, 2), glyph.id);
            try testing.expectEqual(@as(usize, 162), glyph.child);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(167, foreground, &stops)) {
        .reference => |ref| {
            try testing.expectEqual(@as(u16, 1), ref.id);
            try testing.expectEqual(@as(usize, 70), ref.child);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(170, foreground, &stops)) {
        .transform => |paint| {
            try testing.expectEqual(@as(f64, 1), paint.matrix.xx);
            try testing.expectEqual(@as(f64, 1), paint.matrix.dx);
            try testing.expectEqual(@as(usize, 171), paint.child);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(201, foreground, &stops)) {
        .transform => |paint| {
            try testing.expectEqual(@as(f64, 10), paint.matrix.dx);
            try testing.expectEqual(@as(f64, -20), paint.matrix.dy);
            try testing.expectEqual(@as(usize, 202), paint.child);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(209, foreground, &stops)) {
        .transform => |paint| {
            try testing.expectEqual(@as(f64, 0.5), paint.matrix.xx);
            try testing.expectEqual(@as(f64, 1.5), paint.matrix.yy);
            try testing.expectEqual(@as(usize, 210), paint.child);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(217, foreground, &stops)) {
        .transform => |paint| {
            try testing.expectEqual(@as(f64, 0.5), paint.matrix.xx);
            try testing.expectEqual(@as(f64, 1), paint.matrix.yy);
            try testing.expectEqual(@as(f64, 50), paint.matrix.dx);
            try testing.expectEqual(@as(f64, 0), paint.matrix.dy);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(229, foreground, &stops)) {
        .transform => |paint| {
            try testing.expectEqual(@as(f64, 1), paint.matrix.xx);
            try testing.expectEqual(@as(f64, 1), paint.matrix.yy);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(235, foreground, &stops)) {
        .transform => |paint| {
            try testing.expectApproxEqAbs(@cos(0.25 * math.pi), paint.matrix.xx, 1e-9);
            try testing.expectApproxEqAbs(@sin(0.25 * math.pi), paint.matrix.yx, 1e-9);
            try testing.expectApproxEqAbs(-@sin(0.25 * math.pi), paint.matrix.xy, 1e-9);
            try testing.expectApproxEqAbs(@cos(0.25 * math.pi), paint.matrix.yy, 1e-9);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(241, foreground, &stops)) {
        .transform => |paint| {
            try testing.expectApproxEqAbs(@as(f64, 1), paint.matrix.xx, 1e-9);
            try testing.expectApproxEqAbs(@as(f64, -1), paint.matrix.xy, 1e-9);
            try testing.expectEqual(@as(f64, 0), paint.matrix.yx);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(249, foreground, &stops)) {
        .transform => |paint| {
            try testing.expectApproxEqAbs(@as(f64, -1), paint.matrix.xy, 1e-9);
            try testing.expectApproxEqAbs(@as(f64, 200), paint.matrix.dx, 1e-9);
            try testing.expectApproxEqAbs(@as(f64, 0), paint.matrix.dy, 1e-9);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try table.node(261, foreground, &stops)) {
        .composite => |paint| {
            try testing.expectEqual(@as(usize, 262), paint.source);
            try testing.expectEqual(Mode.source_over, paint.mode);
            // Both offsets count from the start of PaintComposite.
            try testing.expectEqual(@as(usize, 268), paint.backdrop);
        },
        else => return error.TestUnexpectedResult,
    }

    const colr_bytes: []const u8 = &colr;
    const cpal_bytes: []const u8 = &cpal;
    const tables = [_][]const u8{ colr_bytes, cpal_bytes };
    const bytes = try testFont(&.{ "COLR", "CPAL" }, &tables);
    defer testing.allocator.free(bytes);
    const opened: Table = try .open(bytes, 0, 4, &.{});
    try testing.expectEqual(@as(usize, 76), try opened.listed(0));
}

test "Affine composition, inversion, and flat matrices" {
    const identity = Affine.identity;
    const matrix: Affine = .{ .xx = 2, .yx = 0, .xy = 0, .yy = 4, .dx = 1, .dy = -2 };
    try expectPoint(identity.apply(.{ 3, 4 }), .{ 3, 4 });
    try expectPoint(matrix.apply(.{ 3, 4 }), .{ 7, 14 });
    const composed: Affine = .compose(identity, matrix);
    try testing.expectEqual(matrix, composed);
    const inverse = Affine.inverse(matrix).?;
    try testing.expectEqual(@as(f64, 0.5), inverse.xx);
    try testing.expectEqual(@as(f64, 0.25), inverse.yy);
    try testing.expectEqual(@as(f64, -0.5), inverse.dx);
    try testing.expectEqual(@as(f64, 0.5), inverse.dy);
    const flat: Affine = .{ .xx = 0, .yx = 0, .xy = 0, .yy = 0, .dx = 0, .dy = 0 };
    try testing.expect(Affine.inverse(flat) == null);
}
