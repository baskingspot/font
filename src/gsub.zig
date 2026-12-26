//! Applies GSUB rules to glyphs in logical order.

const std = @import("std");
const testing = std.testing;

const Buffer = @import("buffer.zig").Buffer;
const Glyph = @import("buffer.zig").Glyph;
const layout = @import("layout.zig");
const child = layout.child;
const read = layout.read;
const matcher = @import("matcher.zig");
const Error = matcher.Error;

/// Rewrite the run by every lookup in the plan. Rules can lengthen it as far
/// as the storage behind the buffer allows. Discard the buffer on any error.
pub fn apply(plan: *const layout.Plan, definitions: layout.Definitions, run: Buffer) Error!Buffer {
    var host: Substituter = .{ .matcher = .init(.gsub, plan, definitions, run) };
    try matcher.execute(&host, plan.entries);
    return host.matcher.run;
}

/// The classes that decide which rules skip a glyph. Null when the font has no
/// classes, so that the characters must supply them.
pub fn classify(definitions: *const layout.Definitions, glyph: *Glyph) layout.Error!void {
    const classes = definitions.classes orelse return;
    const class = try layout.glyphClass(classes, glyph.id);
    glyph.props.base = class == 1;
    glyph.props.ligature = class == 2;
    glyph.props.mark = class == 3;
    glyph.attachment = if (class == 3) if (definitions.attachments) |table|
        @truncate(try layout.glyphClass(table, glyph.id))
    else
        0 else 0;
}

/// Holds a run between stages, for scripts that move glyphs in the middle.
pub const Substituter = struct {
    matcher: matcher.Matcher,
    random: u32 = 1,

    pub fn begin(_: *Substituter) void {}

    /// Whether a stage has a rule that replaces exactly these glyphs, at least
    /// two. `alone` leaves out the rules that depend on the glyphs around them.
    pub fn would(self: *Substituter, stage: u8, ids: []const u16, alone: bool) Error!bool {
        const m = &self.matcher;
        for (m.plan.stages(stage, stage)) |*lookup| {
            if (!lookup.filter.has(ids[0])) continue;
            for (m.plan.subtables[lookup.first..][0..lookup.count]) |*subtable| {
                if (!subtable.filter.has(ids[0])) continue;
                if (subtable.offset == 0) return error.InvalidFont;
                try m.spend(1);
                const table = m.plan.list[subtable.offset..];
                if (switch (subtable.kind) {
                    4 => try self.wouldLigate(table, ids),
                    5 => try matcher.wouldMatch(m, false, table, ids, alone),
                    6 => try matcher.wouldMatch(m, true, table, ids, alone),
                    else => false,
                }) return true;
            }
        }
        return false;
    }

    fn wouldLigate(self: *Substituter, table: []const u8, ids: []const u16) Error!bool {
        const index = try layout.coverage(try child(table, 2), ids[0]) orelse return false;
        const rules = try set(table, index);
        for (0..try read(u16, rules, 0)) |i| {
            try self.matcher.spend(1);
            const rule = try child(rules, 2 + 2 * i);
            if (try read(u16, rule, 2) != ids.len) continue;
            for (ids[1..], 0..) |id, j| {
                if (try read(u16, rule, 4 + 2 * j) != id) break;
            } else return true;
        }
        return false;
    }

    pub fn apply(self: *Substituter, kind: u16, table: []const u8) Error!bool {
        return switch (kind) {
            1 => self.single(table),
            2 => self.multiple(table),
            3 => self.alternate(table),
            4 => self.ligatures(table),
            5 => matcher.contextual(self, false, table),
            6 => matcher.contextual(self, true, table),
            8 => self.reverse(table),
            else => error.UnsupportedLayout,
        };
    }

    fn covered(self: *Substituter, table: []const u8) Error!?usize {
        return layout.coverage(try child(table, 2), self.matcher.run.current().id);
    }

    // Change the current glyph in place. A new glyph can have another class.
    fn rename(self: *Substituter, glyph: *Glyph, id: u16) Error!void {
        glyph.id = id;
        glyph.props.substituted = true;
        if (glyph.kind.hidden()) glyph.kind = .visible;
        self.matcher.run.seen.add(id);
        try classify(&self.matcher.definitions, glyph);
    }

    fn replace(self: *Substituter, id: u16) Error!void {
        const run = &self.matcher.run;
        try self.rename(run.current(), id);
        run.step();
    }

    fn single(self: *Substituter, table: []const u8) Error!bool {
        const index = try self.covered(table) orelse return false;
        const id = self.matcher.run.current().id;
        try self.replace(switch (try read(u16, table, 0)) {
            // Addition modulo 65536 is identical for signed and unsigned delta bits.
            1 => id +% try read(u16, table, 4),
            2 => try entry(table, 4, index),
            else => return error.UnsupportedLayout,
        });
        return true;
    }

    fn multiple(self: *Substituter, table: []const u8) Error!bool {
        const index = try self.covered(table) orelse return false;
        const sequence = try set(table, index);
        const count: usize = try read(u16, sequence, 0);
        if (2 + 2 * count > sequence.len) return error.InvalidFont;
        const run = &self.matcher.run;
        // The specification forbids an empty sequence, but fonts use it.
        if (count == 0) run.delete() else if (count == 1) try self.replace(try read(
            u16,
            sequence,
            2,
        )) else {
            try self.matcher.spend(count);
            const source = run.current().*;
            run.index += 1;
            for (0..count) |i| {
                var part = source;
                try self.rename(&part, try read(u16, sequence, 2 + 2 * i));
                part.props.multiplied = true;
                if (self.matcher.definitions.classes == null and source.props.ligature) {
                    part.props.ligature = false;
                    part.props.base = true;
                }
                // A part of a ligature keeps its place there.
                if (source.ligature == 0) {
                    part.component = @min(i, std.math.maxInt(u8));
                    part.props.counts = false;
                }
                try run.insert(part);
            }
        }
        return true;
    }

    fn alternate(self: *Substituter, table: []const u8) Error!bool {
        const index = try self.covered(table) orelse return false;
        const alternates = try set(table, index);
        const count = try read(u16, alternates, 0);
        if (count == 0) return false;
        var choice: u16 = self.matcher.value;
        if (choice == layout.Feature.random) {
            // The same sequence as HarfBuzz, so a run always looks the same.
            self.random = @intCast(@as(u64, self.random) * 48271 % 2147483647);
            choice = @intCast(self.random % count + 1);
        }
        if (choice > count) return false;
        try self.replace(try read(u16, alternates, 2 * @as(usize, choice)));
        return true;
    }

    fn ligatures(self: *Substituter, table: []const u8) Error!bool {
        const index = try self.covered(table) orelse return false;
        const rules = try set(table, index);
        const count: usize = try read(u16, rules, 0);
        if (2 + 2 * count > rules.len) return error.InvalidFont;
        const m = &self.matcher;
        try m.spend(count);
        // Most rules of a large set differ in their second glyph. Test it
        // first, unless rules could look past it.
        const after = m.run.index + 1;
        const near: ?u16 = if (after < m.run.len and try m.skips(
            .input,
            &m.run.items[after],
            m.flags,
        ) == .no)
            m.run.items[after].id
        else
            null;
        // The order of the set expresses preference, even for overlapping prefixes.
        for (0..count) |i| {
            const rule = try child(rules, 2 + 2 * i);
            const letters: usize = try read(u16, rule, 2);
            if (letters == 0) return error.InvalidFont;
            if (letters == 1) {
                try self.replace(try read(u16, rule, 0));
                return true;
            }
            if (letters > matcher.input_max) continue;
            if (2 + 2 * letters > rule.len) return error.InvalidFont;
            if (after + letters - 2 >= m.run.len) continue;
            if (near) |id| if (try read(u16, rule, 4) != id) continue;
            var positions: [matcher.input_max]u32 = undefined;
            const inputs = try m.matchInput(
                .glyph,
                .{ .bytes = rule[4..][0 .. 2 * (letters - 1)] },
                &positions,
            ) orelse
                continue;
            try self.ligate(
                positions[0..letters],
                inputs.end,
                inputs.letters,
                try read(u16, rule, 0),
            );
            return true;
        }
        return false;
    }

    // Follows HarfBuzz's ligate_input. Marks that the rule looked past stay
    // after the ligature and remember which of its letters they belong to.
    fn ligate(
        self: *Substituter,
        positions: []const u32,
        end: usize,
        letters: usize,
        id: u16,
    ) Error!void {
        const run = &self.matcher.run;
        try self.matcher.spend(end - run.index);
        run.merge(run.index, end);
        // A base that absorbs marks stays a base, and marks combine to a mark.
        const joins = for (positions[1..]) |position| {
            if (!run.items[position].props.mark) break true;
        } else !run.items[positions[0]].props.mark and !run.items[positions[0]].props.base;
        const mark_only = !joins and run.items[positions[0]].props.mark;
        const number = if (joins) run.nextLigature() else 0;
        const first = run.current();
        var last_ligature = first.ligature;
        var last_letters = first.letters();
        var letters_before: usize = 0;
        if (joins) {
            first.ligature = number;
            first.component = @min(letters, std.math.maxInt(u8));
            first.props.counts = true;
        }
        try self.rename(first, id);
        first.props.ligated = true;
        first.props.multiplied = false;
        if (joins and self.matcher.definitions.classes == null) {
            first.props.base = false;
            first.props.mark = false;
            first.props.ligature = true;
        }
        run.step();
        for (positions[1..]) |position| {
            while (run.index < position) {
                if (joins) attachTo(run.current(), number, letters_before, last_letters);
                run.step();
            }
            letters_before += last_letters;
            last_ligature = run.current().ligature;
            last_letters = run.current().lettersAdded();
            run.index += 1;
        }
        if (mark_only or last_ligature == 0) return;
        // Marks after the last component can belong to a ligature inside it.
        for (run.items[run.index..run.len]) |*glyph| {
            if (glyph.ligature != last_ligature or glyph.owner() == 0) break;
            try self.matcher.spend(1);
            attachTo(glyph, number, letters_before, last_letters);
        }
    }

    fn reverse(self: *Substituter, table: []const u8) Error!bool {
        const index = try self.covered(table) orelse return false;
        if (self.matcher.depth != 0) return false;
        const m = &self.matcher;
        if (try read(u16, table, 0) != 1) return error.UnsupportedLayout;
        const back: usize = try read(u16, table, 4);
        const ahead: usize = try read(u16, table, 6 + 2 * back);
        const count_field = 8 + 2 * back + 2 * ahead;
        const id = try entry(table, count_field, index);
        const before: matcher.Values = .{ .bytes = table[6..][0 .. 2 * back], .table = table };
        const after: matcher.Values = .{
            .bytes = table[8 + 2 * back ..][0 .. 2 * ahead],
            .table = table,
        };
        if (!try m.matchContext(.coverage, before, after, m.run.index + 1)) return false;
        try self.rename(m.run.current(), id);
        return true;
    }
};

fn attachTo(glyph: *Glyph, ligature: u8, letters_before: usize, letters: u8) void {
    const place = if (glyph.owner() == 0) letters else @min(glyph.owner(), letters);
    glyph.ligature = ligature;
    glyph.component = @min(letters_before + place, std.math.maxInt(u8));
    glyph.props.counts = false;
}

// A counted array of words.
fn entry(table: []const u8, field: usize, index: usize) layout.Error!u16 {
    if (index >= try read(u16, table, field)) return error.InvalidFont;
    return read(u16, table, field + 2 + 2 * index);
}

// A counted array of offsets to one table per covered glyph.
fn set(table: []const u8, index: usize) layout.Error![]const u8 {
    if (try read(u16, table, 0) != 1) return error.UnsupportedLayout;
    if (index >= try read(u16, table, 4)) return error.InvalidFont;
    return child(table, 6 + 2 * index);
}

const testTable = layout.testTable;
const testWords = layout.testWords;

fn named(id: u16, cluster: u32) Glyph {
    return .{ .id = id, .cluster = cluster };
}

// Shape with the feature that every test table offers. Fail if a truncated
// table reads out of bounds or changes glyphs without reporting an error.
fn substitute(bytes: []const u8, gdef: ?[]const u8, storage: []Glyph, count: usize) ![]Glyph {
    return substituteWith(&.{.{ .tag = "test".* }}, bytes, gdef, storage, count);
}

fn substituteWith(
    features: []const layout.Feature,
    bytes: []const u8,
    gdef: ?[]const u8,
    storage: []Glyph,
    count: usize,
) ![]Glyph {
    const latin: layout.Locale = .{ .scripts = &.{"latn".*} };
    var plan: layout.Plan = try .init(
        testing.allocator,
        .gsub,
        .{ .bytes = bytes },
        latin,
        features,
    );
    defer plan.deinit(testing.allocator);
    const definitions: layout.Definitions = try .init(gdef);
    for (storage[0..count]) |*glyph| try classify(&definitions, glyph);
    const run = try apply(&plan, definitions, .init(storage, count));
    return storage[0..run.len];
}

fn expect(
    bytes: []const u8,
    gdef: ?[]const u8,
    input: []const u16,
    expected: []const [2]u32,
) !void {
    var storage: [32]Glyph = undefined;
    for (input, 0..) |id, i| storage[i] = named(id, @intCast(i));
    const result = try substitute(bytes, gdef, &storage, input.len);
    errdefer for (result) |glyph| std.debug.print("{d}@{d} ", .{ glyph.id, glyph.cluster });
    try testing.expectEqual(expected.len, result.len);
    for (expected, result) |want, glyph|
        try testing.expectEqual(want, [2]u32{ glyph.id, glyph.cluster });
    for (0..bytes.len) |len| {
        for (input, 0..) |id, i| storage[i] = named(id, @intCast(i));
        try testing.expectError(
            error.InvalidFont,
            substitute(bytes[0..len], gdef, &storage, input.len),
        );
    }
}

const minus_one: layout.TestLookup = .{
    .kind = 1,
    .subtables = &.{&.{ 1, 6, 0xffff, 1, 2, 6, 7 }},
}; // 6 and 7.
// 5 5 9 becomes 20, and 5 9 becomes 21.
const ligature_rules = [_]u16{ 1, 8, 1, 14, 1, 1, 5, 2, 6, 14, 20, 3, 5, 9, 21, 2, 9 };
// 8 is a mark of class 1, 9 a mark of class 2. Set 0 holds only 9.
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

test "lookups run in list order, once each, and ligatures take the first cluster" {
    const bytes = comptime testTable(
        &.{ 1, 0, 0 },
        &.{ minus_one, .{ .kind = 4, .subtables = &.{&ligature_rules} } },
    );
    try expect(
        bytes,
        null,
        &.{ 6, 6, 9, 6, 9, 7, 6 },
        &.{ .{ 20, 0 }, .{ 21, 3 }, .{ 6, 5 }, .{ 5, 6 } },
    );
}

test "a mask limits a feature to its glyphs, and each stage repeats a shared lookup" {
    const bytes = comptime testTable(&.{0}, &.{minus_one});
    var storage = [_]Glyph{ named(7, 0), named(7, 1) };
    storage[1].mask = 2;
    var first = "test".*;
    const features = [_]layout.Feature{.{ .tag = first, .mask = 2 }};
    const masked = try substituteWith(&features, bytes, null, &storage, 2);
    try testing.expectEqual(7, masked[0].id);
    try testing.expectEqual(6, masked[1].id);
    // Offer the same lookup as a second feature.
    var two = bytes[0..26].* ++ "\x00\x02\x00\x00\x00\x01".* ++ "\x00\x02".* ++ bytes[32..36].* ++
        "\x00\x0e".* ++ "more\x00\x0e".* ++ bytes[38..].*;
    two[7] = 32;
    two[9] += 8;
    for ([_]u8{ 0, 1 }, [_]u16{ 6, 5 }) |stage, id| {
        storage[0] = named(7, 0);
        first = "test".*;
        const both = [_]layout.Feature{ .{ .tag = "more".*, .stage = stage }, .{ .tag = first } };
        try testing.expectEqual(id, (try substituteWith(&both, &two, null, &storage, 1))[0].id);
    }
}

test "ligatures leave ignored marks behind on the letter they came from" {
    const bytes = comptime testTable(
        &.{0},
        &.{.{ .kind = 4, .flags = 8, .subtables = &.{&ligature_rules} }},
    );
    const gdef = comptime testWords(&.{ 1, 0, 12, 0, 0, 0, 1, 8, 1, 3 });
    var storage: [8]Glyph = undefined;
    for ([_]u16{ 5, 8, 5, 8, 8, 9, 8, 4 }, 0..) |id, i| storage[i] = named(id, @intCast(i));
    const result = try substitute(bytes, gdef, &storage, storage.len);
    for (result, [_]u16{ 20, 8, 8, 8, 8, 4 }, [_]u8{ 3, 1, 2, 2, 0, 0 }) |glyph, id, letter| {
        try testing.expectEqual(id, glyph.id);
        const cluster: u32 = if (id == 4) 7 else if (letter == 0) 6 else 0;
        try testing.expectEqual(cluster, glyph.cluster);
        try testing.expectEqual(letter, glyph.component);
    }
    try testing.expectEqual(result[0].ligature, result[3].ligature);
    try testing.expectEqual(0, result[4].ligature);
    // Marks on different letters must not combine later.
    const marks = comptime testTable(&.{0}, &.{
        .{ .kind = 4, .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 8, 1, 4, 30, 2, 8 }} },
    });
    const joined = try substitute(marks, gdef, &storage, result.len);
    try testing.expectEqual(5, joined.len);
    for (joined, [_]u16{ 20, 8, 30, 8, 4 }) |glyph, id| try testing.expectEqual(id, glyph.id);
    // Nor does a free mark combine with one on a ligature.
    storage[0..2].* = .{ named(8, 0), named(8, 1) };
    storage[1].ligature = 3;
    storage[1].component = 1;
    try testing.expectEqual(2, (try substitute(marks, gdef, &storage, 2)).len);
}

test "the parts of an expansion count as one letter of a ligature" {
    // Split 5 into 5 14, then join 5 14 9 past mark 8.
    const bytes = comptime testTable(&.{ 0, 1 }, &.{
        .{ .kind = 2, .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 5, 2, 5, 14 }} },
        .{ .kind = 4, .flags = 8, .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 5, 1, 4, 20, 3, 14, 9 }} },
    });
    const gdef = comptime testWords(&.{ 1, 0, 12, 0, 0, 0, 1, 8, 1, 3 });
    var storage: [4]Glyph = undefined;
    for ([_]u16{ 5, 8, 9 }, 0..) |id, i| storage[i] = named(id, @intCast(i));
    const result = try substitute(bytes, gdef, &storage, 3);
    try testing.expectEqual(2, result.len);
    try testing.expectEqual(20, result[0].id);
    try testing.expectEqual(2, result[0].component);
    try testing.expectEqual(1, result[1].component);
}

test "lookup flags skip whole classes, and marks by attachment or filtering set" {
    inline for (.{ 1, 2, 3 }) |class| inline for (.{ 2, 4, 8 }, 1..) |flag, skipped| {
        const gdef = comptime testWords(&.{ 1, 0, 12, 0, 0, 0, 1, 8, 1, class });
        const bytes = comptime testTable(&.{0}, &.{
            .{
                .kind = 4,
                .flags = flag,
                .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 5, 1, 4, 21, 2, 6 }},
            },
        });
        var storage = [_]Glyph{ named(5, 0), named(8, 1), named(6, 2) };
        const result = try substitute(bytes, gdef, &storage, 3);
        try testing.expectEqual(if (class == skipped) @as(usize, 2) else 3, result.len);
    };
    const flags = [_]layout.TestLookup{
        .{ .kind = 4, .flags = 0, .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 5, 1, 4, 21, 2, 6 }} },
        .{ .kind = 4, .flags = 8, .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 5, 1, 4, 21, 2, 6 }} },
        .{ .kind = 4, .flags = 0x200, .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 5, 1, 4, 21, 2, 6 }} },
        .{
            .kind = 4,
            .flags = 16,
            .set = 0,
            .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 5, 1, 4, 21, 2, 6 }},
        },
        .{
            .kind = 4,
            .flags = 16,
            .set = 1,
            .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 5, 1, 4, 21, 2, 6 }},
        },
    };
    // Which of the two marks each lookup looks past.
    inline for (flags, [_][2]bool{
        .{ false, false }, .{ true, true }, .{ true, false }, .{ true, false }, .{ true, true },
    }) |lookup, skipped| {
        const bytes = comptime testTable(&.{0}, &.{lookup});
        for ([_]u16{ 8, 9 }, skipped) |mark, skips| {
            var storage = [_]Glyph{ named(5, 0), named(mark, 1), named(6, 2) };
            const result = try substitute(bytes, two_marks, &storage, 3);
            try testing.expectEqual(if (skips) @as(usize, 2) else 3, result.len);
        }
    }
}

test "single and alternate substitution choose by coverage index and feature value" {
    const single = comptime testTable(
        &.{0},
        &.{.{ .kind = 1, .subtables = &.{&.{ 2, 10, 2, 8, 3, 1, 2, 6, 7 }} }},
    );
    try expect(single, null, &.{ 7, 6, 5 }, &.{ .{ 3, 0 }, .{ 8, 1 }, .{ 5, 2 } });
    const choices = comptime testTable(&.{0}, &.{
        .{ .kind = 3, .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 6, 2, 30, 31 }} },
    });
    for ([_]u8{ 1, 2, 3 }, [_]u16{ 30, 31, 6 }) |value, id| {
        var storage = [_]Glyph{named(6, 0)};
        const result = try substituteWith(
            &.{.{ .tag = "test".*, .value = value }},
            choices,
            null,
            &storage,
            1,
        );
        try testing.expectEqual(id, result[0].id);
    }
}

test "multiple substitution grows, deletes and doesn't revisit its output" {
    // 5 becomes 5 14, 6 disappears and 7 becomes 5.
    const bytes = comptime testTable(&.{0}, &.{.{ .kind = 2, .subtables = &.{
        &.{ 1, 12, 3, 22, 28, 30, 1, 3, 5, 6, 7, 2, 5, 14, 0, 1, 5 },
    } }});
    try expect(bytes, null, &.{ 9, 5, 6, 7, 5 }, &.{
        .{ 9, 0 }, .{ 5, 1 }, .{ 14, 1 }, .{ 5, 3 }, .{ 5, 4 }, .{ 14, 4 },
    });
    // The next glyph takes over the cluster of a deleted one.
    var pair = [_]Glyph{ named(6, 0), named(9, 1) };
    try testing.expectEqualSlices(Glyph, &.{named(9, 0)}, try substitute(bytes, null, &pair, 2));
    var tight = [_]Glyph{ named(5, 0), named(5, 1), undefined, undefined };
    try testing.expectError(error.NoRoom, substitute(bytes, null, tight[0..3], 2));
    tight[0..2].* = .{ named(5, 0), named(5, 1) };
    try testing.expectEqual(4, (try substitute(bytes, null, &tight, 2)).len);
}

test "every rule format matches nearest-first context and applies nested lookups" {
    // Change 6 after [4, 5] and before 9. The nested lookup is not selected.
    const glyphs = [_]u16{ 1, 8, 1, 14, 1, 1, 6, 1, 4, 2, 5, 4, 1, 1, 9, 1, 0, 0 };
    const coverages = [_]u16{
        3,
        2,
        24,
        30,
        1,
        36,
        1,
        42,
        1,
        0,
        0,
        0,
        1,
        1,
        5,
        1,
        1,
        4,
        1,
        1,
        6,
        1,
        1,
        9,
    };
    // The backtrack classes are 2 and 1, the lookahead class is 1.
    const classes = [_]u16{ 2, 14, 20, 0, 30, 1, 38, 1, 1, 6, 1, 4, 2, 1, 2, 1, 9, 1, 1, 1, 4 } ++
        [_]u16{ 2, 2, 1, 1, 1, 1, 1, 0, 0 };
    inline for (.{ &glyphs, &coverages, &classes }) |rule| {
        const bytes = comptime testTable(
            &.{1},
            &.{ minus_one, .{ .kind = 6, .subtables = &.{rule} } },
        );
        try expect(bytes, null, &.{ 4, 5, 6, 9 }, &.{ .{ 4, 0 }, .{ 5, 1 }, .{ 5, 2 }, .{ 9, 3 } });
        for ([_][]const u16{
            &.{ 5, 4, 6, 9 },
            &.{ 5, 6, 9 },
            &.{ 4, 5, 6 },
            &.{ 4, 5, 6, 6, 9 },
        }) |miss| {
            var storage: [5]Glyph = undefined;
            for (miss, 0..) |id, i| storage[i] = named(id, @intCast(i));
            const result = try substitute(bytes, null, &storage, miss.len);
            for (result, miss) |glyph, id| try testing.expectEqual(id, glyph.id);
        }
    }
    // Without context, change the second of 6 7.
    const plain = [_]u16{ 1, 8, 1, 14, 1, 1, 6, 1, 4, 2, 1, 7, 1, 0 };
    const plain_classes = [_]u16{
        2,
        12,
        18,
        2,
        0,
        28,
        1,
        1,
        6,
        1,
        6,
        2,
        1,
        2,
        1,
        4,
        2,
        1,
        2,
        1,
        0,
    };
    const plain_coverages = [_]u16{ 3, 2, 1, 14, 20, 1, 0, 1, 1, 6, 1, 1, 7 };
    inline for (.{ &plain, &plain_classes, &plain_coverages }) |rule| {
        const bytes = comptime testTable(
            &.{1},
            &.{ minus_one, .{ .kind = 5, .subtables = &.{rule} } },
        );
        try expect(bytes, null, &.{ 6, 7, 6 }, &.{ .{ 6, 0 }, .{ 6, 1 }, .{ 6, 2 } });
    }
}

test "a rule sees nothing beyond its syllable if its feature stops there" {
    // Change the first of 6 6 before 9.
    const rule = [_]u16{ 3, 0, 2, 20, 20, 1, 26, 1, 0, 0, 1, 1, 6, 1, 1, 9 };
    const bytes = comptime testTable(
        &.{1},
        &.{ minus_one, .{ .kind = 6, .subtables = &.{&rule} } },
    );
    for ([_]u4{ 1, 2 }) |serial| for ([_]bool{ false, true }) |crosses| {
        var storage = [_]Glyph{ named(6, 0), named(6, 1), named(9, 2) };
        for (&storage) |*glyph| glyph.syllable = .{ .kind = .consonant, .serial = 1 };
        storage[2].syllable.serial = serial;
        const features = [_]layout.Feature{.{ .tag = "test".*, .past = .{ .syllable = crosses } }};
        const result = try substituteWith(&features, bytes, null, &storage, 3);
        try testing.expectEqual(if (crosses or serial == 1) @as(u16, 5) else 6, result[0].id);
    };
}

test "nested lookups that change the length keep later positions on their glyphs" {
    // On 5 9 7 4: join 5 9, then change what is now second. Then split 5 and
    // change the third, which is the original second.
    const join = [_]u16{ 1, 8, 1, 14, 1, 1, 5, 1, 4, 5, 2, 9 };
    const split = [_]u16{ 1, 8, 1, 14, 1, 1, 5, 2, 3, 3 };
    const inputs = [_]u16{ 1, 8, 1, 14, 1, 1, 5, 1, 4 };
    const joined = comptime testTable(&.{2}, &.{ minus_one, .{
        .kind = 4,
        .subtables = &.{&join},
    }, .{
        .kind = 5,
        .subtables = &.{&(inputs ++ [_]u16{ 3, 2, 9, 7, 0, 1, 1, 0 })},
    } });
    try expect(joined, null, &.{ 5, 9, 7, 4 }, &.{ .{ 5, 0 }, .{ 6, 2 }, .{ 4, 3 } });
    const grown = comptime testTable(&.{2}, &.{ minus_one, .{
        .kind = 2,
        .subtables = &.{&split},
    }, .{
        .kind = 5,
        .subtables = &.{&(inputs ++ [_]u16{ 2, 2, 7, 0, 1, 2, 0 })},
    } });
    // The match ends after its last glyph, so the next 5 7 matches again.
    try expect(grown, null, &.{ 5, 7, 5, 7 }, &.{
        .{ 3, 0 }, .{ 3, 0 }, .{ 6, 1 }, .{ 3, 2 }, .{ 3, 2 }, .{ 6, 3 },
    });
    // Position one now names the glyph that the split added.
    const added = comptime testTable(&.{2}, &.{
        minus_one,
        .{ .kind = 2, .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 5, 2, 9, 7 }} },
        .{ .kind = 5, .subtables = &.{&(inputs ++ [_]u16{ 2, 2, 7, 0, 1, 1, 0 })} },
    });
    try expect(added, null, &.{ 5, 7 }, &.{ .{ 9, 0 }, .{ 6, 0 }, .{ 7, 1 } });
    // After 5 grows, a rule with a nested lookup of its own runs at the glyph before.
    const back = comptime testTable(&.{3}, &.{
        minus_one,
        .{ .kind = 2, .subtables = &.{&.{ 1, 18, 1, 8, 4, 5, 14, 14, 14, 1, 1, 5 }} },
        .{ .kind = 5, .subtables = &.{&.{ 3, 1, 1, 12, 0, 0, 1, 1, 6 }} },
        .{ .kind = 5, .subtables = &.{&.{ 3, 2, 2, 18, 24, 1, 1, 0, 2, 1, 1, 6, 1, 1, 5 }} },
    });
    try expect(
        back,
        null,
        &.{ 6, 5 },
        &.{ .{ 5, 0 }, .{ 5, 1 }, .{ 14, 1 }, .{ 14, 1 }, .{ 14, 1 } },
    );
}

test "reverse chains run from the end and see their own results ahead" {
    // Change 6 to 9 before 9.
    const bytes = comptime testTable(&.{0}, &.{.{ .kind = 8, .subtables = &.{
        &.{ 1, 14, 0, 1, 20, 1, 9, 1, 1, 6, 1, 1, 9 },
    } }});
    try expect(bytes, null, &.{ 6, 6, 9, 6 }, &.{ .{ 9, 0 }, .{ 9, 1 }, .{ 9, 2 }, .{ 6, 3 } });
}

test "extensions resolve to subtables of one kind, relative to the wrapper" {
    const wrapped = comptime testTable(&.{0}, &.{
        .{ .kind = 7, .subtables = &.{&([_]u16{ 1, 1, 0, 8 } ++ .{ 1, 6, 0xffff, 1, 1, 6 })} },
    });
    try expect(wrapped, null, &.{ 6, 7 }, &.{ .{ 5, 0 }, .{ 7, 1 } });
    // A second kind could run backward inside a forward lookup.
    const mixed = comptime testTable(&.{0}, &.{.{ .kind = 7, .subtables = &.{
        &([_]u16{ 1, 1, 0, 8 } ++ .{ 1, 6, 0xffff, 1, 1, 6 }),
        &([_]u16{ 1, 8, 0, 8 } ++ .{ 1, 10, 0, 0, 0, 1, 1, 9 }),
    } }});
    var storage = [_]Glyph{named(9, 0)};
    try testing.expectError(error.InvalidFont, substitute(mixed, null, &storage, 1));
}

test "hidden characters: rules look past some, stop at others and can name any" {
    const bytes = comptime testTable(&.{0}, &.{
        .{ .kind = 4, .subtables = &.{&.{ 1, 8, 1, 14, 1, 1, 5, 1, 4, 21, 2, 9 }} },
    });
    const Kind = Glyph.Kind;
    for ([_]Kind{ .skipped, .joiner, .nonjoiner, .barrier }) |kind| {
        const joins = kind == .skipped or kind == .joiner;
        var storage = [_]Glyph{ named(5, 0), named(3, 1), named(9, 2) };
        storage[1].kind = kind;
        const result = try substitute(bytes, null, &storage, 3);
        try testing.expectEqual(if (joins) @as(usize, 2) else 3, result.len);
        if (joins) try testing.expectEqual(kind, result[1].kind);
        // Arabic keeps letters apart at a joiner too.
        storage = .{ named(5, 0), named(3, 1), named(9, 2) };
        storage[1].kind = kind;
        const features = [_]layout.Feature{.{ .tag = "test".*, .past = .{ .joiner = false } }};
        const apart = try substituteWith(&features, bytes, null, &storage, 3);
        try testing.expectEqual(if (kind == .skipped) @as(usize, 2) else 3, apart.len);
        // A rule that names the character uses it up.
        storage = .{ named(5, 0), named(9, 1), named(4, 2) };
        storage[1].kind = kind;
        try testing.expectEqual(2, (try substitute(bytes, null, &storage, 3)).len);
    }
}

test "damaged and hostile tables stop within the budget" {
    // A rule that starts itself, at the same glyph.
    const loop = comptime testTable(
        &.{0},
        &.{.{ .kind = 5, .subtables = &.{&.{ 3, 1, 2, 16, 0, 0, 0, 0, 1, 1, 6 }} }},
    );
    var storage: [4]Glyph = @splat(named(6, 0));
    try testing.expectError(error.LayoutTooComplex, substitute(loop, null, &storage, 4));
    // Many ligatures share one long rule that fails at the end.
    const count = 6000;
    var bytes = (comptime testTable(&.{0}, &.{.{ .kind = 4, .subtables = &.{
        &([_]u16{
            1,
            8,
            1,
            14,
            1,
            1,
            5,
            count,
        } ++ @as([count]u16, @splat(2 + 2 * count)) ++ .{ 21, 4, 5, 5, 9 }),
    } }}))[0 .. 30 + 14 + 4 + 8 + 16 + 2 * count + 10].*;
    var run: [40]Glyph = @splat(named(5, 0));
    try testing.expectError(error.LayoutTooComplex, substitute(&bytes, null, &run, run.len));
    // An unknown kind matters only to a run that reaches it.
    const unknown = comptime testTable(
        &.{0},
        &.{.{ .kind = 9, .subtables = &.{&.{ 1, 6, 0, 1, 1, 6 }} }},
    );
    storage[0] = named(9, 0);
    _ = try substitute(unknown, null, &storage, 1);
    storage[0] = named(6, 0);
    try testing.expectError(error.UnsupportedLayout, substitute(unknown, null, &storage, 1));
}

test "the required feature runs unasked, and a font without rules changes nothing" {
    const bytes = comptime testTable(&.{0}, &.{minus_one});
    var storage = [_]Glyph{named(6, 0)};
    try testing.expectEqual(6, (try substituteWith(&.{}, bytes, null, &storage, 1))[0].id);
    var required = bytes[0..bytes.len].*;
    @memset(required[24..26], 0);
    try testing.expectEqual(5, (try substituteWith(&.{}, &required, null, &storage, 1))[0].id);
    @memset(required[4..10], 0);
    storage[0] = named(6, 0);
    try testing.expectEqual(6, (try substitute(&required, null, &storage, 1))[0].id);
}
