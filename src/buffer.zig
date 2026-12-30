//! The run of glyphs that layout rules rewrite in place.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const Filter = @import("layout.zig").Filter;
const syllable = @import("syllable.zig");

pub const Glyph = struct {
    /// Byte offset of the first character the glyph stands for.
    cluster: u32,
    id: u16,
    props: Props,
    /// Mark attachment class from GDEF.
    attachment: u8,
    /// Features that apply to this glyph alone. See layout.Feature.
    mask: u16,
    kind: Kind,
    /// Glyphs that came from the same ligature share this number.
    ligature: u8,
    /// For a ligature, how many letters it holds. For a mark on one, the
    /// letter it belongs to, from one. For an expansion, the part, from zero.
    component: u8,
    /// The syllable it belongs to, in the scripts that order glyphs by syllable.
    /// They use the next two and `props.word` as well.
    syllable: syllable.Syllable,
    category: syllable.Category,
    place: syllable.Place,

    pub fn init(cluster: u32, id: u16) Glyph {
        return .{
            .cluster = cluster,
            .id = id,
            .props = .{},
            .attachment = 0,
            .mask = 0,
            .kind = .visible,
            .ligature = 0,
            .component = 0,
            .syllable = .none,
            .category = .other,
            .place = .end,
        };
    }

    /// The glyph classes sit at the bits of the lookup flags that skip them.
    pub const Props = packed struct(u8) {
        /// A rule made this glyph since the flag was last cleared.
        substituted: bool = false,
        base: bool = false,
        ligature: bool = false,
        mark: bool = false,
        /// A rule formed this ligature. The font's class alone doesn't count.
        ligated: bool = false,
        /// A rule expanded one glyph into several, including this one.
        multiplied: bool = false,
        /// The component field counts the letters of a ligature.
        counts: bool = false,
        /// Part of a word, rather than a space or a sign.
        word: bool = false,
    };

    /// How rules treat a character that HarfBuzz hides. A rule can name one.
    /// Otherwise it looks past the character or stops there. Substitution
    /// makes the glyph visible again. The Shaper adds kinds above `visible`.
    pub const Kind = enum(u8) {
        /// Every rule can look past this one.
        skipped,
        nonjoiner,
        joiner,
        /// Substitution stops here.
        barrier,
        visible,
        _,

        /// How rules treat a character that HarfBuzz hides. Null for the others.
        pub fn of(scalar: u21) ?Kind {
            return switch (scalar) {
                0x200c => .nonjoiner,
                0x200d => .joiner,
                // Tags, and the variation selectors of Mongolian.
                0x180b...0x180d, 0x180f, 0xe0020...0xe007f => .barrier,
                0xad, 0x34f, 0x61c, 0x17b4, 0x17b5, 0x180e, 0x200b, 0x200e, 0x200f => .skipped,
                0x202a...0x202e, 0x2060...0x206f => .skipped,
                0xfe00...0xfe0f, 0xfeff, 0xfff0...0xfff8, 0x1d173...0x1d17a => .skipped,
                0xe0000...0xe001f, 0xe0080...0xe0fff => .skipped,
                else => null,
            };
        }

        pub fn hidden(self: Kind) bool {
            return @backingInt(self) < @backingInt(Kind.visible);
        }
    };

    /// A mark's place on a ligature, or zero.
    pub fn owner(self: *const Glyph) u8 {
        return if (self.props.counts) 0 else self.component;
    }

    pub fn letters(self: *const Glyph) u8 {
        return if (self.props.ligature and self.props.counts) self.component else 1;
    }

    /// Whether a rule expanded a glyph and this isn't its first part.
    pub fn laterPart(self: *const Glyph) bool {
        return self.props.multiplied and self.owner() != 0;
    }

    /// How many letters this adds to a ligature. The parts of an expansion
    /// count as one letter, because a mark can sit only on the first.
    pub fn lettersAdded(self: *const Glyph) u8 {
        return if (self.laterPart()) 0 else self.letters();
    }
};

/// A gap buffer. Rules read ahead in [index, len) and find what they already
/// passed in [0, out). Growth opens a gap between the two at most once per
/// lookup, so rules that expand every glyph still take linear time.
pub const Buffer = struct {
    items: []Glyph,
    len: usize,
    index: usize,
    out: usize,
    /// Covers every glyph in the run, and possibly some that rules replaced.
    seen: Filter,
    /// Every feature bit that some glyph carries.
    masks: u16,
    ligatures: u8,

    pub fn init(items: []Glyph, len: usize) Buffer {
        assert(len <= items.len);
        var self: Buffer = .{
            .items = items,
            .len = len,
            .index = 0,
            .out = 0,
            .seen = .empty,
            .masks = 0,
            .ligatures = 0,
        };
        self.survey();
        return self;
    }

    /// Bring `seen` and `masks` up to date after editing glyphs between passes.
    pub fn survey(self: *Buffer) void {
        self.masks = 0;
        for (self.items[0..self.len]) |*glyph| {
            self.seen.add(glyph.id);
            self.masks |= glyph.mask;
        }
    }

    /// The glyphs between passes.
    pub fn slice(self: *const Buffer) []Glyph {
        assert(self.index == 0);
        assert(self.out == 0);
        return self.items[0..self.len];
    }

    pub inline fn current(self: *Buffer) *Glyph {
        return &self.items[self.index];
    }

    /// How many glyphs the run would hold if the pass ended here.
    pub fn total(self: *const Buffer) usize {
        return self.out + self.len - self.index;
    }

    /// Keep the current glyph and move past it.
    pub inline fn step(self: *Buffer) void {
        if (self.out != self.index) self.items[self.out] = self.items[self.index];
        self.out += 1;
        self.index += 1;
    }

    /// Keep glyphs up to the next one that the filter may cover.
    pub inline fn seek(self: *Buffer, filter: *const Filter) void {
        const from = self.index;
        // Copy the filter so that it can stay in registers.
        const wanted = filter.*;
        const rest = self.items[from..self.len];
        const count = for (rest, 0..) |*glyph, i| {
            if (wanted.has(glyph.id)) break i;
        } else rest.len;
        if (self.out != from) @memmove(self.items[self.out..][0..count], rest[0..count]);
        self.out += count;
        self.index += count;
    }

    /// Insert a copy of a glyph before the current one.
    pub fn insert(self: *Buffer, glyph: Glyph) error{NoRoom}!void {
        if (self.out == self.index) {
            const gap = self.items.len - self.len;
            if (gap == 0) return error.NoRoom;
            @memmove(
                self.items[self.index + gap ..][0 .. self.len - self.index],
                self.items[self.index..self.len],
            );
            self.index += gap;
            self.len += gap;
        }
        self.items[self.out] = glyph;
        self.out += 1;
    }

    /// Continue from a position counted from the start of the output.
    pub fn moveTo(self: *Buffer, position: usize) void {
        assert(position <= self.total());
        if (position >= self.out) {
            const count = position - self.out;
            if (self.out != self.index) {
                @memmove(self.items[self.out..][0..count], self.items[self.index..][0..count]);
            }
            self.out += count;
            self.index += count;
        } else {
            const count = self.out - position;
            if (self.out != self.index) {
                @memmove(
                    self.items[self.index - count ..][0..count],
                    self.items[position..self.out],
                );
            }
            self.out -= count;
            self.index -= count;
        }
    }

    /// End a pass that read the whole run, and return to its start.
    pub fn finish(self: *Buffer) void {
        assert(self.index == self.len);
        self.len = self.out;
        self.index = 0;
        self.out = 0;
    }

    /// Give glyphs in [start, end), and any that share a cluster with the
    /// first or last, the earliest cluster among them.
    pub fn merge(self: *Buffer, first: usize, last: usize) void {
        assert(first >= self.index);
        if (last - first < 2) return;
        const items = self.items;
        var cluster = items[first].cluster;
        for (items[first + 1 .. last]) |glyph| cluster = @min(cluster, glyph.cluster);
        var start = first;
        var end = last;
        if (cluster != items[last - 1].cluster) {
            while (end < self.len and items[end].cluster == items[last - 1].cluster) end += 1;
        }
        if (cluster != items[first].cluster) {
            const old = items[first].cluster;
            while (start > self.index and items[start - 1].cluster == old) start -= 1;
            if (start == self.index) {
                var i = self.out;
                while (i > 0 and items[i - 1].cluster == old) : (i -= 1)
                    items[i - 1].cluster = cluster;
            }
        }
        for (items[start..end]) |*glyph| glyph.cluster = cluster;
    }

    /// Drop the current glyph. A neighbor takes over its cluster.
    pub fn delete(self: *Buffer) void {
        const items = self.items;
        const cluster = items[self.index].cluster;
        const next = self.index + 1;
        const shared = next < self.len and items[next].cluster == cluster or
            self.out > 0 and items[self.out - 1].cluster == cluster;
        if (!shared) {
            if (self.out > 0) {
                const old = items[self.out - 1].cluster;
                var i = self.out;
                if (cluster < old) while (i > 0 and items[i - 1].cluster == old) : (i -= 1) {
                    items[i - 1].cluster = cluster;
                };
            } else if (next < self.len) self.merge(self.index, next + 1);
        }
        self.index = next;
    }

    /// Zero stays reserved for glyphs outside any ligature.
    pub fn nextLigature(self: *Buffer) u8 {
        self.ligatures +%= 1;
        if (self.ligatures == 0) self.ligatures = 1;
        return self.ligatures;
    }
};

test "a gap buffer edits, moves back and grows like two separate lists" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..500) |_| {
        var storage: [64]Glyph = undefined;
        const count = random.intRangeAtMost(usize, 0, 12);
        // Keep the expected output and the input left to read in two lists.
        var before: [64]u16 = undefined;
        var after: [64]u16 = undefined;
        var done: usize = 0;
        var left: usize = count;
        for (storage[0..count], 0..) |*glyph, i| {
            glyph.* = Glyph.init(@intCast(i), random.int(u16));
            after[count - 1 - i] = glyph.id; // Reversed, so the next glyph is last.
        }
        var buffer: Buffer = .init(&storage, count);
        for (0..30) |_| {
            switch (random.uintLessThan(u8, 4)) {
                0 => if (left > 0) {
                    buffer.step();
                    before[done] = after[left - 1];
                    done += 1;
                    left -= 1;
                },
                1 => {
                    const id = random.int(u16);
                    const result = buffer.insert(Glyph.init(0, id));
                    if (done + left == storage.len) {
                        try testing.expectError(error.NoRoom, result);
                    } else {
                        try result;
                        before[done] = id;
                        done += 1;
                    }
                },
                2 => if (left > 0) {
                    buffer.delete();
                    left -= 1;
                },
                else => {
                    const target = random.uintAtMost(usize, done + left);
                    buffer.moveTo(target);
                    while (done > target) {
                        done -= 1;
                        after[left] = before[done];
                        left += 1;
                    }
                    while (done < target) {
                        left -= 1;
                        before[done] = after[left];
                        done += 1;
                    }
                },
            }
            try testing.expectEqual(done, buffer.out);
            try testing.expectEqual(done + left, buffer.total());
            for (before[0..done], buffer.items[0..buffer.out]) |id, glyph|
                try testing.expectEqual(id, glyph.id);
            for (0..left) |i| try testing.expectEqual(
                after[left - 1 - i],
                buffer.items[buffer.index + i].id,
            );
        }
    }
}

test "merging and deleting clusters keeps them in order" {
    var items: [6]Glyph = undefined;
    for (&items, [_]u32{ 0, 0, 3, 5, 5, 7 }) |*glyph, cluster|
        glyph.* = Glyph.init(cluster, 1);
    var buffer: Buffer = .init(&items, items.len);
    buffer.step();
    buffer.merge(1, 4); // The last glyph brings the rest of its cluster along.
    for (items, [_]u32{ 0, 0, 0, 0, 0, 7 }) |glyph, cluster|
        try testing.expectEqual(cluster, glyph.cluster);
    buffer.moveTo(5);
    buffer.delete(); // Later than the output, so nothing changes.
    try testing.expectEqual(0, items[4].cluster);
    buffer = .init(items[4..], 2);
    buffer.delete();
    try testing.expectEqual(0, items[5].cluster);
}
