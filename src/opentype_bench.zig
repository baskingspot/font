//! Face parsing and sfnt table reads: directory open, cmap lookup, advance,
//! and contour decoding. The face bytes stay borrowed during each row.

const font = @import("font");
const testingx = @import("testingx");

const fonts = @import("bench_fonts.zig");

const ascii: []const u8 = "The quick brown fox jumps over the lazy dog. 0123456789";

pub fn benchmarkFaceInit(b: *testingx.B) !void {
    const gpa = b.allocator;
    const bytes = try fonts.load(b, gpa, "dejavu/DejaVuSans.ttf");
    defer gpa.free(bytes);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const face: font.Face = try .init(b.blackBox(bytes));
        sink +%= face.glyph_count;
    }
}

pub fn benchmarkGlyphIndex(b: *testingx.B) !void {
    const gpa = b.allocator;
    const bytes = try fonts.load(b, gpa, "dejavu/DejaVuSans.ttf");
    defer gpa.free(bytes);
    const face: font.Face = try .init(bytes);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const text = b.blackBox(ascii);
        for (text) |byte| sink +%= try face.glyphIndex(byte);
    }
}

pub fn benchmarkAdvance(b: *testingx.B) !void {
    const gpa = b.allocator;
    const bytes = try fonts.load(b, gpa, "dejavu/DejaVuSans.ttf");
    defer gpa.free(bytes);
    const face: font.Face = try .init(bytes);
    var ids: [ascii.len]u16 = undefined;
    for (ascii, 0..) |byte, i| ids[i] = try face.glyphIndex(byte);
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const glyphs = b.blackBox(&ids);
        for (glyphs.*) |id| sink +%= try face.advance(id);
    }
}

pub fn benchmarkOutline(b: *testingx.B) !void {
    const gpa = b.allocator;
    const bytes = try fonts.load(b, gpa, "dejavu/DejaVuSans.ttf");
    defer gpa.free(bytes);
    const face: font.Face = try .init(bytes);
    const glyph = try face.glyphIndex('A');
    var scratch: [512]font.Point = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const points = try face.outline(glyph, &scratch);
        sink +%= points.len;
    }
}
