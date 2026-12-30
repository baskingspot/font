//! The glyph outlines of one face, from glyf, CFF or CFF2 with its variation
//! axes applied, in font units with y up.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const isFinite = std.math.isFinite;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const cff = @import("cff.zig");
const opentype = @import("opentype.zig");
const Point = opentype.Point;
const variation = @import("variation.zig");

const Outlines = @This();

tables: Tables,
/// Where the face stands on its variation axes.
coords: variation.Coordinates,

pub const Tables = union(enum) { glyf: opentype.Font, cff: cff.Face };

// Composites and tuples can ask for any number of points. This bounds the
// memory of a damaged font, at four times what a rasterizer can draw.
const points_max = 1 << 18;

/// Keep the bytes alive and unchanged while using the outlines. Bits 16 to 30
/// of the index select a named instance, as in Shaper.initWithAxes. Later axis
/// values override earlier ones and the instance.
pub fn init(bytes: []const u8, index: u32, axes: []const variation.Axis) !Outlines {
    for (axes) |axis| if (!isFinite(axis.value)) return error.InvalidAxis;
    var coords: variation.Coordinates = .empty;
    const tables: Tables = if (opentype.Font.initIndex(bytes, index & 0xffff)) |face|
        .{ .glyf = face }
    else |err| switch (err) {
        error.UnsupportedCff => .{ .cff = try .initIndex(bytes, index) },
        error.UnsupportedCff2 => .{ .cff = try .initCff2(bytes, index, axes, &coords) },
        else => return err,
    };
    if (tables == .glyf and (axes.len != 0 or index >> 16 != 0)) {
        coords = try variation.resolve(&tables.glyf, index >> 16, axes);
    }
    return .{ .tables = tables, .coords = coords };
}

pub fn glyphCount(self: *const Outlines) u16 {
    return switch (self.tables) {
        inline else => |*face| face.glyph_count,
    };
}

pub fn unitsPerEm(self: *const Outlines) u16 {
    return switch (self.tables) {
        inline else => |*face| face.units_per_em,
    };
}

/// The outline borrows points, which only grow and can serve any face. After
/// an error their contents are undefined, but the list stays usable.
pub fn load(
    self: *const Outlines,
    gpa: Allocator,
    glyph: u16,
    points: *std.ArrayList(Point),
) !Outline {
    points.clearRetainingCapacity();
    var capacity = @max(256, points.capacity);
    while (true) : (capacity *= 2) {
        try points.ensureTotalCapacityPrecise(gpa, capacity);
        const found = switch (self.tables) {
            .glyf => |*face| variation.outline(face, glyph, &self.coords, points.allocatedSlice()),
            .cff => |*face| face.outline(glyph, points.allocatedSlice()),
        } catch |err| {
            if (err != error.BufferTooSmall) return err;
            if (capacity >= points_max) return error.OutlineTooComplex;
            continue;
        };
        points.items.len = found.len;
        return .{
            .points = points.items,
            .curves = if (self.tables == .glyf) .quadratic else .cubic,
        };
    }
}

pub const Vec = @Vector(2, f32);

pub const Segment = union(enum) {
    move: Vec,
    line: Vec,
    quad: struct { control: Vec, to: Vec },
    cubic: struct { control1: Vec, control2: Vec, to: Vec },
    close,
};

/// Closed contours to fill by the nonzero rule. Move the points in place to
/// transform it, but keep their order and flags.
pub const Outline = struct {
    points: []Point,
    curves: Curves,

    /// Quadratic contours may start off the curve and leave out the points
    /// between two controls. Cubic ones have both controls and every end.
    pub const Curves = enum { quadratic, cubic };

    pub fn segments(self: Outline) Segments {
        return .{
            .rest = self.points,
            .curves = self.curves,
            .contour = &.{},
            .start = undefined,
            .control = null,
            .state = .closed,
        };
    }
};

/// Every contour is a move, its lines and curves, and a close.
pub const Segments = struct {
    /// Contours after the open one.
    rest: []const Point,
    curves: Outline.Curves,
    /// What is left of the open contour.
    contour: []const Point,
    start: Vec,
    control: ?Vec,
    state: enum { closed, open },

    // Painting calls this for each segment of each new glyph. A call costs CFF
    // text about 3%.
    pub inline fn next(self: *Segments) ?Segment {
        if (self.state == .closed) return self.open();
        return switch (self.curves) {
            .quadratic => self.nextQuadratic(),
            .cubic => self.nextCubic(),
        };
    }

    fn open(self: *Segments) ?Segment {
        if (self.rest.len == 0) return null;
        var end: usize = 1;
        while (!self.rest[end - 1].end_contour) end += 1;
        self.contour = self.rest[0..end];
        self.rest = self.rest[end..];
        self.state = .open;
        const first = self.contour[0];
        const last = self.contour[end - 1];
        if (first.on_curve) {
            self.start = at(first);
            self.contour = self.contour[1..];
        } else {
            // Start between the last and first controls when neither is on the curve.
            assert(self.curves == .quadratic);
            self.start = if (last.on_curve) at(last) else between(at(last), at(first));
        }
        return .{ .move = self.start };
    }

    fn nextQuadratic(self: *Segments) Segment {
        while (self.contour.len != 0) {
            const point = self.contour[0];
            self.contour = self.contour[1..];
            const to = at(point);
            const control = self.control;
            self.control = if (point.on_curve) null else to;
            if (control) |c| return .{ .quad = .{
                .control = c,
                .to = if (point.on_curve) to else between(c, to),
            } };
            if (point.on_curve) return .{ .line = to };
        }
        if (self.control) |control| {
            self.control = null;
            return .{ .quad = .{ .control = control, .to = self.start } };
        }
        self.state = .closed;
        return .close;
    }

    fn nextCubic(self: *Segments) Segment {
        if (self.contour.len == 0) {
            self.state = .closed;
            return .close;
        }
        const count: usize = if (self.contour[0].on_curve) 1 else 3;
        const points = self.contour[0..count];
        self.contour = self.contour[count..];
        return if (count == 1) .{ .line = at(points[0]) } else .{ .cubic = .{
            .control1 = at(points[0]),
            .control2 = at(points[1]),
            .to = at(points[2]),
        } };
    }
};

fn at(point: Point) Vec {
    return .{ point.x, point.y };
}

fn between(a: Vec, b: Vec) Vec {
    return (a + b) / @as(Vec, @splat(2));
}

fn expectSegments(expected: []const Segment, outline: Outline) !void {
    var segments = outline.segments();
    for (expected) |segment| try testing.expectEqualDeep(segment, segments.next().?);
    for (0..2) |_| try testing.expectEqual(null, segments.next());
}

test "quadratic contours imply the points between controls, also at the seam" {
    var points = [_]Point{
        // No point is on the curve.
        .{ .x = 0, .y = 0, .on_curve = false, .end_contour = false },
        .{ .x = 6, .y = 0, .on_curve = false, .end_contour = false },
        .{ .x = 2, .y = 4, .on_curve = false, .end_contour = true },
        // Only the last one is.
        .{ .x = 1, .y = 7, .on_curve = false, .end_contour = false },
        .{ .x = 3, .y = 5, .on_curve = true, .end_contour = true },
        // Only the first one is.
        .{ .x = 8, .y = 9, .on_curve = true, .end_contour = false },
        .{ .x = 5, .y = 6, .on_curve = false, .end_contour = true },
        // A single point still makes a contour.
        .{ .x = 4, .y = 2, .on_curve = true, .end_contour = true },
    };
    try expectSegments(&.{
        .{ .move = .{ 1, 2 } },
        .{ .quad = .{ .control = .{ 0, 0 }, .to = .{ 3, 0 } } },
        .{ .quad = .{ .control = .{ 6, 0 }, .to = .{ 4, 2 } } },
        .{ .quad = .{ .control = .{ 2, 4 }, .to = .{ 1, 2 } } },
        .close,
        .{ .move = .{ 3, 5 } },
        .{ .quad = .{ .control = .{ 1, 7 }, .to = .{ 3, 5 } } },
        .close,
        .{ .move = .{ 8, 9 } },
        .{ .quad = .{ .control = .{ 5, 6 }, .to = .{ 8, 9 } } },
        .close,
        .{ .move = .{ 4, 2 } },
        .close,
    }, .{ .points = &points, .curves = .quadratic });
}

/// The fixture with more tables, behind a longer directory.
fn testFont(comptime tags: []const *const [4]u8, comptime tables: []const []const u8) ![]u8 {
    const plain = opentype.Fixture.make();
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
        try w.writeAll(tag ++ "\x00\x00\x00\x00");
        try w.writeInt(u32, start, .big);
        try w.writeInt(u32, @intCast(table.len), .big);
        start += @intCast(table.len);
    }
    try w.writeAll(&plain);
    for (tables) |table| try w.writeAll(table);
    return out.toOwnedSlice();
}

test "a glyf face opens at its instance and axes, which bend the outline" {
    const gpa = testing.allocator;
    // Weight 100 to 900 with an instance at 650, half of the way from 400. At
    // 900 the last two points of glyph 1 move by (32, -4) and (0, 6).
    const fvar = "\x00\x01\x00\x00\x00\x10\x00\x02\x00\x01\x00\x14\x00\x01\x00\x08" ++
        "wght\x00\x64\x00\x00\x01\x90\x00\x00\x03\x84\x00\x00\x00\x00\x01\x00" ++
        "\x01\x01\x00\x00\x02\x8a\x00\x00";
    const gvar = "\x00\x01\x00\x00\x00\x01\x00\x01\x00\x00\x00\x1c\x00\x03\x00\x00" ++
        "\x00\x00\x00\x1e\x00\x00\x00\x00\x00\x09\x00\x09\x40\x00" ++
        "\x80\x01\x00\x08\x00\x06\x00\x00\x02\x01\x02\x01\x01\x20\x00\x01\xfc\x06";
    const bytes = try testFont(&.{ "fvar", "gvar" }, &.{ fvar, gvar });
    defer gpa.free(bytes);

    var points: std.ArrayList(Point) = .empty;
    defer points.deinit(gpa);
    const regular: Outlines = try .init(bytes, 0, &.{});
    try testing.expectEqual(3, regular.glyphCount());
    try testing.expectEqual(2048, regular.unitsPerEm());
    try expectSegments(&.{}, try regular.load(gpa, 0, &points));
    try expectSegments(&.{
        .{ .move = .{ 6, 300 } },
        .{ .quad = .{ .control = .{ 11, 298 }, .to = .{ 15, 293.5 } } },
        .{ .quad = .{ .control = .{ 19, 289 }, .to = .{ 3, 289 } } },
        .close,
    }, try regular.load(gpa, 1, &points));
    try testing.expectError(error.InvalidGlyph, regular.load(gpa, 3, &points));

    const bent = [_]Segment{
        .{ .move = .{ 9, 300 } },
        .{ .quad = .{ .control = .{ 19, 298 }, .to = .{ 27, 292.5 } } },
        .{ .quad = .{ .control = .{ 35, 287 }, .to = .{ 3, 292 } } },
        .close,
    };
    const instance: Outlines = try .init(bytes, 1 << 16, &.{});
    try expectSegments(&bent, try instance.load(gpa, 1, &points));
    const axes = [_]variation.Axis{
        .{ .tag = "wght".*, .value = 400 },
        .{ .tag = "wght".*, .value = 650 },
    };
    const custom: Outlines = try .init(bytes, 0, &axes);
    try expectSegments(&bent, try custom.load(gpa, 1, &points));

    try testing.expectError(error.InvalidFaceIndex, init(bytes, 1, &.{}));
    try testing.expectError(error.InvalidFaceIndex, init(bytes, 2 << 16, &.{}));
}

test "a CFF face draws lines and cubics, and an empty glyph draws nothing" {
    // Glyph 1 starts at (-100, -50), arches to (0, -50) and drops by 100.
    const zero = "\x00\x00\x00\x00";
    const bytes = "OTTO\x00\x03\x00\x00\x00\x00\x00\x00" ++
        "head" ++ zero ++ "\x00\x00\x00\x3c\x00\x00\x00\x14" ++
        "maxp" ++ zero ++ "\x00\x00\x00\x50\x00\x00\x00\x06" ++
        "CFF " ++ zero ++ "\x00\x00\x00\x58\x00\x00\x00\x29" ++
        zero ++ zero ++ zero ++ zero ++ "\x00\x00\x03\xe8" ++
        "\x00\x00\x50\x00\x00\x02\x00\x00" ++
        "\x01\x00\x04\x01\x00\x01\x01\x01\x02A" ++
        "\x00\x01\x01\x01\x03\xa0\x11" ++ zero ++
        "\x00\x02\x01\x01\x02\x0f\x0e" ++
        "\x27\x59\x15\x8b\xef\xef\x8b\x8b\x27\x08\x27\x07\x0e";
    const outlines: Outlines = try .init(bytes, 0, &.{});
    var points: std.ArrayList(Point) = .empty;
    defer points.deinit(testing.allocator);
    try testing.expectEqual(2, outlines.glyphCount());
    try testing.expectEqual(1000, outlines.unitsPerEm());
    try expectSegments(&.{}, try outlines.load(testing.allocator, 0, &points));
    try expectSegments(&.{
        .{ .move = .{ -100, -50 } },
        .{ .cubic = .{ .control1 = .{ -100, 50 }, .control2 = .{ 0, 50 }, .to = .{ 0, -50 } } },
        .{ .line = .{ 0, -150 } },
        .close,
    }, try outlines.load(testing.allocator, 1, &points));
    try testing.expectError(error.InvalidGlyph, outlines.load(testing.allocator, 2, &points));
    const nan = [_]variation.Axis{.{ .tag = "none".*, .value = std.math.nan(f32) }};
    try testing.expectError(error.InvalidAxis, init(bytes, 0, &nan));
}
