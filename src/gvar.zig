//! TrueType contours and component offsets. Each tuple interpolates from the original
//! contours, never from the partial sum of earlier tuples.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const Blend = @import("Blend.zig");
const ot = @import("opentype.zig");
const next = ot.next;
const Point = ot.Point;
const range = ot.range;
const read = ot.read;
const take = ot.take;

pub const Error = ot.Error || error{UnsupportedVariation};

/// Points moved by all tuples of one glyph, including its components.
/// Google Sans Flex, with 239 tuples on some letters, stays below 2^18.
pub const work_max = 1 << 22;

/// Returns the movement of the left phantom, where the horizontal pen starts.
/// The caller subtracts it once, after assembling the whole glyph.
/// Scratch must not overlap points. It needs twice their number and a few
/// more. Charge work with the points moved, and fail when it runs out.
pub fn apply(
    data: []const u8,
    glyph_count: u16,
    glyph: u16,
    coords: []const i32,
    points: []Point,
    scratch: []Point,
    work: *usize,
) Error!f32 {
    assert(glyph < glyph_count);
    if (try read(u32, data, 0) != 0x10000) return error.UnsupportedVariation;
    if (try read(u16, data, 4) != coords.len) return error.InvalidFont;
    const shared_count: usize = try read(u16, data, 6);
    const shared_offset = try read(u32, data, 8);
    if (try read(u16, data, 12) != glyph_count) return error.InvalidFont;
    const flags = try read(u16, data, 14);
    if (flags > 1) return error.UnsupportedVariation;
    const base = try read(u32, data, 16);
    const width: usize = if (flags == 1) 4 else 2;
    const first = 20 + width * (@as(usize, glyph_count) + 1);
    if (base < first or base > data.len) return error.InvalidFont;
    if (shared_count > 4096 or (shared_count != 0 and shared_offset < first))
        return error.InvalidFont;
    const shared = try range(data, shared_offset, shared_count * coords.len * 2);
    const pair = data[20 + width * glyph ..];
    const begin: usize = if (flags == 1) try read(
        u32,
        pair,
        0,
    ) else @as(usize, try read(u16, pair, 0)) * 2;
    const end: usize = if (flags == 1) try read(
        u32,
        pair,
        4,
    ) else @as(usize, try read(u16, pair, 2)) * 2;
    if (end < begin or end > data.len - base) return error.InvalidFont;
    if (begin == end) return 0;
    if (shared.len != 0 and shared_offset < base + end and
        base + begin < shared_offset + shared.len)
        return error.InvalidFont;
    return tuples(data[base..][begin..end], shared, coords, points, scratch, work);
}

fn tuples(
    data: []const u8,
    shared: []const u8,
    coords: []const i32,
    points: []Point,
    scratch: []Point,
    work: *usize,
) Error!f32 {
    const flags = try read(u16, data, 0);
    const count = flags & 0xfff;
    if (flags & 0x7000 != 0) return error.UnsupportedVariation;
    const offset = try read(u16, data, 2);
    if (offset < 4 or offset > data.len) return error.InvalidFont;
    var headers = data[4..offset];
    var payload = data[offset..];
    const total = points.len + 4; // Horizontal and vertical phantom pairs.
    var buffer: std.heap.FixedBufferAllocator = .init(std.mem.sliceAsBytes(scratch));
    const sum = try alloc(&buffer, [2]f32, points.len);
    const deltas = try alloc(&buffer, ?f32, total);
    const common = try alloc(&buffer, u16, total);
    const private = try alloc(&buffer, u16, total);
    const indices = if (flags & 0x8000 != 0) try numbers(&payload, total, common) else null;
    @memset(sum, .{ 0, 0 });
    var origin: f32 = 0;
    for (0..count) |_| {
        var bytes = try take(&payload, try next(u16, &headers));
        const index = try next(u16, &headers);
        if (index & 0x1000 != 0) return error.UnsupportedVariation;
        const scale = try scalar(&headers, index, shared, coords);
        // Most tuples of a font with many axes don't reach this instance.
        if (scale == 0) continue;
        if (total > work.*) return error.OutlineTooComplex;
        work.* -= total;
        const selection = if (index & 0x2000 != 0) try numbers(&bytes, total, private) else indices;
        inline for (.{ "x", "y" }, 0..) |axis, dim| {
            try unpack(&bytes, selection, deltas);
            if (dim == 0) origin += scale * (deltas[points.len] orelse 0);
            if (selection != null) interpolate(axis, points, deltas[0..points.len]);
            for (sum, deltas[0..points.len]) |*total_delta, delta|
                total_delta[dim] += scale * (delta orelse 0);
        }
        if (bytes.len != 0) return error.UnsupportedVariation;
    }
    for (points, 0..) |*p, i| {
        p.x += sum[i][0];
        p.y += sum[i][1];
    }
    return origin;
}

fn alloc(buffer: *std.heap.FixedBufferAllocator, comptime T: type, count: usize) Error![]T {
    return buffer.allocator().alloc(T, count) catch error.BufferTooSmall;
}

fn scalar(headers: *[]const u8, index: u16, shared: []const u8, coords: []const i32) Error!f32 {
    const size = coords.len * 2;
    const peaks = if (index & 0x8000 != 0) try take(
        headers,
        size,
    ) else try range(shared, (index & 0xfff) * size, size);
    const region = if (index & 0x4000 != 0) try take(headers, size * 2) else null;
    var scale: i64 = 65536;
    var participating = false;
    for (coords, 0..) |coord, i| {
        const peak = try fixed(peaks, i * 2);
        const start = if (region) |r| try fixed(r, i * 2) else @min(0, peak);
        const end = if (region) |r| try fixed(r, size + i * 2) else @max(0, peak);
        if (start < -65536 or end > 65536 or start > peak or peak > end) return error.InvalidFont;
        if (peak == 0) continue;
        participating = true;
        if (start < 0 and end > 0) return error.UnsupportedVariation;
        scale = Blend.scale(scale, coord, start, peak, end);
    }
    if (!participating) return error.UnsupportedVariation;
    return @as(f32, @floatFromInt(scale)) / 65536;
}

fn fixed(bytes: []const u8, offset: usize) Error!i32 {
    return @as(i32, try read(i16, bytes, offset)) * 4;
}

fn float(value: i32) f32 {
    return @floatFromInt(value);
}

// A zero count denotes all points, including all four phantoms.
fn numbers(bytes: *[]const u8, total: usize, storage: []u16) Error!?[]const u16 {
    const first = try next(u8, bytes);
    if (first == 0) return null;
    const count: usize = if (first < 128) first else @as(
        usize,
        first & 127,
    ) * 256 + try next(u8, bytes);
    if (count == 0 or count > total) return error.InvalidFont;
    var used: usize = 0;
    var index: u32 = 0;
    while (used < count) {
        const control = try next(u8, bytes);
        const length = (control & 127) + 1;
        if (length > count - used) return error.InvalidFont;
        for (storage[used..][0..length]) |*slot| {
            const step = if (control < 128) try next(u8, bytes) else try next(u16, bytes);
            if (used != 0 and step == 0) return error.InvalidFont;
            index += step;
            if (index >= total) return error.InvalidFont;
            slot.* = @intCast(index);
            used += 1;
        }
    }
    return storage[0..count];
}

fn unpack(bytes: *[]const u8, indices: ?[]const u16, deltas: []?f32) Error!void {
    const count = if (indices) |list| list.len else deltas.len;
    if (indices != null) @memset(deltas, null);
    var used: usize = 0;
    while (used < count) {
        const control = try next(u8, bytes);
        const length = (control & 63) + 1;
        if (length > count - used) return error.InvalidFont;
        for (used..used + length) |i| {
            deltas[if (indices) |list| list[i] else i] = switch (control >> 6) {
                0 => float(try next(i8, bytes)),
                1 => float(try next(i16, bytes)),
                2 => 0,
                3 => return error.UnsupportedVariation,
                else => unreachable,
            };
        }
        used += length;
    }
}

// IUP closes each contour cyclically. No references means no movement;
// a single reference shifts the whole contour by the same amount.
fn interpolate(comptime axis: []const u8, points: []const Point, deltas: []?f32) void {
    var start: usize = 0;
    var first: ?usize = null;
    var last: usize = undefined;
    for (points, 0..) |point, i| {
        if (deltas[i] != null) {
            if (first != null) {
                fill(axis, points, deltas, last, i, last + 1, i);
            } else first = i;
            last = i;
        }
        if (!point.end_contour) continue;
        if (first) |ref| {
            fill(axis, points, deltas, last, ref, last + 1, i + 1);
            fill(axis, points, deltas, last, ref, start, ref);
        }
        first = null;
        start = i + 1;
    }
    assert(start == points.len);
}

fn fill(
    comptime axis: []const u8,
    points: []const Point,
    deltas: []?f32,
    a: usize,
    b: usize,
    start: usize,
    end: usize,
) void {
    if (start == end) return;
    const ordered = @field(points[a], axis) <= @field(points[b], axis);
    const lo = if (ordered) a else b;
    const hi = if (ordered) b else a;
    const x = @field(points[lo], axis);
    const y = @field(points[hi], axis);
    const dx = deltas[lo].?;
    const dy = deltas[hi].?;
    for (start..end) |i| {
        const value = @field(points[i], axis);
        deltas[i] = if (x == y and dx != dy)
            0
        else if (value <= x)
            dx
        else if (value >= y)
            dy
        else
            dx + (dy - dx) * (value - x) / (y - x);
    }
}

test "long offsets, embedded intermediate peak and private all-points run" {
    const data = "\x00\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x01\x00\x01" ++
        "\x00\x00\x00\x1c\x00\x00\x00\x00\x00\x00\x00\x14" ++
        "\x00\x01\x00\x0e\x00\x06\xe0\x00\x20\x00\x00\x00\x40\x00" ++
        "\x00\x40\xff\x00\x83\x84";
    var points = [_]Point{.{ .x = 5, .y = 7, .on_curve = true, .end_contour = true }};
    var scratch: [16]Point = undefined;
    var work: usize = 5;
    for (0..data.len) |i| {
        work = 5;
        const result = apply(data[0..i], 1, 0, &.{49152}, &points, &scratch, &work);
        try testing.expectError(error.InvalidFont, result);
    }
    work = 5;
    try testing.expectError(
        error.BufferTooSmall,
        apply(data, 1, 0, &.{49152}, &points, scratch[0..4], &work),
    );
    try testing.expectEqual(0, try apply(data, 1, 0, &.{49152}, &points, &scratch, &work));
    try testing.expectEqual(-123, points[0].x);
    try testing.expectEqual(7, points[0].y);
    // One point and four phantoms used all the work.
    try testing.expectError(
        error.OutlineTooComplex,
        apply(data, 1, 0, &.{49152}, &points, &scratch, &work),
    );
    // Move the same delta to the left phantom by removing the visible point.
    var phantom = data.*;
    phantom[46] = 0x82;
    phantom[47] = 0x83;
    work = 4;
    try testing.expectEqual(-64, try apply(&phantom, 1, 0, &.{8192}, &.{}, &scratch, &work));
}

test "tuple runs cannot borrow from the next tuple or partially apply on error" {
    const data = "\x00\x02\x00\x0c\x00\x04\x00\x00\x00\x04\x00\x00" ++
        "\x84\x00\x0a\x83\x84\x00\x0a\x83";
    var points = [_]Point{.{ .x = 5, .y = 7, .on_curve = true, .end_contour = true }};
    var scratch: [16]Point = undefined;
    var work: usize = work_max;
    for ([_][2]u8{ .{ 5, 3 }, .{ 16, 0x85 }, .{ 11, 1 } }) |bad| {
        var bytes = data.*;
        bytes[bad[0]] = bad[1];
        const result = tuples(&bytes, "\x40\x00", &.{8192}, &points, &scratch, &work);
        try testing.expectError(error.InvalidFont, result);
        try testing.expectEqual(7, points[0].y);
    }
    try testing.expectEqual(0, try tuples(data, "\x40\x00", &.{32768}, &points, &scratch, &work));
    try testing.expectEqual(17, points[0].y);
}

test "more tuples than any one master, as in Google Sans Flex" {
    // Each of 300 tuples raises the point by 1 at its peak.
    const count = 300;
    var data: [4 + 8 * count]u8 = undefined;
    @memcpy(data[0..4], "\x01\x2c\x04\xb4");
    for (0..count) |i| {
        @memcpy(data[4 + 4 * i ..][0..4], "\x00\x04\x00\x00");
        @memcpy(data[4 + 4 * count + 4 * i ..][0..4], "\x84\x00\x01\x83");
    }
    var points = [_]Point{.{ .x = 5, .y = 7, .on_curve = true, .end_contour = true }};
    var scratch: [16]Point = undefined;
    var work: usize = work_max;
    _ = try tuples(&data, "\x40\x00", &.{65536}, &points, &scratch, &work);
    try testing.expectEqual(5, points[0].x);
    try testing.expectEqual(307, points[0].y);
}
