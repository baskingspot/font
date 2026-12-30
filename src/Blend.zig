//! CFF2 VariationStore. Resolve the weight of each region once per instance.
//! Each data set then picks its regions, in the order used by blend operands.

const mem = @import("std").mem;

const ot = @import("opentype.zig");
const next = ot.next;

const Blend = @This();

// maxstack in the CFF2 spec leaves room for one value and this many deltas.
const limit = 511;
weights: [limit]f32,
store: []const u8,

/// Region indices of one ItemVariationData, big-endian.
pub const Set = []const [2]u8;

pub fn parse(bytes: []const u8, coordinates: []const i32) !Blend {
    const size = try ot.read(u16, bytes, 0);
    if (size == 65535) return error.UnsupportedCff;
    const store = try ot.range(bytes, 2, size);
    const sets = try ot.read(u16, store, 6);
    if (try ot.read(u16, store, 0) != 1 or sets == 0) return error.UnsupportedCff;
    const region_offset = try ot.read(u32, store, 2);
    if (region_offset < 8 + 4 * @as(usize, sets) or region_offset > size) return error.InvalidFont;
    var regions = store[region_offset..];
    if (coordinates.len == 0 or try next(
        u16,
        &regions,
    ) != coordinates.len) return error.InvalidFont;
    const count = try next(u16, &regions);
    if (count == 0 or count > limit) return error.UnsupportedCff;
    var result: Blend = .{ .weights = @splat(0), .store = store };
    for (result.weights[0..count]) |*weight| weight.* = try regionWeight(&regions, coordinates);
    for (0..sets) |i| for (try result.set(i)) |index| {
        if (mem.readInt(u16, &index, .big) >= count) return error.InvalidFont;
    };
    return result;
}

pub fn set(self: *const Blend, index: usize) !Set {
    if (index >= try ot.read(u16, self.store, 6)) return error.InvalidFont;
    const offset = try ot.read(u32, self.store, 8 + 4 * index);
    if (offset < 12 or offset > self.store.len) return error.InvalidFont;
    var data = self.store[offset..];
    // Unlike HVAR, CFF2 stores the deltas in the charstrings themselves.
    if (try next(u32, &data) != 0) return error.UnsupportedCff;
    const count = try next(u16, &data);
    if (count == 0 or count > limit) return error.UnsupportedCff;
    return @ptrCast(try ot.take(&data, 2 * @as(usize, count)));
}

fn regionWeight(data: *[]const u8, coordinates: []const i32) !f32 {
    var weight: i64 = 65536;
    for (coordinates) |value| {
        const start = @as(i32, try next(i16, data)) * 4;
        const peak = @as(i32, try next(i16, data)) * 4;
        const end = @as(i32, try next(i16, data)) * 4;
        if (start < -65536 or start > peak or peak > end or end > 65536) return error.InvalidFont;
        if (peak == 0) continue;
        if (start < 0 and end > 0) return error.InvalidFont;
        weight = scale(weight, value, start, peak, end);
    }
    return @as(f32, @floatFromInt(weight)) / 65536;
}

/// FreeType multiplies the running 16.16 scalar by each axis ratio, rounding
/// after each axis. HVAR's F2DOT14 coordinates lose precision here, and a
/// one-bit difference can round a component to a different design unit.
pub fn scale(weight: i64, value: i32, start: i32, peak: i32, end: i32) i64 {
    if (value == peak) return weight;
    if (value <= start or value >= end) return 0;
    const distance = if (value < peak) value - start else end - value;
    const span = if (value < peak) peak - start else end - peak;
    return @divFloor(weight * distance + @divFloor(span, 2), span);
}

pub fn apply(self: *const Blend, regions: Set, stack: []f64) !usize {
    if (stack.len == 0) return error.InvalidFont;
    const n = stack[stack.len - 1];
    if (n < 1 or n > 513 or @trunc(n) != n) return error.InvalidFont;
    const count: usize = @intFromFloat(n);
    const needed = count * (1 + regions.len) + 1;
    if (needed > stack.len) return error.InvalidFont;
    const start = stack.len - needed;
    var delta = start + count;
    for (stack[start..delta]) |*base| {
        for (regions) |index| {
            const weight = self.weights[mem.readInt(u16, &index, .big)];
            base.* += @round(stack[delta] * weight * 65536) / 65536;
            delta += 1;
        }
        if (base.* < -32768 or base.* >= 32768) return error.OutlineTooComplex;
    }
    return start + count;
}
