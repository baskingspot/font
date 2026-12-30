//! Share instance resolution between shaping and painting.

const std = @import("std");
const math = std.math;
const mem = std.mem;

const gvar = @import("gvar.zig");
const opentype = @import("opentype.zig");

pub const deltas = @import("deltas.zig");

pub const max_axes = 64;
pub const Axis = struct { tag: [4]u8, value: f32 };
pub const Error = error{ InvalidFont, InvalidFaceIndex, InvalidAxis, UnsupportedVariation };

/// Only the first count entries are meaningful, in fvar order. Design units
/// are quantized to 16.16 for FreeType; normalized coordinates are F2DOT14.
pub const Coordinates = struct {
    count: usize,
    non_default: bool,
    design: [max_axes]f32,
    normalized: [max_axes]i16,
    // FreeType keeps 16.16 through avar and gvar. Rounding to HarfBuzz's
    // F2DOT14 here can move a narrow tuple all the way to its peak.
    blend: [max_axes]i32,

    pub const empty: Coordinates = .{
        .count = 0,
        .non_default = false,
        .design = undefined,
        .normalized = undefined,
        .blend = undefined,
    };
};

/// Pass coordinates resolved for this face. As with Face.outline, discard
/// scratch on error. A varied glyph also works in scratch, which needs about
/// three times its points. Never retry a failed variation at default coordinates.
pub fn outline(
    face: *const opentype.Font,
    glyph: u16,
    coords: *const Coordinates,
    scratch: []opentype.Point,
) (Error || opentype.Error)![]const opentype.Point {
    if (!coords.non_default) return face.outline(glyph, scratch);
    if (try table(face, "VARC") != null) return error.UnsupportedVariation;
    // Without gvar the axes change metrics or features, never the outlines.
    const data = try table(face, "gvar") orelse return face.outline(glyph, scratch);
    return opentype.variedOutline(face, glyph, scratch, data, coords.blend[0..coords.count]);
}

/// Open the low 16 bits with Face.initIndex first. Pass the high bits here
/// as instance (zero for defaults, otherwise one-based).
pub fn resolve(face: *const opentype.Font, instance: u32, axes: []const Axis) Error!Coordinates {
    return resolveTables(try table(face, "fvar"), try table(face, "avar"), instance, axes);
}

fn table(face: *const opentype.Font, tag: *const [4]u8) Error!?[]const u8 {
    return face.table(tag) catch |err| switch (err) {
        error.MissingTable => null,
        else => error.InvalidFont,
    };
}

/// Unknown tags have no effect. The last matching override wins, preserving
/// the selected instance on every other axis. Static faces return count zero.
pub fn resolveTables(
    fvar: ?[]const u8,
    avar: ?[]const u8,
    instance: u32,
    axes: []const Axis,
) Error!Coordinates {
    for (axes) |axis| if (!math.isFinite(axis.value)) return error.InvalidAxis;
    if (instance > math.maxInt(i15)) return error.InvalidFaceIndex;
    const data = fvar orelse {
        if (avar != null) return error.InvalidFont;
        if (instance != 0) return error.InvalidFaceIndex;
        return .empty;
    };
    if (data.len < 16) return error.InvalidFont;
    if (read(u32, data, 0) != 0x10000) return error.UnsupportedVariation;
    const offset: usize = read(u16, data, 4);
    const count: usize = read(u16, data, 8);
    const instances: usize = read(u16, data, 12);
    const stride: usize = read(u16, data, 14);
    if (offset < 16 or count == 0 or read(u16, data, 10) != 20) return error.InvalidFont;
    if (count > max_axes) return error.UnsupportedVariation;
    if (stride != 4 + count * 4 and stride != 6 + count * 4) return error.InvalidFont;
    const start = offset + count * 20;
    if (start + instances * stride > data.len) return error.InvalidFont;
    if (instance > instances) return error.InvalidFaceIndex;

    var result: Coordinates = .empty;
    result.count = count;
    const records = data[offset..start];
    for (0..count) |i| {
        const record = records[i * 20 ..];
        for (0..i) |j| {
            if (mem.eql(u8, record[0..4], records[j * 20 ..][0..4])) return error.InvalidFont;
        }
        const min = try design(read(i32, record, 4));
        const default = try design(read(i32, record, 8));
        const max = try design(read(i32, record, 12));
        if (min > default or default > max) return error.InvalidFont;
        var value = default;
        if (instance != 0) {
            value = try design(read(i32, data, start + (instance - 1) * stride + 4 + i * 4));
            if (value < min or value > max) return error.InvalidFont;
        }
        for (axes) |axis| {
            if (!mem.eql(u8, &axis.tag, record[0..4])) continue;
            value = @round(math.clamp(axis.value, min, max) * 65536) / 65536;
        }
        result.design[i] = value;
        if (value != default) result.non_default = true;
        result.normalized[i] = roundLayout(normalize(f32, min, default, max, value) * 16384);
        result.blend[i] = @intFromFloat(@round(normalize(f64, min, default, max, value) * 65536));
    }
    if (avar) |maps| try remap(maps, &result);
    return result;
}

// A rounded endpoint can collapse a narrow axis or exceed signed 16.16.
fn design(value: i32) Error!f32 {
    const scaled: f32 = @floatFromInt(value);
    if (@as(i64, @intFromFloat(scaled)) != value) return error.UnsupportedVariation;
    return scaled / 65536;
}

fn normalize(comptime T: type, min: T, default: T, max: T, value: T) T {
    if (value == default) return 0;
    const span = if (value < default) default - min else max - default;
    return (value - default) / span;
}

// HarfBuzz rounds F2DOT14 ties toward positive infinity, even below zero.
fn roundLayout(value: f32) i16 {
    return @intFromFloat(@floor(value + 0.5));
}

fn remap(data: []const u8, coordinates: *Coordinates) Error!void {
    if (data.len < 8) return error.InvalidFont;
    if (read(u32, data, 0) != 0x10000) return error.UnsupportedVariation;
    if (read(u16, data, 6) != coordinates.count) return error.InvalidFont;
    var rest = data[8..];
    for (0..coordinates.count) |i| {
        if (rest.len < 2) return error.InvalidFont;
        const count: usize = read(u16, rest, 0);
        // An axis with no map keeps its value, as in FreeType and HarfBuzz.
        if (count == 0) {
            rest = rest[2..];
            continue;
        }
        if (count < 3 or rest.len < 2 + count * 4) return error.InvalidFont;
        const points = rest[2..][0 .. count * 4];
        coordinates.normalized[i] = try interpolate(
            points,
            coordinates.normalized[i],
            &coordinates.blend[i],
        );
        rest = rest[2 + count * 4 ..];
    }
}

fn interpolate(points: []const u8, value: i16, blend: *i32) Error!i16 {
    const unit = 16384;
    var x: i32 = read(i16, points, 0);
    var y: i32 = read(i16, points, 2);
    if (x != -unit or y != -unit) return error.InvalidFont;
    var zero = false;
    var result = value;
    const fixed = blend.*;
    // Validate the entire map even if the requested segment comes first.
    for (1..points.len / 4) |i| {
        const next_x: i32 = read(i16, points, i * 4);
        const next_y: i32 = read(i16, points, i * 4 + 2);
        if (next_x <= x or next_y < y) return error.InvalidFont;
        if (next_x == 0 and next_y == 0) zero = true;
        if (value > x and value < next_x) {
            const rise: f32 = @floatFromInt(next_y - y);
            const distance: f32 = @floatFromInt(value - x);
            const span: f32 = @floatFromInt(next_x - x);
            const mapped = @as(f32, @floatFromInt(y)) + rise * distance / span;
            result = roundLayout(mapped);
        }
        if (value == next_x) result = @intCast(next_y);
        if (fixed > x * 4 and fixed <= next_x * 4) {
            // FT_MulDiv rounds the positive offset before adding the base.
            const product = @as(i64, fixed - x * 4) * (next_y - y);
            const span = next_x - x;
            blend.* = @intCast(y * 4 + @divFloor(product + @divFloor(span, 2), span));
        }
        x = next_x;
        y = next_y;
    }
    if (!zero or x != unit or y != unit) return error.InvalidFont;
    return result;
}

// Each parent verifies the full record extent before decoding any fields.
fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    return mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .big);
}

test {
    _ = gvar;
    _ = @import("variation_test.zig");
}
