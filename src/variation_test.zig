const std = @import("std");
const math = std.math;
const mem = std.mem;
const testing = std.testing;

const opentype = @import("opentype.zig");
const variation = @import("variation.zig");
const resolve = variation.resolveTables;

// wght 100:400:900, slnt -12:0:0. Two instances with PostScript names.
const fvar = "\x00\x01\x00\x00\x00\x10\x00\x02\x00\x02\x00\x14\x00\x02\x00\x0e" ++
    "wght\x00\x64\x00\x00\x01\x90\x00\x00\x03\x84\x00\x00\x00\x00\x01\x00" ++
    "slnt\xff\xf4\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x01\x01" ++
    "\x01\x02\x00\x00\x00\xfa\x00\x00\xff\xf4\x00\x00\xff\xff" ++
    "\x01\x03\x00\x00\x02\x8a\x00\x00\xff\xfa\x00\x00\xff\xff";

// wght maps +0.5 to +0.25, slnt maps -0.5 to -0.75.
const avar = "\x00\x01\x00\x00\x00\x00\x00\x02" ++
    "\x00\x04\xc0\x00\xc0\x00\x00\x00\x00\x00\x20\x00\x10\x00\x40\x00\x40\x00" ++
    "\x00\x04\xc0\x00\xc0\x00\xe0\x00\xd0\x00\x00\x00\x00\x00\x40\x00\x40\x00";

test "static and default faces, named instances and partial overrides" {
    const bytes = opentype.Fixture.make();
    const face: opentype.Font = try .init(&bytes);
    try testing.expectEqual(0, (try variation.resolve(&face, 0, &.{})).count);
    try testing.expectError(error.InvalidFaceIndex, variation.resolve(&face, 1, &.{}));
    const base = try resolve(fvar, avar, 0, &.{.{ .tag = "xxxx".*, .value = 5 }});
    try testing.expectEqualSlices(f32, &.{ 400, 0 }, base.design[0..base.count]);
    try testing.expectEqualSlices(i16, &.{ 0, 0 }, base.normalized[0..base.count]);
    const first = try resolve(fvar, null, 1, &.{});
    try testing.expectEqualSlices(i16, &.{ -8192, -16384 }, first.normalized[0..first.count]);
    const last = try resolve(fvar, avar, 2, &.{});
    try testing.expectEqualSlices(i16, &.{ 4096, -12288 }, last.normalized[0..last.count]);
    const partial = try resolve(fvar, avar, 2, &.{
        .{ .tag = "wght".*, .value = 300 },
        .{ .tag = "wght".*, .value = 775 },
    });
    try testing.expectEqualSlices(f32, &.{ 775, -6 }, partial.design[0..partial.count]);
    try testing.expectEqualSlices(i16, &.{ 10240, -12288 }, partial.normalized[0..partial.count]);
}

test "clamp before quantizing design coordinates to signed 16.16" {
    const high = try resolve(fvar, avar, 1, &.{
        .{ .tag = "wght".*, .value = math.floatMax(f32) },
        .{ .tag = "slnt".*, .value = 1 },
    });
    try testing.expectEqualSlices(i16, &.{ 16384, 0 }, high.normalized[0..2]);
    const low = try resolve(fvar, avar, 0, &.{
        .{ .tag = "wght".*, .value = -1 },
        .{ .tag = "slnt".*, .value = -0.5 / 65536.0 },
    });
    try testing.expectEqualSlices(f32, &.{ 100, -1.0 / 65536.0 }, low.design[0..2]);
    for ([_]f32{ math.nan(f32), math.inf(f32), -math.inf(f32) }) |value| {
        try testing.expectError(
            error.InvalidAxis,
            resolve(null, null, 0, &.{.{ .tag = "xxxx".*, .value = value }}),
        );
    }
}

test "HarfBuzz rounds fvar and avar ties upward independently of FreeType blends" {
    // One representable design step either side of +0.5 and -0.5 in F2DOT14.
    for ([_]f32{ -1, 0, 1 }, [_]i16{ 0, 1, 1 }, [_]i16{ -1, 0, 0 }) |step, weight, slant| {
        const axes = [_]variation.Axis{
            .{ .tag = "wght".*, .value = 400 + (500 + step) / 32768 },
            .{ .tag = "slnt".*, .value = (-24 + step) / 65536 },
        };
        const plain = try resolve(fvar, null, 0, &axes);
        try testing.expectEqualSlices(i16, &.{ weight, slant }, plain.normalized[0..2]);
        try testing.expectEqualSlices(i32, &.{ 2, -2 }, plain.blend[0..2]);
        // avar maps +1 to +0.5 and -1 to -1.5.
        const mapped = try resolve(fvar, avar, 0, &axes);
        try testing.expectEqualSlices(i16, &.{ weight, slant }, mapped.normalized[0..2]);
        try testing.expectEqualSlices(i32, &.{ 1, -3 }, mapped.blend[0..2]);
    }
}

test "reject truncated tables, invalid extents, duplicate axes and malformed instances" {
    for (0..fvar.len) |i| try testing.expectError(
        error.InvalidFont,
        resolve(fvar[0..i], null, 0, &.{}),
    );
    for (0..avar.len) |i| try testing.expectError(
        error.InvalidFont,
        resolve(fvar, avar[0..i], 0, &.{}),
    );
    try testing.expectError(error.InvalidFont, resolve(null, avar, 0, &.{}));
    try testing.expectError(error.InvalidFaceIndex, resolve(fvar, null, 3, &.{}));
    try testing.expectError(error.InvalidFaceIndex, resolve(fvar, null, 32768, &.{}));
    const cases = [_][2]u16{
        .{ 4, 15 },  .{ 8, 0 },    .{ 10, 19 },  .{ 12, 65535 },
        .{ 14, 13 }, .{ 20, 401 }, .{ 60, 901 },
    };
    for (cases) |bad| {
        var data = fvar.*;
        mem.writeInt(u16, data[bad[0]..][0..2], bad[1], .big);
        try testing.expectError(error.InvalidFont, resolve(&data, null, 1, &.{}));
    }
    var data = fvar.*;
    data[36..40].* = "wght".*;
    try testing.expectError(error.InvalidFont, resolve(&data, null, 0, &.{}));
}

test "last axis at capacity, instance without a PostScript name" {
    var data: [16 + 64 * 20 + 260]u8 = @splat(0);
    data[0..16].* = fvar[0..16].*;
    data[9] = 64;
    data[13] = 1;
    mem.writeInt(u16, data[14..16], 260, .big);
    for (0..64) |i| {
        const record = data[16 + 20 * i ..];
        record[0..20].* = fvar[16..36].*;
        record[3] = @intCast(32 + i);
        mem.writeInt(i32, data[1300 + i * 4 ..][0..4], 400 << 16, .big);
    }
    const result = try resolve(&data, null, 1, &.{.{ .tag = "wgh_".*, .value = 900 }});
    try testing.expectEqual(64, result.count);
    try testing.expectEqualSlices(i16, &.{ 0, 16384 }, result.normalized[62..64]);
}

test "avar requires ordered inputs, nondecreasing outputs and all three anchors" {
    for ([_][2]u16{
        .{ 6, 1 },
        .{ 8, 2 },
        .{ 10, 0 },
        .{ 16, 1 },
        .{ 18, 0 },
        .{ 20, 65535 },
        .{ 42, 1 },
    }) |bad| {
        var data = avar.*;
        mem.writeInt(u16, data[bad[0]..][0..2], bad[1], .big);
        try testing.expectError(error.InvalidFont, resolve(fvar, &data, 1, &.{}));
    }
    // Drop the weight map. The slant map after it still applies.
    const unmapped = avar[0..8] ++ "\x00\x00" ++ avar[26..];
    const identity = try resolve(fvar, unmapped, 2, &.{});
    try testing.expectEqualSlices(i16, &.{ 8192, -12288 }, identity.normalized[0..2]);
    var flat = avar.*;
    flat[20] = 0;
    try testing.expectEqual(0, (try resolve(fvar, &flat, 2, &.{})).normalized[0]);
}

test "unsupported formats and precision require native resolution" {
    var maps = avar.*;
    maps[1] = 2;
    try testing.expectError(error.UnsupportedVariation, resolve(fvar, &maps, 0, &.{}));
    for ([_]usize{ 1, 9, 31 }) |index| {
        var data = fvar.*;
        data[index] = 65;
        try testing.expectError(error.UnsupportedVariation, resolve(&data, null, 0, &.{}));
    }
}

test "non-default simple outlines use gvar, including cyclic sparse interpolation" {
    const bytes = opentype.Fixture.make();
    var face: opentype.Font = try .init(&bytes);
    const base = try resolve(fvar, null, 0, &.{.{ .tag = "wght".*, .value = 400 }});
    const varied = try resolve(fvar, null, 2, &.{});
    var scratch: [48]opentype.Point = undefined;
    try testing.expectEqual(8, (try variation.outline(&face, 2, &base, &scratch)).len);
    // Geist Serif has axes but no gvar. Its outlines never change.
    const plain = try variation.outline(&face, 1, &varied, &scratch);
    try testing.expectEqualSlices(opentype.Point, try face.outline(1, scratch[4..]), plain);

    // Supply a shared wght peak and shared points 2 and 3 for glyph 1.
    // At half weight, x deltas 16 and 0 interpolate around the closing
    // edge. The y references coincide but disagree, so neither propagates.
    const data = "\x00\x01\x00\x00\x00\x02\x00\x01\x00\x00\x00\x1c\x00\x03\x00\x00" ++
        "\x00\x00\x00\x20\x00\x00\x00\x00\x00\x09\x00\x09\x40\x00\x00\x00" ++
        "\x80\x01\x00\x08\x00\x06\x00\x00\x02\x01\x02\x01\x01\x20\x00\x01\xfc\x06";
    face.bytes = data;
    face.directory = "gvar\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x32";
    // The parent has no tuple. Scale the varied contour in glyph space,
    // then attach the unscaled copy at its last point.
    const attached = try variation.outline(&face, 2, &varied, &scratch);
    try testing.expectEqual(-0.5, attached[0].x);
    try testing.expectEqual(-3.5, attached[4].x);
    try testing.expectEqual(149, attached[4].y);
    try testing.expectError(
        error.BufferTooSmall,
        variation.outline(&face, 1, &varied, scratch[0..3]),
    );
    try testing.expectEqual(0, (try variation.outline(&face, 0, &varied, &scratch)).len);
    try testing.expectEqualSlices(opentype.Point, &.{
        .{ .x = 9, .y = 300, .on_curve = true, .end_contour = false },
        .{ .x = 19, .y = 298, .on_curve = false, .end_contour = false },
        .{ .x = 35, .y = 287, .on_curve = false, .end_contour = false },
        .{ .x = 3, .y = 292, .on_curve = true, .end_contour = true },
    }, try variation.outline(&face, 1, &varied, &scratch));

    // Move the peak to one F2DOT14 step. avar halves each input, so
    // consecutive 16.16 positions hit quarter steps, then leave the tuple.
    var narrow = data.*;
    narrow[28..30].* = .{ 0, 1 };
    face.bytes = &narrow;
    for ([_]f32{ 19, 27, 27, 35, 35, 43, 43, 51, 51, 19 }, 0..) |x, i| {
        const weight = 400 + @as(f32, @floatFromInt(i)) * 500 / 65536;
        const coords = try resolve(fvar, avar, 0, &.{.{ .tag = "wght".*, .value = weight }});
        const points = try variation.outline(&face, 1, &coords, &scratch);
        try testing.expectEqual(x, points[2].x);
    }
    for ([_]u8{ 0, 6 }) |step| {
        var malformed = data.*;
        malformed[43] = step;
        face.bytes = &malformed;
        try testing.expectError(error.InvalidFont, variation.outline(&face, 1, &varied, &scratch));
    }
}

test "vary each child in glyph space and move only the selected component" {
    const bytes = opentype.Fixture.make();
    var face: opentype.Font = try .init(&bytes);
    var glyf = face.glyf[0..50].*;
    // Inherit the first child's pen (-6). Mix signed byte and word offsets.
    @memcpy(glyf[36..], "\x02\x22\x00\x01\xfe\x03\x00\x03\x00\x01\x01\x00\xff\x00");
    face.glyf = &glyf;
    const varied = try resolve(fvar, null, 2, &.{});
    // At half weight the child's single reference shifts the contour by
    // (10,-5). Only component 1 receives (-3.5,4.5), rounded to (-3,5).
    const header = "\x00\x01\x00\x00\x00\x02\x00\x01\x00\x00\x00\x1c\x00\x03\x00\x00" ++
        "\x00\x00\x00\x20\x00\x00\x00\x00\x00\x08\x00\x10\x40\x00\x00\x00";
    const tuple = "\x00\x01\x00\x08\x00\x07\x20\x00\x01\x00";
    var data = (header ++ tuple ++ "\x00\x00\x14\x00\xf6\x00" ++ tuple ++
        "\x01\x00\xf9\x00\x09\x00").*;
    face.bytes = &data;
    face.directory = "gvar\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x40";
    var scratch: [48]opentype.Point = undefined;
    try testing.expectError(
        error.BufferTooSmall,
        variation.outline(&face, 2, &varied, scratch[0..7]),
    );
    const points = try variation.outline(&face, 2, &varied, &scratch);
    try testing.expectEqual(8, points.len);
    try testing.expectEqual(14, points[0].x);
    try testing.expectEqual(298, points[0].y);
    try testing.expectEqual(266, points[7].x);
    try testing.expectEqual(33, points[7].y);
    // Move left phantoms instead. The parent's has no effect because the
    // first child supplies the pen, but its component stays put.
    data[58] = 2;
    const inherited = try variation.outline(&face, 2, &varied, &scratch);
    try testing.expectEqual(14, inherited[0].x);
    try testing.expectEqual(269, inherited[7].x);
    try testing.expectEqual(28, inherited[7].y);
    data[58] = 1;
    // The child's contour stays put while its pen moves right by 10, so
    // both copies end up 20 to the left of where they were.
    data[42] = 4;
    const shifted = try variation.outline(&face, 2, &varied, &scratch);
    try testing.expectEqual(-6, shifted[0].x);
    try testing.expectEqual(303, shifted[0].y);
    try testing.expectEqual(246, shifted[7].x);
    data[42] = 0;
    glyf[46..48].* = .{ 0x80, 0 };
    try testing.expectError(
        error.UnsupportedVariation,
        variation.outline(&face, 2, &varied, &scratch),
    );
    glyf[43] = 1; // Word point numbers are unsigned, not signed offsets.
    data[27] = 8;
    try testing.expectError(error.InvalidFont, variation.outline(&face, 2, &varied, &scratch));
    glyf[43] = 3;
    glyf[46..48].* = .{ 1, 0 };
    try testing.expectEqual(269, (try variation.outline(&face, 2, &varied, &scratch))[7].x);

    // A second axis halves 32767/65536. Round the scalar to 16384/65536
    // before multiplying by 2, or the component misses its half-unit tie.
    data[27] = 16;
    data[30] = 0xc0;
    data[60] = 2;
    const weight = 400 + 32767.0 * 500 / 65536.0;
    const near = try resolve(fvar, null, 2, &.{.{ .tag = "wght".*, .value = weight }});
    try testing.expectEqual(265, (try variation.outline(&face, 2, &near, &scratch))[7].x);
}

test "vary scaled offsets before aligning a rotated component by point" {
    const bytes = opentype.Fixture.make();
    var face: opentype.Font = try .init(&bytes);
    const varied = try resolve(fvar, null, 2, &.{});
    var glyf: [60]u8 = undefined;
    @memcpy(glyf[0..36], face.glyf[0..36]);
    // Scale both the first child and its offset by (0.5, 1.5). Rotate
    // the second child 90 degrees and align its point 0 to parent point 3.
    @memcpy(glyf[36..], "\x08\x62\x00\x01\xfe\x03\x20\x00\x60\x00" ++
        "\x00\x80\x00\x01\x03\x00\x00\x00\x40\x00\xc0\x00\x00\x00");
    face.glyf = &glyf;
    face.loca = &.{ 0, 0, 0, 0, 0, 13, 0, 30 };
    // At half weight move the child by (10,-5), the first offset by
    // (-4,4.5), and ignore (15,-25) on the point-attached component.
    face.bytes = "\x00\x01\x00\x00\x00\x02\x00\x01\x00\x00\x00\x1c\x00\x03\x00\x00" ++
        "\x00\x00\x00\x20\x00\x00\x00\x00\x00\x08\x00\x11\x40\x00\x00\x00" ++
        "\x00\x01\x00\x08\x00\x07\x20\x00\x01\x00\x00\x00\x14\x00\xf6\x00" ++
        "\x00\x01\x00\x08\x00\x0a\x20\x00\x02\x01\x00\x01\x01\xf8\x1e\x01\x09\xce";
    face.directory = "gvar\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x42";
    var scratch: [48]opentype.Point = undefined;
    try testing.expectError(
        error.BufferTooSmall,
        variation.outline(&face, 2, &varied, scratch[0..7]),
    );
    // FreeType 2.13.2, unhinted at one pixel per design unit.
    const expected = [_][2]f32{
        .{ 2, 454.5 }, .{ 4.5, 451.5 }, .{ 8.5, 438 },  .{ 0.5, 438 },
        .{ 0.5, 438 }, .{ 2.5, 443 },   .{ 11.5, 451 }, .{ 11.5, 435 },
    };
    const points = try variation.outline(&face, 2, &varied, &scratch);
    for (points, expected, 0..) |point, xy, i| {
        try testing.expectEqual(xy[0], point.x);
        try testing.expectEqual(xy[1], point.y);
        try testing.expectEqual(i == 3 or i == 7, point.end_contour);
    }
    glyf[51] = 4;
    try testing.expectError(
        error.UnsupportedComponent,
        variation.outline(&face, 2, &varied, &scratch),
    );
    glyf[51] = 8;
    try testing.expectError(error.InvalidFont, variation.outline(&face, 2, &varied, &scratch));
}

test "a varied composite keeps the parts of every open parent" {
    const bytes = opentype.Fixture.make();
    var face: opentype.Font = try .init(&bytes);
    const varied = try resolve(fvar, null, 2, &.{});
    // No glyph has tuples, but every part still passes through scratch.
    face.bytes = "\x00\x01\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00\x03\x00\x00" ++
        "\x00\x00\x00\x1c\x00\x00\x00\x00\x00\x00\x00\x00";
    face.directory = "gvar\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x1c";
    // Glyph 2 includes glyph 1 100 times, moved right by 1 more each time.
    // Glyph 1 includes a triangle from glyph 0 twice, moved up by 0 and 5.
    const triangle = "\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x00" ++
        "\x31\x33\x35\x01\x01\x00";
    const pair = "\xff\xff\x00\x00\x00\x00\x00\x00\x00\x00" ++
        "\x00\x22\x00\x00\x00\x00\x00\x02\x00\x00\x00\x05";
    const count = 100;
    const first = triangle.len;
    const second = first + pair.len;
    var glyf: [second + 10 + 6 * count]u8 = @splat(0);
    @memcpy(glyf[0..first], triangle);
    @memcpy(glyf[first..second], pair);
    glyf[second..][0..2].* = .{ 255, 255 };
    for (0..count) |i| {
        const flags: u8 = if (i + 1 < count) 0x22 else 2;
        glyf[second + 10 + 6 * i ..][0..6].* = .{ 0, flags, 0, 1, @intCast(i), 0 };
    }
    face.glyf = &glyf;
    face.loca = &.{ 0, 0, 0, first / 2, 0, second / 2, glyf.len / 2 >> 8, glyf.len / 2 & 255 };
    face.hmtx = "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    var scratch: [6 * count + 300]opentype.Point = undefined;
    try testing.expectError(
        error.BufferTooSmall,
        variation.outline(&face, 2, &varied, scratch[0 .. 6 * count]),
    );
    const points = try variation.outline(&face, 2, &varied, &scratch);
    try testing.expectEqual(6 * count, points.len);
    for (points, 0..) |point, i| {
        const part: f32 = @floatFromInt(i / 6);
        const up: f32 = if (i % 6 < 3) 0 else 5;
        // The triangle is (0, 0), (1, 0), (1, 1).
        try testing.expectEqual(part + @as(f32, if (i % 3 == 0) 0 else 1), point.x);
        try testing.expectEqual(up + @as(f32, if (i % 3 == 2) 1 else 0), point.y);
    }
}
