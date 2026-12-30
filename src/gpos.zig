//! Applies GPOS rules to a run in logical order.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const Glyph = @import("buffer.zig").Glyph;
const Store = @import("deltas.zig").Store;
const gsub = @import("gsub.zig");
const layout = @import("layout.zig");
const glyphClass = layout.glyphClass;
const read = layout.read;
const matcher = @import("matcher.zig");
const Error = matcher.Error;

/// In 26.6 pixels, Y up. Fill in the nominal advances before positioning.
pub const Position = struct {
    x_advance: i32,
    x_offset: i32,
    y_offset: i32,
    /// Distance to the glyph that carries this one, until `finish`.
    parent: i32,
    link: enum { none, mark, cursive },

    pub fn init(x_advance: i32) Position {
        return .{
            .x_advance = x_advance,
            .x_offset = 0,
            .y_offset = 0,
            .parent = 0,
            .link = .none,
        };
    }
};

// ast-grep-ignore: public-struct-field-default -- options bag: positioning scale
pub const Scale = struct {
    /// 26.6 pixels per design unit.
    factor: f32,
    ppem: u16 = 0,
    store: ?*const Store = null,
};

pub const Direction = enum { ltr, rtl };

/// Position every glyph of the run by every lookup in the plan. Glyphs keep
/// their order and identity. Discard the positions on any error.
pub fn apply(
    plan: *const layout.Plan,
    definitions: layout.Definitions,
    glyphs: []Glyph,
    positions: []Position,
    scale: Scale,
    direction: Direction,
) Error!void {
    assert(glyphs.len == positions.len);
    if (!(scale.factor > 0 and scale.factor <= 128)) return error.UnsupportedLayout;
    var host: Positioner = .{
        .matcher = .init(.gpos, plan, definitions, .init(glyphs, glyphs.len)),
        .positions = positions,
        .scale = scale,
        .direction = direction,
    };
    try matcher.execute(&host, plan.entries);
}

/// Turn offsets from a parent glyph into offsets from each glyph's own origin.
/// Set the final advances first.
pub fn finish(positions: []Position, direction: Direction) Error!void {
    // Every link costs one step for each glyph it spans.
    var budget: usize = layout.workBudget(positions.len);
    for (0..positions.len) |step| {
        // Start where most chains end, so that long ones settle link by link.
        const i = if (direction == .rtl) positions.len - 1 - step else step;
        if (positions[i].parent != 0) try settle(positions, i, direction, &budget, link_max);
    }
}

const link_max = 64;

/// The bits of a value format that add a field to each record. Like HarfBuzz
/// and Windows, take no room for the reserved ones.
const formats = 0xff;

// A chain can lead to a glyph that hasn't settled itself. Like HarfBuzz, stop
// after 64 links, which also bounds the stack.
fn settle(
    positions: []Position,
    i: usize,
    direction: Direction,
    budget: *usize,
    links: usize,
) Error!void {
    const self = &positions[i];
    if (self.parent == 0) return;
    const distance = self.parent;
    self.parent = 0;
    const at = @as(i64, @intCast(i)) + distance;
    if (at < 0 or at >= positions.len or links == 0) return;
    const parent: usize = @intCast(at);
    try settle(positions, parent, direction, budget, links - 1);
    if (self.link == .cursive) {
        self.y_offset = try sum(self.y_offset, positions[parent].y_offset);
        return;
    }
    assert(parent < i);
    if (i - parent > budget.*) return error.LayoutTooComplex;
    budget.* -= i - parent;
    var x: i64 = @as(i64, self.x_offset) + positions[parent].x_offset;
    switch (direction) {
        .ltr => for (positions[parent..i]) |position| {
            x -= position.x_advance;
        },
        .rtl => for (positions[parent + 1 .. i + 1]) |position| {
            x += position.x_advance;
        },
    }
    self.x_offset = std.math.cast(i32, x) orelse return error.LayoutTooComplex;
}

// A font can repeat one lookup thousands of times. Stop well before i32 so
// that chains of attachments and line widths can still add these up.
pub fn sum(total: i32, amount: i32) layout.Error!i32 {
    const result = @as(i64, total) + amount;
    if (@abs(result) > 1 << 28) return error.LayoutTooComplex;
    return @intCast(result);
}

const Positioner = struct {
    matcher: matcher.Matcher,
    positions: []Position,
    scale: Scale,
    direction: Direction,
    // The base that the current lookup found last, and where it stopped
    // looking. Marks in a row then share one search.
    base: ?usize = null,
    searched: usize = 0,

    pub fn begin(self: *Positioner) void {
        self.base = null;
        self.searched = 0;
    }

    pub fn apply(self: *Positioner, kind: u16, table: []const u8) Error!bool {
        return switch (kind) {
            1 => self.single(table),
            2 => self.pair(table),
            3 => self.cursive(table),
            4 => self.markToBase(table),
            5 => self.markToLigature(table),
            6 => self.markToMark(table),
            7 => matcher.contextual(self, false, table),
            8 => matcher.contextual(self, true, table),
            else => error.UnsupportedLayout,
        };
    }

    fn covered(self: *Positioner, table: []const u8, field: usize, at: usize) Error!?usize {
        return layout.coverage(try layout.child(table, field), self.matcher.run.items[at].id);
    }

    // Nothing opens a gap here, so the output is the same run.
    fn jump(self: *Positioner, to: usize) void {
        self.matcher.run.moveTo(to);
    }

    fn single(self: *Positioner, table: []const u8) Error!bool {
        const at = self.matcher.run.index;
        const index = try self.covered(table, 2, at) orelse return false;
        const mask = try read(u16, table, 4) & formats;
        var cursor: usize = 6;
        switch (try read(u16, table, 0)) {
            1 => {},
            2 => {
                const count: usize = try read(u16, table, 6);
                const size: usize = 2 * @popCount(mask);
                if (8 + count * size > table.len) return error.InvalidFont;
                // Ek Mukta covers more glyphs than it has values for.
                if (index >= count) return false;
                cursor = 8 + index * size;
            },
            else => return error.UnsupportedLayout,
        }
        try self.adjust(table, &cursor, mask, at);
        self.jump(at + 1);
        return true;
    }

    fn pair(self: *Positioner, table: []const u8) Error!bool {
        const m = &self.matcher;
        const at = m.run.index;
        const index = try self.covered(table, 2, at) orelse return false;
        const second = try m.next(.input, at, matcher.Any{}) orelse return false;
        const a = try read(u16, table, 4) & formats;
        const b = try read(u16, table, 6) & formats;
        const size: usize = 2 * (@as(usize, @popCount(a)) + @popCount(b));
        // Device offsets in format 1 are relative to PairSet, not PairPos.
        var values = table;
        var cursor: usize = undefined;
        switch (try read(u16, table, 0)) {
            1 => {
                const sets: usize = try read(u16, table, 8);
                if (index >= sets or table.len < 10 + sets * 2) return error.InvalidFont;
                values = try layout.child(table, 10 + index * 2);
                cursor = try pairSet(values, m.run.items[second].id, size) orelse return false;
            },
            2 => {
                const cell = try matrix(table, m.run.items[at].id, m.run.items[second].id, size);
                cursor = cell orelse return false;
            },
            else => return error.UnsupportedLayout,
        }
        try self.adjust(values, &cursor, a, at);
        try self.adjust(values, &cursor, b, second);
        // A present second record consumes the glyph even if its values are zero.
        self.jump(if (b == 0) second else second + 1);
        return true;
    }

    fn adjust(
        self: *Positioner,
        values: []const u8,
        cursor: *usize,
        mask: u16,
        at: usize,
    ) Error!void {
        if (mask == 0) return;
        const position = &self.positions[at];
        const factor = self.scale.factor;
        // Horizontal text ignores vertical advances.
        const fields = [_]?*i32{
            &position.x_offset,
            &position.y_offset,
            &position.x_advance,
            null,
        };
        for (fields, 0..) |field, bit| {
            if (mask & @as(u16, 1) << @intCast(bit) == 0) continue;
            if (field) |total| total.* = try sum(
                total.*,
                scaled(try read(i16, values, cursor.*), factor),
            );
            cursor.* += 2;
        }
        if (mask & 0xf0 == 0) return;
        for (fields, 4..) |field, bit| {
            if (mask & @as(u16, 1) << @intCast(bit) == 0) continue;
            const offset: usize = try read(u16, values, cursor.*);
            cursor.* += 2;
            if (field) |total| {
                const delta = try device(values, offset, self.scale);
                total.* = try sum(total.*, @intFromFloat(@floor(delta + 0.5)));
            }
        }
    }

    // Connected scripts let each glyph name where the next one starts.
    fn cursive(self: *Positioner, table: []const u8) Error!bool {
        const m = &self.matcher;
        const at = m.run.index;
        if (try read(u16, table, 0) != 1) return error.UnsupportedLayout;
        const index = try self.covered(table, 2, at) orelse return false;
        const count: usize = try read(u16, table, 4);
        if (index >= count) return error.InvalidFont;
        const entry_offset = try read(u16, table, 6 + 4 * index);
        if (entry_offset == 0) return false;
        const before = try m.previous(.input, at, matcher.Any{}) orelse return false;
        const other = try self.covered(table, 2, before) orelse return false;
        if (other >= count) return error.InvalidFont;
        if (try read(u16, table, 8 + 4 * other) == 0) return false;
        const exit = try anchor(try layout.child(table, 8 + 4 * other), self.scale);
        const entry = try anchor(try layout.child(table, 6 + 4 * index), self.scale);
        const i = &self.positions[before];
        const j = &self.positions[at];
        const zero: Coordinate = .{ .value = 0 };
        const exit_x = difference(exit.x, zero);
        const entry_x = difference(entry.x, zero);
        switch (self.direction) {
            .ltr => {
                i.x_advance = try sum(exit_x, i.x_offset);
                const shift = try sum(entry_x, j.x_offset);
                j.x_advance = try sum(j.x_advance, -shift);
                j.x_offset = try sum(j.x_offset, -shift);
            },
            .rtl => {
                const shift = try sum(exit_x, i.x_offset);
                i.x_advance = try sum(i.x_advance, -shift);
                i.x_offset = try sum(i.x_offset, -shift);
                j.x_advance = try sum(entry_x, j.x_offset);
            },
        }
        // The flag says which end of the word stays on the baseline.
        const rises = m.flags & 1 == 0;
        const child_at = if (rises) at else before;
        const parent_at = if (rises) before else at;
        const y = difference(entry.y, exit.y);
        try self.reverseLinks(child_at, parent_at);
        const child = &self.positions[child_at];
        const parent = &self.positions[parent_at];
        child.link = .cursive;
        child.parent = @intCast(@as(i64, @intCast(parent_at)) - @as(i64, @intCast(child_at)));
        child.y_offset = if (rises) -y else y;
        if (parent.parent == -child.parent) {
            parent.parent = 0;
            parent.y_offset = 0;
        }
        self.jump(at + 1);
        return true;
    }

    // If the child already hangs from another glyph, turn that chain around so
    // that all of it hangs from the new parent.
    fn reverseLinks(self: *Positioner, child: usize, new_parent: usize) Error!void {
        var at = child;
        var distance = self.positions[at].parent;
        var y = self.positions[at].y_offset;
        if (distance == 0 or self.positions[at].link != .cursive) return;
        self.positions[at].parent = 0;
        for (0..link_max + 1) |_| {
            try self.matcher.spend(1);
            const next: usize = @intCast(@as(i64, @intCast(at)) + distance);
            if (next == new_parent) return;
            const position = &self.positions[next];
            const following = position.parent;
            const following_y = position.y_offset;
            const linked = following != 0 and position.link == .cursive;
            position.y_offset = -y;
            position.parent = -distance;
            position.link = .cursive;
            if (!linked) return;
            at = next;
            distance = following;
            y = following_y;
        }
    }

    // The nearest glyph before the current one that isn't a mark.
    fn findBase(
        self: *Positioner,
        bases: []const u8,
        comptime kind: enum { letter, ligature },
    ) Error!?usize {
        const m = &self.matcher;
        const at = m.run.index;
        if (self.searched > at) self.begin();
        var i = at;
        while (i > self.searched) {
            i -= 1;
            try m.spend(1);
            const glyph = &m.run.items[i];
            const ignore_marks = 8;
            if (try m.skips(.input, glyph, ignore_marks) != .no) continue;
            if (m.mask != 0 and glyph.mask & m.mask == 0) {
                self.base = null;
                break;
            }
            // Attach to the first part of an expansion, or to the ligature that
            // took it in, unless the font has anchors for a later part.
            const later = if (kind == .letter) self.continuesPart(i) else glyph.laterPart();
            if (later and try layout.coverage(bases, glyph.id) == null) continue;
            self.base = i;
            break;
        }
        self.searched = at;
        return self.base;
    }

    // A mark inside the expansion starts it anew.
    fn continuesPart(self: *Positioner, i: usize) bool {
        const glyph = &self.matcher.run.items[i];
        if (!glyph.laterPart() or i == 0) return false;
        const previous = &self.matcher.run.items[i - 1];
        return !previous.props.mark and previous.props.multiplied and
            glyph.ligature == previous.ligature and glyph.owner() == previous.owner() + 1;
    }

    fn markToBase(self: *Positioner, table: []const u8) Error!bool {
        const mark = try self.covered(table, 2, self.matcher.run.index) orelse return false;
        const bases = try layout.child(table, 4);
        const at = try self.findBase(bases, .letter) orelse return false;
        const base = try layout.coverage(bases, self.matcher.run.items[at].id) orelse return false;
        return self.attach(table, try layout.child(table, 10), mark, base, at);
    }

    fn markToLigature(self: *Positioner, table: []const u8) Error!bool {
        const mark = try self.covered(table, 2, self.matcher.run.index) orelse return false;
        const at = try self.findBase(try layout.child(table, 4), .ligature) orelse return false;
        const index = try self.covered(table, 4, at) orelse return false;
        const ligatures = try layout.child(table, 10);
        if (index >= try read(u16, ligatures, 0)) return error.InvalidFont;
        const anchors = try layout.child(ligatures, 2 + 2 * index);
        const rows: usize = try read(u16, anchors, 0);
        if (rows == 0) return false;
        // A mark without a letter of its own goes to the last one.
        const base = &self.matcher.run.items[at];
        const glyph = self.matcher.run.current();
        const own = base.ligature != 0 and base.ligature == glyph.ligature and glyph.owner() != 0;
        const row = if (own) @min(rows, glyph.owner()) - 1 else rows - 1;
        return self.attach(table, anchors, mark, row, at);
    }

    fn markToMark(self: *Positioner, table: []const u8) Error!bool {
        const m = &self.matcher;
        const mark = try self.covered(table, 2, m.run.index) orelse return false;
        // Only the mark filters apply here, not the flags for whole classes.
        const flags = m.flags;
        m.flags &= ~@as(u16, 0x0e);
        const found = m.previous(.input, m.run.index, matcher.Any{});
        m.flags = flags;
        const at = try found orelse return false;
        const base = &m.run.items[at];
        if (!base.props.mark) return false;
        const glyph = m.run.current();
        // Both marks must sit on the same letter, unless one of them is itself
        // a ligature of marks.
        const together = if (glyph.ligature == base.ligature)
            glyph.ligature == 0 or glyph.owner() == base.owner()
        else
            glyph.ligature != 0 and glyph.owner() == 0 or base.ligature != 0 and base.owner() == 0;
        if (!together) return false;
        const row = try self.covered(table, 4, at) orelse return false;
        return self.attach(table, try layout.child(table, 10), mark, row, at);
    }

    fn attach(
        self: *Positioner,
        table: []const u8,
        bases: []const u8,
        mark: usize,
        row: usize,
        to: usize,
    ) Error!bool {
        if (try read(u16, table, 0) != 1) return error.UnsupportedLayout;
        const columns: usize = try read(u16, table, 6);
        const marks = try layout.child(table, 8);
        const rows: usize = try read(u16, bases, 0);
        if (mark >= try read(u16, marks, 0) or row >= rows) return error.InvalidFont;
        const column = try read(u16, marks, 2 + 4 * mark);
        if (column >= columns or rows > (bases.len - 2) / (2 * columns)) return error.InvalidFont;
        const field = 2 + 2 * (row * columns + column);
        // Without this anchor, the next subtable can still have one.
        if (try read(u16, bases, field) == 0) return false;
        const source = try anchor(try layout.child(marks, 4 + 4 * mark), self.scale);
        const target = try anchor(try layout.child(bases, field), self.scale);
        const at = self.matcher.run.index;
        const position = &self.positions[at];
        position.x_offset = difference(target.x, source.x);
        position.y_offset = try sum(difference(target.y, source.y), try self.height(to));
        position.link = .mark;
        position.parent = -@as(i32, @intCast(at - to));
        self.jump(at + 1);
        return true;
    }

    // How far above the baseline a glyph stands so far, along its cursive chain.
    // Like HarfBuzz, a mark takes this height when it attaches. Rules that
    // move the glyph later leave the mark where it is.
    fn height(self: *Positioner, start: usize) Error!i32 {
        var at = start;
        var total = self.positions[at].y_offset;
        for (1..self.positions.len) |_| {
            const position = &self.positions[at];
            if (position.link != .cursive or position.parent == 0) break;
            try self.matcher.spend(1);
            at = @intCast(@as(i64, @intCast(at)) + position.parent);
            total = try sum(total, self.positions[at].y_offset);
        }
        return total;
    }
};

const Coordinate = struct { value: f32, delta: f32 = 0 };
const Anchor = struct { x: Coordinate, y: Coordinate };

// Round only the result, as HarfBuzz does.
fn difference(target: Coordinate, source: Coordinate) i32 {
    const exact = (target.value + target.delta) - (source.value + source.delta);
    return @intFromFloat(@floor(exact + 0.5));
}

fn anchor(bytes: []const u8, scale: Scale) Error!Anchor {
    const format = try read(u16, bytes, 0);
    switch (format) {
        1 => {},
        // The reference uses unhinted OT font functions, without contour points.
        2 => _ = try read(u16, bytes, 6),
        3 => {},
        else => return error.UnsupportedLayout,
    }
    const x: f32 = @floatFromInt(try read(i16, bytes, 2));
    const y: f32 = @floatFromInt(try read(i16, bytes, 4));
    var point: Anchor = .{
        .x = .{ .value = x * scale.factor },
        .y = .{ .value = y * scale.factor },
    };
    if (format == 3) {
        point.x.delta = try device(bytes, try read(u16, bytes, 6), scale);
        point.y.delta = try device(bytes, try read(u16, bytes, 8), scale);
    }
    return point;
}

fn device(values: []const u8, offset: usize, scale: Scale) Error!f32 {
    if (offset == 0) return 0;
    const format = try read(u16, values, offset + 4);
    if (format != 0x8000) return hinted(values, offset, format, scale.ppem);
    // The default instance has no deltas.
    const store = scale.store orelse return 0;
    const delta = store.delta(try read(u32, values, offset)) catch return error.InvalidFont;
    // Keep one scaled adjustment far below the limit on their sum.
    if (@abs(delta) > 32000) return error.UnsupportedLayout;
    return delta * scale.factor;
}

// Whole pixels for some sizes, packed 2, 4 or 8 bits each.
fn hinted(values: []const u8, offset: usize, format: u16, ppem: u16) Error!f32 {
    if (format < 1 or format > 3) return 0;
    const first = try read(u16, values, offset);
    if (ppem < first or ppem > try read(u16, values, offset + 2)) return 0;
    const index: usize = ppem - first;
    const size = @as(usize, 1) << @intCast(format);
    const word = try read(u16, values, offset + 6 + 2 * (index * size / 16));
    const moved = word << @intCast(index * size % 16);
    const pixels = @as(i16, @bitCast(moved)) >> @intCast(16 - size);
    return @floatFromInt(@as(i32, pixels) * 64);
}

/// Scale a 16-bit metric or adjustment. HarfBuzz truncates the multiplier
/// to 16.16 before rounding each product, including negative adjustments.
pub fn scaled(value: i32, scale: f32) i32 {
    assert(value >= -32768);
    assert(value <= 65535);
    assert(scale > 0);
    assert(scale <= 255);
    const multiplier: i64 = @intFromFloat(scale * 65536);
    return @intCast((value * multiplier + 32768) >> 16);
}

fn pairSet(set: []const u8, second: u16, size: usize) layout.Error!?usize {
    const stride = 2 + size;
    var high: usize = try read(u16, set, 0);
    if (set.len < 2 + high * stride) return error.InvalidFont;
    var low: usize = 0;
    while (low < high) {
        const mid = (low + high - 1) / 2;
        const offset = 2 + mid * stride;
        const id = try read(u16, set, offset);
        if (id == second) return offset + 2;
        if (id < second) low = mid + 1 else high = mid;
    }
    return null;
}

fn matrix(table: []const u8, first: u16, second: u16, size: usize) layout.Error!?usize {
    const rows: usize = try read(u16, table, 12);
    const cols: usize = try read(u16, table, 14);
    const row: usize = try glyphClass(try layout.child(table, 8), first);
    const col: usize = try glyphClass(try layout.child(table, 10), second);
    if (row >= rows or col >= cols) return null;
    // Two u16 counts fit in 32 bits, but their product times the stride may not.
    if (size != 0 and rows * cols > (table.len - 16) / size) return error.InvalidFont;
    return 16 + (row * cols + col) * size;
}

const testTable = layout.testTable;
const testWords = layout.testWords;

const Run = struct {
    glyphs: [8]Glyph = undefined,
    positions: [8]Position = undefined,
    len: usize,

    // Every glyph is 100 units wide, and marks have class 3 in GDEF.
    fn init(ids: []const u16, gdef: ?[]const u8) !Run {
        const definitions: layout.Definitions = try .init(gdef);
        var self: Run = .{ .len = ids.len };
        for (ids, 0..) |id, i| {
            self.glyphs[i] = .init(@intCast(i), id);
            try gsub.classify(&definitions, &self.glyphs[i]);
            self.positions[i] = Position.init(100);
        }
        return self;
    }

    fn place(
        self: *Run,
        bytes: []const u8,
        gdef: ?[]const u8,
        scale: Scale,
        direction: Direction,
    ) ![]Position {
        const features = [_]layout.Feature{.{ .tag = "test".* }};
        const locale: layout.Locale = .{ .scripts = &.{"latn".*} };
        var plan: layout.Plan = try .init(
            testing.allocator,
            .gpos,
            .{ .bytes = bytes },
            locale,
            &features,
        );
        defer plan.deinit(testing.allocator);
        const glyphs = self.glyphs[0..self.len];
        const positions = self.positions[0..self.len];
        try apply(&plan, try .init(gdef), glyphs, positions, scale, direction);
        for (glyphs, positions) |glyph, *pos| if (glyph.props.mark) {
            pos.x_advance = 0;
        };
        try finish(positions, direction);
        return positions;
    }
};

// Expected values are the advance and both offsets of each glyph.
fn expect(
    bytes: []const u8,
    gdef: ?[]const u8,
    direction: Direction,
    ids: []const u16,
    expected: []const [3]i32,
) !void {
    var run: Run = try .init(ids, gdef);
    const result = try run.place(bytes, gdef, .{ .factor = 1 }, direction);
    for (result, expected) |pos, want| {
        try testing.expectEqual(want, [3]i32{ pos.x_advance, pos.x_offset, pos.y_offset });
    }
    for (0..bytes.len) |len| {
        run = try .init(ids, gdef);
        try testing.expectError(
            error.InvalidFont,
            run.place(bytes[0..len], gdef, .{ .factor = 1 }, direction),
        );
    }
}

// 7 before 7 has two value records. 7 before 9 has them too, with devices off.
const glyph_pairs = [_]u16{
    1,
    12,
    5,
    10,
    1,
    18,
    1,
    1,
    7,
    2,
    7,
    3,
    0x8000,
    0,
    0,
    9,
    0xfffe,
    20,
    4,
    0xffff,
};
// 7 before class 0, 1 (7) or 2 (9), for two classes of first glyphs.
const class_pairs = [_]u16{ 2, 28, 4, 0, 34, 42, 2, 3, 0, 0, 0, 5, 0xfffc, 11 } ++
    [_]u16{ 1, 1, 7, 1, 7, 1, 1, 2, 2, 6, 7, 1, 9, 9, 2 };
const two_marks = testWords(&.{
    1,
    2,
    14,
    0,
    0,
    38,
    24,
    1,
    8,
    2,
    3,
    3,
    1,
    1,
    0,
    8,
    1,
    1,
    9,
    1,
    8,
    2,
    1,
    2,
});

test "a second value record consumes its glyph, even a zero one" {
    const bytes = comptime testTable(&.{0}, &.{.{ .kind = 2, .subtables = &.{&glyph_pairs} }});
    try expect(bytes, null, .ltr, &.{ 7, 7, 7, 9 }, &.{
        .{ 100 - 32768, 3, 0 }, .{ 100, 0, 0 }, .{ 120, -2, 0 }, .{ 100, 0, 4 },
    });
}

test "reserved bits of a value format take no room" {
    // Add 5 to the 7 before 9. The second format has nothing but such bits.
    const pairs = [_]u16{ 1, 12, 0x104, 0xf000, 1, 18, 1, 1, 7, 2, 8, 3, 9, 5 };
    const bytes = comptime testTable(&.{0}, &.{.{ .kind = 2, .subtables = &.{&pairs} }});
    try expect(
        bytes,
        null,
        .ltr,
        &.{ 7, 9, 7 },
        &.{ .{ 105, 0, 0 }, .{ 100, 0, 0 }, .{ 100, 0, 0 } },
    );
}

test "class pairs overlap, gate on coverage and default to class zero" {
    const bytes = comptime testTable(&.{0}, &.{.{ .kind = 2, .subtables = &.{&class_pairs} }});
    try expect(bytes, null, .ltr, &.{ 7, 7, 9, 7, 8, 7 }, &.{
        .{ 96, 0, 0 },
        .{ 111, 0, 0 },
        .{ 100, 0, 0 },
        .{ 105, 0, 0 },
        .{ 100, 0, 0 },
        .{ 100, 0, 0 },
    });
}

test "the first matching subtable wins, and lookups round before they add" {
    const both: layout.TestLookup = .{ .kind = 2, .subtables = &.{ &glyph_pairs, &class_pairs } };
    const bytes = comptime testTable(&.{ 0, 1 }, &.{ both, both });
    try expect(bytes, null, .ltr, &.{ 7, 7, 7, 8 }, &.{
        .{ 100 - 65536, 6, 0 }, .{ 100, 0, 0 }, .{ 110, 0, 0 }, .{ 100, 0, 0 },
    });
    var run: Run = try .init(&.{ 7, 8 }, null);
    const half = try run.place(bytes, null, .{ .factor = 0.5 }, .ltr);
    try testing.expectEqual(106, half[0].x_advance); // Two separately rounded 2.5 adjustments.
}

test "pairs look past the marks that their lookup ignores" {
    for ([_]u16{ 0, 8, 0x200, 0x100 }, [_]i32{ 100, 111, 111, 100 }) |flags, advance| {
        inline for (.{ 0, 8, 0x200, 0x100 }) |known| if (known == flags) {
            const bytes = comptime testTable(
                &.{0},
                &.{.{ .kind = 2, .flags = known, .subtables = &.{&class_pairs} }},
            );
            // Mark 8 has attachment class 1. Pairs 7 8 would add 5.
            var run: Run = try .init(&.{ 7, 8, 9 }, two_marks);
            run.glyphs[2].props.mark = false;
            const result = try run.place(bytes, two_marks, .{ .factor = 1 }, .ltr);
            try testing.expectEqual(
                if (advance == 100) @as(i32, 105) else advance,
                result[0].x_advance,
            );
        };
    }
}

// Anchor 7 at (310, 520) and mark 8 at (10, 20).
const base_marks = [_]u16{
    1,
    12,
    18,
    1,
    24,
    36,
    1,
    1,
    8,
    1,
    1,
    7,
    1,
    0,
    6,
    1,
    10,
    20,
    1,
    4,
    1,
    310,
    520,
};
// Mark 8 on mark 8, at (10, 105) from (17, 5).
const mark_marks = [_]u16{
    1,
    12,
    18,
    1,
    24,
    36,
    1,
    1,
    8,
    1,
    1,
    8,
    1,
    0,
    6,
    1,
    17,
    5,
    1,
    4,
    1,
    10,
    105,
};
const one_mark = testWords(&.{ 1, 0, 12, 0, 0, 0, 1, 8, 1, 3 });

test "marks hang from their base and stack on each other in both directions" {
    const lookups = [_]layout.TestLookup{
        .{ .kind = 4, .subtables = &.{&base_marks} }, .{ .kind = 6, .subtables = &.{&mark_marks} },
    };
    const bytes = comptime testTable(&.{ 0, 1 }, &lookups);
    // Left to right, the pen has already passed the base.
    try expect(bytes, one_mark, .ltr, &.{ 7, 8, 8, 8 }, &.{
        .{ 100, 0, 0 }, .{ 0, 200, 500 }, .{ 0, 193, 600 }, .{ 0, 186, 700 },
    });
    try expect(
        bytes,
        one_mark,
        .rtl,
        &.{ 7, 8, 8 },
        &.{ .{ 100, 0, 0 }, .{ 0, 300, 500 }, .{ 0, 293, 600 } },
    );
    // The later lookup wins, so a base attachment replaces the stack.
    const reversed = comptime testTable(&.{ 0, 1 }, &.{ lookups[1], lookups[0] });
    try expect(
        reversed,
        one_mark,
        .ltr,
        &.{ 7, 8, 8 },
        &.{ .{ 100, 0, 0 }, .{ 0, 200, 500 }, .{ 0, 200, 500 } },
    );
}

test "a mark on a ligature goes to its own letter, or else the last one" {
    const bytes = comptime testTable(&.{0}, &.{.{ .kind = 5, .subtables = &.{
        &.{
            1,
            12,
            18,
            1,
            24,
            36,
            1,
            1,
            8,
            1,
            1,
            7,
            1,
            0,
            6,
            1,
            0,
            0,
            1,
            4,
            2,
            6,
            12,
            1,
            101,
            29,
            1,
            5,
            10,
        },
    } }});
    for ([_]u8{ 0, 1, 2, 3 }, [_]i32{ 10, 29, 10, 10 }) |letter, y| {
        var run: Run = try .init(&.{ 7, 8 }, one_mark);
        run.glyphs[0].ligature = 1;
        run.glyphs[0].component = 2;
        run.glyphs[0].props.counts = true;
        run.glyphs[1].ligature = 1;
        run.glyphs[1].component = letter;
        const result = try run.place(bytes, one_mark, .{ .factor = 1 }, .ltr);
        try testing.expectEqual(y, result[1].y_offset);
    }
    // The ligature took in the first part of an expansion. Pass over the rest.
    var run: Run = try .init(&.{ 7, 5, 8 }, one_mark);
    run.glyphs[1].props.multiplied = true;
    run.glyphs[1].component = 1;
    const result = try run.place(bytes, one_mark, .{ .factor = 1 }, .ltr);
    try testing.expectEqual(10, result[2].y_offset);
}

test "marks stack on each other only over the same letter" {
    const bytes = comptime testTable(&.{0}, &.{.{ .kind = 6, .subtables = &.{&mark_marks} }});
    for ([_]u8{ 1, 2 }, [_]i32{ 100, 0 }) |letter, y| {
        var run: Run = try .init(&.{ 7, 8, 8 }, one_mark);
        for (run.glyphs[1..3], [_]u8{ 1, letter }) |*glyph, owner| {
            glyph.ligature = 1;
            glyph.component = owner;
        }
        const result = try run.place(bytes, one_mark, .{ .factor = 1 }, .ltr);
        try testing.expectEqual(y, result[2].y_offset);
    }
}

test "a mark looks for a base and a subtable that have an anchor for it" {
    // The first subtable has no anchor on 7.
    const empty = [_]u16{ 1, 12, 18, 1, 24, 36, 1, 1, 8, 1, 1, 7, 1, 0, 6, 1, 10, 20, 1, 0 };
    const bytes = comptime testTable(
        &.{0},
        &.{.{ .kind = 4, .subtables = &.{ &empty, &base_marks } }},
    );
    try expect(bytes, one_mark, .ltr, &.{ 7, 8 }, &.{ .{ 100, 0, 0 }, .{ 0, 200, 500 } });
    // A rule split one glyph into 7 5. Skip the part that has no anchors.
    for ([_]bool{ true, false }, [_]i32{ 500, 0 }) |split, y| {
        var run: Run = try .init(&.{ 7, 5, 8 }, one_mark);
        for (run.glyphs[0..2], 0..) |*glyph, part| {
            glyph.props.multiplied = split;
            glyph.component = @intCast(part);
        }
        const result = try run.place(bytes, one_mark, .{ .factor = 1 }, .ltr);
        try testing.expectEqual(y, result[2].y_offset);
    }
}

test "cursive glyphs meet at their anchors, and the flag picks which end stays" {
    // Exit at (90, 30) and entry at (10, 5).
    const rule = [_]u16{ 1, 10, 1, 16, 22, 1, 1, 7, 1, 10, 5, 1, 90, 30 };
    const rising = comptime testTable(&.{0}, &.{.{ .kind = 3, .subtables = &.{&rule} }});
    try expect(
        rising,
        null,
        .ltr,
        &.{ 7, 7, 7 },
        &.{ .{ 90, 0, 0 }, .{ 80, -10, 25 }, .{ 90, -10, 50 } },
    );
    const falling = comptime testTable(
        &.{0},
        &.{.{ .kind = 3, .flags = 1, .subtables = &.{&rule} }},
    );
    try expect(
        falling,
        null,
        .rtl,
        &.{ 7, 7, 7 },
        &.{ .{ 10, -90, -50 }, .{ -80, -90, -25 }, .{ 10, 0, 0 } },
    );
    // A second lookup hangs 7 from the 9 after it, exit (90, 30) to entry
    // (0, 10). The 7 before comes along.
    const next = [_]u16{ 1, 14, 2, 0, 22, 28, 0, 1, 2, 7, 9, 1, 90, 30, 1, 0, 10 };
    const both = comptime testTable(&.{ 0, 1 }, &.{
        .{ .kind = 3, .subtables = &.{&rule} }, .{ .kind = 3, .flags = 1, .subtables = &.{&next} },
    });
    try expect(
        both,
        null,
        .ltr,
        &.{ 7, 7, 9 },
        &.{ .{ 90, 0, -45 }, .{ 80, -10, -20 }, .{ 100, 0, 0 } },
    );
    // Linking the same two glyphs both ways keeps the later one.
    const twice = comptime testTable(&.{ 0, 1 }, &.{
        .{ .kind = 3, .subtables = &.{&rule} }, .{ .kind = 3, .flags = 1, .subtables = &.{&rule} },
    });
    try expect(twice, null, .ltr, &.{ 7, 7 }, &.{ .{ 90, 0, -25 }, .{ 90, -10, 0 } });
}

test "contexts position the glyph that a nested lookup names" {
    // Add 25 to the second of 7 9, but only before 7.
    const nested: layout.TestLookup = .{ .kind = 1, .subtables = &.{&.{ 1, 8, 4, 25, 1, 1, 9 }} };
    const rule = [_]u16{ 3, 0, 2, 20, 26, 1, 20, 1, 1, 0, 1, 1, 7, 1, 1, 9 };
    const bytes = comptime testTable(&.{1}, &.{ nested, .{ .kind = 8, .subtables = &.{&rule} } });
    try expect(bytes, null, .ltr, &.{ 7, 9, 7, 9 }, &.{
        .{ 100, 0, 0 }, .{ 125, 0, 0 }, .{ 100, 0, 0 }, .{ 100, 0, 0 },
    });
}

// One axis with two deltas at its maximum: -6 and 14.
const variable = testWords(&([_]u16{ 1, 3, 18, 0, 0, 0, 0, 0, 30, 1, 7, 3, 1, 0, 3 } ++
    [_]u16{ 1, 0, 12, 1, 0, 22, 1, 1, 0, 16384, 16384, 2, 1, 1, 0, 0xfffa, 14 }));

test "variations round apart from values, but anchors round once" {
    const store = (try Store.gdef(variable, &.{8192})).?;
    const scale: Scale = .{ .factor = 0.5, .store = &store };
    const single = comptime testTable(&.{0}, &.{
        .{ .kind = 1, .subtables = &.{&.{ 1, 10, 0x44, 0xfffd, 16, 1, 1, 7, 0, 0, 0x8000 }} },
    });
    var run: Run = try .init(&.{7}, variable);
    try testing.expectEqual(98, (try run.place(single, variable, scale, .ltr))[0].x_advance);
    // Half of the deltas moves the anchor of the mark from (11, 17) to (8, 24).
    // The offset is the distance to it in half units, less the base's advance.
    inline for (.{ .{ 310, 520 }, .{ 311, 520 }, .{ 310, 521 } }, [_][2]i32{
        .{ 51, 248 }, .{ 52, 248 }, .{ 51, 249 },
    }) |base, expected| {
        const bytes = comptime testTable(&.{0}, &.{.{ .kind = 4, .subtables = &.{
            &([_]u16{ 1, 12, 18, 1, 24, 52, 1, 1, 9, 1, 1, 7, 1, 0, 6 } ++
                .{ 3, 11, 17, 10, 16, 0, 0, 0x8000, 0, 1, 0x8000, 1, 4, 1 } ++ base),
        } }});
        run = try .init(&.{ 7, 9 }, variable);
        const mark = (try run.place(bytes, variable, scale, .ltr))[1];
        try testing.expectEqual(expected, [2]i32{ mark.x_offset, mark.y_offset });
    }
}

test "device tables move whole pixels at their sizes" {
    // Sizes 9 to 11 use two bits each: 1, -2 and 0 pixels.
    const bytes = comptime testTable(&.{0}, &.{.{ .kind = 1, .subtables = &.{
        &.{ 1, 10, 0x44, 0, 16, 1, 1, 7, 9, 11, 1, 0x6000 },
    } }});
    for ([_]u16{ 8, 9, 10, 11, 12 }, [_]i32{ 100, 164, -28, 100, 100 }) |ppem, advance| {
        var run: Run = try .init(&.{7}, null);
        const result = try run.place(bytes, null, .{ .factor = 1, .ppem = ppem }, .ltr);
        try testing.expectEqual(advance, result[0].x_advance);
    }
}

test "HarfBuzz 16.16 scaling at a rounding boundary and negative tie" {
    // Noto Sans R, 13 ppem in 26.6 pixels. Direct float rounding gives 518.
    try testing.expectEqual(517, scaled(622, 0.832));
    try testing.expectEqual(-2, scaled(-5, 0.5));
}
