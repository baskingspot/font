//! Glyph outline rows: face open, contour decoding, and segment iteration for
//! the static DejaVu face and the variable Roboto Flex subset.

const std = @import("std");

const font = @import("font");
const testingx = @import("testingx");

const fonts = @import("bench_fonts.zig");

pub fn benchmarkOutlinesInit(b: *testingx.B) !void {
    const gpa = b.allocator;
    const bytes = try fonts.load(b, gpa, "dejavu/DejaVuSans.ttf");
    defer gpa.free(bytes);
    var sink: u16 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const outlines: font.Outlines = try .init(b.blackBox(bytes), 0, &.{});
        sink +%= outlines.unitsPerEm();
    }
}

pub fn benchmarkLoad(b: *testingx.B) !void {
    const gpa = b.allocator;
    const bytes = try fonts.load(b, gpa, "dejavu/DejaVuSans.ttf");
    defer gpa.free(bytes);
    const outlines: font.Outlines = try .init(bytes, 0, &.{});
    const face: font.Face = try .init(bytes);
    const glyph = try face.glyphIndex('g');
    var points: std.ArrayList(font.Point) = .empty;
    defer points.deinit(gpa);
    // Reserve the point storage before the timed loop.
    _ = try outlines.load(gpa, glyph, &points);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const outline = try outlines.load(gpa, glyph, &points);
        sink +%= outline.points.len;
    }
}

pub fn benchmarkSegments(b: *testingx.B) !void {
    const gpa = b.allocator;
    const bytes = try fonts.load(b, gpa, "dejavu/DejaVuSans.ttf");
    defer gpa.free(bytes);
    const outlines: font.Outlines = try .init(bytes, 0, &.{});
    const face: font.Face = try .init(bytes);
    const glyph = try face.glyphIndex('g');
    var points: std.ArrayList(font.Point) = .empty;
    defer points.deinit(gpa);
    const outline = try outlines.load(gpa, glyph, &points);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var segments = outline.segments();
        while (segments.next()) |_| sink +%= 1;
    }
}

pub fn benchmarkVariableLoad(b: *testingx.B) !void {
    const gpa = b.allocator;
    const bytes = try fonts.load(b, gpa, "roboto-flex/RobotoFlex.subset.ttf");
    defer gpa.free(bytes);
    const axes = [_]font.variation.Axis{.{ .tag = "wght".*, .value = 700 }};
    const outlines: font.Outlines = try .init(bytes, 0, &axes);
    const face: font.Face = try .init(bytes);
    const glyph = try face.glyphIndex('g');
    var points: std.ArrayList(font.Point) = .empty;
    defer points.deinit(gpa);
    _ = try outlines.load(gpa, glyph, &points);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const outline = try outlines.load(gpa, glyph, &points);
        sink +%= outline.points.len;
    }
}
