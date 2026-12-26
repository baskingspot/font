//! Unicode 18 canonical ordering and composition for a letter with its marks,
//! in the order that HarfBuzz gives them and fonts expect. Covers the scripts
//! in property().

const std = @import("std");
const testing = std.testing;

const normalize = @import("text").normalize;
const unicode = @import("text").unicode;

const Kind = @import("buffer.zig").Glyph.Kind;

/// What a cluster can do with a character.
const Property = union(enum) {
    unsupported,
    starter,
    /// A combining class as HarfBuzz orders it, or null for a mark that stays
    /// in place.
    mark: ?u8,
};

fn property(scalar: u21) Property {
    const category = unicode.category(scalar);
    const block = isListed(scalar);
    // A letter takes marks, and a mark of class zero selects a variant or hides,
    // which the shaper maps itself.
    const strict = !block and switch (unicode.script(scalar)) {
        // Their marked letters need no reordering beyond canonical order.
        .Latin, .Greek, .Cyrillic, .Hiragana, .Katakana, .Inherited => true,
        // The other plain scripts of script.zig that have marks. None compose.
        .Bamum, .Bassa_Vah, .Coptic, .Egyptian_Hieroglyphs, .Ethiopic, .Glagolitic => false,
        .Mende_Kikakui, .Nyiakeng_Puachue_Hmong, .Old_Permic, .Pahawh_Hmong, .Samaritan => false,
        .SignWriting, .Thaana, .Tifinagh => false,
        else => return .unsupported,
    };
    switch (category) {
        .Lu, .Ll, .Lt, .Lm, .Lo => return .starter,
        .Mn, .Me => {},
        .Mc, .Cn => return .unsupported,
        else => return if (strict) .unsupported else .starter,
    }
    const class = normalize.combiningClass(scalar);
    if (class != 0) return .{ .mark = fontClass(class) };
    // Enclosing marks and the grapheme joiner keep their place.
    return if (strict and category != .Me and scalar != 0x34f) .unsupported else .{ .mark = null };
}

// Hebrew, Arabic with Syriac, Thai and Lao. Order holds their other rules.
fn isListed(scalar: u21) bool {
    return switch (scalar) {
        0x590...0x77f, 0x860...0x8ff, 0xe00...0xeff => true,
        0xfb1d...0xfdff, 0xfe70...0xfeff, 0x10ec0...0x10eff => true,
        else => false,
    };
}

// HarfBuzz orders vowels and other points as fonts expect them.
fn fontClass(class: u8) u8 {
    return switch (class) {
        10 => 22,
        11 => 15,
        12 => 16,
        13 => 17,
        14 => 23,
        15 => 18,
        16 => 19,
        17 => 20,
        18 => 21,
        19 => 14,
        20 => 24,
        21 => 12,
        22 => 25,
        23 => 13,
        24 => 10,
        25 => 11,
        27 => 28,
        28 => 29,
        29 => 30,
        30 => 31,
        31 => 32,
        32 => 33,
        33 => 27,
        103 => 3,
        else => class,
    };
}

fn compose(base: u21, mark: u21) ?u21 {
    const composite = normalize.composePair(base, mark) orelse return null;
    // Symbols, such as a crossed out equals sign, stay in parts.
    return if (property(composite) == .starter) composite else null;
}

/// Whether HarfBuzz can spell this letter as another one with a mark.
pub fn decomposes(scalar: u21) bool {
    return pairOf(scalar) != null;
}

/// The character that this one only repeats, such as omega for the ohm sign.
pub fn original(scalar: u21) ?u21 {
    const first, const second = canonical(scalar) orelse return null;
    return if (second == 0) first else null;
}

fn pairOf(scalar: u21) ?[2]u21 {
    const pair = canonical(scalar) orelse return null;
    return if (pair[1] == 0 or property(scalar) != .unsupported) pair else null;
}

// One step of canonical decomposition, also for the characters that
// composition never makes. The second part is zero if there is only one.
fn canonical(scalar: u21) ?[2]u21 {
    if (!normalize.isCompositionExcluded(scalar)) return normalize.decomposePair(scalar);
    var storage: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    const parts = normalize.normalize(fixed.allocator(), .nfc, &.{scalar}) catch unreachable;
    return switch (parts.len) {
        1 => .{ parts[0], 0 },
        2 => parts[0..2].*,
        // The first two make a character that composition never makes either.
        else => .{ switch (parts[0]) {
            0x5e9 => 0xfb49,
            0x1d158 => 0x1d15f,
            0x1d1b9 => 0x1d1bb,
            0x1d1ba => 0x1d1bc,
            else => unreachable,
        }, parts[2] },
    };
}

// Splits off marks as far as the font has them. Returns the letter or mark that
// is left, or null if the font can't spell the first one in parts.
fn decompose(
    font: anytype,
    scalar: u21,
    comptime whole: bool,
    marks: *[4]Part,
    count: *usize,
) !?u21 {
    const base, const mark = pairOf(scalar) orelse return null;
    if (mark != 0 and try font.glyphIndex(mark) == 0) return null;
    const present = try font.glyphIndex(base) != 0;
    const inner = if (whole or !present) try decompose(font, base, whole, marks, count) else null;
    if (inner == null and !present) return null;
    if (mark == 0) return inner orelse base;
    // No letter in the table has more than three marks.
    marks[count.*] = .{ .scalar = mark, .class = property(mark).mark orelse 0, .id = undefined };
    count.* += 1;
    return inner orelse base;
}

/// Rules that a script adds to canonical order. Canonical takes one grapheme,
/// the others leave the text after the marks.
pub const Order = enum { canonical, plain, arabic, hebrew, thai };

pub const Part = struct {
    scalar: u21,
    id: u16,
    /// Combining class as HarfBuzz orders it. Zero for a letter, and for a
    /// mark that stays in place.
    class: u8,
    /// A grapheme joiner that keeps the marks around it out of order.
    blocks: bool = false,

    fn before(_: void, a: Part, b: Part) bool {
        return a.class < b.class;
    }
};

/// HarfBuzz leaves longer stacks of marks in the order they came.
const marks_max = 32;
pub const Cluster = [marks_max + 1]Part;

/// Consume the marks after `first` in validated UTF-8. The caller assigns all
/// returned glyphs the original starter offset and discards the run on error.
pub fn mapCluster(
    font: anytype,
    order: Order,
    first: u21,
    it: *std.unicode.Utf8Iterator,
    out: *Cluster,
) ![]Part {
    out[0] = .{ .scalar = first, .id = undefined, .class = 0 };
    if (first >= ' ' and first <= '~' and (it.i == it.bytes.len or it.bytes[it.i] < 128)) {
        out[0].id = try font.glyphIndex(first);
        return out[0..1];
    }
    var len = try collect(font, order, it, out);
    const marked = len != 1;

    // A letter alone keeps its own glyph, or splits no further than it must.
    // Marks split it completely, so that they can combine in canonical order.
    var split: [4]Part = undefined;
    var count: usize = 0;
    const base = if (marked)
        try decompose(font, first, true, &split, &count)
    else if (try font.glyphIndex(first) == 0)
        try decompose(font, first, false, &split, &count)
    else
        null;
    if (base) |letter| {
        if (len + count > out.len) return error.UnsupportedLayout;
        out[0].scalar = letter;
        @memmove(out[1 + count ..][0 .. len - 1], out[1..len]);
        @memcpy(out[1..][0..count], split[0..count]);
        len += count;
    }
    sort(order, out[0..len]);
    for (out[1..len], 1..) |*part, i| {
        if (part.scalar == 0x34f and i + 1 < len) {
            part.blocks = out[i + 1].class != 0 and out[i - 1].class > out[i + 1].class;
        }
    }
    out[0].id = try font.glyphIndex(out[0].scalar);
    var starter: usize = 0;
    var kept: usize = 1;
    for (out[1..len]) |part| {
        // A mark of the same or a higher class blocks one from its letter.
        if (starter == kept - 1 or out[kept - 1].class < part.class) {
            if (compose(out[starter].scalar, part.scalar)) |combined| {
                const id = try font.glyphIndex(combined);
                if (id != 0) {
                    out[starter] = .{ .scalar = combined, .id = id, .class = 0 };
                    continue;
                }
            }
        }
        out[kept] = part;
        out[kept].id = try font.glyphIndex(part.scalar);
        if (part.class == 0) starter = kept;
        kept += 1;
    }
    return out[0..kept];
}

// Take the marks after the first character. Return how many parts there are.
fn collect(font: anytype, order: Order, it: *std.unicode.Utf8Iterator, out: *Cluster) !usize {
    const first = out[0].scalar;
    switch (property(first)) {
        // Only text itself can start with a mark.
        .mark => |class| {
            if (order == .canonical) return error.UnsupportedLayout;
            out[0].class = class orelse 0;
        },
        .starter => {},
        .unsupported => if (!carries(original(first) orelse first)) return error.UnsupportedLayout,
    }
    var len: usize = 1;
    if (order == .thai and isSaraAm(first)) {
        out[0].scalar = nikhahit(first);
        out[1] = .{ .scalar = first - 1, .id = undefined, .class = 0 };
        len = 2;
    }
    while (it.i < it.bytes.len and it.bytes[it.i] >= 128) {
        var peek = it.*;
        const scalar = peek.nextCodepoint().?;
        const next = property(scalar);
        const am = order == .thai and isSaraAm(scalar);
        if (next != .mark and !am) {
            if (next == .starter or order != .canonical) break;
            return error.UnsupportedLayout;
        }
        if (len + @intFromBool(am) >= out.len) return error.UnsupportedLayout;
        it.* = peek;
        if (am) {
            // Its circle goes under the tone marks before it.
            var at = len;
            while (at > 0 and isAbove(out[at - 1].scalar)) at -= 1;
            @memmove(out[at + 1 .. len + 1], out[at..len]);
            out[at] = .{ .scalar = nikhahit(scalar), .id = undefined, .class = 0 };
            out[len + 1] = .{ .scalar = scalar - 1, .id = undefined, .class = 0 };
            len += 2;
        } else {
            var split: [4]Part = undefined;
            var count: usize = 0;
            // Only marks that composition never makes come apart.
            const mark = if (normalize.isCompositionExcluded(scalar))
                try decompose(font, scalar, true, &split, &count) orelse scalar
            else
                scalar;
            if (len + count >= out.len) return error.UnsupportedLayout;
            out[len] = .{ .scalar = mark, .id = undefined, .class = next.mark orelse 0 };
            @memcpy(out[len + 1 ..][0..count], split[0..count]);
            len += 1 + count;
        }
    }
    return len;
}

// Characters besides letters that can hold a mark without changing.
fn carries(scalar: u21) bool {
    return switch (scalar) {
        ' '...'~', 0xa0, 0xab, 0xbb, 0x2002...0x200a, 0x2010...0x2027, 0x25cc => true,
        else => Kind.of(scalar) != null,
    };
}

// The Thai and Lao vowel that fonts draw as a circle above and a letter.
fn isSaraAm(scalar: u21) bool {
    return scalar == 0xe33 or scalar == 0xeb3;
}

fn nikhahit(sara_am: u21) u21 {
    return sara_am + 0x1a;
}

// The Lao block repeats the Thai one.
fn isAbove(scalar: u21) bool {
    return switch (scalar & ~@as(u21, 0x80)) {
        0xe31, 0xe34...0xe37, 0xe3b, 0xe47...0xe4e => true,
        else => false,
    };
}

fn sort(order: Order, parts: []Part) void {
    var start: usize = 0;
    while (start < parts.len) : (start += 1) {
        const rest = parts[start..];
        const len = for (rest, 0..) |part, i| {
            if (part.class == 0) break i;
        } else rest.len;
        if (len == 0) continue;
        std.sort.insertion(Part, rest[0..len], {}, Part.before);
        switch (order) {
            .canonical, .plain, .thai => {},
            .arabic => reorderArabic(rest[0..len]),
            .hebrew => reorderHebrew(rest[0..len]),
        }
        start += len;
    }
}

// Hamza and small letters belong to the letter, so they go before its vowels.
// See https://www.unicode.org/reports/tr53/.
fn reorderArabic(marks: []Part) void {
    var start: usize = 0;
    var i: usize = 0;
    for ([_]u8{ 220, 230 }, [_]u8{ 25, 26 }) |class, front| {
        while (i < marks.len and marks[i].class < class) i += 1;
        const first = i;
        while (i < marks.len and marks[i].class == class and modifies(marks[i].scalar)) i += 1;
        std.mem.rotate(Part, marks[start..i], first - start);
        // Keep the classes in order, because a lower one can still combine.
        for (marks[start..][0 .. i - first]) |*mark| mark.class = front;
        start += i - first;
    }
}

fn modifies(scalar: u21) bool {
    return switch (scalar) {
        0x654, 0x655, 0x658, 0x6dc, 0x6e3, 0x6e7, 0x6e8 => true,
        0x8ca, 0x8cb, 0x8cd...0x8cf, 0x8d3, 0x8f3 => true,
        else => false,
    };
}

// Put meteg between a vowel and the sheva or hiriq that follows it.
fn reorderHebrew(marks: []Part) void {
    for (2..@max(marks.len, 2)) |i| {
        const vowel = marks[i - 2].class;
        const point = marks[i - 1].class;
        const below = marks[i].class;
        if ((vowel == 20 or vowel == 21) and (point == 22 or point == 23) and
            (below == 25 or below == 220))
        {
            return std.mem.swap(Part, &marks[i - 1], &marks[i]);
        }
    }
}

const TestFont = struct {
    missing: u21 = 0,
    also: u21 = 0,

    pub fn glyphIndex(self: TestFont, scalar: u21) !u16 {
        return if (scalar == self.missing or scalar == self.also) 0 else @intCast(scalar);
    }

    fn check(self: TestFont, text: []const u8, expected: []const u16) !void {
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        var cluster: Cluster = undefined;
        const actual = try mapCluster(self, .canonical, it.nextCodepoint().?, &it, &cluster);
        try expectIds(expected, actual);
        try testing.expectEqual(text.len, it.i);
    }
};

fn expectIds(expected: []const u16, actual: []const Part) !void {
    var ids: [8]u16 = undefined;
    for (actual, ids[0..actual.len]) |part, *id| id.* = part.id;
    try testing.expectEqualSlices(u16, expected, ids[0..actual.len]);
}

test "stable order includes hidden marks and only retained marks block" {
    const font: TestFont = .{};
    try font.check("A\u{301}\u{323}", &.{ 'Ạ', 0x301 });
    try font.check("Á\u{323}", &.{ 'Ạ', 0x301 });
    try font.check("Ấ\u{323}", &.{ 'Ậ', 0x301 });
    try font.check("Ǻ\u{323}", &.{ 'Ạ', 0x30a, 0x301 });
    try font.check("Å\u{301}", &.{'Ǻ'});
    try font.check("Á\u{30a}", &.{ 'Á', 0x30a });
    try font.check("e\u{30a}\u{301}", &.{ 'e', 0x30a, 0x301 });
    try font.check("A\u{30a}\u{301}\u{331}\u{334}", &.{ 'Ǻ', 0x334, 0x331 });
}

test "a font without a composite spells it with the parts it has" {
    const missing: TestFont = .{ .missing = 'Á' };
    try missing.check("Á", &.{ 'A', 0x301 });
    try missing.check("A\u{301}", &.{ 'A', 0x301 });
    // Alone, a letter keeps as much of its composite as the font has.
    try (TestFont{ .missing = 'Ấ' }).check("Ấ", &.{ 'Â', 0x301 });
    try (TestFont{ .missing = 'Â' }).check("Ấ\u{323}", &.{ 'Ậ', 0x301 });
    for ([_]u21{ 'A', 0x301 }) |component| {
        const font: TestFont = .{ .missing = component };
        try font.check("Á", &.{'Á'});
        try font.check("A\u{301}", &.{'Á'});
    }
    // Without the mark, nothing can replace the composite.
    const bare: TestFont = .{ .missing = 0x301, .also = 'Á' };
    try bare.check("Á", &.{0});
    try bare.check("A\u{301}", &.{ 'A', 0 });
}

test "a split letter recombines with the marks the font has whole" {
    const font: TestFont = .{ .missing = 'ṩ', .also = 'ṣ' };
    try font.check("ṩ", &.{ 'ṡ', 0x323 });
}

test "Greek, Cyrillic and kana marks combine" {
    const font: TestFont = .{};
    try font.check("и\u{306}", &.{'й'});
    try font.check("ι\u{308}\u{301}", &.{'ΐ'});
    try font.check("ω\u{345}\u{313}\u{342}", &.{'ᾦ'});
    try font.check("か\u{3099}", &.{'が'});
    try font.check("ハ\u{309a}", &.{'パ'});
    try font.check("т\u{483}", &.{ 'т', 0x483 });
    try (TestFont{ .missing = 'й' }).check("й", &.{ 'и', 0x306 });
}

test "Arabic, Hebrew, Thai and Lao marks go where fonts expect them" {
    const font: TestFont = .{};
    const Case = struct { Order, []const u8, []const u16 };
    for ([_]Case{
        .{ .arabic, "ر\u{64e}\u{651}", &.{ 'ر', 0x651, 0x64e } },
        .{ .arabic, "م\u{670}\u{64e}", &.{ 'م', 0x64e, 0x670 } },
        // Hamza stays next to its letter, below before above.
        .{ .arabic, "ب\u{64e}\u{6e1}\u{654}\u{655}", &.{ 'ب', 0x655, 0x64e, 0x6e1, 0x654 } },
        .{ .arabic, "ب\u{64e}\u{654}\u{655}", &.{ 'ب', 0x655, 0x654, 0x64e } },
        .{ .arabic, "ا\u{64f}\u{654}", &.{ 'أ', 0x64f } },
        .{ .arabic, "أ\u{655}", &.{ 'إ', 0x654 } },
        .{ .arabic, "\u{64e}\u{651}", &.{ 0x651, 0x64e } },
        // Shin dot, dagesh, then vowels.
        .{ .hebrew, "ש\u{5b8}\u{5bc}\u{5c1}", &.{ 'ש', 0x5c1, 0x5bc, 0x5b8 } },
        .{ .hebrew, "ל\u{5b7}\u{5b4}\u{5bd}", &.{ 'ל', 0x5b7, 0x5bd, 0x5b4 } },
        .{ .hebrew, "ל\u{5b6}\u{5b4}\u{5bd}", &.{ 'ל', 0x5b6, 0x5b4, 0x5bd } },
        .{ .thai, "น้ำ", &.{ 0xe19, 0xe4d, 0xe49, 0xe32 } },
        .{ .thai, "นุ่ำ", &.{ 0xe19, 0xe38, 0xe4d, 0xe48, 0xe32 } },
        .{ .thai, "ก\u{e48}\u{e38}", &.{ 0xe01, 0xe38, 0xe48 } },
        .{ .thai, "ก\u{e48}\u{e34}", &.{ 0xe01, 0xe48, 0xe34 } },
        .{ .thai, "ก\u{e48}\u{e34}\u{e48}\u{e38}", &.{ 0xe01, 0xe48, 0xe34, 0xe38, 0xe48 } },
        .{ .thai, "ນ້ຳ", &.{ 0xe99, 0xecd, 0xec9, 0xeb2 } },
        .{ .thai, "ำ", &.{ 0xe4d, 0xe32 } },
    }) |case| {
        const order, const text, const expected = case;
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        var cluster: Cluster = undefined;
        try expectIds(expected, try mapCluster(font, order, it.nextCodepoint().?, &it, &cluster));
        try testing.expectEqual(text.len, it.i);
    }
}

test "parts beyond the limit defer the cluster" {
    const font: TestFont = .{};
    const tones: [31 * 3]u8 = @bitCast(@as([31][3]u8, @splat("\u{e48}".*)));
    const acutes: [31 * 2]u8 = @bitCast(@as([31][2]u8, @splat("\u{301}".*)));
    var cluster: Cluster = undefined;
    for ([_]Order{ .thai, .thai, .thai, .canonical, .canonical }, [_][]const u8{
        "ก" ++ tones ++ "\u{e48}",
        "ก" ++ tones ++ "ำ",
        "ก" ++ tones ++ "\u{e48}ำ",
        "á" ++ acutes,
        "ấ" ++ acutes,
    }, [_]?usize{ 33, null, null, 32, null }) |order, text, count| {
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        const result = mapCluster(font, order, it.nextCodepoint().?, &it, &cluster);
        if (count) |n| {
            try testing.expectEqual(n, (try result).len);
        } else try testing.expectError(error.UnsupportedLayout, result);
    }
}

test "reordering leaves the iterator on the next UTF-8 starter" {
    const font: TestFont = .{};
    var it = std.unicode.Utf8View.initUnchecked("Â\u{323}é\u{323}V").iterator();
    var cluster: Cluster = undefined;
    try expectIds(&.{'Ậ'}, try mapCluster(font, .canonical, it.nextCodepoint().?, &it, &cluster));
    try testing.expectEqual(4, it.i);
    try expectIds(
        &.{ 'ẹ', 0x301 },
        try mapCluster(font, .canonical, it.nextCodepoint().?, &it, &cluster),
    );
    try testing.expectEqual(8, it.i);
    try testing.expectEqual('V', it.nextCodepoint().?);
}

test "marks split a letter only into parts that the font has" {
    // Without its mark or its letter, the composite keeps the outer mark out.
    try (TestFont{ .missing = 0x301 }).check("Á\u{323}", &.{ 'Á', 0x323 });
    try (TestFont{ .missing = 'A' }).check("Á\u{323}", &.{ 'Á', 0x323 });
    // A mark can combine past another one of a lower class.
    try (TestFont{ .missing = 'Ạ' }).check("Á\u{323}", &.{ 'Á', 0x323 });
}

test "a grapheme joiner keeps marks apart if they would change places" {
    const font: TestFont = .{};
    var cluster: Cluster = undefined;
    // An acute above, then a dot below or another mark above.
    const texts = [_][]const u8{
        "o\u{301}\u{34f}\u{323}",
        "o\u{323}\u{34f}\u{301}",
        "o\u{301}\u{34f}",
    };
    const glyphs = [_][]const u16{
        &.{ 'ó', 0x34f, 0x323 },
        &.{ 'ọ', 0x34f, 0x301 },
        &.{ 'ó', 0x34f },
    };
    for (texts, [_]bool{ true, false, false }, glyphs) |text, blocks, ids| {
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        const found = try mapCluster(font, .canonical, it.nextCodepoint().?, &it, &cluster);
        try expectIds(ids, found);
        try testing.expectEqual(blocks, found[1].blocks);
    }
}

// HarfBuzz carries its own tables. Zero stands for no second part here too.
extern fn hb_unicode_decompose(*anyopaque, u32, *u32, *u32) c_int;
extern fn hb_unicode_funcs_get_default() *anyopaque;

test "every character comes apart in the same steps as in HarfBuzz" {
    const functions = hb_unicode_funcs_get_default();
    var count: usize = 0;
    for (0..0x110000) |i| {
        const scalar: u21 = @intCast(i);
        errdefer std.debug.print("U+{X:0>4}\n", .{scalar});
        var first: u32 = 0;
        var second: u32 = 0;
        const splits = hb_unicode_decompose(functions, scalar, &first, &second) != 0;
        const expected: ?[2]u21 = if (splits) .{ @intCast(first), @intCast(second) } else null;
        try testing.expectEqual(expected, canonical(scalar));
        if (normalize.isCompositionExcluded(scalar)) count += 1;
    }
    try testing.expect(count > 1000);
}

test "defer unsupported stacks" {
    const font: TestFont = .{};
    for ([_][]const u8{
        "\u{301}",
        "X" ++ @as([66]u8, @bitCast(@as([33][2]u8, @splat("\u{301}".*)))),
    }) |text| {
        try testing.expectError(error.UnsupportedLayout, font.check(text, &.{}));
    }
}
