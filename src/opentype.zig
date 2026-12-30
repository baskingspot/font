//! Allocation-free sfnt views. Keep the backing bytes alive and immutable.
//! Reads default-instance horizontal metrics and unhinted quadratic outlines only.
//! CFF1 shaping uses sfnt metrics; cubic outlines live in cff.zig.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;
const validScalar = std.unicode.utf8ValidCodepoint;

const cff = @import("cff.zig");
const color = @import("color.zig");
const gvar = @import("gvar.zig");

pub const Error = error{
    InvalidFont,
    InvalidFaceIndex,
    UnsupportedNamedInstance,
    UnsupportedCff,
    UnsupportedCff2,
    MissingTable,
    UnsupportedFont,
    UnsupportedCmap,
    UnsupportedComponent,
    InvalidScalar,
    InvalidGlyph,
    OutlineTooComplex,
    BufferTooSmall,
};

/// Original contour points in design units, Y up. Consecutive off-curve
/// points imply an on-curve midpoint, including across the closing edge.
pub const Point = struct {
    x: f32,
    y: f32,
    on_curve: bool,
    end_contour: bool,
};

pub const Font = struct {
    bytes: []const u8,
    directory: []const u8,
    units_per_em: u16,
    glyph_count: u16,
    ascender: i16,
    descender: i16,
    line_gap: i16,
    metric_count: u16,
    hmtx: []const u8,
    cmap: Cmap,
    loca: ?[]const u8, // Only quadratic outlines use loca.
    long_offsets: bool,
    glyf: []const u8,

    /// Open the first face of a standalone font or collection.
    pub fn init(bytes: []const u8) Error!Font {
        return initIndex(bytes, 0);
    }

    /// Catalog index: low 16 bits select a member, high 16 select a named instance.
    pub fn initIndex(bytes: []const u8, face_index: u32) Error!Font {
        if (face_index > 0xffff) return error.UnsupportedNamedInstance;
        return initTables(bytes, @intCast(face_index), .truetype);
    }

    /// Bitmap-only faces still supply cmap and horizontal metrics for shaping.
    pub fn initBitmapMetrics(bytes: []const u8, index: u16) Error!Font {
        _ = try color.Strike.init(bytes, index);
        return initTables(bytes, index, .bitmap);
    }

    /// Accept only the static CFF1 faces supported by the cubic reader.
    pub fn initCffMetrics(bytes: []const u8, face_index: u32) !Font {
        _ = try cff.Face.initIndex(bytes, face_index);
        return initTables(bytes, @intCast(face_index), .cff);
    }

    /// CFF2 advances come from hmtx and HVAR, independent of outline blends.
    pub fn initCff2Metrics(bytes: []const u8, index: u16) Error!Font {
        const font = try initTables(bytes, index, .cff2);
        try cff.checkCff2Header(try font.table("CFF2"));
        return font;
    }

    fn initTables(bytes: []const u8, index: u16, kind: Kind) Error!Font {
        const directory = try faceDirectory(bytes, index, kind);
        const head = try find(bytes, directory, "head");
        const hhea = try find(bytes, directory, "hhea");
        const hmtx = try find(bytes, directory, "hmtx");
        const loca = if (kind == .truetype) try find(bytes, directory, "loca") else null;
        const glyf = if (kind == .truetype) try find(bytes, directory, "glyf") else &.{};
        const units = try read(u16, head, 18);
        const format = try read(u16, head, 50);
        if (units < 16 or units > 16384 or format > 1) return error.InvalidFont;
        if (try read(i16, head, 52) != 0) return error.UnsupportedFont;
        const glyphs: usize = try read(u16, try find(bytes, directory, "maxp"), 4);
        const metrics: usize = try read(u16, hhea, 34);
        if (metrics == 0 or metrics > glyphs) return error.InvalidFont;
        if (hmtx.len < (metrics + glyphs) * 2) return error.InvalidFont;
        const font: Font = .{
            .bytes = bytes,
            .directory = directory,
            .units_per_em = units,
            .glyph_count = @intCast(glyphs),
            .ascender = try read(i16, hhea, 4),
            .descender = try read(i16, hhea, 6),
            .line_gap = try read(i16, hhea, 8),
            .metric_count = @intCast(metrics),
            .hmtx = hmtx,
            .cmap = try .init(try find(bytes, directory, "cmap")),
            .loca = loca,
            .long_offsets = format == 1,
            .glyf = glyf,
        };
        if (loca == null) return font;
        var previous: usize = 0;
        for (0..glyphs + 1) |i| {
            const offset = try font.glyphOffset(i);
            if (offset < previous or offset > glyf.len) return error.InvalidFont;
            previous = offset;
        }
        return font;
    }

    pub fn table(self: *const Font, tag: *const [4]u8) Error![]const u8 {
        return find(self.bytes, self.directory, tag);
    }

    /// Missing characters map to glyph zero (.notdef).
    pub fn glyphIndex(self: *const Font, scalar: u21) Error!u16 {
        if (!validScalar(scalar)) return error.InvalidScalar;
        const glyph = if (scalar >= ' ' and scalar <= '~' and self.cmap.ascii_delta != null)
            @as(u16, @intCast(scalar)) +% self.cmap.ascii_delta.?
        else
            try self.cmap.lookup(scalar);
        if (glyph >= self.glyph_count) return error.InvalidFont;
        return glyph;
    }

    /// A default sequence uses the ordinary cmap. Unsupported sequences return null.
    pub fn variationGlyph(self: *const Font, scalar: u21, selector: u21) Error!?u16 {
        if (!validScalar(scalar) or !validScalar(selector)) return error.InvalidScalar;
        const bytes = self.cmap.variations orelse return null;
        const data = try range(bytes, 0, try read(u32, bytes, 2));
        const selectors = try variationRecords(11, data, 6);
        const record = findVariation(11, selectors, selector) orelse return null;
        const header = 10 + selectors.len * 11;
        const defaults = try read(u32, &record, 3);
        if (defaults != 0) {
            if (defaults < header) return error.InvalidFont;
            const ranges = try variationRecords(4, data, defaults);
            if (findVariation(4, ranges, scalar) != null) {
                const glyph = try self.glyphIndex(scalar);
                return if (glyph == 0) null else glyph;
            }
        }
        const mappings = try read(u32, &record, 7);
        if (mappings == 0) return null;
        if (mappings < header) return error.InvalidFont;
        const pairs = try variationRecords(5, data, mappings);
        const pair = findVariation(5, pairs, scalar) orelse return null;
        const glyph = try read(u16, &pair, 3);
        if (glyph >= self.glyph_count) return error.InvalidFont;
        return if (glyph == 0) null else glyph;
    }

    /// Every glyph has its own record. USE_MY_METRICS moves a composite's
    /// outline, but HarfBuzz and other shapers keep the advance in hmtx.
    pub fn advance(self: *const Font, glyph: u16) Error!u16 {
        if (glyph >= self.glyph_count) return error.InvalidGlyph;
        const index: usize = @min(glyph, self.metric_count - 1);
        // initTables validates every long metric, including the shared last one.
        return mem.readInt(u16, self.hmtx[index * 4 ..][0..2], .big);
    }

    pub fn rawBearing(self: *const Font, index: usize) Error!i16 {
        if (index >= self.glyph_count) return error.InvalidGlyph;
        const offset = (index + @min(index + 1, self.metric_count)) * 2;
        return read(i16, self.hmtx, offset);
    }

    const depth_max = 16; // Composite nesting limit in maxp.
    const visits_max = 4096;

    /// Returns pen-relative points in the used prefix of scratch. Discard scratch on error.
    /// Bound depth and total visits independently: even empty children can fan out.
    pub fn outline(self: *const Font, glyph: u16, scratch: []Point) Error![]const Point {
        return self.walk(glyph, scratch, null) catch |err| switch (err) {
            error.UnsupportedVariation => unreachable,
            else => |other| return other,
        };
    }

    // Points fill scratch from the front. A varied glyph also keeps the moved
    // components of its open composites at the back and works in between.
    fn walk(
        self: *const Font,
        glyph: u16,
        scratch: []Point,
        instance: ?*Instance,
    ) gvar.Error![]const Point {
        if (glyph >= self.glyph_count) return error.InvalidGlyph;
        var end = scratch.len;
        var stack: [depth_max + 1]Frame = undefined;
        var depth: usize = 0;
        var used: usize = 0;
        stack[0] = try self.frame(glyph, 0);
        var visits: usize = 1;
        while (true) {
            const current = &stack[depth];
            const id = if (depth == 0) glyph else current.component.glyph;
            if (current.contours > 0) {
                used += try simple(current.data, @intCast(current.contours), scratch[used..end]);
            } else if (current.more) {
                if (depth == depth_max or visits == visits_max) return error.OutlineTooComplex;
                const component = if (instance) |variation| blk: {
                    if (current.first) {
                        const varied = try variation.components(
                            id,
                            &current.data,
                            scratch[used..end],
                        );
                        current.end = end;
                        end -= varied.storage;
                        current.parts = varied.parts;
                        current.origin_x += varied.origin_x;
                    }
                    const part = current.parts[0];
                    current.parts = current.parts[1..];
                    break :blk part;
                } else try Component.parse(&current.data, current.first);
                current.first = false;
                current.more = component.flags.more;
                if (!current.more and component.flags.instructions) try skipHints(&current.data);
                depth += 1;
                visits += 1;
                stack[depth] = try self.frame(component.glyph, used);
                stack[depth].component = component;
                continue;
            }
            if (instance) |variation| {
                if (current.contours >= 0) {
                    current.origin_x += try gvar.apply(
                        variation.data,
                        self.glyph_count,
                        id,
                        variation.coords,
                        scratch[current.start..used],
                        scratch[used..end],
                        &variation.work,
                    );
                } else end = current.end;
            }
            // Components share glyph space. Move to the horizontal pen only once.
            if (depth == 0) {
                if (current.origin_x != 0) {
                    for (scratch[0..used]) |*point| point.x -= current.origin_x;
                }
                return scratch[0..used];
            }
            depth -= 1;
            if (current.component.flags.use_metrics) stack[depth].origin_x = current.origin_x;
            const parent = scratch[stack[depth].start..current.start];
            try current.component.place(parent, scratch[current.start..used]);
        }
    }

    const Frame = struct {
        data: []const u8,
        contours: i16,
        more: bool,
        first: bool = true,
        start: usize,
        origin_x: f32,
        component: Component = undefined, // Root has no parent transform.
        parts: []const Component = undefined, // Varied offsets, in component order.
        end: usize = undefined, // Scratch limit before storing parts.
    };

    pub fn glyphData(self: *const Font, glyph: usize) Error![]const u8 {
        if (glyph >= self.glyph_count) return error.InvalidFont;
        const begin = try self.glyphOffset(glyph);
        const end = try self.glyphOffset(glyph + 1);
        return self.glyf[begin..end];
    }

    fn frame(self: *const Font, glyph: usize, start: usize) Error!Frame {
        var data = try self.glyphData(glyph);
        var contours: i16 = 0;
        var origin_x: i32 = 0;
        if (data.len != 0) {
            const header = try take(&data, 10);
            contours = try read(i16, header, 0);
            origin_x = try read(i16, header, 2);
            origin_x -= try self.rawBearing(glyph);
            if (contours == 0 and data.len != 0) try skipHints(&data);
        }
        return .{
            .data = data,
            .contours = contours,
            .more = contours < 0,
            .start = start,
            .origin_x = @floatFromInt(origin_x),
        };
    }

    fn glyphOffset(self: *const Font, index: usize) Error!usize {
        const loca = self.loca orelse return error.UnsupportedCff;
        if (self.long_offsets) {
            const offset = try read(u32, loca, index * 4);
            return offset;
        }
        const half: usize = try read(u16, loca, index * 2);
        return half * 2;
    }
};

pub const Kind = enum { truetype, bitmap, cff, cff2 };

pub fn faceDirectory(bytes: []const u8, index: u16, kind: Kind) Error![]const u8 {
    var header_end: usize = 0;
    var start: usize = 0;
    if (try read(u32, bytes, 0) == 0x74746366) { // ttcf
        const trailer: usize = switch (try read(u32, bytes, 4)) {
            0x00010000 => 0,
            0x00020000 => 12, // DSIG fields, even when unsigned.
            else => return error.UnsupportedFont,
        };
        const count: usize = try read(u32, bytes, 8);
        if (count == 0 or count > (bytes.len - 12) / 4) return error.InvalidFont;
        _ = try range(bytes, 12 + count * 4, trailer);
        header_end = 12 + count * 4 + trailer;
        if (index >= count) return error.InvalidFaceIndex;
        start = try read(u32, bytes, 12 + @as(usize, index) * 4);
        if (start < header_end) return error.InvalidFont;
    } else if (index != 0) return error.InvalidFaceIndex;

    const sfnt = try range(bytes, start, 12);
    const flavor = try read(u32, sfnt, 0);
    switch (flavor) {
        0x00010000, 0x74727565, 0x4f54544f => {}, // TrueType, true, OTTO.
        else => return error.UnsupportedFont,
    }
    const count: usize = try read(u16, sfnt, 4);
    const directory = try range(bytes, start + 12, count * 16);
    for (0..count) |i| {
        const record = directory[i * 16 ..];
        const offset: usize = try read(u32, record, 8);
        const length = try read(u32, record, 12);
        _ = try range(bytes, offset, length);
        // Shared tables may precede this directory, but cannot overlap it.
        if (length != 0 and offset < start + 12 + directory.len) {
            if (offset < header_end or offset + length > start) return error.InvalidFont;
        }
        if (kind != .cff2 and mem.eql(u8, record[0..4], "CFF2")) return error.UnsupportedCff2;
        if (kind != .cff and mem.eql(u8, record[0..4], "CFF ")) return error.UnsupportedCff;
    }
    const quadratic_or_bitmap = kind == .truetype or kind == .bitmap;
    if (quadratic_or_bitmap and flavor == 0x4f54544f) return error.UnsupportedCff;
    if (!quadratic_or_bitmap and flavor != 0x4f54544f) return error.UnsupportedFont;
    return directory;
}

pub fn find(bytes: []const u8, directory: []const u8, tag: *const [4]u8) Error![]const u8 {
    for (0..directory.len / 16) |i| {
        const record = directory[i * 16 ..];
        if (mem.eql(u8, record[0..4], tag)) {
            return range(bytes, try read(u32, record, 8), try read(u32, record, 12));
        }
    }
    return error.MissingTable;
}

pub fn variedOutline(
    face: *const Font,
    glyph: u16,
    scratch: []Point,
    data: []const u8,
    coords: []const i32,
) gvar.Error![]const Point {
    var instance: Instance = .{ .data = data, .coords = coords, .glyph_count = face.glyph_count };
    return face.walk(glyph, scratch, &instance);
}

const Instance = struct {
    data: []const u8,
    coords: []const i32,
    glyph_count: u16,
    work: usize = gvar.work_max,

    const Varied = struct { parts: []const Component, storage: usize, origin_x: f32 };

    // Store the parts at the end of scratch and report how many points they take.
    fn components(
        self: *Instance,
        glyph: u16,
        bytes: *[]const u8,
        scratch: []Point,
    ) gvar.Error!Varied {
        var count: usize = 0;
        var data = bytes.*;
        while (true) {
            const part: Component = try .parse(&data, count == 0);
            count += 1;
            if (!part.flags.more) break;
        }
        const size = count * @sizeOf(Component);
        const storage = std.math.divCeil(usize, size, @sizeOf(Point)) catch unreachable;
        if (storage + count > scratch.len) return error.BufferTooSmall;
        const split = scratch.len - storage;
        const parts = mem.bytesAsSlice(Component, mem.sliceAsBytes(scratch[split..])[0..size]);
        for (parts, 0..) |*part, i| part.* = try .parse(bytes, i == 0);

        // gvar indexes components, not flattened points. Each offset is a
        // one-point contour: sparse tuples never interpolate between siblings.
        const offsets = scratch[0..count];
        @memset(offsets, .{ .x = 0, .y = 0, .on_curve = true, .end_contour = true });
        const origin_x = try gvar.apply(
            self.data,
            self.glyph_count,
            glyph,
            self.coords,
            offsets,
            scratch[count..split],
            &self.work,
        );
        for (parts, offsets) |*part, offset| {
            // Point numbers consume a gvar slot but ignore its deltas. Align
            // the anchors in place() after varying and transforming the child.
            if (!part.flags.xy) continue;
            part.arg1 = try translate(part.arg1, offset.x);
            part.arg2 = try translate(part.arg2, offset.y);
        }
        return .{ .parts = parts, .storage = storage, .origin_x = origin_x };
    }

    fn translate(arg: u16, movement: f32) gvar.Error!u16 {
        // FreeType rounds the accumulated delta to design units (ties up).
        const shift = @floor(movement + 0.5);
        if (shift < -32768 or shift > 32767) return error.UnsupportedVariation;
        const base: i16 = @bitCast(arg);
        return @bitCast(std.math.add(
            i16,
            base,
            @intFromFloat(shift),
        ) catch return error.UnsupportedVariation);
    }
};

pub fn range(bytes: []const u8, offset: usize, length: usize) Error![]const u8 {
    if (offset > bytes.len or length > bytes.len - offset) return error.InvalidFont;
    return bytes[offset..][0..length];
}

pub fn read(comptime T: type, bytes: []const u8, offset: usize) Error!T {
    const data = try range(bytes, offset, @sizeOf(T));
    return mem.readInt(T, data[0..@sizeOf(T)], .big);
}

pub fn take(bytes: *[]const u8, length: usize) Error![]const u8 {
    const data = try range(bytes.*, 0, length);
    bytes.* = bytes.*[length..];
    return data;
}

pub fn next(comptime T: type, bytes: *[]const u8) Error!T {
    return mem.readInt(T, (try take(bytes, @sizeOf(T)))[0..@sizeOf(T)], .big);
}

// Format 14 uses sorted arrays prefixed by a 32-bit count. Bound each array
// by the declared subtable length before multiplying, even on 32-bit hosts.
fn variationRecords(comptime size: usize, data: []const u8, offset: usize) Error![]const [size]u8 {
    const count = try read(u32, data, offset);
    const records = data[offset + 4 ..];
    if (count > records.len / size) return error.InvalidFont;
    return mem.bytesAsSlice([size]u8, records[0 .. count * size]);
}

fn findVariation(comptime size: usize, records: []const [size]u8, scalar: u21) ?[size]u8 {
    const Search = struct {
        fn compare(key: u21, record: [size]u8) std.math.Order {
            const first: u32 = mem.readInt(u24, record[0..3], .big);
            if (key < first) return .lt;
            // Only default ranges include an additional codepoint count.
            const last = if (size == 4) first + record[3] else first;
            return if (key > last) .gt else .eq;
        }
    };
    const index = std.sort.binarySearch(
        [size]u8,
        records,
        scalar,
        Search.compare,
    ) orelse return null;
    return records[index];
}

const Cmap = struct {
    data: []const u8,
    count: usize,
    full: bool,
    ascii_delta: ?u16 = null,
    variations: ?[]const u8 = null,

    fn init(bytes: []const u8) Error!Cmap {
        if (try read(u16, bytes, 0) != 0) return error.UnsupportedCmap;
        const records: usize = try read(u16, bytes, 2);
        const header_size = 4 + 8 * records;
        if (header_size > bytes.len) return error.InvalidFont;
        var best: ?[]const u8 = null;
        var full = false;
        var variations: ?[]const u8 = null;
        for (0..records) |i| {
            const record = try range(bytes, 4 + 8 * i, 8);
            const platform = try read(u16, record, 0);
            const encoding = try read(u16, record, 2);
            if (platform != 0 and !(platform == 3 and (encoding == 1 or encoding == 10))) continue;
            const offset = try read(u32, record, 4);
            if (offset < header_size) return error.InvalidFont;
            const format = try read(u16, bytes, offset);
            if (platform == 0 and encoding == 5) {
                if (format == 14) variations = bytes[offset..];
                continue;
            }
            if (format == 12 and !full) {
                best = bytes[offset..];
                full = true;
            }
            if (format == 4 and best == null) best = bytes[offset..];
        }
        var map = try validate(best orelse return error.UnsupportedCmap, full);
        map.variations = variations;
        return map;
    }

    fn validate(bytes: []const u8, full: bool) Error!Cmap {
        const length: usize = if (full) try read(u32, bytes, 4) else try read(u16, bytes, 2);
        const data = try range(bytes, 0, length);
        if (data.len < 16) return error.InvalidFont;
        const size: usize = if (full) 12 else 8;
        const twice = try read(u16, data, 6);
        if (!full and twice % 2 != 0) return error.InvalidFont;
        const count: usize = if (full) try read(u32, data, 12) else twice / 2;
        if (count == 0 or count > (length - 16) / size) return error.InvalidFont;
        var map: Cmap = .{ .data = data, .count = count, .full = full };
        var previous: u32 = 0;
        for (0..count) |i| {
            const first = map.start(i);
            const last = map.end(i);
            if (first > last or (i > 0 and first <= previous)) return error.InvalidFont;
            previous = last;
            if (full) {
                if (last > 0x10ffff) return error.InvalidFont;
                const base = mem.readInt(u32, data[24 + 12 * i ..][0..4], .big);
                if (base > 65535 or last - first > 65535 - base) return error.InvalidFont;
                if (first <= ' ' and last >= '~') map.ascii_delta = @truncate(base -% first);
            } else {
                const at = 16 + 6 * count + 2 * i;
                const offset = try read(u16, data, at);
                if (offset == 0) {
                    if (first <= ' ' and last >= '~') map.ascii_delta = try read(
                        u16,
                        data,
                        at - 2 * count,
                    );
                    continue;
                }
                if (offset % 2 != 0 or at + offset < 16 + 8 * count) return error.InvalidFont;
                _ = try read(u16, data, at + offset + 2 * (last - first));
            }
        }
        if (!full and previous != 0xffff) return error.InvalidFont;
        return map;
    }

    // validate bounds the complete group or segment arrays before reading any entry.
    fn start(self: *const Cmap, i: usize) u32 {
        if (self.full) return mem.readInt(u32, self.data[16 + 12 * i ..][0..4], .big);
        return mem.readInt(u16, self.data[16 + 2 * (self.count + i) ..][0..2], .big);
    }

    fn end(self: *const Cmap, i: usize) u32 {
        if (self.full) return mem.readInt(u32, self.data[20 + 12 * i ..][0..4], .big);
        return mem.readInt(u16, self.data[14 + 2 * i ..][0..2], .big);
    }

    fn lookup(self: *const Cmap, scalar: u21) Error!u16 {
        var low: usize = 0;
        var high = self.count;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.end(mid) < scalar) low = mid + 1 else high = mid;
        }
        if (low == self.count) return 0;
        const first = self.start(low);
        if (scalar < first) return 0;
        const index = scalar - first;
        if (self.full) return @intCast(mem.readInt(
            u32,
            self.data[24 + 12 * low ..][0..4],
            .big,
        ) + index);
        const adjustment = try read(u16, self.data, 16 + 4 * self.count + 2 * low);
        // idRangeOffset is relative to its own word, not the array base.
        const at = 16 + 6 * self.count + 2 * low;
        const offset = try read(u16, self.data, at);
        if (offset == 0) return @as(u16, @intCast(scalar)) +% adjustment;
        const glyph = try read(u16, self.data, at + offset + 2 * index);
        return if (glyph == 0) 0 else glyph +% adjustment;
    }
};

fn skipHints(data: *[]const u8) Error!void {
    const length = try next(u16, data);
    _ = try take(data, length);
}

const Run = struct {
    flags: packed struct(u8) {
        on_curve: bool,
        short_x: bool,
        short_y: bool,
        repeat: bool,
        same_or_positive_x: bool,
        same_or_positive_y: bool,
        overlap: bool,
        reserved: bool,
    },
    count: usize,

    fn parse(data: *[]const u8) Error!Run {
        var run: Run = .{ .flags = @bitCast(try next(u8, data)), .count = 1 };
        if (run.flags.reserved) return error.InvalidFont;
        if (run.flags.repeat) run.count += try next(u8, data);
        return run;
    }
};

fn simple(bytes: []const u8, contours: usize, scratch: []Point) Error!usize {
    var data = bytes;
    const ends = try take(&data, contours * 2);
    const count = @as(usize, try read(u16, ends, ends.len - 2)) + 1;
    if (count > scratch.len) return error.BufferTooSmall;
    try skipHints(&data);

    // Validate both streams once. Replaying the same runs consumes exactly
    // these lengths without a bounds check per delta or a flag per point.
    var runs = data;
    var remaining = count;
    var x_length: usize = 0;
    var y_length: usize = 0;
    while (remaining != 0) {
        const run: Run = try .parse(&data);
        if (run.count > remaining) return error.InvalidFont;
        remaining -= run.count;
        const f = run.flags;
        x_length += run.count * deltaSize(f.short_x, f.same_or_positive_x);
        y_length += run.count * deltaSize(f.short_y, f.same_or_positive_y);
    }
    var xs = try take(&data, x_length);
    var ys = try take(&data, y_length);
    var x: i32 = 0;
    var y: i32 = 0;
    var i: usize = 0;
    while (i < count) {
        const run: Run = try .parse(&runs);
        const f = run.flags;
        for (scratch[i..][0..run.count]) |*point| {
            x += delta(&xs, f.short_x, f.same_or_positive_x);
            y += delta(&ys, f.short_y, f.same_or_positive_y);
            if (x < -32768 or x > 32767 or y < -32768 or y > 32767) return error.InvalidFont;
            point.* = .{
                .x = @floatFromInt(x),
                .y = @floatFromInt(y),
                .on_curve = f.on_curve,
                .end_contour = false,
            };
        }
        i += run.count;
    }
    assert(xs.len == 0);
    assert(ys.len == 0);
    var start: usize = 0;
    for (0..contours) |j| {
        const end: usize = try read(u16, ends, 2 * j);
        if (end < start or end >= count) return error.InvalidFont;
        scratch[end].end_contour = true;
        start = end + 1;
    }
    return count;
}

fn deltaSize(short: bool, same_or_positive: bool) usize {
    return if (short) 1 else if (same_or_positive) 0 else 2;
}

fn delta(data: *[]const u8, short: bool, same_or_positive: bool) i32 {
    const bytes = data.*;
    data.* = bytes[deltaSize(short, same_or_positive)..];
    if (!short) return if (same_or_positive) 0 else mem.readInt(i16, bytes[0..2], .big);
    const magnitude: i32 = bytes[0];
    return if (same_or_positive) magnitude else -magnitude;
}

const Component = struct {
    flags: packed struct(u16) {
        words: bool,
        xy: bool,
        round_to_grid: bool,
        uniform: bool,
        obsolete: bool,
        more: bool,
        independent: bool,
        matrix: bool,
        instructions: bool,
        use_metrics: bool,
        overlap: bool,
        scaled_offset: bool,
        unscaled_offset: bool,
        reserved: u3, // Ubuntu sets one. Rasterizers ignore them and the obsolete bit.
    },
    glyph: u16,
    arg1: u16,
    arg2: u16,
    xx: f32 = 1,
    xy: f32 = 0,
    yx: f32 = 0,
    yy: f32 = 1,

    fn parse(data: *[]const u8, first: bool) Error!Component {
        const bits = try next(u16, data);
        const glyph = try next(u16, data);
        var part: Component = .{
            .flags = @bitCast(bits),
            .glyph = glyph,
            .arg1 = undefined,
            .arg2 = undefined,
        };
        const flags = part.flags;
        if (first and !flags.xy) return error.InvalidFont;
        if (flags.scaled_offset and flags.unscaled_offset) return error.InvalidFont;
        if (flags.uniform and (flags.independent or flags.matrix)) return error.InvalidFont;
        if (flags.independent and flags.matrix) return error.InvalidFont;
        part.arg1 = try argument(data, flags.words, flags.xy);
        part.arg2 = try argument(data, flags.words, flags.xy);
        if (flags.uniform or flags.independent or flags.matrix) {
            part.xx = try coefficient(data);
            if (flags.matrix) {
                part.xy = try coefficient(data);
                part.yx = try coefficient(data);
            }
            part.yy = if (flags.uniform) part.xx else try coefficient(data);
        }
        return part;
    }

    fn argument(data: *[]const u8, words: bool, signed: bool) Error!u16 {
        if (words) return next(u16, data);
        if (signed) return @bitCast(@as(i16, try next(i8, data)));
        const byte = try next(u8, data);
        return byte;
    }

    fn coefficient(data: *[]const u8) Error!f32 {
        return @as(f32, @floatFromInt(try next(i16, data))) / 16384;
    }

    fn transform(self: *const Component, x: *f32, y: *f32) void {
        const old_x = x.*;
        x.* = self.xx * old_x + self.yx * y.*;
        y.* = self.xy * old_x + self.yy * y.*;
    }

    fn place(self: *const Component, parent: []const Point, child: []Point) Error!void {
        if (self.flags.uniform or self.flags.independent or self.flags.matrix) {
            for (child) |*p| self.transform(&p.x, &p.y);
        }
        var x: f32 = undefined;
        var y: f32 = undefined;
        if (self.flags.xy) {
            x = @floatFromInt(@as(i16, @bitCast(self.arg1)));
            y = @floatFromInt(@as(i16, @bitCast(self.arg2)));
            // Default to unscaled offsets. Grid rounding only applies after scaling to pixels.
            if (self.flags.scaled_offset) self.transform(&x, &y);
        } else {
            // Four phantom points follow each outline, but scratch holds contours only.
            if (self.arg1 >= parent.len + 4 or self.arg2 >= child.len + 4) return error.InvalidFont;
            if (self.arg1 >= parent.len or self.arg2 >= child.len)
                return error.UnsupportedComponent;
            x = parent[self.arg1].x - child[self.arg2].x;
            y = parent[self.arg1].y - child[self.arg2].y;
        }
        if (x == 0 and y == 0) return;
        for (child) |*p| {
            p.x += x;
            p.y += y;
        }
    }
};

// Three glyphs: empty .notdef, a quadratic contour and two attached copies.
pub const Fixture = struct {
    const cmap = 124;
    const bmp = cmap + 20;
    const full = bmp + 44;
    const head = 228;
    const hhea = 284;
    const hmtx = 320;
    const loca = 332;
    const maxp = 348;
    const glyf = 356;
    const composite = glyf + 26;
    const Bytes = [composite + 24]u8;

    pub fn make() Bytes {
        var bytes: Bytes = @splat(0);
        bytes[1] = 1;
        bytes[5] = 7;
        const tags = [_]*const [4]u8{ "cmap", "glyf", "head", "hhea", "hmtx", "loca", "maxp" };
        const starts = [_]u32{ cmap, glyf, head, hhea, hmtx, loca, maxp };
        const lengths = [_]u32{ 104, 50, 54, 36, 10, 16, 6 };
        for (tags, starts, lengths, 0..) |tag, offset, length, i| {
            const entry = bytes[12 + 16 * i ..];
            @memcpy(entry[0..4], tag);
            mem.writeInt(u32, entry[8..12], offset, .big);
            mem.writeInt(u32, entry[12..16], length, .big);
        }
        bytes[head + 18] = 8;
        bytes[maxp + 5] = 3;
        @memcpy(bytes[hhea + 4 ..][0..6], "\x03\x20\xff\x38\x00\x14");
        bytes[hhea + 35] = 2;
        @memcpy(bytes[hmtx..][0..10], "\x01\x90\x00\x00\x02\x58\x00\x03\xff\xf9");
        @memcpy(bytes[cmap..][0..20], "\x00\x00\x00\x02\x00\x03\x00\x01\x00\x00\x00\x14" ++
            "\x00\x00\x00\x04\x00\x00\x00\x40");
        @memcpy(bytes[bmp..][0..44], "\x00\x04\x00\x2c\x00\x00\x00\x06\x00\x04\x00\x01\x00\x02" ++
            "\x00A\x00D\xff\xff\x00\x00\x00A\x00C\xFF\xff" ++
            "\xff\xc0\x00\x01\x00\x01\x00\x00\x00\x04\x00\x00\x00\x01\x00\x00");
        bytes[full + 1] = 12;
        bytes[full + 7] = 40;
        bytes[full + 15] = 2;
        bytes[full + 19] = 'A';
        bytes[full + 23] = 'A';
        bytes[full + 27] = 1;
        @memcpy(bytes[full + 28 ..][0..8], "\x00\x10\xff\xfe\x00\x10\xff\xff");
        bytes[full + 39] = 1;
        bytes[loca + 5] = 13;
        bytes[loca + 7] = 25;
        bytes[glyf + 1] = 1;
        @memcpy(bytes[glyf + 2 ..][0..2], "\xff\xfd");
        bytes[glyf + 11] = 3;
        @memcpy(bytes[glyf + 14 ..][0..12], "\x11\x1e\x01\x21\x05\x08\xff\xf0\x01\x2c\x02\x09");
        bytes[composite] = 255;
        bytes[composite + 1] = 255;
        @memcpy(bytes[composite + 2 ..][0..2], "\xff\xf9");
        @memcpy(
            bytes[composite + 10 ..],
            "\x00\x2a\x00\x01\xfe\x03\x20\x00\x00\x00\x00\x01\x03\x00",
        );
        return bytes;
    }
};

const Collection = struct {
    const first = 32;
    const second = 440;
    const hmtx_offset = second + 20 + 4 * 16;
    const metrics = second + Fixture.cmap;
    const Bytes = [metrics + 10]u8;

    // The second member shares everything before its directory except hmtx.
    fn make() Bytes {
        var bytes: Bytes = @splat(0);
        @memcpy(bytes[0..4], "ttcf");
        bytes[5] = 2;
        bytes[11] = 2;
        mem.writeInt(u32, bytes[12..16], first, .big);
        mem.writeInt(u32, bytes[16..20], second, .big);
        const font = Fixture.make();
        @memcpy(bytes[first..][0..font.len], &font);
        for (0..7) |i| {
            const offset = bytes[first + 20 + 16 * i ..][0..4];
            mem.writeInt(u32, offset, first + mem.readInt(u32, offset, .big), .big);
        }
        @memcpy(bytes[second..metrics], bytes[first..][0..Fixture.cmap]);
        mem.writeInt(u32, bytes[hmtx_offset..][0..4], metrics, .big);
        mem.writeInt(u16, bytes[metrics + 4 ..][0..2], 777, .big);
        return bytes;
    }
};

test "collection members borrow shared and private tables at file offsets" {
    for ([_]u8{ 1, 2 }) |version| {
        var bytes = Collection.make();
        bytes[5] = version;
        const first: Font = try .init(&bytes);
        const second: Font = try .initIndex(&bytes, 1);
        try testing.expectEqual(600, try first.advance(1));
        try testing.expectEqual(777, try second.advance(1));
        try testing.expectEqual(1, try second.glyphIndex('A'));
        try testing.expect((try second.table("glyf")).ptr == first.glyf.ptr);
        try testing.expect((try second.table("hmtx")).ptr == bytes[Collection.metrics..].ptr);
        try testing.expectError(error.MissingTable, second.table("kern"));
        try testing.expectError(error.InvalidFaceIndex, Font.initIndex(&bytes, 2));
        try testing.expectError(error.UnsupportedNamedInstance, Font.initIndex(&bytes, 0x10001));
    }
}

test "collection bounds cover the header, selected directory and shared table extent" {
    var bytes = Collection.make();
    for (0..bytes.len) |n| try testing.expectError(
        error.InvalidFont,
        Font.initIndex(bytes[0..n], 1),
    );
    for ([_]u32{ 0, 0xffffffff }) |count| {
        mem.writeInt(u32, bytes[8..12], count, .big);
        try testing.expectError(error.InvalidFont, Font.init(&bytes));
    }
    bytes = Collection.make();
    for ([_]u32{ 20, 0xffffffff }) |offset| {
        mem.writeInt(u32, bytes[16..20], offset, .big);
        try testing.expectError(error.InvalidFont, Font.initIndex(&bytes, 1));
        _ = try Font.init(&bytes);
    }
    bytes = Collection.make();
    for ([_]u32{ 16, Collection.second - 4, Collection.second, 0xffffffff }) |offset| {
        mem.writeInt(u32, bytes[Collection.hmtx_offset..][0..4], offset, .big);
        try testing.expectError(error.InvalidFont, Font.initIndex(&bytes, 1));
    }
}

test "unsupported outlines belong to the selected face" {
    var bytes = Collection.make();
    const member = bytes[Collection.second..];
    @memcpy(member[0..4], "OTTO");
    @memcpy(member[12..16], "CFF ");
    try testing.expectError(error.UnsupportedCff, Font.initIndex(&bytes, 1));
    @memcpy(member[12..16], "CFF2");
    try testing.expectError(error.UnsupportedCff2, Font.initIndex(&bytes, 1));
    _ = try Font.init(&bytes);
}

test "borrowed table, signed bearings and trailing glyphs sharing the last advance" {
    const bytes = Fixture.make();
    const font: Font = try .init(&bytes);
    try testing.expect((try font.table("head")).ptr == bytes[Fixture.head..].ptr);
    try testing.expectError(error.MissingTable, font.table("kern"));
    try testing.expectEqual(2048, font.units_per_em);
    try testing.expectEqual(-200, font.descender);
    try testing.expectEqual(400, try font.advance(0));
    try testing.expectEqual(600, try font.advance(1));
    try testing.expectEqual(600, try font.advance(2));
    try testing.expectEqual(3, try font.rawBearing(1));
    try testing.expectEqual(-7, try font.rawBearing(2));
    try testing.expectError(error.InvalidGlyph, font.advance(3));
    try testing.expectError(error.InvalidGlyph, font.rawBearing(65535));
}

test "prefer format 12, validate scalars, and distinguish unmapped from bad glyphs" {
    var bytes = Fixture.make();
    const font: Font = try .init(&bytes);
    try testing.expectEqual(1, try font.glyphIndex('A'));
    try testing.expectEqual(0, try font.glyphIndex(0x10fffd));
    try testing.expectEqual(1, try font.glyphIndex(0x10fffe));
    try testing.expectEqual(2, try font.glyphIndex(0x10ffff));
    try testing.expectError(error.InvalidScalar, font.glyphIndex(0x110000));
    try testing.expectError(error.InvalidScalar, font.glyphIndex(0xd800));
    try testing.expectError(error.InvalidScalar, font.glyphIndex(0xdfff));
    bytes[Fixture.full + 39] = 2;
    try testing.expectError(error.InvalidFont, (try Font.init(&bytes)).glyphIndex(0x10ffff));
    bytes[Fixture.full + 36] = 255;
    try testing.expectError(error.InvalidFont, Font.init(&bytes));
}

test "format 14 after format 12 distinguishes default ranges, alternate glyphs and misses" {
    var bytes = Fixture.make();
    try testing.expectEqual(null, try (try Font.init(&bytes)).variationGlyph('A', 0xe0100));
    const cmap = bytes[Fixture.cmap..];
    @memcpy(cmap[4..12], cmap[12..20]);
    @memcpy(cmap[12..20], "\x00\x00\x00\x05\x00\x00\x00\x14");
    const data = cmap[20..64];
    @memcpy(data[0..38], "\x00\x0e\x00\x00\x00\x26\x00\x00\x00\x01" ++
        "\x0e\x01\x00\x00\x00\x00\x15\x00\x00\x00\x1d" ++
        "\x00\x00\x00\x01\x10\xff\xfe\x01" ++
        "\x00\x00\x00\x01\x00\x00A\x00\x02");
    const font: Font = try .init(&bytes);
    try testing.expectEqual(1, try font.glyphIndex('A'));
    try testing.expectEqual(2, try font.variationGlyph('A', 0xe0100));
    try testing.expectEqual(1, try font.variationGlyph(0x10fffe, 0xe0100));
    try testing.expectEqual(2, try font.variationGlyph(0x10ffff, 0xe0100));
    try testing.expectEqual(null, try font.variationGlyph('B', 0xe0100));
    try testing.expectEqual(null, try font.variationGlyph('A', 0xe0101));
    try testing.expectError(error.InvalidScalar, font.variationGlyph(0xdfff, 0xe0100));
    try testing.expectError(error.InvalidScalar, font.variationGlyph('A', 0x110000));
    for ([_]usize{ 6, 13, 17, 21, 29, 37 }) |at| {
        const saved = data[at];
        data[at] = 255;
        try testing.expectError(
            error.InvalidFont,
            (try Font.init(&bytes)).variationGlyph('A', 0xe0100),
        );
        data[at] = saved;
    }
    for (0..38) |length| {
        data[5] = @intCast(length);
        try testing.expectError(
            error.InvalidFont,
            (try Font.init(&bytes)).variationGlyph('A', 0xe0100),
        );
    }
}

test "a contiguous ASCII segment still checks glyph bounds and leaves gaps unmapped" {
    var bytes = Fixture.make();
    bytes[Fixture.full + 19] = ' ';
    bytes[Fixture.full + 23] = '~';
    // Move the second format 4 segment out of ASCII and map space to glyph 1.
    const bmp = bytes[Fixture.bmp..];
    bmp[15] = '~';
    bmp[16] = 1;
    bmp[23] = ' ';
    bmp[24] = 1;
    bmp[29] = 0xe1;
    for ([_]u8{ 2, 1 }) |records| {
        bytes[Fixture.cmap + 3] = records;
        const font: Font = try .init(&bytes);
        try testing.expectEqual(0, try font.glyphIndex(31));
        try testing.expectEqual(1, try font.glyphIndex(' '));
        try testing.expectEqual(2, try font.glyphIndex('!'));
        try testing.expectError(error.InvalidFont, font.glyphIndex('~'));
        try testing.expectEqual(0, try font.glyphIndex(127));
    }
}

test "format 4 direct and indirect delta, gaps, sentinel and subtable bounds" {
    var bytes = Fixture.make();
    bytes[Fixture.cmap + 3] = 1;
    const font: Font = try .init(&bytes);
    try testing.expectEqual(1, try font.glyphIndex('A'));
    try testing.expectEqual(0, try font.glyphIndex('B'));
    try testing.expectEqual(2, try font.glyphIndex('C'));
    try testing.expectEqual(0, try font.glyphIndex('D'));
    try testing.expectEqual(0, try font.glyphIndex(0xffff));
    try testing.expectEqual(0, try font.glyphIndex(0x10000));
    bytes[Fixture.bmp + 37] = 6;
    try testing.expectError(error.InvalidFont, Font.init(&bytes));
    bytes[Fixture.bmp + 1] = 6;
    try testing.expectError(error.UnsupportedCmap, Font.init(&bytes));
}

test "short and long loca, repeated off-curve flags, signed deltas and exact scratch" {
    var bytes = Fixture.make();
    for (0..2) |format| {
        if (format == 1) {
            bytes[Fixture.head + 51] = 1;
            @memset(bytes[Fixture.loca..][0..16], 0);
            bytes[Fixture.loca + 11] = 26;
            bytes[Fixture.loca + 15] = 50;
        }
        const font: Font = try .init(&bytes);
        var scratch: [4]Point = undefined;
        try testing.expectEqual(0, (try font.outline(0, &.{})).len);
        try testing.expectError(error.InvalidGlyph, font.outline(3, &scratch));
        try testing.expectError(error.BufferTooSmall, font.outline(1, scratch[0..3]));
        try testing.expectEqualSlices(Point, &.{
            .{ .x = 6, .y = 300, .on_curve = true, .end_contour = false },
            .{ .x = 11, .y = 298, .on_curve = false, .end_contour = false },
            .{ .x = 19, .y = 289, .on_curve = false, .end_contour = false },
            .{ .x = 3, .y = 289, .on_curve = true, .end_contour = true },
        }, try font.outline(1, &scratch));
    }
}

test "composite scales before translation and aligns the second child to a parent point" {
    const bytes = Fixture.make();
    const font: Font = try .init(&bytes);
    var scratch: [8]Point = undefined;
    try testing.expectError(error.BufferTooSmall, font.outline(2, scratch[0..7]));
    const points = try font.outline(2, &scratch);
    try testing.expectEqual(8, points.len);
    try testing.expectEqual(-2, points[0].x);
    try testing.expectEqual(153, points[0].y);
    try testing.expect(points[3].end_contour and points[7].end_contour);
    try testing.expectEqual(-3.5, points[4].x);
    try testing.expectEqual(147.5, points[4].y);
    try testing.expectEqual(1.5, points[5].x);
}

test "composite rotates both coordinates and an explicitly scaled offset" {
    var bytes = Fixture.make();
    @memcpy(bytes[Fixture.composite + 10 ..], "\x08\x82\x00\x01\xfe\x03" ++
        "\x00\x00\x40\x00\xc0\x00\x00\x00");
    var scratch: [4]Point = undefined;
    const points = try (try Font.init(&bytes)).outline(2, &scratch);
    try testing.expectEqual(-301, points[1].x);
    try testing.expectEqual(3, points[1].y);
}

test "USE_MY_METRICS moves the outline but keeps the glyph's own metrics" {
    var bytes = Fixture.make();
    bytes[12 + 4 * 16 + 15] = 12; // Extend hmtx to three full records.
    bytes[Fixture.hhea + 35] = 3;
    @memcpy(bytes[Fixture.hmtx + 8 ..][0..4], "\x03\x20\xff\xf9");
    const own: Font = try .init(&bytes);
    try testing.expectEqual(800, try own.advance(2));
    try testing.expectEqual(-7, try own.rawBearing(2));

    bytes[Fixture.composite + 18] = 2; // USE_MY_METRICS on the second child.
    for ([_]i16{ -1, -2, -32768 }) |count| {
        mem.writeInt(i16, bytes[Fixture.composite..][0..2], count, .big);
        const font: Font = try .init(&bytes);
        try testing.expectEqual(800, try font.advance(2));
        try testing.expectEqual(-7, try font.rawBearing(2));
        var scratch: [8]Point = undefined;
        const points = try font.outline(2, &scratch);
        try testing.expectEqual(4, points[0].x); // -2 minus the child's origin (-3 - 3).
    }
}

test "empty components still count against the visit limit" {
    const start = Fixture.composite + 10;
    var bytes: [start + 4096 * 6]u8 = undefined;
    bytes[0..@sizeOf(Fixture.Bytes)].* = Fixture.make();
    const length = bytes.len - Fixture.glyf;
    mem.writeInt(u32, bytes[40..44], length, .big); // glyf directory length.
    mem.writeInt(u16, bytes[Fixture.loca + 6 ..][0..2], length / 2, .big);
    for (0..4096) |i| @memcpy(bytes[start + i * 6 ..][0..6], "\x00\x22\x00\x00\x00\x00");
    bytes[start + 4095 * 6 + 1] = 2;
    try testing.expectError(error.OutlineTooComplex, (try Font.init(&bytes)).outline(2, &.{}));
    bytes[start + 4094 * 6 + 1] = 2;
    try testing.expectEqual(0, (try (try Font.init(&bytes)).outline(2, &.{})).len);
}

test "parent and child phantom attachments are unsupported, beyond them is malformed" {
    var scratch: [8]Point = undefined;
    for (22..24) |arg| {
        var bytes = Fixture.make();
        for (4..8) |phantom| {
            bytes[Fixture.composite + arg] = @intCast(phantom);
            const font: Font = try .init(&bytes);
            try testing.expectError(error.UnsupportedComponent, font.outline(2, &scratch));
        }
        bytes[Fixture.composite + arg] = 8;
        try testing.expectError(error.InvalidFont, (try Font.init(&bytes)).outline(2, &scratch));
    }
    var bytes = Fixture.make();
    bytes[Fixture.composite + 11] = 0x28; // First component must specify an offset.
    bytes[Fixture.composite + 14] = 0;
    try testing.expectError(error.InvalidFont, (try Font.init(&bytes)).outline(2, &scratch));
}

test "malformed outlines cannot read the next glyph or expand cycles" {
    var bytes = Fixture.make();
    var scratch: [8]Point = undefined;
    // Truncate each four-byte coordinate stream after every possible prefix.
    bytes[Fixture.head + 51] = 1;
    @memset(bytes[Fixture.loca..][0..16], 0);
    bytes[Fixture.loca + 15] = 50;
    for (18..26) |end| {
        bytes[Fixture.loca + 11] = @intCast(end);
        try testing.expectError(error.InvalidFont, (try Font.init(&bytes)).outline(1, &scratch));
    }
    bytes = Fixture.make();
    bytes[Fixture.glyf + 16] = 255;
    try testing.expectError(error.InvalidFont, (try Font.init(&bytes)).outline(1, &scratch));
    bytes = Fixture.make();
    bytes[Fixture.composite + 13] = 2;
    try testing.expectError(error.OutlineTooComplex, (try Font.init(&bytes)).outline(2, &scratch));
}

test "reserved component flags change neither the outline nor the advance" {
    var bytes = Fixture.make();
    var expected: [8]Point = undefined;
    const want = try (try Font.init(&bytes)).outline(2, &expected);
    bytes[Fixture.composite + 10] |= 0xe0;
    bytes[Fixture.composite + 11] |= 0x10;
    const font: Font = try .init(&bytes);
    var actual: [8]Point = undefined;
    try testing.expectEqualSlices(Point, want, try font.outline(2, &actual));
    try testing.expectEqual(600, try font.advance(2));
}

test "reject truncated, unsupported and inconsistent sfnt data" {
    var bytes = Fixture.make();
    for (0..bytes.len) |n| try testing.expectError(error.InvalidFont, Font.init(bytes[0..n]));
    try testing.expectError(error.InvalidFaceIndex, Font.initIndex(&bytes, 1));
    try testing.expectError(error.UnsupportedNamedInstance, Font.initIndex(&bytes, 0x10000));
    try testing.expectError(error.InvalidFont, Font.init("OTTO"));
    try testing.expectError(error.InvalidFont, Font.init("ttcf"));
    bytes[Fixture.loca + 7] = 26;
    try testing.expectError(error.InvalidFont, Font.init(&bytes));
    bytes[Fixture.loca + 7] = 12;
    try testing.expectError(error.InvalidFont, Font.init(&bytes));
    bytes = Fixture.make();
    bytes[Fixture.hhea + 35] = 0;
    try testing.expectError(error.InvalidFont, Font.init(&bytes));
    bytes = Fixture.make();
    @memset(bytes[20..24], 255);
    try testing.expectError(error.InvalidFont, Font.init(&bytes));
}
