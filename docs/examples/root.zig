//! Examples for the guide, compiled as a separate consumer of the font package.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const testing = std.testing;

const font = @import("font");

fn readFont(name: []const u8) ![]u8 {
    const root = testing.environ.getPosix("TEST_FONTS") orelse "/usr/share/fonts/truetype";
    const dir = try Io.Dir.cwd().openDir(testing.io, root, .{});
    defer dir.close(testing.io);
    return dir.readFileAlloc(
        testing.io,
        name,
        testing.allocator,
        .limited(32 << 20),
    ) catch |err| {
        print("cannot read {s}/{s}\n", .{ root, name });
        return err;
    };
}

test "create a shaper and shape one run" {
    const bytes = try readFont("dejavu/DejaVuSans.ttf");
    defer testing.allocator.free(bytes);

    var shaper: font.Shaper = try .init(bytes, 0);
    defer shaper.deinit(testing.allocator);

    var storage: [16]font.Shaper.Glyph = undefined;
    const glyphs = try shaper.shape(testing.allocator, "Hello", 16, &storage);
    try testing.expectEqual(@as(usize, 5), glyphs.len);
    try testing.expectEqual(@as(u32, 0), glyphs[0].cluster);
    try testing.expect(glyphs[0].x_advance > 0);
    try testing.expectEqual(@as(i32, 0), glyphs[0].y_advance);

    const missing = try shaper.missingGlyph(4, 16);
    try testing.expectEqual(@as(u32, 0), missing.id);
    try testing.expectEqual(@as(u32, 4), missing.cluster);
}

test "split a line into runs" {
    const bytes = try readFont("dejavu/DejaVuSans.ttf");
    defer testing.allocator.free(bytes);

    var shaper: font.Shaper = try .init(bytes, 0);
    defer shaper.deinit(testing.allocator);

    const text = "AБ";
    var glyphs: std.ArrayList(font.Shaper.Glyph) = .empty;
    defer glyphs.deinit(testing.allocator);
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    var storage: [64]font.Shaper.Glyph = undefined;
    while (it.i < text.len) {
        const start = it.i;
        var run: font.Shaper.Run = .next(&it, 16);
        run.style.features = &.{.{ .tag = "liga".*, .value = 0 }};
        const shaped = try shaper.shapeRange(
            testing.allocator,
            text,
            .{ .start = start, .end = it.i },
            run,
            &storage,
        );
        try glyphs.appendSlice(testing.allocator, shaped);
    }
    try testing.expectEqual(@as(usize, 2), glyphs.items.len);
    try testing.expectEqual(@as(u32, 0), glyphs.items[0].cluster);
    try testing.expectEqual(@as(u32, 1), glyphs.items[1].cluster);
    try testing.expectError(
        error.MixedScripts,
        shaper.shape(testing.allocator, text, 16, &storage),
    );
}

test "set features and a language" {
    const bytes = try readFont("jetbrains-mono/JetBrainsMono-Regular.ttf");
    defer testing.allocator.free(bytes);

    const face: font.Face = try .init(bytes);
    var shaper: font.Shaper = try .init(bytes, 0);
    defer shaper.deinit(testing.allocator);

    const text = "a != 0 r ->";
    var storage: [16]font.Shaper.Glyph = undefined;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    var run: font.Shaper.Run = .next(&it, 20);
    const plain = try shaper.shapeRun(testing.allocator, text, run, &storage);
    const zero = try face.glyphIndex('0');
    try testing.expectEqual(zero, plain[5].id);

    run.style.features = &.{
        .{ .tag = "liga".*, .value = 0 },
        .{ .tag = "calt".*, .value = 0 },
        .{ .tag = "zero".* },
    };
    const language: font.Language = .parse("sr");
    run.style.language = language;
    const styled = try shaper.shapeRun(testing.allocator, text, run, &storage);
    try testing.expect(styled[5].id != zero);

    const tags = language.slice();
    try testing.expectEqual(@as(usize, 1), tags.len);
    try testing.expectEqualSlices(u8, "SRB ", &tags[0]);
}

test "read scaled and font-unit metrics" {
    const bytes = try readFont("dejavu/DejaVuSans.ttf");
    defer testing.allocator.free(bytes);

    var shaper: font.Shaper = try .init(bytes, 0);
    defer shaper.deinit(testing.allocator);

    const metrics = try shaper.metrics(32);
    try testing.expectEqual(@as(i32, 1901), metrics.ascender);
    try testing.expectEqual(@as(i32, -483), metrics.descender);
    try testing.expectEqual(@as(i32, 0), metrics.line_gap);
    const line_height = metrics.ascender - metrics.descender + metrics.line_gap;
    try testing.expectEqual(@as(i32, 2384), line_height);

    const flex = try readFont("roboto-flex/RobotoFlex.subset.ttf");
    defer testing.allocator.free(flex);
    var variable: font.Shaper = try .init(flex, 0);
    defer variable.deinit(testing.allocator);
    const units = try variable.unitMetrics();
    try testing.expectEqual(@as(f32, 1052), units.x_height.?);
}

test "load glyph outlines and walk segments" {
    const bytes = try readFont("dejavu/DejaVuSans.ttf");
    defer testing.allocator.free(bytes);

    const face: font.Face = try .init(bytes);
    const outlines: font.Outlines = try .init(bytes, 0, &.{});
    try testing.expectEqual(@as(u16, 2048), outlines.unitsPerEm());
    try testing.expectEqual(face.glyph_count, outlines.glyphCount());

    var points: std.ArrayList(font.Point) = .empty;
    defer points.deinit(testing.allocator);
    const glyph = try face.glyphIndex('A');
    const outline = try outlines.load(testing.allocator, glyph, &points);
    try testing.expect(outline.points.len > 0);
    try testing.expectEqual(font.Outlines.Outline.Curves.quadratic, outline.curves);

    var segments = outline.segments();
    var moves: usize = 0;
    while (segments.next()) |segment| {
        switch (segment) {
            .move => {
                moves += 1;
            },
            .line, .quad, .cubic, .close => {},
        }
    }
    try testing.expect(moves >= 1);
}

test "apply variable axes to shaping and outlines" {
    const bytes = try readFont("roboto-flex/RobotoFlex.subset.ttf");
    defer testing.allocator.free(bytes);

    const axes = [_]font.variation.Axis{
        .{ .tag = "wght".*, .value = 700 },
    };
    var shaper: font.Shaper = try .initWithAxes(bytes, 0, &axes);
    defer shaper.deinit(testing.allocator);
    var storage: [4]font.Shaper.Glyph = undefined;
    const glyphs = try shaper.shape(testing.allocator, "A", 32, &storage);
    try testing.expectEqual(@as(usize, 1), glyphs.len);
    try testing.expect(glyphs[0].id != 0);

    const outlines: font.Outlines = try .init(bytes, 0, &axes);
    const face: font.Face = try .init(bytes);
    const glyph = try face.glyphIndex('A');
    var points: std.ArrayList(font.Point) = .empty;
    defer points.deinit(testing.allocator);
    const outline = try outlines.load(testing.allocator, glyph, &points);
    try testing.expect(outline.points.len > 0);
}

test "read faces, tables, and nominal glyphs" {
    const bytes = try readFont("dejavu/DejaVuSans.ttf");
    defer testing.allocator.free(bytes);

    const face: font.Face = try .init(bytes);
    try testing.expectEqual(@as(u16, 2048), face.units_per_em);
    const glyph = try face.glyphIndex('A');
    try testing.expectEqual(@as(u16, 36), glyph);
    try testing.expectEqual(@as(u16, 1401), try face.advance(glyph));
    _ = try face.rawBearing(glyph);
    const head = try face.table("head");
    try testing.expect(head.len >= 54);

    var scratch: [128]font.Point = undefined;
    const points = try face.outline(glyph, &scratch);
    try testing.expect(points.len > 0);

    var simple: [8]font.Glyph = undefined;
    const run = try font.shapeSimple(&face, "A", &simple);
    try testing.expectEqual(@as(usize, 1), run.glyphs.len);
    try testing.expectEqual(@as(u64, 1401), run.x_advance);
}

test "decode a CBLC strike" {
    const bytes = try readFont("noto/NotoColorEmoji.ttf");
    defer testing.allocator.free(bytes);

    var shaper: font.Shaper = try .init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var storage: [4]font.Shaper.Glyph = undefined;
    const glyphs = try shaper.shape(testing.allocator, "😀", 32, &storage);
    const glyph_id = glyphs[0].id;

    const strike: font.color.Strike = try .init(bytes, 0);
    var scratch: font.color.Scratch = undefined;
    const out = try testing.allocator.alloc(u8, font.color.pixels_max);
    defer testing.allocator.free(out);
    const bitmap = try strike.render(glyph_id, &scratch, out);
    try testing.expect(strike.ppem > 0);
    try testing.expect(bitmap.width > 0);
    try testing.expect(bitmap.height > 0);
    try testing.expectEqual(@as(usize, bitmap.width) * 4, bitmap.stride);
    try testing.expectEqual(bitmap.stride * @as(usize, bitmap.height), bitmap.pixels.len);
}
