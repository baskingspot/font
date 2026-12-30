//! COLR color glyphs, versions 0 and 1, colored by the first CPAL palette.
//! Decodes one paint node at a time. The painter owns traversal, so it also
//! owns cycles, nesting and the cost of a glyph.

const std = @import("std");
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
        return self.bases + try read(u32, records, index * 6 + 2);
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
        const at = self.clips + try offset24(records, record + 4);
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
        return self.list + try read(u32, self.bytes, self.list + 4 + 4 * @as(usize, index));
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
        return at + offset;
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
