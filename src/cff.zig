//! Borrowed CFF1 and CFF2. Unhinted Type 2 outlines in
//! sfnt design units. No per-dictionary matrices or affine transforms.

const std = @import("std");
const testing = std.testing;

const Blend = @import("Blend.zig");
const ot = @import("opentype.zig");
const next = ot.next;
const Point = ot.Point;
const take = ot.take;
const variation = @import("variation.zig");

pub fn checkCff2Header(table: []const u8) ot.Error!void {
    if (table.len < 5 or !std.mem.eql(
        u8,
        table[0..3],
        "\x02\x00\x05",
    )) return error.UnsupportedCff2;
    if (try ot.read(u16, table, 3) > table.len - 5) return error.InvalidFont;
}

pub const Face = struct {
    units_per_em: u16,
    glyph_count: u16,
    strings: Index,
    global: Index,
    local: Index,
    cid: ?Cid,
    blend: ?Blend,

    pub fn initIndex(bytes: []const u8, index: u32) !Face {
        if (index > 0xffff) return error.UnsupportedNamedInstance;
        const dir = try ot.faceDirectory(bytes, @intCast(index), .cff);
        if (ot.find(bytes, dir, "fvar")) |_| return error.UnsupportedCff else |err| {
            if (err != error.MissingTable) return err;
        }
        const units = try ot.read(u16, try ot.find(bytes, dir, "head"), 18);
        const count = try ot.read(u16, try ot.find(bytes, dir, "maxp"), 4);
        const table = try ot.find(bytes, dir, "CFF ");
        return initTable(table, units, count);
    }

    fn initTable(table: []const u8, units: u16, count: u16) !Face {
        if (table.len < 4 or table[0] != 1 or table[1] != 0 or table[2] < 4 or
            table[2] > table.len or table[3] == 0 or table[3] > 4) return error.InvalidFont;
        var data = table[table[2]..];
        const names: Index = try .parse(&data);
        const top: Index = try .parse(&data);
        if (names.count != 1 or top.count != 1) return error.UnsupportedCff;
        const custom: Index = try .parse(&data);
        const global: Index = try .parse(&data);
        const dict: Dict = try .parse(try top.get(0), .top);
        if (!dict.ros) try checkScale(dict.scale orelse 0.001, units);
        if (dict.strings == 0 or dict.strings > table.len) return error.InvalidFont;
        data = table[dict.strings..];
        const strings: Index = try .parse(&data);
        if (count == 0 or strings.count != count) return error.InvalidFont;
        var face: Face = .{
            .units_per_em = units,
            .glyph_count = count,
            .strings = strings,
            .global = global,
            .local = .{},
            .cid = null,
            .blend = null,
        };
        if (dict.ros) {
            face.cid = try .parse(
                table,
                &dict,
                count,
                .{ .units = units, .sids = 391 + custom.count },
            );
        } else {
            face.local = try readLocal(table, &dict, .private);
        }
        return face;
    }

    /// Keep the resolved design coordinates for glyphs that need FreeType.
    pub fn initCff2(
        bytes: []const u8,
        index: u32,
        axes: []const variation.Axis,
        coords: *variation.Coordinates,
    ) !Face {
        const dir = try ot.faceDirectory(bytes, @truncate(index), .cff2);
        if (ot.find(bytes, dir, "VARC")) |_| return error.UnsupportedCff else |err| {
            if (err != error.MissingTable) return err;
        }
        const fvar = try ot.find(bytes, dir, "fvar");
        const avar = ot.find(bytes, dir, "avar") catch |err| switch (err) {
            error.MissingTable => null,
            else => return err,
        };
        coords.* = try variation.resolveTables(fvar, avar, index >> 16, axes);
        const units = try ot.read(u16, try ot.find(bytes, dir, "head"), 18);
        const count = try ot.read(u16, try ot.find(bytes, dir, "maxp"), 4);
        const table = try ot.find(bytes, dir, "CFF2");
        try checkCff2Header(table);
        var data = table[5..];
        const top: Dict = try .parse(try take(&data, try ot.read(u16, table, 3)), .top2);
        try checkScale(top.scale orelse 0.001, units);
        const global: Index = try .parse2(&data);
        if (top.fd_array == 0 or top.store == 0 or top.strings == 0) return error.UnsupportedCff;
        if (@max(top.fd_array, top.store, top.strings) > table.len) return error.InvalidFont;
        data = table[top.strings..];
        const strings: Index = try .parse2(&data);
        if (count == 0 or strings.count != count) return error.InvalidFont;
        var face: Face = .{
            .units_per_em = units,
            .glyph_count = count,
            .strings = strings,
            .global = global,
            .blend = try .parse(table[top.store..], coords.blend[0..coords.count]),
            .local = .{},
            .cid = null,
        };
        if (top.fd_select != 0) {
            face.cid = try .parse(table, &top, count, null);
        } else {
            data = table[top.fd_array..];
            const fonts: Index = try .parse2(&data);
            if (fonts.count != 1) return error.InvalidFont;
            const dict: Dict = try .parse(try fonts.get(0), .font);
            face.local = try readLocal(table, &dict, .private2);
        }
        return face;
    }

    fn localOffset(table: []const u8, dict: *const Dict, kind: Dict.Kind) !usize {
        const private = try ot.range(table, dict.offset, dict.size);
        const subrs = (try Dict.parse(private, kind)).subrs;
        if (subrs == 0) return 0;
        if (subrs < dict.size or subrs > table.len - dict.offset) return error.InvalidFont;
        return dict.offset + subrs;
    }

    fn readLocal(table: []const u8, dict: *const Dict, kind: Dict.Kind) !Index {
        const offset = try localOffset(table, dict, kind);
        if (offset == 0) return .{};
        var data = table[offset..];
        return if (kind == .private2) Index.parse2(&data) else Index.parse(&data);
    }

    /// Design units, Y up. Each contour starts on curve; controls always
    /// occur in pairs followed by an endpoint. Never use scratch on error.
    pub fn outline(self: *const Face, glyph: u16, scratch: []Point) ![]const Point {
        if (glyph >= self.glyph_count) return error.InvalidGlyph;
        var pen: Pen = .{ .points = .initBuffer(scratch), .glyph = glyph };
        try pen.run(self, try self.strings.get(glyph));
        return pen.points.items;
    }
};

const Cid = struct {
    table: []const u8,
    select: []const u8,
    // Store only offsets, not a full Index per dictionary in every Face.
    locals: [32]u32 = @splat(0),

    /// What only CFF1 has: string IDs, and a matrix in each font dictionary.
    const First = struct { units: u16, sids: usize };

    fn parse(table: []const u8, top: *const Dict, count: u16, cff1: ?First) !Cid {
        // CFF2 widens every INDEX count.
        const cff2 = cff1 == null;
        if (cff1) |first| if (top.max_sid >= first.sids) return error.InvalidFont;
        if (top.fd_array == 0 or top.fd_select == 0) return error.InvalidFont;
        if (@max(top.fd_array, top.fd_select) >= table.len) return error.InvalidFont;
        var data = table[top.fd_array..];
        const fonts = if (cff2) try Index.parse2(&data) else try Index.parse(&data);
        if (fonts.count == 0) return error.InvalidFont;
        var result: Cid = .{
            .table = table,
            .select = try parseSelect(table[top.fd_select..], count, fonts.count),
        };
        if (fonts.count > result.locals.len) return error.UnsupportedCff;
        for (0..fonts.count) |i| {
            const font: Dict = try .parse(try fonts.get(i), if (cff2) .font else .cid_font);
            if (font.offset == 0) return error.InvalidFont;
            if (cff1) |first| {
                if (font.font_name == null or font.font_name.? >= first.sids)
                    return error.InvalidFont;
                // Either dictionary can hold the scale, or both a part of it.
                const own: f64 = font.scale orelse if (top.scale == null) 0.001 else 1;
                try checkScale(own * (top.scale orelse 1), first.units);
            }
            const offset = try Face.localOffset(
                table,
                &font,
                if (cff2) .private2 else .cid_private,
            );
            if (offset == 0) continue;
            data = table[offset..];
            _ = if (cff2) try Index.parse2(&data) else try Index.parse(&data);
            result.locals[i] = @intCast(offset);
        }
        return result;
    }

    fn parseSelect(bytes: []const u8, count: u16, fonts: usize) ![]const u8 {
        var data = bytes;
        switch (try next(u8, &data)) {
            0 => for (try take(&data, count)) |fd| {
                if (fd >= fonts) return error.InvalidFont;
            },
            3 => {
                const ranges = try next(u16, &data);
                if (ranges == 0 or ranges > count) return error.InvalidFont;
                var first = try next(u16, &data);
                if (first != 0) return error.InvalidFont;
                for (0..ranges) |_| {
                    if (try next(u8, &data) >= fonts) return error.InvalidFont;
                    const limit = try next(u16, &data);
                    if (limit <= first) return error.InvalidFont;
                    first = limit;
                }
                if (first != count) return error.InvalidFont;
            },
            else => return error.UnsupportedCff,
        }
        return bytes[0 .. bytes.len - data.len];
    }

    fn local(self: *const Cid, glyph: u16, cff2: bool) !Index {
        const fd = if (self.select[0] == 0) self.select[1 + @as(usize, glyph)] else fd: {
            // Find the last range starting at or before this glyph ID.
            var low: usize = 0;
            var high: usize = try ot.read(u16, self.select, 1);
            while (high - low > 1) {
                const mid = (low + high) / 2;
                if (try ot.read(u16, self.select, 3 + mid * 3) <= glyph) low = mid else high = mid;
            }
            break :fd self.select[5 + low * 3];
        };
        const offset = self.locals[fd];
        if (offset == 0) return .{};
        // All offsets and object extents were checked at face initialization.
        var data = self.table[offset..];
        return Index.header(&data, if (cff2) try next(u32, &data) else try next(u16, &data));
    }
};

const Index = struct {
    count: usize = 0,
    width: usize = 0,
    offsets: []const u8 = &.{},
    data: []const u8 = &.{},

    fn parse(data: *[]const u8) !Index {
        return parseCount(data, try next(u16, data));
    }

    fn parse2(data: *[]const u8) !Index {
        const count = try next(u32, data);
        if (count > 65535) return error.UnsupportedCff;
        return parseCount(data, count);
    }

    fn header(data: *[]const u8, count: usize) !Index {
        if (count == 0) return .{};
        const width: usize = try next(u8, data);
        if (width == 0 or width > 4) return error.InvalidFont;
        const offsets = try take(data, (count + 1) * width);
        return .{
            .count = count,
            .width = width,
            .offsets = offsets,
            .data = data.*,
        };
    }

    fn parseCount(data: *[]const u8, count: usize) !Index {
        var result = try header(data, count);
        if (count == 0) return result;
        if (result.offset(0) != 1) return error.InvalidFont;
        var previous: usize = 1;
        for (1..count + 1) |i| {
            const end = result.offset(i);
            if (end < previous) return error.InvalidFont;
            previous = end;
        }
        result.data = try take(data, previous - 1);
        return result;
    }

    fn offset(self: *const Index, i: usize) usize {
        var value: u32 = 0;
        for (self.offsets[i * self.width ..][0..self.width]) |b| value = value << 8 | b;
        return value;
    }

    fn get(self: *const Index, i: usize) ![]const u8 {
        if (i >= self.count) return error.InvalidFont;
        return self.data[self.offset(i) - 1 .. self.offset(i + 1) - 1];
    }

    fn call(self: *const Index, operand: f64) ![]const u8 {
        const bias: f64 = if (self.count < 1240) 107 else if (self.count < 33900) 1131 else 32768;
        const i = operand + bias;
        if (i < 0 or i > 65535 or @trunc(i) != i) return error.InvalidFont;
        return self.get(@intFromFloat(i));
    }
};

fn integer(b: u8, data: *[]const u8) !i32 {
    const n: i32 = b;
    return switch (b) {
        28 => try next(i16, data),
        32...246 => n - 139,
        247...250 => (n - 247) * 256 + try next(u8, data) + 108,
        251...254 => -(n - 251) * 256 - try next(u8, data) - 108,
        else => error.InvalidFont,
    };
}

fn real(data: *[]const u8) !f64 {
    var buf: [48]u8 = undefined;
    var len: usize = 0;
    while (len + 4 <= buf.len) {
        const byte = try next(u8, data);
        for ([_]u8{ byte >> 4, byte & 15 }) |digit| {
            if (digit == 15) {
                const value = std.fmt.parseFloat(f64, buf[0..len]) catch return error.InvalidFont;
                if (!std.math.isFinite(value)) return error.UnsupportedCff;
                return value;
            }
            if (digit == 13) return error.InvalidFont;
            if (digit == 12) {
                buf[len] = 'e';
                len += 1;
            }
            buf[len] = "0123456789.e-?-"[digit];
            len += 1;
        }
    }
    return error.UnsupportedCff;
}

// Inter encodes 1/2048 as 0.00048828. Accept decimal rounding only when the
// implied integer em agrees with head.
fn checkScale(scale: f64, units: u16) !void {
    if (units < 16 or units > 16384 or @abs(scale * @as(f64, @floatFromInt(units)) - 1) > 0.00001)
        return error.UnsupportedCff;
}

const Dict = struct {
    strings: usize = 0,
    offset: usize = 0,
    size: usize = 0,
    subrs: usize = 0,
    fd_array: usize = 0,
    fd_select: usize = 0,
    ros: bool = false,
    max_sid: u16 = 0,
    font_name: ?u16 = null,
    store: usize = 0,
    scale: ?f64 = null,

    const Kind = enum { top, private, cid_font, cid_private, top2, font, private2 };

    fn cidOperator(self: *Dict, op: u16, args: []const i32) !void {
        switch (op) {
            0x0c24, 0x0c25 => {
                const offset = if (op == 0x0c24) &self.fd_array else &self.fd_select;
                if (offset.* != 0 or args.len != 1 or args[0] <= 0) return error.InvalidFont;
                offset.* = @intCast(args[0]);
            },
            // Naming, metrics and CID metadata do not select outlines by glyph ID.
            0...4, 0x0c00, 0x0c15 => {
                if (args.len != 1 or args[0] < 0 or args[0] > 65535) return error.InvalidFont;
                self.max_sid = @max(self.max_sid, @as(u16, @intCast(args[0])));
            },
            5 => if (args.len != 4) return error.InvalidFont,
            15, 0x0c01...0x0c04, 0x0c1f...0x0c22 => if (args.len != 1) return error.InvalidFont,
            else => return error.UnsupportedCff,
        }
    }

    fn metadata(self: *Dict, kind: Kind, op: u16, args: []const i32) !void {
        const n = args.len;
        switch (kind) {
            .cid_font => {
                if (op != 0x0c26) return error.UnsupportedCff;
                if (n != 1 or self.font_name != null) return error.InvalidFont;
                self.font_name = std.math.cast(u16, args[0]) orelse return error.InvalidFont;
            },
            .cid_private => switch (op) {
                6...9 => if (n % 2 != 0 or n > @as(
                    usize,
                    if (op == 6 or op == 8) 14 else 10,
                )) return error.InvalidFont,
                0x0c0c, 0x0c0d => if (n > 12) return error.InvalidFont,
                10, 11, 20, 21, 0x0c09...0x0c0b, 0x0c0e, 0x0c11...0x0c13 => if (n != 1)
                    return error.InvalidFont,
                else => return error.UnsupportedCff,
            },
            .top2, .font => return error.UnsupportedCff,
            .private2 => switch (op) {
                // Blended hint values do not affect unhinted geometry.
                6...11, 23, 0x0c09...0x0c0e, 0x0c11 => {},
                22 => if (n != 1 or args[0] != 0) return error.UnsupportedCff,
                else => return error.UnsupportedCff,
            },
            .top, .private => if ((op < 0x0c00 and op > 21) or
                (kind == .top and (op == 0x0c06 or op >= 0x0c14)))
                return error.UnsupportedCff,
        }
    }

    fn parse(bytes: []const u8, kind: Kind) !Dict {
        if (bytes.len > 65535) return error.UnsupportedCff;
        var data = bytes;
        var result: Dict = .{};
        // CFF2 private hint arrays can carry a delta per region per value.
        var stack: [513]i32 = undefined;
        // FontMatrix and the ROS supplement accept both integer and real operands.
        var values: [6]f64 = undefined;
        var n: usize = 0;
        var first = true;
        while (data.len != 0) {
            const b = try next(u8, &data);
            if (b >= 28) {
                if (n == stack.len or (kind != .private2 and n == 48)) return error.InvalidFont;
                if (b == 30) {
                    const value = try real(&data);
                    if (n < values.len) values[n] = value;
                    stack[n] = -1; // A real cannot be a byte offset or SID.
                } else {
                    stack[n] = if (b == 29) try next(i32, &data) else try integer(b, &data);
                    if (n < values.len) values[n] = @floatFromInt(stack[n]);
                }
                n += 1;
                continue;
            }
            const op: u16 = if (b == 12) 0x0c00 + @as(u16, try next(u8, &data)) else b;
            if (kind == .top and op == 0x0c1e) {
                if (!first or n != 3 or stack[0] < 0 or stack[1] < 0 or values[2] < 0)
                    return error.InvalidFont;
                result.max_sid = std.math.cast(
                    u16,
                    @max(stack[0], stack[1]),
                ) orelse return error.InvalidFont;
                result.ros = true;
            } else if ((kind == .top or kind == .top2 or kind == .cid_font) and op == 0x0c07) {
                if (n != 6 or result.scale != null or values[0] <= 0 or values[0] != values[3] or
                    values[1] != 0 or values[2] != 0 or values[4] != 0 or values[5] != 0)
                    return error.UnsupportedCff;
                result.scale = values[0];
            } else if (kind == .top2 and (op == 0x0c24 or op == 0x0c25)) {
                try result.cidOperator(op, stack[0..n]);
            } else if (kind == .top2 and op == 24) {
                if (n != 1 or stack[0] <= 0 or result.store != 0) return error.InvalidFont;
                result.store = @intCast(stack[0]);
            } else if ((kind == .top or kind == .top2) and op == 17) {
                if (n != 1 or stack[0] <= 0 or result.strings != 0) return error.InvalidFont;
                result.strings = @intCast(stack[0]);
            } else if (result.ros) {
                try result.cidOperator(op, stack[0..n]);
            } else if ((kind == .top or kind == .font or kind == .cid_font) and op == 18) {
                if (n != 2 or stack[0] < 0 or stack[1] < 0) return error.InvalidFont;
                if (kind != .top and (stack[1] == 0 or result.offset != 0))
                    return error.InvalidFont;
                result.size = @intCast(stack[0]);
                result.offset = @intCast(stack[1]);
            } else if (op == 19 and
                (kind == .private or kind == .private2 or kind == .cid_private))
            {
                if (n != 1 or stack[0] <= 0 or result.subrs != 0) return error.InvalidFont;
                result.subrs = @intCast(stack[0]);
            } else try result.metadata(kind, op, stack[0..n]);
            first = false;
            n = 0;
        }
        if (n != 0) return error.InvalidFont;
        return result;
    }
};

const Pen = struct {
    points: std.ArrayList(Point),
    glyph: u16 = 0,
    x: f64 = 0,
    y: f64 = 0,
    stems: usize = 0,
    width_pending: bool = true,
    cff2: bool = false,
    move_pending: bool = false,

    fn run(self: *Pen, face: *const Face, program: []const u8) !void {
        self.cff2 = face.blend != null;
        const local = if (face.cid) |*cid| try cid.local(self.glyph, self.cff2) else face.local;
        self.width_pending = !self.cff2;
        var data = program;
        var returns: [10][]const u8 = undefined;
        var depth: usize = 0;
        var stack: [513]f64 = undefined;
        var n: usize = 0;
        var allow_vsindex = self.cff2;
        var regions: Blend.Set = if (face.blend) |*blend| try blend.set(0) else &.{};
        // Bound expanded work even for repeated calls that emit no points.
        for (0..1 << 18) |_| {
            // CFF2 uses the INDEX object boundary for return and endchar.
            const implicit = data.len == 0 and self.cff2;
            const op: u8 = if (implicit) (if (depth == 0) 14 else 11) else try next(u8, &data);
            if (!implicit and self.cff2 and (op == 11 or op == 14)) return error.UnsupportedCff;
            switch (op) {
                28, 32...255 => {
                    if (n == 48 and !self.cff2) return error.InvalidFont;
                    if (n == stack.len) return error.OutlineTooComplex;
                    stack[n] = if (op == 255)
                        @as(f64, @floatFromInt(try next(i32, &data))) / 65536
                    else
                        @floatFromInt(try integer(op, &data));
                    n += 1;
                },
                15 => {
                    const blend = if (face.blend) |*b| b else return error.UnsupportedCff;
                    if (!allow_vsindex or n != 1 or stack[0] < 0 or stack[0] > 65535)
                        return error.InvalidFont;
                    allow_vsindex = false;
                    regions = try blend.set(@intFromFloat(stack[0]));
                    n = 0;
                },
                16 => {
                    const blend = if (face.blend) |*b| b else return error.UnsupportedCff;
                    allow_vsindex = false;
                    n = try blend.apply(regions, stack[0..n]);
                },
                10, 29 => {
                    if (n == 0) return error.InvalidFont;
                    if (depth == returns.len) return error.OutlineTooComplex;
                    returns[depth] = data;
                    depth += 1;
                    n -= 1;
                    const subrs = if (op == 10) &local else &face.global;
                    data = try subrs.call(stack[n]);
                },
                11 => {
                    if (depth == 0) return error.InvalidFont;
                    depth -= 1;
                    data = returns[depth];
                },
                14 => {
                    // Four extra operands select deprecated seac composition.
                    if (n > @as(
                        usize,
                        @intFromBool(self.width_pending),
                    )) return error.UnsupportedCff;
                    self.close();
                    return;
                },
                else => {
                    try self.execute(op, stack[0..n], &data);
                    self.width_pending = false;
                    n = 0;
                },
            }
        }
        return error.OutlineTooComplex;
    }

    fn close(self: *Pen) void {
        if (self.points.items.len != 0)
            self.points.items[self.points.items.len - 1].end_contour = true;
    }

    fn point(self: *Pen, dx: f64, dy: f64, on: bool) !void {
        self.x += dx;
        self.y += dy;
        if (@abs(self.x) > 32768 or @abs(self.y) > 32768) return error.OutlineTooComplex;
        // FreeType's unhinted 1/64 transform rounds to 16.16 before it
        // floors to design units. Never quantize the relative pen itself.
        self.points.appendBounded(.{
            .x = @floatCast(if (self.cff2) @floor(@round(self.x * 1024) / 1024) else self.x),
            .y = @floatCast(if (self.cff2) @floor(@round(self.y * 1024) / 1024) else self.y),
            .on_curve = on,
            .end_contour = false,
        }) catch return error.BufferTooSmall;
    }

    fn execute(self: *Pen, op: u8, args: []const f64, data: *[]const u8) !void {
        var a = args;
        switch (op) {
            1, 3, 18, 19, 20, 23 => {
                if (a.len % 2 != 0 and !self.width_pending) return error.InvalidFont;
                self.stems += a.len / 2;
                if (self.stems > 96) return error.InvalidFont;
                if (op == 19 or op == 20) _ = try take(data, (self.stems + 7) / 8);
                return;
            },
            4, 21, 22 => {
                const count: usize = if (op == 21) 2 else 1;
                if (self.width_pending and a.len == count + 1) a = a[1..];
                if (a.len != count) return error.InvalidFont;
                self.close();
                // Moves change the relative origin, but only drawn contours
                // contribute to the control box or consume point storage.
                if (op != 4) self.x += a[0];
                if (op != 22) self.y += a[count - 1];
                self.move_pending = true;
                return;
            },
            else => {},
        }
        if (self.move_pending) {
            try self.point(0, 0, true);
            self.move_pending = false;
        }
        if (self.points.items.len == 0 or a.len == 0) return error.InvalidFont;
        switch (op) {
            6, 7 => {
                var horizontal = op == 6;
                for (a) |delta| {
                    try self.point(
                        if (horizontal) delta else 0,
                        if (horizontal) 0 else delta,
                        true,
                    );
                    horizontal = !horizontal;
                }
            },
            5, 8, 24, 25 => {
                const tail: usize = if (op == 24) 2 else if (op == 25) 6 else 0;
                const step: usize = if (op == 5 or op == 25) 2 else 6;
                if (a.len <= tail or (a.len - tail) % step != 0) return error.InvalidFont;
                while (a.len > tail) : (a = a[step..]) try self.segment(a[0..step]);
                if (tail != 0) try self.segment(a);
            },
            26, 27, 30, 31 => try self.curves(op, a),
            12 => try self.flex(try next(u8, data), a),
            else => return error.UnsupportedCff,
        }
    }

    // Unhinted flex always draws two cubics, regardless of flex depth.
    fn flex(self: *Pen, op: u8, a: []const f64) !void {
        switch (op) {
            34 => { // hflex
                if (a.len != 7) return error.InvalidFont;
                try self.segment(&.{ a[0], 0, a[1], a[2], a[3], 0 });
                try self.segment(&.{ a[4], 0, a[5], -a[2], a[6], 0 });
            },
            35 => { // flex
                if (a.len != 13) return error.InvalidFont;
                try self.segment(a[0..6]);
                try self.segment(a[6..12]);
            },
            36 => { // hflex1
                if (a.len != 9) return error.InvalidFont;
                try self.segment(&.{ a[0], a[1], a[2], a[3], a[4], 0 });
                try self.segment(&.{ a[5], 0, a[6], a[7], a[8], -(a[1] + a[3] + a[7]) });
            },
            37 => { // flex1 returns to the origin on the shorter axis.
                if (a.len != 11) return error.InvalidFont;
                const dx = a[0] + a[2] + a[4] + a[6] + a[8];
                const dy = a[1] + a[3] + a[5] + a[7] + a[9];
                const horizontal = @abs(dx) > @abs(dy);
                try self.segment(a[0..6]);
                const last_x = if (horizontal) a[10] else -dx;
                const last_y = if (horizontal) -dy else a[10];
                try self.segment(&.{ a[6], a[7], a[8], a[9], last_x, last_y });
            },
            else => return error.UnsupportedCff,
        }
    }

    fn segment(self: *Pen, a: []const f64) !void {
        if (a.len == 6) {
            try self.point(a[0], a[1], false);
            try self.point(a[2], a[3], false);
        }
        try self.point(a[a.len - 2], a[a.len - 1], true);
    }

    // vv/hh can specify the first control's other delta. vh/hv alternate
    // direction and can specify the last endpoint's other delta instead.
    fn curves(self: *Pen, op: u8, args: []const f64) !void {
        if (args.len < 4 or args.len % 4 > 1) return error.InvalidFont;
        var horizontal = op == 27 or op == 31;
        const alternate = op >= 30;
        const extra = !alternate and args.len % 4 == 1;
        var first: f64 = if (extra) args[0] else 0;
        var a = args[@intFromBool(extra)..];
        while (a.len >= 4) : (a = a[4..]) {
            try self.point(if (horizontal) a[0] else first, if (horizontal) first else a[0], false);
            try self.point(a[1], a[2], false);
            if (alternate) horizontal = !horizontal;
            const last = if (a.len == 5) a[4] else 0;
            try self.point(if (horizontal) a[3] else last, if (horizontal) last else a[3], true);
            first = 0;
        }
    }
};

test "CID selects local subroutines by glyph ID even inside a global call" {
    const program = "\x8b\x16\x20\x1d\x0e";
    const prefix = "\x01\x00\x04\x01\x00\x01\x01\x01\x02A" ++
        "\x00\x01\x01\x01\x10\x8b\x8c\x8b\x0c\x1e\xb3\x0f\xb8\x11\xce\x0c\x24\xf4\x0c\x25" ++
        "\x00\x00\x00\x01\x01\x01\x04\x20\x0a\x0b" ++ // Global calls local -107.
        "\x00\x00\x07\x00\x09" ++ // CIDs 0, 7, 9.
        "\x00\x03\x01\x01\x06\x0b\x10" ++ program ++ program ++ program ++
        "\x00\x02\x01\x01\x07\x0d\x8c\x0c\x26\x8d\xe0\x12\x8d\x0c\x26\x8d\xea\x12" ++
        "\x8d\x13\x00\x01\x01\x01\x04\x90\x06\x0b" ++ // Private at 85: +5.
        "\x8d\x13\x00\x01\x01\x01\x04\x84\x06\x0b"; // Private at 95: -7.
    const direct = prefix ++ "\x00\x01\x01\x00";
    const ranges = prefix ++ "\x03\x00\x02\x00\x00\x01\x00\x02\x00\x00\x03";
    var scratch: [2]Point = undefined;
    for ([_][]const u8{ direct, ranges }) |table| {
        const face: Face = try .initTable(table, 1000, 3);
        for ([_]f32{ -7, -7, 5 }, 0..) |x, i| {
            const points = try face.outline(@intCast(i), &scratch);
            try testing.expectEqual(2, points.len);
            try testing.expectEqual(x, points[1].x);
            try testing.expect(points[1].end_contour);
        }
        try testing.expectError(error.InvalidGlyph, face.outline(3, &scratch));
        for (0..table.len) |len| {
            try testing.expectError(error.InvalidFont, Face.initTable(table[0..len], 1000, 3));
        }
    }
    for ([_]struct { usize, u8 }{
        .{ 24, 139 }, // Null FDArray.
        .{ 27, 139 }, // Null FDSelect.
        .{ 82, 246 }, // Private extends past the table.
        .{ 95, 140 }, // Subrs overlaps Private.
        .{ 95, 246 }, // Subrs past the table.
        .{ 100, 0 }, // Local INDEX starts at zero.
        .{ 101, 255 }, // Local object extends past the table.
    }) |change| {
        var bad = direct.*;
        bad[change[0]] = change[1];
        try testing.expectError(error.InvalidFont, Face.initTable(&bad, 1000, 3));
    }
    // A dictionary without Subrs cannot borrow another dictionary's program.
    var missing = direct.*;
    missing[96] = 20; // defaultWidthX instead of Subrs.
    const face: Face = try .initTable(&missing, 1000, 3);
    try testing.expectError(error.InvalidFont, face.outline(1, &scratch));
    try testing.expectEqual(5, (try face.outline(2, &scratch))[1].x);
}

test "CID font dictionaries can hold the scale, like in Unifont" {
    // 0.05 for an em of 20 units.
    const matrix = "\x1e\xa0\x5f\x8b\x8b\x1e\xa0\x5f\x8b\x8b\x0c\x07";
    const program = "\x8b\x16\x20\x1d\x0e";
    const table = "\x01\x00\x04\x01\x00\x01\x01\x01\x02A" ++
        "\x00\x01\x01\x01\x11\x8b\x8c\x8b\x0c\x1e\xb4\x0f\xb9\x11\xcf\x0c\x24\xf7\x18\x0c\x25" ++
        "\x00\x00\x00\x01\x01\x01\x04\x20\x0a\x0b\x00\x00\x07\x00\x09" ++
        "\x00\x03\x01\x01\x06\x0b\x10" ++ program ++ program ++ program ++
        "\x00\x02\x01\x01\x14\x27" ++ matrix ++ "\x8c\x0c\x26\x8d\xf7\x04\x12" ++
        matrix ++ "\x8d\x0c\x26\x8d\xf7\x0e\x12" ++
        "\x8d\x13\x00\x01\x01\x01\x04\x90\x06\x0b" ++
        "\x8d\x13\x00\x01\x01\x01\x04\x84\x06\x0b\x00\x01\x01\x00";
    const face: Face = try .initTable(table, 20, 3);
    var scratch: [2]Point = undefined;
    try testing.expectEqual(5, (try face.outline(2, &scratch))[1].x);
    try testing.expectError(error.UnsupportedCff, Face.initTable(table, 1000, 3));
}

test "CID ROS accepts a real supplement but requires integer string IDs" {
    const ros: Dict = try .parse("\x8b\x8c\x1e\x0f\x0c\x1e", .top);
    try testing.expect(ros.ros);
    try testing.expectEqual(1, ros.max_sid);
    try testing.expectError(error.InvalidFont, Dict.parse("\x8b\x8c\x1e\xe1\xff\x0c\x1e", .top));
    try testing.expectError(error.InvalidFont, Dict.parse("\x1e\x0f\x8c\x8b\x0c\x1e", .top));
}

test "CID requires a complete FDSelect and unambiguous dictionaries" {
    for ([_][]const u8{
        "\x00\x00\x01\x02", // Invalid FD in format 0.
        "\x03\x00\x00\x00\x03", // Empty ranges.
        "\x03\x00\x01\x00\x01\x00\x00\x03", // Missing glyph zero.
        "\x03\x00\x01\x00\x00\x02\x00\x03", // Invalid FD in format 3.
        "\x03\x00\x02\x00\x00\x00\x00\x00\x01\x00\x03", // Duplicate start.
        "\x03\x00\x01\x00\x00\x00\x00\x02", // Short sentinel.
        "\x03\x00\x01\x00\x00\x00\x00\x04", // Long sentinel.
    }) |data| try testing.expectError(error.InvalidFont, Cid.parseSelect(data, 3, 2));
    try testing.expectError(error.UnsupportedCff, Cid.parseSelect("\x04", 3, 2));
    const offsets: [34]u8 = @splat(1);
    const too_many = "\x00\x00\x00\x00\x21\x01" ++ offsets;
    try testing.expectError(
        error.UnsupportedCff,
        Cid.parse(
            too_many,
            &.{ .fd_select = 1, .fd_array = 3 },
            1,
            .{ .units = 1000, .sids = 391 },
        ),
    );
    const ros = "\x8b\x8c\x8b\x0c\x1e";
    const fd = "\x8c\x0c\x24";
    try testing.expectError(error.UnsupportedCff, Dict.parse(fd, .top));
    try testing.expectError(error.InvalidFont, Dict.parse(ros ++ ros, .top));
    try testing.expectError(error.InvalidFont, Dict.parse(ros ++ fd ++ fd, .top));
    try testing.expectError(error.InvalidFont, Dict.parse("\x8c\x8d\x12\x8c\x8e\x12", .cid_font));
    try testing.expectError(error.InvalidFont, Dict.parse("\x8f\x13\x8f\x13", .cid_private));
}

test "FontMatrix accepts Inter's rounded reciprocal but not transforms or mismatched em" {
    const scale = "\x1e\x48\x82\x8c\x8f"; // 48828E-8
    const diagonal = scale ++ "\x8b\x8b" ++ scale;
    const dict: Dict = try .parse(diagonal ++ "\x8b\x8b\x0c\x07", .top);
    try checkScale(dict.scale.?, 2048);
    try testing.expectError(error.UnsupportedCff, checkScale(dict.scale.?, 2047));
    try testing.expectError(error.UnsupportedCff, Dict.parse(diagonal ++ "\x8b\x8c\x0c\x07", .top));
    try testing.expectError(
        error.UnsupportedCff,
        Dict.parse(scale ++ "\x8b\x8c" ++ scale ++ "\x8b\x8b\x0c\x07", .top),
    );
    try testing.expectError(error.InvalidFont, Dict.parse(scale ++ "\x11", .top));
}

test "CFF2 selects wide local indexes and multiplies overlapping axis ramps" {
    const table = "\x00\x00\x01\x00" ++ // FDSelect: glyphs use dictionaries 1, 0.
        "\x00\x00\x00\x02\x01\x01\x04\x07\x8d\x9d\x12\x8d\xab\x12" ++
        "\x8d\x13\x00\x00\x00\x01\x01\x01\x06\x95\x9b\x8c\x10\x06" ++ // 10 + 16w
        "\x8d\x13\x00\x00\x00\x01\x01\x01\x06\x90\x83\x8c\x10\x06"; // 5 - 8w
    const top: Dict = try .parse("\x8f\x0c\x24\x8c\x0c\x25", .top2);
    const store = "\x00\x24\x00\x01\x00\x00\x00\x0c\x00\x01\x00\x00\x00\x1c" ++
        "\x00\x02\x00\x01\x00\x00\x20\x00\x40\x00\xc0\x00\xc0\x00\x00\x00" ++
        "\x00\x00\x00\x00\x00\x01\x00\x00";
    var strings: []const u8 = "\x00\x00\x00\x02\x01\x01\x05\x09\x8b\x16\x20\x0a\x8b\x16\x20\x0a";
    const face: Face = .{
        .units_per_em = 1000,
        .glyph_count = 2,
        .strings = try .parse2(&strings),
        .global = .{},
        .cid = try .parse(table, &top, 2, null),
        .blend = try .parse(store, &.{ 49152, -16384 }), // 1/2 × 1/4
        .local = .{},
    };
    var scratch: [2]Point = undefined;
    try testing.expectEqual(4, (try face.outline(0, &scratch))[1].x);
    try testing.expectEqual(12, (try face.outline(1, &scratch))[1].x);
    try testing.expectError(error.InvalidFont, Blend.parse(store, &.{0}));
    try testing.expectError(error.InvalidFont, Cid.parse(table[0 .. table.len - 1], &top, 2, null));
    const hints: [54]u8 = @splat(139);
    _ = try Dict.parse(hints ++ "\x91\x17\x06", .private2);
}

test "CFF2 blends in region index order and returns implicitly with a fractional pen" {
    // Negative then positive endpoint regions, referenced in reverse order.
    const store = "\x00\x26\x00\x01\x00\x00\x00\x0c\x00\x01\x00\x00\x00\x1c" ++
        "\x00\x01\x00\x02\xc0\x00\xc0\x00\x00\x00\x00\x00\x40\x00\x40\x00" ++
        "\x00\x00\x00\x00\x00\x02\x00\x01\x00\x00";
    for (0..store.len) |len| try testing.expectError(
        error.InvalidFont,
        Blend.parse(store[0..len], &.{0}),
    );
    try testing.expectError(error.InvalidFont, Blend.parse(store[0..39] ++ "\x02", &.{0}));
    try testing.expectError(
        error.InvalidFont,
        Blend.parse(store[0..9] ++ "\x02" ++ store[10..], &.{0}),
    );
    // The local subroutine leaves (-0.5, 4.5) for both move and line.
    var local: []const u8 = "\x00\x00\x00\x01\x01\x01\x09" ++
        "\x8b\x8e\x8a\x91\x8e\x95\x8d\x10";
    var strings: []const u8 = "\x00\x00\x00\x02\x01\x01\x01\x09\x8b\x0f\x20\x0a\x15\x20\x0a\x05";
    const face: Face = .{
        .units_per_em = 1000,
        .glyph_count = 2,
        .strings = try .parse2(&strings),
        .local = try .parse2(&local),
        .global = .{},
        .blend = try .parse(store, &.{32768}),
        .cid = null,
    };
    var scratch: [2]Point = undefined;
    try testing.expectEqual(0, (try face.outline(0, &scratch)).len);
    const points = try face.outline(1, &scratch);
    try testing.expectEqual(2, points.len);
    try testing.expectEqual(-1, points[0].x);
    try testing.expectEqual(4, points[0].y);
    try testing.expectEqual(-1, points[1].x);
    try testing.expectEqual(9, points[1].y);
    try testing.expect(points[1].end_contour);
    // At Cantarell weight 300 a delta of -3 times 43692/65536
    // lands just below -2. The unhinted transform rounds it back to -2.
    var light = face;
    light.blend = try Blend.parse(store, &.{-43692});
    var near: []const u8 = "\x00\x00\x00\x01\x01\x01\x09\x8b\x8b\x88\x8c\x10\x16\x8c\x06";
    light.strings = try Index.parse2(&near);
    try testing.expectEqual(-2, (try light.outline(0, &scratch))[0].x);
    var pen: Pen = .{ .points = .initBuffer(&scratch) };
    try testing.expectError(error.InvalidFont, pen.run(&face, "\x8b\x8c\x10"));
    try testing.expectError(error.InvalidFont, pen.run(&face, "\x8b\x8b\x8b\x15"));
    try testing.expectError(error.InvalidFont, pen.run(&face, "\x8c\x0f"));
    try testing.expectError(error.InvalidFont, pen.run(&face, "\x8b\x0f\x8b\x0f"));
    try testing.expectError(error.UnsupportedCff, pen.run(&face, "\x0e"));
    const overflow: [514]u8 = @splat(139);
    try testing.expectError(error.OutlineTooComplex, pen.run(&face, &overflow));
}

test "a CFF2 glyph blends with the regions of the data set it names" {
    // Two axis ends. Source Sans keeps both in set 0 and the first in set 1.
    const store = "\x00\x32\x00\x01\x00\x00\x00\x10\x00\x02\x00\x00\x00\x20" ++
        "\x00\x00\x00\x2a\x00\x01\x00\x02\xc0\x00\xc0\x00\x00\x00\x00\x00\x40\x00\x40\x00" ++
        "\x00\x00\x00\x00\x00\x02\x00\x00\x00\x01" ++ "\x00\x00\x00\x00\x00\x01\x00\x00";
    // Move to 100 blended with (10, 20), then to 100 blended with 40.
    var strings: []const u8 = "\x00\x00\x00\x02\x01\x01\x09\x12" ++
        "\xef\x95\x9f\x8c\x10\x16\x8c\x06" ++ "\x8c\x0f\xef\xb3\x8c\x10\x16\x8c\x06";
    var face: Face = .{
        .units_per_em = 1000,
        .glyph_count = 2,
        .strings = try .parse2(&strings),
        .global = .{},
        .local = .{},
        .cid = null,
        .blend = null,
    };
    // Half way to either end.
    const wanted = [_][2]f32{ .{ 105, 120 }, .{ 100, 100 }, .{ 110, 100 } };
    for ([_]i32{ -32768, 0, 32768 }, wanted) |at, expected| {
        face.blend = try .parse(store, &.{at});
        var scratch: [2]Point = undefined;
        for (expected, 0..) |x, glyph| {
            try testing.expectEqual(x, (try face.outline(@intCast(glyph), &scratch))[0].x);
        }
    }
    // The second set must fit and name known regions too.
    try testing.expectError(error.InvalidFont, Blend.parse(store[0..49] ++ "\x02\x00\x00", &.{0}));
    try testing.expectError(error.InvalidFont, Blend.parse(store[0..51] ++ "\x02", &.{0}));
}

test "CFF2 blend keeps the signed 16.16 range asymmetric" {
    var strings: []const u8 = "\x00\x00\x00\x02\x01\x01\x0a\x13" ++
        "\x1c\x80\x01\x8a\x8c\x10\x16\x8c\x06" ++ // -32767 - 1
        "\x1c\x7f\xff\x8c\x8c\x10\x16\x8a\x06"; // 32767 + 1
    const face: Face = .{
        .units_per_em = 1000,
        .glyph_count = 2,
        .strings = try .parse2(&strings),
        .global = .{},
        .blend = .{ .weights = @splat(1), .store = "\x00\x01\x00\x00\x00\x00" ++
            "\x00\x01\x00\x00\x00\x0c" ++
            "\x00\x00\x00\x00\x00\x01\x00\x00" },
        .local = .{},
        .cid = null,
    };
    var scratch: [2]Point = undefined;
    try testing.expectEqual(-32768, (try face.outline(0, &scratch))[0].x);
    try testing.expectError(error.OutlineTooComplex, face.outline(1, &scratch));
}

test "INDEX validates one-based monotonic offsets and object extents" {
    for ([_][]const u8{
        "\x00\x01\x00",               "\x00\x01\x05",          "\x00\x01\x01\x00\x01",
        "\x00\x02\x01\x01\x03\x02xx", "\x00\x01\x01\x01\x03x",
    }) |bytes| {
        var data = bytes;
        try testing.expectError(error.InvalidFont, Index.parse(&data));
    }
    try testing.expectError(error.InvalidFont, Dict.parse("\x8b\x0c\x1e", .top)); // ROS.
    try testing.expectError(error.UnsupportedCff, Dict.parse("\x8b\x0c\x07", .top)); // FontMatrix.
    try testing.expectError(error.InvalidFont, Dict.parse("\x1e\x11", .private));
}

test "Type 2 shares operands through biased calls and skips mask bytes, not operators" {
    // Width, nine stems, two mask bytes, move to (-3,4), call local with
    // dx1 already on stack. Global supplies remaining hvcurveto deltas.
    var local: []const u8 = "\x00\x01\x01\x01\x05\x20\x1d\x1f\x0b";
    var global: []const u8 = "\x00\x01\x01\x01\x06\x8d\x8e\x8f\x90\x0b";
    const face: Face = .{
        .units_per_em = 1000,
        .glyph_count = 1,
        .strings = .{},
        .local = try .parse(&local),
        .global = try .parse(&global),
        .cid = null,
        .blend = null,
    };
    var scratch: [4]Point = undefined;
    const program = [_]u8{
        150, 139, 140, 139, 140, 139, 140, 139, 140, 139, 140, 139, 140, 139, 140, 139, 140, 18,
        139, 140, 19,  14,  14,  239, 22,  36,  143, 21,  140, 32,  10,  137, 22,  14,
    };
    var pen: Pen = .{ .points = .initBuffer(&scratch) };
    try pen.run(&face, &program);
    for (pen.points.items, [_]i8{ -3, -2, 0, 5 }, [_]i8{ 4, 4, 7, 11 }, 0..) |p, x, y, i| {
        try testing.expectEqual(@as(f32, @floatFromInt(x)), p.x);
        try testing.expectEqual(@as(f32, @floatFromInt(y)), p.y);
        try testing.expectEqual(i == 0 or i >= 3, p.on_curve);
        try testing.expectEqual(i >= 3, p.end_contour);
    }
}

test "Type 2 flex draws two cubics and restores the implied axis relative to the move" {
    const face: Face = .{
        .units_per_em = 1000,
        .glyph_count = 1,
        .strings = .{},
        .global = .{},
        .local = .{},
        .cid = null,
        .blend = null,
    };
    const move = "\x95\x9f\x15"; // (10, 20)
    const args = "\x8c\x8d\x8e\x8f\x90\x91\x92\x93\x94\x95\x96\x97\x98";
    var scratch: [7]Point = undefined;
    inline for (.{
        .{ args[0..7] ++ "\x0c\x22", 35, 20 },
        .{ args ++ "\x0c\x23", 46, 62 },
        .{ args[0..9] ++ "\x0c\x24", 41, 20 },
        .{ args[0..11] ++ "\x0c\x25", 10, 61 },
        .{ "\x81" ++ args[1..11] ++ "\x0c\x25", 10, 61 },
        .{ "\x4f" ++ args[1..11] ++ "\x0c\x25", -15, 20 },
    }) |case| {
        var pen: Pen = .{ .points = .initBuffer(&scratch) };
        try pen.run(&face, move ++ case[0] ++ "\x0e");
        try testing.expectEqual(7, pen.points.items.len);
        for (scratch, 0..) |p, i| try testing.expectEqual(i % 3 == 0, p.on_curve);
        try testing.expectEqual(case[1], scratch[6].x);
        try testing.expectEqual(case[2], scratch[6].y);
    }
    var pen: Pen = .{ .points = .initBuffer(&scratch) };
    try testing.expectError(
        error.InvalidFont,
        pen.run(&face, move ++ args[0..10] ++ "\x0c\x25\x0e"),
    );
}

test "Type 2 refuses truncated programs, unbounded calls and unsupported composition" {
    var subrs: []const u8 = "\x00\x01\x01\x01\x03\x20\x0a";
    const face: Face = .{
        .units_per_em = 1000,
        .glyph_count = 1,
        .strings = .{},
        .local = try .parse(&subrs),
        .global = .{},
        .cid = null,
        .blend = null,
    };
    var scratch: [4]Point = undefined;
    const overflow: [49]u8 = @splat(139);
    for ([_][]const u8{
        &overflow, "\x0b", "\x21\x0a", "\x8b\x8c\x13", "\x8b\x16\x8b\x08", "\xff\x00", "\x8b\x16",
    }) |bytes| {
        var pen: Pen = .{ .points = .initBuffer(&scratch) };
        try testing.expectError(error.InvalidFont, pen.run(&face, bytes));
    }
    var pen: Pen = .{ .points = .initBuffer(&scratch) };
    try testing.expectError(error.OutlineTooComplex, pen.run(&face, "\x20\x0a"));
    try testing.expectError(error.UnsupportedCff, pen.run(&face, "\x8b\x8b\x8b\x8b\x0e"));
    try testing.expectError(error.UnsupportedCff, pen.run(&face, "\x8b\x16\x8c\x0c\x09"));
}
