//! Borrowed OpenType layout tables shared by GSUB and GPOS. Decode only the
//! requested language system and its selected lookups.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

pub const Tag = [4]u8;
pub const Error = error{ InvalidFont, UnsupportedLayout, LayoutTooComplex };

pub fn read(comptime T: type, bytes: []const u8, offset: usize) Error!T {
    if (offset > bytes.len or bytes.len - offset < @sizeOf(T)) return error.InvalidFont;
    return mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .big);
}

/// Required Offset16 relative to the start of the parent table.
pub inline fn child(bytes: []const u8, field: usize) Error![]const u8 {
    const offset = try read(u16, bytes, field);
    if (offset == 0 or offset >= bytes.len) return error.InvalidFont;
    return bytes[offset..];
}

/// One lookup. Extension subtables name their own kind.
pub const Lookup = struct {
    bytes: []const u8,
    kind: u16,
    flags: u16,
    /// Index into GDEF's mark filtering sets, if the flags ask for one.
    set: u16,
    count: usize,

    pub const Subtable = struct { bytes: []const u8, kind: u16 };

    pub fn subtable(self: *const Lookup, comptime stage: Stage, i: usize) Error!Subtable {
        if (i >= self.count) return error.InvalidFont;
        const bytes = try child(self.bytes, 6 + 2 * i);
        const extension = if (stage == .gsub) 7 else 9;
        if (self.kind != extension) return .{ .bytes = bytes, .kind = self.kind };
        if (try read(u16, bytes, 0) != 1) return error.UnsupportedLayout;
        const kind = try read(u16, bytes, 2);
        const offset = try read(u32, bytes, 4);
        if (kind == extension or offset < 8 or offset >= bytes.len) return error.InvalidFont;
        return .{ .bytes = bytes[offset..], .kind = kind };
    }
};

pub const Stage = enum { gsub, gpos };

const lookup_limit = 4096;
const subtable_limit = 65536;

// A code font spends about 100 units on a glyph of ordinary text. Rows of
// symbols and variable display fonts such as Kablammo reach 3,000. The Urdu
// font Gulzar tries thousands of rules even on a short word.
pub const work_base = 65536;
pub const work_per_glyph = 2048;

/// Work that GSUB or GPOS may spend on a run. Charge glyphs, subtables, rules
/// and comparisons, so that repeated offsets can't turn a short run into an
/// unbounded search.
pub fn workBudget(glyphs: usize) usize {
    return work_base +| glyphs *| work_per_glyph;
}

/// Which glyphs a set of rules can start with. May include others, but never
/// leaves one out. Two filters without a common bit share no glyph.
pub const Filter = struct {
    // One bit each for the low, middle and high bits of an ID. Neighbors in a
    // font differ in their low bits, scripts and alternates in the high ones.
    masks: [3]u64,

    pub const empty: Filter = .{ .masks = @splat(0) };
    const shifts = [3]u4{ 0, 4, 9 };
    const full: Filter = .{ .masks = @splat(std.math.maxInt(u64)) };

    inline fn bit(id: u16, shift: u4) u6 {
        return @truncate(id >> shift);
    }

    pub inline fn add(self: *Filter, id: u16) void {
        inline for (&self.masks, shifts) |*mask, shift| mask.* |= @as(u64, 1) << bit(id, shift);
    }

    pub inline fn has(self: *const Filter, id: u16) bool {
        var hit: u64 = 1;
        inline for (self.masks, shifts) |mask, shift| hit &= mask >> bit(id, shift);
        return hit != 0;
    }

    pub inline fn overlaps(self: *const Filter, other: *const Filter) bool {
        var hit = true;
        inline for (self.masks, other.masks) |a, b| hit = hit and a & b != 0;
        return hit;
    }

    fn include(self: *Filter, first: u16, last: u16) void {
        inline for (&self.masks, shifts) |*mask, shift| {
            const from = @as(u64, 1) << bit(first, shift);
            const to = @as(u64, 1) << bit(last, shift);
            // A run of bits that wraps past the top continues from the bottom.
            const run = to +% (to -% from) -% @intFromBool(to < from);
            const wide = (last >> shift) - (first >> shift) >= 63;
            mask.* |= if (wide) std.math.maxInt(u64) else run;
        }
    }

    fn join(self: *Filter, other: Filter) void {
        for (&self.masks, other.masks) |*mask, more| mask.* |= more;
    }
};

/// A feature to apply. GSUB runs lookups in stage order, and within a stage in
/// LookupList order. GPOS has a single stage.
// ast-grep-ignore: public-struct-field-default -- options bag: feature request
pub const Feature = struct {
    tag: Tag,
    stage: u8 = 0,
    /// Apply only to glyphs that carry one of these bits. Zero means all.
    mask: u16 = 0,
    /// Which alternate to choose, from one.
    value: u8 = 1,
    /// Whether rules look past joiners between the glyphs they replace, and
    /// past the end of a syllable. GPOS ignores syllables.
    past: Past = .{},

    pub const Past = packed struct(u8) {
        nonjoiner: bool = true,
        joiner: bool = true,
        syllable: bool = true,
        reserved: u5 = 0,
    };
    /// Choose an alternate at random.
    pub const random = 255;
};

/// Which of a font's rule sets to use. Without one for the script or for any of
/// the languages, take the font's defaults.
// ast-grep-ignore: public-struct-field-default -- options bag: locale request
pub const Locale = struct {
    /// Best first. Some scripts have a newer tag for fonts that expect another
    /// order of glyphs.
    scripts: []const Tag,
    /// Best first.
    languages: []const Tag = &.{},
};

/// The rules that a locale and a list of features select, in execution order.
/// Borrows the table. Reuse it for any run of the same font instance.
pub const Plan = struct {
    list: []const u8,
    count: u16,
    entries: []const Entry,
    subtables: []const Prepared,
    /// Bit i is set when the language system offers feature i of the request.
    offered: std.bit_set.Integer(128),

    pub const empty: Plan = .{
        .list = &.{},
        .count = 0,
        .entries = &.{},
        .subtables = &.{},
        .offered = .empty,
    };

    pub const Entry = struct {
        filter: Filter,
        first: u32,
        count: u16,
        index: u16,
        flags: u16,
        set: u16,
        kind: u16,
        stage: u8,
        mask: u16,
        value: u8,
        past: Feature.Past,
    };

    pub const Prepared = struct {
        filter: Filter,
        /// Relative to the lookup list. Zero marks a damaged subtable, which
        /// fails any run that reaches it.
        offset: u32,
        kind: u16,

        /// A damaged subtable, which matches every glyph and fails on use.
        pub const empty: Prepared = .{ .filter = Filter.full, .offset = 0, .kind = 0 };
    };

    /// Free with deinit. Take at most 128 features.
    pub fn init(
        gpa: mem.Allocator,
        // ziglint-ignore: Z023 -- gpa first is the published parameter order
        comptime stage: Stage,
        table: Table,
        locale: Locale,
        features: []const Feature,
    ) (Error || mem.Allocator.Error)!Plan {
        const system = try System.init(table, locale) orelse return .empty;
        var self: Plan = .empty;
        self.list = system.list;
        self.count = try read(u16, system.list, 0);
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(gpa);
        try self.select(gpa, &system, features, &entries);
        if (stage == .gpos) for (entries.items) |*entry| {
            entry.stage = 0;
            entry.past.syllable = true;
        };
        merge(&entries);
        // Shared offsets must not multiply this pass beyond a real font's needs.
        var records: usize = 262144;
        var subtables: std.ArrayList(Prepared) = .empty;
        defer subtables.deinit(gpa);
        for (entries.items) |*entry| {
            const found = try self.lookup(entry.index);
            if (subtables.items.len + found.count > subtable_limit) return error.LayoutTooComplex;
            entry.first = @intCast(subtables.items.len);
            entry.count = @intCast(found.count);
            entry.flags = found.flags;
            entry.set = found.set;
            entry.kind = found.kind;
            for (try subtables.addManyAsSlice(gpa, found.count), 0..) |*prepared, i| {
                prepared.* = self.prepare(stage, &found, i, &records);
                // Extensions can't mix kinds, since some kinds run backward.
                if (i == 0)
                    entry.kind = prepared.kind
                else if (prepared.kind != entry.kind) prepared.* = .empty;
                entry.filter.join(prepared.filter);
            }
        }
        self.entries = try entries.toOwnedSlice(gpa);
        errdefer gpa.free(self.entries);
        self.subtables = try subtables.toOwnedSlice(gpa);
        return self;
    }

    pub fn deinit(self: *Plan, gpa: mem.Allocator) void {
        gpa.free(self.entries);
        gpa.free(self.subtables);
        self.* = undefined;
    }

    /// The lookups of the stages from first to last.
    pub fn stages(self: *const Plan, first: u8, last: u8) []const Entry {
        const after = struct {
            fn compare(stage: u8, entry: Entry) std.math.Order {
                return std.math.order(stage, entry.stage);
            }
        }.compare;
        const start = std.sort.lowerBound(Entry, self.entries, first, after);
        return self.entries[start..std.sort.upperBound(Entry, self.entries, last, after)];
    }

    fn select(
        self: *Plan,
        gpa: mem.Allocator,
        system: *const System,
        features: []const Feature,
        entries: *std.ArrayList(Entry),
    ) (Error || mem.Allocator.Error)!void {
        if (self.count > lookup_limit or system.count > 1024 or features.len > 128)
            return error.LayoutTooComplex;
        // Shared offsets and duplicate indices can otherwise multiply parsing work.
        var remaining: usize = 16384;
        var substitutions: usize = 65536;
        var required: Feature = .{ .tag = undefined };
        for (0..system.count) |i| {
            const index = try system.feature(i);
            const tag = try system.tag(index);
            for (features, 0..) |feature, j| {
                if (!mem.eql(u8, &feature.tag, &tag) or self.offered.isSet(j)) continue;
                self.offered.set(j);
                const bytes = try system.table.feature(system.records, index, &substitutions);
                try self.append(gpa, bytes, feature, entries, &remaining);
            }
        }
        if (system.required) |index| {
            // It runs with the feature of the same name, or before everything.
            const tag = try system.tag(index);
            for (features) |feature| if (mem.eql(u8, &feature.tag, &tag)) {
                required.stage = feature.stage;
            };
            const bytes = try system.table.feature(system.records, index, &substitutions);
            try self.append(gpa, bytes, required, entries, &remaining);
        }
    }

    // A lookup runs once per stage, for every feature that asked for it.
    fn merge(entries: *std.ArrayList(Entry)) void {
        mem.sort(Entry, entries.items, {}, before);
        var end: usize = 0;
        for (entries.items) |entry| {
            if (end > 0) {
                const last = &entries.items[end - 1];
                if (last.index == entry.index and last.stage == entry.stage) {
                    const both = last.mask != 0 and entry.mask != 0;
                    last.mask = if (both) last.mask | entry.mask else 0;
                    last.value = @max(last.value, entry.value);
                    last.past.nonjoiner = last.past.nonjoiner and entry.past.nonjoiner;
                    last.past.joiner = last.past.joiner and entry.past.joiner;
                    last.past.syllable = last.past.syllable and entry.past.syllable;
                    continue;
                }
            }
            entries.items[end] = entry;
            end += 1;
        }
        entries.shrinkRetainingCapacity(end);
    }

    fn before(_: void, a: Entry, b: Entry) bool {
        return if (a.stage != b.stage) a.stage < b.stage else a.index < b.index;
    }

    fn append(
        self: *const Plan,
        gpa: mem.Allocator,
        bytes: []const u8,
        feature: Feature,
        entries: *std.ArrayList(Entry),
        remaining: *usize,
    ) (Error || mem.Allocator.Error)!void {
        const count: usize = try read(u16, bytes, 2);
        if (count > remaining.*) return error.LayoutTooComplex;
        remaining.* -= count;
        for (0..count) |i| {
            const index = try read(u16, bytes, 4 + 2 * i);
            if (index >= self.count) return error.InvalidFont;
            try entries.append(gpa, .{
                .filter = .empty,
                .first = 0,
                .count = 0,
                .index = index,
                .flags = 0,
                .set = 0,
                .kind = 0,
                .stage = feature.stage,
                .mask = feature.mask,
                .value = feature.value,
                .past = feature.past,
            });
        }
    }

    fn prepare(
        self: *const Plan,
        comptime stage: Stage,
        found: *const Lookup,
        i: usize,
        records: *usize,
    ) Prepared {
        const subtable = found.subtable(stage, i) catch return .empty;
        var result: Prepared = .{
            .filter = Filter.full,
            .offset = @intCast(@intFromPtr(subtable.bytes.ptr) - @intFromPtr(self.list.ptr)),
            .kind = subtable.kind,
        };
        var filter: Filter = .empty;
        const field = firstCoverage(stage, subtable) catch return result;
        includeCoverage(
            &filter,
            child(subtable.bytes, field) catch return result,
            records,
        ) catch return result;
        result.filter = filter;
        return result;
    }

    // The field that holds the coverage of the first glyph a rule replaces.
    fn firstCoverage(comptime stage: Stage, subtable: Lookup.Subtable) Error!usize {
        const context = if (stage == .gsub) 5 else 7;
        if (try read(u16, subtable.bytes, 0) != 3) return 2;
        if (subtable.kind == context) return 6;
        if (subtable.kind == context + 1) return 6 + 2 * @as(
            usize,
            try read(u16, subtable.bytes, 2),
        );
        return error.UnsupportedLayout;
    }

    fn includeCoverage(filter: *Filter, bytes: []const u8, remaining: *usize) Error!void {
        const stride: usize = switch (try read(u16, bytes, 0)) {
            1 => 2,
            2 => 6,
            else => return error.UnsupportedLayout,
        };
        const count: usize = try read(u16, bytes, 2);
        if (count > remaining.*) return error.LayoutTooComplex;
        remaining.* -= count;
        if (4 + stride * count > bytes.len) return error.InvalidFont;
        for (0..count) |i| {
            const offset = 4 + stride * i;
            const first = try read(u16, bytes, offset);
            const last = if (stride == 2) first else try read(u16, bytes, offset + 2);
            if (last < first) return error.InvalidFont;
            filter.include(first, last);
        }
    }

    pub fn lookup(self: *const Plan, i: usize) Error!Lookup {
        if (i >= self.count) return error.InvalidFont;
        const bytes = try child(self.list, 2 + 2 * i);
        const count: usize = try read(u16, bytes, 4);
        if (6 + 2 * count > bytes.len) return error.InvalidFont;
        const flags = try read(u16, bytes, 2);
        return .{
            .bytes = bytes,
            .kind = try read(u16, bytes, 0),
            .flags = flags,
            .set = if (flags & 16 != 0) try read(u16, bytes, 6 + 2 * count) else 0,
            .count = count,
        };
    }
};

/// A GSUB or GPOS table at one variable font instance. Borrows both slices.
pub const Table = struct {
    bytes: []const u8,
    /// The FeatureTableSubstitution this instance selects, if any.
    substitution: ?[]const u8 = null,

    /// Take normalized coordinates in axis order. Missing ones are zero, so
    /// an empty slice selects the default instance.
    pub fn init(bytes: []const u8, coordinates: []const i16) Error!Table {
        const none: Table = .{ .bytes = bytes };
        if (try read(u32, bytes, 0) != 0x00010001) return none;
        const table = try wideChild(bytes, 10) orelse return none;
        if (try read(u16, table, 0) != 1) return error.UnsupportedLayout;
        const count = try read(u32, table, 4);
        // Shared offsets can otherwise multiply the conditions to check.
        var remaining: usize = 65536;
        for (0..count) |i| {
            const record = 8 + 8 * i;
            // The first match wins, even if it substitutes nothing.
            if (!try matches(try wideChild(table, record), coordinates, &remaining)) continue;
            return .{ .bytes = bytes, .substitution = try wideChild(table, record + 4) };
        }
        return none;
    }

    // Offset32 relative to the start of the parent. Null means absent.
    fn wideChild(bytes: []const u8, field: usize) Error!?[]const u8 {
        const offset = try read(u32, bytes, field);
        if (offset == 0) return null;
        if (offset >= bytes.len) return error.InvalidFont;
        return bytes[offset..];
    }

    fn matches(set: ?[]const u8, coordinates: []const i16, remaining: *usize) Error!bool {
        if (remaining.* == 0) return error.LayoutTooComplex;
        remaining.* -= 1;
        const bytes = set orelse return true;
        for (0..try read(u16, bytes, 0)) |i| {
            if (remaining.* == 0) return error.LayoutTooComplex;
            remaining.* -= 1;
            const condition = try wideChild(bytes, 2 + 4 * i) orelse return false;
            // A set with an unknown condition never matches.
            if (try read(u16, condition, 0) != 1) return false;
            const axis = try read(u16, condition, 2);
            const value = if (axis < coordinates.len) coordinates[axis] else 0;
            if (value < try read(
                i16,
                condition,
                4,
            ) or value > try read(i16, condition, 6)) return false;
        }
        return true;
    }

    // A substitution replaces the whole feature, including its lookup list.
    fn feature(self: Table, records: []const u8, index: usize, remaining: *usize) Error![]const u8 {
        if (self.substitution) |bytes| {
            if (try read(u16, bytes, 0) != 1) return error.UnsupportedLayout;
            for (0..try read(u16, bytes, 4)) |i| {
                if (remaining.* == 0) return error.LayoutTooComplex;
                remaining.* -= 1;
                const record = 6 + 6 * i;
                if (try read(u16, bytes, record) != index) continue;
                return try wideChild(bytes, record + 2) orelse error.InvalidFont;
            }
        }
        return child(records, 6 + 6 * index);
    }
};

/// The features that a font offers for one script and language.
const System = struct {
    table: Table,
    records: []const u8,
    list: []const u8,
    bytes: []const u8,
    count: usize,
    record_count: u16,
    required: ?u16,

    fn init(table: Table, locale: Locale) Error!?System {
        const bytes = table.bytes;
        switch (try read(u32, bytes, 0)) {
            0x00010000, 0x00010001 => {},
            else => return error.UnsupportedLayout,
        }
        // Subsetters leave a null list when a font keeps no rules of this kind.
        for ([_]usize{ 4, 6, 8 }) |field| if (try read(u16, bytes, field) == 0) return null;
        const scripts = try child(bytes, 4);
        const script = try findScript(scripts, locale.scripts) orelse return null;
        const language = try languageSystem(
            try child(scripts, script + 4),
            locale,
        ) orelse return null;
        if (try read(u16, language, 0) != 0) return error.UnsupportedLayout;
        const records = try child(bytes, 6);
        const required = try read(u16, language, 2);
        const record_count = try read(u16, records, 0);
        return .{
            .table = table,
            .records = records,
            .list = try child(bytes, 8),
            .bytes = language,
            .count = try read(u16, language, 4),
            .record_count = record_count,
            // 0xffff stands for none. GNU Unifont has zero there and no features.
            .required = if (required < record_count) required else null,
        };
    }

    fn feature(self: *const System, i: usize) Error!u16 {
        return read(u16, self.bytes, 6 + 2 * i);
    }

    fn tag(self: *const System, index: usize) Error!Tag {
        if (index >= self.record_count) return error.InvalidFont;
        return @bitCast(mem.nativeToBig(u32, try read(u32, self.records, 2 + 6 * index)));
    }
};

/// Whether a locale can use a feature, even one without any rules.
pub fn offers(table: Table, locale: Locale, tag: Tag) Error!bool {
    const system = try System.init(table, locale) orelse return false;
    for (0..system.count) |i| {
        if (mem.eql(u8, &try system.tag(try system.feature(i)), &tag)) return true;
    }
    return false;
}

/// The script whose rules a font would use for one with these tags. It can
/// fall back to another one. Null when the font has neither.
pub fn chooseScript(table: Table, wanted: []const Tag) Error!?Tag {
    if (try read(u16, table.bytes, 4) == 0) return null;
    const scripts = try child(table.bytes, 4);
    const field = try findScript(scripts, wanted) orelse return null;
    return scripts[field..][0..4].*;
}

// The field of the best script record, falling back to the font's defaults.
fn findScript(scripts: []const u8, wanted: []const Tag) Error!?usize {
    const defaults = [_]Tag{ "DFLT".*, "dflt".*, "latn".* };
    var best: ?usize = null;
    var rank = wanted.len + defaults.len;
    for (0..try read(u16, scripts, 0)) |i| {
        const tag = try read(u32, scripts, 2 + 6 * i);
        for (0..rank) |j| {
            const candidate = if (j < wanted.len) wanted[j] else defaults[j - wanted.len];
            if (tag != mem.readInt(u32, &candidate, .big)) continue;
            best = 2 + 6 * i;
            rank = j;
            break;
        }
        if (rank == 0) break;
    }
    return best;
}

fn languageSystem(table: []const u8, locale: Locale) Error!?[]const u8 {
    const system = system: {
        for (locale.languages) |language| if (try findLanguage(
            table,
            language,
        )) |found| break :system found;
        // Some fonts list their defaults by name.
        break :system try findLanguage(table, "dflt".*) orelse 0;
    };
    if (try read(u16, table, system) == 0) return null;
    const bytes = try child(table, system);
    return bytes;
}

// The field that holds a language's offset.
fn findLanguage(script: []const u8, language: Tag) Error!?usize {
    for (0..try read(u16, script, 2)) |i| {
        if (try read(u32, script, 4 + 6 * i) == mem.readInt(u32, &language, .big)) return 8 + 6 * i;
    }
    return null;
}

/// The parts of GDEF that decide which glyphs a lookup skips.
pub const Definitions = struct {
    classes: ?[]const u8 = null,
    attachments: ?[]const u8 = null,
    sets: ?[]const u8 = null,

    pub fn init(gdef: ?[]const u8) Error!Definitions {
        const bytes = gdef orelse return .{};
        const classes = try glyphClasses(bytes);
        return .{
            .classes = classes,
            .attachments = if (try read(u16, bytes, 10) != 0) try child(bytes, 10) else null,
            .sets = if (try read(u16, bytes, 2) >= 2 and try read(u16, bytes, 12) != 0) try child(
                bytes,
                12,
            ) else null,
        };
    }

    /// Coverage of one mark filtering set. Null when the font lacks it, which
    /// skips every mark.
    pub fn set(self: *const Definitions, index: usize) Error!?[]const u8 {
        const sets = self.sets orelse return null;
        if (try read(u16, sets, 0) != 1) return error.UnsupportedLayout;
        if (index >= try read(u16, sets, 2)) return null;
        const offset = try read(u32, sets, 4 + 4 * index);
        if (offset == 0) return null;
        if (offset >= sets.len) return error.InvalidFont;
        return sets[offset..];
    }
};

/// Null when the table defines no glyph classes.
pub fn glyphClasses(bytes: []const u8) Error!?[]const u8 {
    const header: usize = switch (try read(u32, bytes, 0)) {
        0x00010000 => 12,
        0x00010002 => 14,
        0x00010003 => 18,
        else => return error.UnsupportedLayout,
    };
    if (bytes.len < header) return error.InvalidFont;
    const offset = try read(u16, bytes, 4);
    if (offset == 0) return null;
    if (offset < header or offset >= bytes.len) return error.InvalidFont;
    return bytes[offset..];
}

pub fn glyphClass(bytes: []const u8, glyph: u16) Error!u16 {
    const format = try read(u16, bytes, 0);
    if (format == 1) {
        const start: usize = try read(u16, bytes, 2);
        const count: usize = try read(u16, bytes, 4);
        if (start + count > 65536 or bytes.len < 6 + count * 2) return error.InvalidFont;
        if (glyph < start or glyph >= start + count) return 0;
        return read(u16, bytes, 6 + (glyph - start) * 2);
    }
    if (format != 2) return error.UnsupportedLayout;
    var high: usize = try read(u16, bytes, 2);
    if (bytes.len < 4 + high * 6) return error.InvalidFont;
    var low: usize = 0;
    while (low < high) {
        const mid = (low + high - 1) / 2;
        const offset = 4 + mid * 6;
        const record = bytes[offset..][0..6];
        const start = mem.readInt(u16, record[0..2], .big);
        const end = mem.readInt(u16, record[2..4], .big);
        if (start > end) return error.InvalidFont;
        if (glyph < start) {
            high = mid;
        } else if (glyph > end) {
            low = mid + 1;
        } else {
            return mem.readInt(u16, record[4..6], .big);
        }
    }
    return 0;
}

/// Binary search the sorted glyphs (format 1) or disjoint ranges (format 2).
/// Probe like HarfBuzz, so that both pick the same one of two equal records.
/// Inline the dispatch and propagate errors here so callers that only need
/// membership can discard the index without copying an error union per glyph.
pub inline fn coverage(bytes: []const u8, glyph: u16) Error!?usize {
    return switch (try read(u16, bytes, 0)) {
        1 => try searchCoverage(2, bytes, glyph),
        2 => try searchCoverage(6, bytes, glyph),
        else => return error.UnsupportedLayout,
    };
}

// Validate the entire record array once, before probing fixed-width records.
fn searchCoverage(comptime stride: usize, bytes: []const u8, glyph: u16) Error!?usize {
    var lo: usize = 0;
    var hi: usize = try read(u16, bytes, 2);
    if (4 + stride * hi > bytes.len) return error.InvalidFont;
    while (lo < hi) {
        const mid = (lo + hi - 1) / 2;
        const field = 4 + stride * mid;
        const record = bytes[field..][0..stride];
        const first = mem.readInt(u16, record[0..2], .big);
        const last = if (stride == 2) first else mem.readInt(u16, record[2..4], .big);
        if (last < first) return error.InvalidFont;
        if (glyph < first) {
            hi = mid;
        } else if (glyph > last) {
            lo = mid + 1;
        } else {
            if (stride == 2) return mid;
            const start: usize = mem.readInt(u16, record[4..6], .big);
            if (start + (last - first) > 65535) return error.InvalidFont;
            return start + (glyph - first);
        }
    }
    return null;
}

/// Builds a small table for tests, with one script whose feature "test"
/// selects the given lookups.
pub fn testTable(comptime selected: []const u16, comptime list: []const TestLookup) []const u8 {
    comptime {
        @setEvalBranchQuota(100000);
        const header = 30 + 2 * (6 + selected.len);
        const system = [_]u16{ 1, 0, 10, 30, header, 1, 0x6c61, 0x746e, 8, 4, 0, 0, 0xffff, 1, 0 };
        var words: []const u16 = &system;
        words = words ++ [_]u16{ 1, 0x7465, 0x7374, 8, 0, selected.len } ++ selected;
        var offsets: []const u16 = &.{list.len};
        var bodies: []const u16 = &.{};
        for (list) |item| {
            offsets = offsets ++ [_]u16{2 + 2 * list.len + 2 * bodies.len};
            const extra = if (item.set == null) 0 else 1;
            var subtables: []const u16 = &.{};
            bodies = bodies ++ [_]u16{ item.kind, item.flags, item.subtables.len };
            for (item.subtables) |subtable| {
                const offset = 6 + 2 * (item.subtables.len + extra) + 2 * subtables.len;
                bodies = bodies ++ [_]u16{offset};
                subtables = subtables ++ subtable;
            }
            if (item.set) |set| bodies = bodies ++ [_]u16{set};
            bodies = bodies ++ subtables;
        }
        return testWords(words ++ offsets ++ bodies);
    }
}

// ast-grep-ignore: public-struct-field-default -- options bag: lookup spec for tests
pub const TestLookup = struct {
    kind: u16,
    flags: u16 = 0,
    set: ?u16 = null,
    subtables: []const []const u16,
};

pub fn testWords(comptime words: []const u16) []const u8 {
    comptime {
        var bytes: [words.len * 2]u8 = undefined;
        for (words, 0..) |word, i| mem.writeInt(u16, bytes[2 * i ..][0..2], word, .big);
        const result = bytes;
        return &result;
    }
}

test "lookups reject truncated offset arrays" {
    const end = 10 + 512 * 2;
    var bytes: [end + 2]u8 = @splat(0);
    @memcpy(bytes[0..8], "\x00\x01\x00\x04\x00\x06\x00\x00");
    var it: Plan = .empty;
    it.list = &bytes;
    it.count = 1;
    mem.writeInt(u16, bytes[8..10], 512, .big);
    mem.writeInt(u16, bytes[end - 2 .. end], end - 4, .big);
    const lookup = try it.lookup(0);
    try testing.expectEqual(2, (try lookup.subtable(.gsub, 511)).bytes.len);
    it.list = bytes[0 .. end - 1];
    try testing.expectError(error.InvalidFont, it.lookup(0));
}

test "coverage maps endpoints and holes in both formats" {
    const ids = "\x00\x01\x00\x03\x00\x02\x00\x03\xff\xff";
    const ranges = "\x00\x02\x00\x02\x00\x02\x00\x03\x00\x00\xff\xff\xff\xff\x00\x02";
    for ([_][]const u8{ ids, ranges }) |bytes| {
        try testing.expectEqual(null, try coverage(bytes, 1));
        try testing.expectEqual(0, try coverage(bytes, 2));
        try testing.expectEqual(1, try coverage(bytes, 3));
        try testing.expectEqual(null, try coverage(bytes, 4));
        try testing.expectEqual(2, try coverage(bytes, 65535));
        try testing.expectError(error.InvalidFont, coverage(bytes[0 .. bytes.len - 1], 2));
    }
}

test "a filter keeps every glyph of its ranges and drops distant ones" {
    const ranges = [_][3]u16{
        .{ 5, 5, 6 },
        .{ 60, 70, 71 },
        .{ 100, 163, 200 },
        .{ 100, 900, 5000 },
        .{ 4090, 4100, 4120 },
    };
    for (ranges) |range| {
        var filter: Filter = .empty;
        filter.include(range[0], range[1]);
        for (range[0]..@as(usize, range[1]) + 1) |id| {
            try testing.expect(filter.has(@intCast(id)));
            var one: Filter = .empty;
            one.add(@intCast(id));
            try testing.expect(filter.overlaps(&one));
        }
        try testing.expect(!filter.has(range[2]));
    }
    var all: Filter = .empty;
    all.include(0, 65535);
    for ([_]u16{ 0, 63, 64, 65535 }) |id| try testing.expect(all.has(id));
}
