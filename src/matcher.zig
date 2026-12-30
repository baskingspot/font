//! Runs lookups over a buffer and matches the contextual rules that GSUB and
//! GPOS share. The behavior follows HarfBuzz, including where a rule may look
//! past marks, ligatures and hidden characters.

const std = @import("std");
const assert = std.debug.assert;

const buffer = @import("buffer.zig");
const Buffer = buffer.Buffer;
const Glyph = buffer.Glyph;
const layout = @import("layout.zig");
const child = layout.child;
const read = layout.read;
const Syllable = @import("syllable.zig").Syllable;

pub const Error = layout.Error || error{NoRoom};

/// Glyphs that one rule may replace, including those that nested lookups add.
pub const input_max = 64;
// A nested lookup can start another. Each level holds one Positions on the
// stack, and the work budget limits how often a font can branch.
const depth_max = 32;

const Positions = [input_max]u32;

pub const Matcher = struct {
    run: Buffer,
    plan: *const layout.Plan,
    definitions: layout.Definitions,
    stage: layout.Stage,
    budget: usize,
    depth: u8,
    flags: u16,
    set: ?[]const u8,
    mask: u16,
    value: u8,
    past: layout.Feature.Past,
    /// The only syllable that a rule may look at, if any.
    syllable: Syllable,

    pub fn init(
        stage: layout.Stage,
        plan: *const layout.Plan,
        definitions: layout.Definitions,
        run: Buffer,
    ) Matcher {
        return .{
            .run = run,
            .plan = plan,
            .definitions = definitions,
            .stage = stage,
            .budget = layout.workBudget(run.len),
            .depth = 0,
            .flags = 0,
            .set = null,
            .mask = 0,
            .value = 1,
            .past = .{},
            .syllable = .none,
        };
    }

    pub inline fn spend(self: *Matcher, work: usize) Error!void {
        if (work > self.budget) return error.LayoutTooComplex;
        self.budget -= work;
    }

    fn selectFlags(self: *Matcher, flags: u16, set: u16) Error!void {
        self.flags = flags;
        self.set = if (flags & 16 != 0) try self.definitions.set(set) else null;
    }

    pub const Skip = enum { no, yes, unless_named };

    pub inline fn skips(
        self: *const Matcher,
        comptime part: Part,
        glyph: *const Glyph,
        flags: u16,
    ) Error!Skip {
        const props: u8 = @bitCast(glyph.props);
        if (props & flags & 0x0e != 0) return .yes;
        if (flags & 0xff10 != 0 and glyph.props.mark) {
            if (flags & 16 != 0) {
                const set = self.set orelse return .yes;
                if (try layout.coverage(set, glyph.id) == null) return .yes;
            } else if (glyph.attachment != flags >> 8) return .yes;
        }
        if (!glyph.kind.hidden()) return .no;
        const looks_past = switch (glyph.kind) {
            .skipped => true,
            .nonjoiner => self.stage == .gpos or part == .context and self.past.nonjoiner,
            .joiner => part == .context or self.past.joiner,
            .barrier => self.stage == .gpos,
            else => unreachable,
        };
        return if (looks_past) .unless_named else .no;
    }

    pub const Part = enum { input, context };
    pub const Verdict = enum { match, miss, skip };

    pub inline fn check(
        self: *Matcher,
        comptime part: Part,
        glyph: *const Glyph,
        target: anytype,
    ) Error!Verdict {
        try self.spend(1);
        // Rules don't look past the end of a syllable either.
        if (self.syllable != Syllable.none and self.syllable != glyph.syllable) return .miss;
        const skip = try self.skips(part, glyph, self.flags);
        if (skip == .yes) return .skip;
        if (part == .context or self.mask == 0 or glyph.mask & self.mask != 0) {
            if (@TypeOf(target) == Any) {
                if (skip == .no) return .match;
            } else if (try target.matches(glyph.id)) return .match;
        }
        return if (skip == .no) .miss else .skip;
    }

    /// The next glyph after this one that a rule sees, if it matches.
    pub inline fn next(
        self: *Matcher,
        comptime part: Part,
        from: usize,
        target: anytype,
    ) Error!?usize {
        var i = from + 1;
        while (i < self.run.len) : (i += 1) switch (try self.check(
            part,
            &self.run.items[i],
            target,
        )) {
            .match => return i,
            .miss => return null,
            .skip => {},
        };
        return null;
    }

    /// The nearest glyph before this output position that a rule sees.
    pub inline fn previous(
        self: *Matcher,
        comptime part: Part,
        from: usize,
        target: anytype,
    ) Error!?usize {
        var i = from;
        while (i > 0) {
            i -= 1;
            switch (try self.check(part, &self.run.items[i], target)) {
                .match => return i,
                .miss => return null,
                .skip => {},
            }
        }
        return null;
    }

    /// Find every input after the first. Returns the end of the last one.
    pub fn matchInput(
        self: *Matcher,
        comptime kind: Kind,
        rule: Values,
        positions: *Positions,
    ) Error!?Inputs {
        const run = &self.run;
        const first = run.current();
        self.syllable = if (self.past.syllable) .none else first.syllable;
        const ligature = first.ligature;
        const owner = first.owner();
        var letters: usize = first.letters();
        var base: enum { unchecked, visible, skipped } = .unchecked;
        positions[0] = @intCast(run.index);
        var at = run.index;
        for (0..rule.count()) |i| {
            at = try self.next(.input, at, rule.target(kind, i)) orelse return null;
            positions[i + 1] = @intCast(at);
            const glyph = &run.items[at];
            // Marks on different letters of a ligature don't combine, unless
            // the lookup ignores the ligature itself.
            if (ligature != 0 and owner != 0) {
                if (glyph.ligature != ligature or glyph.owner() != owner) {
                    if (base == .unchecked)
                        base = if (try self.skipsBase(ligature)) .skipped else .visible;
                    if (base == .visible) return null;
                }
            } else if (glyph.ligature != 0 and glyph.owner() != 0 and glyph.ligature != ligature)
                return null;
            letters += glyph.lettersAdded();
        }
        return .{ .end = at + 1, .letters = letters };
    }

    fn skipsBase(self: *Matcher, ligature: u8) Error!bool {
        var i = self.run.out;
        while (i > 0 and self.run.items[i - 1].ligature == ligature) {
            i -= 1;
            try self.spend(1);
            const glyph = &self.run.items[i];
            if (glyph.owner() == 0) return try self.skips(.input, glyph, self.flags) == .yes;
        }
        return false;
    }

    pub fn matchContext(
        self: *Matcher,
        comptime kind: Kind,
        back: Values,
        ahead: Values,
        end: usize,
    ) Error!bool {
        const run = &self.run;
        self.syllable = if (self.past.syllable) .none else run.current().syllable;
        var at = end - 1;
        for (0..ahead.count()) |i| at = try self.next(
            .context,
            at,
            ahead.target(kind, i),
        ) orelse return false;
        at = run.out;
        for (0..back.count()) |i| at = try self.previous(
            .context,
            at,
            back.target(kind, i),
        ) orelse return false;
        return true;
    }
};

pub const Inputs = struct { end: usize, letters: usize };

/// How the values of a rule name glyphs.
pub const Kind = enum { glyph, class, coverage };

/// Matches whatever glyph comes next.
pub const Any = struct {};

fn Target(comptime kind: Kind) type {
    return struct {
        const Self = @This();

        /// Class definitions, or the table that coverage offsets start from.
        table: []const u8,
        value: u16,

        inline fn matches(self: Self, id: u16) Error!bool {
            return switch (kind) {
                .glyph => id == self.value,
                .class => try classOf(self.table, id) == self.value,
                .coverage => blk: {
                    if (self.value == 0 or self.value >= self.table.len) return error.InvalidFont;
                    break :blk try layout.coverage(self.table[self.value..], id) != null;
                },
            };
        }
    };
}

// Without definitions, every glyph belongs to class zero.
fn classOf(definitions: []const u8, id: u16) Error!u16 {
    return if (definitions.len == 0) 0 else layout.glyphClass(definitions, id);
}

/// The glyphs that one part of a rule names, as big-endian words.
pub const Values = struct {
    bytes: []const u8,
    table: []const u8,

    pub fn init(bytes: []const u8, table: []const u8) Values {
        return .{ .bytes = bytes, .table = table };
    }

    inline fn count(self: Values) usize {
        return self.bytes.len / 2;
    }

    inline fn target(self: Values, comptime kind: Kind, i: usize) Target(kind) {
        return .{
            .table = self.table,
            .value = std.mem.readInt(u16, self.bytes[2 * i ..][0..2], .big),
        };
    }

    fn matches(self: Values, comptime kind: Kind, i: usize, id: u16) Error!bool {
        return self.target(kind, i).matches(id);
    }
};

const Rule = struct {
    back: Values,
    /// Without the first glyph, which the caller has already matched.
    input: Values,
    ahead: Values,
    records: []const u8,
};

const Tables = struct {
    back: []const u8 = &.{},
    input: []const u8 = &.{},
    ahead: []const u8 = &.{},
};

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn word(self: *Reader) Error!u16 {
        defer self.at += 2;
        return read(u16, self.bytes, self.at);
    }

    fn take(self: *Reader, size: usize) Error![]const u8 {
        if (self.at + size > self.bytes.len) return error.InvalidFont;
        defer self.at += size;
        return self.bytes[self.at..][0..size];
    }
};

// Null when the rule replaces no glyph or more than we can track.
fn parseRule(
    comptime chained: bool,
    comptime kind: Kind,
    bytes: []const u8,
    tables: Tables,
) Error!?Rule {
    var reader: Reader = .{ .bytes = bytes, .at = if (kind == .coverage) 2 else 0 };
    const back = if (chained) try reader.take(2 * @as(usize, try reader.word())) else &.{};
    const count: usize = try reader.word();
    // The records come last, but a plain rule counts them first.
    const plain: usize = if (chained) 0 else try reader.word();
    if (count == 0 or count > input_max) return null;
    if (kind == .coverage) _ = try reader.take(2);
    const input = try reader.take(2 * (count - 1));
    const ahead = if (chained) try reader.take(2 * @as(usize, try reader.word())) else &.{};
    const actions = if (chained) try reader.word() else plain;
    return .{
        .back = .init(back, tables.back),
        .input = .init(input, tables.input),
        .ahead = .init(ahead, tables.ahead),
        .records = try reader.take(4 * @as(usize, actions)),
    };
}

/// Try one contextual or chained subtable at the current glyph. The host
/// holds a Matcher and applies the subtables of nested lookups.
pub fn contextual(host: anytype, comptime chained: bool, table: []const u8) Error!bool {
    const id = host.matcher.run.current().id;
    switch (try read(u16, table, 0)) {
        1 => {
            const index = try layout.coverage(try child(table, 2), id) orelse return false;
            return ruleSet(host, chained, .glyph, table, 4, index, .{});
        },
        2 => {
            if (try layout.coverage(try child(table, 2), id) == null) return false;
            const input = try classTable(table, if (chained) 6 else 4);
            const tables: Tables = if (chained) .{
                .back = try classTable(table, 4),
                .input = input,
                .ahead = try classTable(table, 8),
            } else .{ .input = input };
            return ruleSet(
                host,
                chained,
                .class,
                table,
                if (chained) 10 else 6,
                try classOf(input, id),
                tables,
            );
        },
        3 => {
            const tables: Tables = .{ .back = table, .input = table, .ahead = table };
            const rule = try parseRule(chained, .coverage, table, tables) orelse return false;
            const first = if (chained) 6 + rule.back.bytes.len else 6;
            if (try layout.coverage(try child(table, first), id) == null) return false;
            return applyRule(host, .coverage, &rule);
        },
        else => return error.UnsupportedLayout,
    }
}

fn classTable(table: []const u8, field: usize) Error![]const u8 {
    return if (try read(u16, table, field) == 0) &.{} else child(table, field);
}

fn ruleSet(
    host: anytype,
    comptime chained: bool,
    comptime kind: Kind,
    table: []const u8,
    sets: usize,
    index: usize,
    tables: Tables,
) Error!bool {
    const m = &host.matcher;
    if (index >= try read(
        u16,
        table,
        sets,
    )) return if (kind == .glyph) error.InvalidFont else false;
    const field = sets + 2 + 2 * index;
    if (try read(u16, table, field) == 0) return false;
    const set = try child(table, field);
    const count: usize = try read(u16, set, 0);
    if (2 + 2 * count > set.len) return error.InvalidFont;
    try m.spend(count);
    // Most rules of a large set differ in the glyph that follows. Test it
    // first, unless some rules could look past it.
    const after = m.run.index + 1;
    const near: ?struct { input: u16, ahead: u16 } = if (after < m.run.len and
        try m.skips(.input, &m.run.items[after], m.flags) == .no and
        try m.skips(.context, &m.run.items[after], m.flags) == .no)
    near: {
        const id = m.run.items[after].id;
        // Look up its classes once, not for every rule.
        break :near switch (kind) {
            .glyph => .{ .input = id, .ahead = id },
            .class => .{
                .input = try classOf(tables.input, id),
                .ahead = try classOf(tables.ahead, id),
            },
            .coverage => comptime unreachable,
        };
    } else null;
    for (0..count) |i| {
        const rule = try parseRule(
            chained,
            kind,
            try child(set, 2 + 2 * i),
            tables,
        ) orelse continue;
        const inputs = rule.input.count() != 0;
        const follows = if (inputs) rule.input else rule.ahead;
        if (follows.count() != 0) {
            if (after == m.run.len) continue;
            if (near) |values| {
                if (follows.target(
                    kind,
                    0,
                ).value != if (inputs) values.input else values.ahead) continue;
            }
        }
        if (try applyRule(host, kind, &rule)) return true;
    }
    return false;
}

/// Whether a contextual subtable replaces exactly these glyphs. `alone` leaves
/// out the rules that depend on the glyphs around them.
pub fn wouldMatch(
    m: *Matcher,
    comptime chained: bool,
    table: []const u8,
    ids: []const u16,
    alone: bool,
) Error!bool {
    switch (try read(u16, table, 0)) {
        inline 1, 2 => |format| {
            const index = try layout.coverage(try child(table, 2), ids[0]) orelse return false;
            const input = if (format == 2) try classTable(table, if (chained) 6 else 4) else &.{};
            const sets: usize = if (format == 1) 4 else if (chained) 10 else 6;
            const choice = if (format == 1) index else try classOf(input, ids[0]);
            if (choice >= try read(u16, table, sets)) return false;
            const field = sets + 2 + 2 * choice;
            if (try read(u16, table, field) == 0) return false;
            const set = try child(table, field);
            for (0..try read(u16, set, 0)) |i| {
                try m.spend(1);
                const kind: Kind = if (format == 1) .glyph else .class;
                const record = try child(set, 2 + 2 * i);
                const rule = try parseRule(
                    chained,
                    kind,
                    record,
                    .{ .input = input },
                ) orelse continue;
                if (try matchesAll(kind, &rule, ids, alone)) return true;
            }
            return false;
        },
        3 => {
            const rule = try parseRule(
                chained,
                .coverage,
                table,
                .{ .input = table },
            ) orelse return false;
            const first = if (chained) 6 + rule.back.bytes.len else 6;
            if (try layout.coverage(try child(table, first), ids[0]) == null) return false;
            return matchesAll(.coverage, &rule, ids, alone);
        },
        else => return error.UnsupportedLayout,
    }
}

fn matchesAll(comptime kind: Kind, rule: *const Rule, ids: []const u16, alone: bool) Error!bool {
    if (alone and rule.back.count() + rule.ahead.count() != 0) return false;
    if (rule.input.count() + 1 != ids.len) return false;
    for (ids[1..], 0..) |id, i| if (!try rule.input.matches(kind, i, id)) return false;
    return true;
}

fn applyRule(host: anytype, comptime kind: Kind, rule: *const Rule) Error!bool {
    const m = &host.matcher;
    var positions: Positions = undefined;
    const inputs = try m.matchInput(kind, rule.input, &positions) orelse return false;
    if (!try m.matchContext(kind, rule.back, rule.ahead, inputs.end)) return false;
    try applyRecords(host, &positions, rule.input.count() + 1, rule.records, inputs.end);
    return true;
}

// Positions count from the start of the output, so they survive edits before
// them. A nested lookup can add or remove glyphs. Like HarfBuzz, assume that
// it did so right after its own position.
fn applyRecords(
    host: anytype,
    positions: *Positions,
    inputs: usize,
    records: []const u8,
    match_end: usize,
) Error!void {
    const m = &host.matcher;
    const run = &m.run;
    const shift = run.index - run.out;
    var count = inputs;
    for (positions[0..count]) |*position| position.* -= @intCast(shift);
    var end = match_end - shift;
    var at: usize = 0;
    while (at < records.len) : (at += 4) {
        const index: usize = try read(u16, records, at);
        if (index >= count) continue;
        const before = run.total();
        const position = positions[index];
        if (position >= before) continue;
        try moveTo(m, position);
        if (!try nested(host, try read(u16, records, at + 2))) continue;
        const after = run.total();
        if (after > before) {
            const added = after - before;
            end += added;
            // HarfBuzz drops the remaining records here too.
            if (count + added > input_max) break;
            @memmove(positions[index + 1 + added .. count + added], positions[index + 1 .. count]);
            count += added;
            for (index + 1..index + 1 + added) |i| positions[i] = positions[i - 1] + 1;
            for (positions[index + 1 + added .. count]) |*moved| moved.* += @intCast(added);
        } else if (after < before) {
            // Never end before the glyph that the nested lookup started from.
            const removed = @min(before - after, end - position);
            end -= removed;
            const dropped = @min(removed, count - index - 1);
            @memmove(
                positions[index + 1 .. count - dropped],
                positions[index + 1 + dropped .. count],
            );
            count -= dropped;
            for (positions[index + 1 .. count]) |*moved| moved.* -= @intCast(dropped);
        }
    }
    try moveTo(m, end);
}

fn moveTo(m: *Matcher, position: usize) Error!void {
    const out = m.run.out;
    try m.spend(if (position > out) position - out else out - position);
    m.run.moveTo(position);
}

fn nested(host: anytype, index: u16) Error!bool {
    const m = &host.matcher;
    if (m.depth == depth_max) return error.LayoutTooComplex;
    const lookup = try m.plan.lookup(index);
    const flags = m.flags;
    const set = m.set;
    m.depth += 1;
    try m.selectFlags(lookup.flags, lookup.set);
    const applied = for (0..lookup.count) |i| {
        try m.spend(1);
        const subtable = switch (m.stage) {
            inline else => |stage| try lookup.subtable(stage, i),
        };
        if (try host.apply(subtable.kind, subtable.bytes)) break true;
    } else false;
    m.depth -= 1;
    m.flags = flags;
    m.set = set;
    return applied;
}

/// Run lookups of the plan over the whole buffer. The host's `begin` runs
/// before each one.
pub fn execute(host: anytype, entries: []const layout.Plan.Entry) Error!void {
    const m = &host.matcher;
    if (m.run.len == 0) return;
    const reversed: u16 = if (m.stage == .gsub) 8 else 0;
    for (entries) |*entry| {
        if (entry.mask != 0 and entry.mask & m.run.masks == 0) continue;
        if (!entry.filter.overlaps(&m.run.seen)) continue;
        try m.selectFlags(entry.flags, entry.set);
        m.mask = entry.mask;
        m.value = entry.value;
        m.past = entry.past;
        host.begin();
        const subtables = m.plan.subtables[entry.first..][0..entry.count];
        if (entry.kind == reversed) {
            // Each glyph sees the results after it and the originals before it.
            var i = m.run.len;
            while (i > 0) {
                i -= 1;
                if (!entry.filter.has(m.run.items[i].id)) continue;
                m.run.moveTo(i);
                _ = try attempt(host, subtables);
            }
            m.run.moveTo(0);
            continue;
        }
        while (true) {
            m.run.seek(&entry.filter);
            if (m.run.index == m.run.len) break;
            if (!try attempt(host, subtables)) m.run.step();
        }
        m.run.finish();
        if (m.run.len == 0) return;
    }
}

inline fn attempt(
    host: anytype,
    subtables: []const layout.Plan.Prepared,
) Error!bool {
    const m = &host.matcher;
    const glyph = m.run.current();
    if (m.mask != 0 and glyph.mask & m.mask == 0) return false;
    if (m.flags & 0xff1e != 0 and try m.skips(.input, glyph, m.flags) == .yes) return false;
    try m.spend(1 + subtables.len / 16);
    for (subtables) |*subtable| {
        if (subtables.len > 1 and !subtable.filter.has(glyph.id)) continue;
        if (subtable.offset == 0) return error.InvalidFont;
        try m.spend(1);
        if (try host.apply(subtable.kind, m.plan.list[subtable.offset..])) return true;
    }
    return false;
}
