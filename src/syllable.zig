//! What a character does in an Indian syllable, and where syllables end.
//! See generate_syllables.py for the grammar and the exceptions.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

pub const Category = enum(u6) {
    other,
    consonant,
    vowel,
    nukta,
    virama,
    nonjoiner,
    joiner,
    /// A vowel sign.
    matra,
    modifier,
    accent,
    placeholder,
    dotted_circle,
    register,
    matra_post,
    /// A reph with a character of its own.
    repha,
    ra,
    medial,
    symbol,
    stacked,
    modifier_post,
    // The rest is for Khmer, Burmese and the Universal Shaping Engine.
    vowel_above,
    vowel_below,
    vowel_before,
    vowel_after,
    /// Changes the sound of a Khmer letter.
    robatic,
    upper_sign,
    final_sign,
    /// Silences the vowel of a Burmese letter.
    asat,
    medial_ha,
    medial_ra,
    medial_wa,
    medial_ya,
    tone,
    selector,
    medial_la,
    // The rest is for the Universal Shaping Engine.
    /// Never holds a sign.
    inert,
    /// A letter below another one that needs no virama.
    subjoined,
    /// Sinhala's virama can follow a vowel sign too.
    virama_modifier,
    /// A virama that never shows.
    stacker,
    sakot,
    reordering_killer,
    number,
    number_joiner,
    /// Changes the sound of a letter.
    nukta_above,
    nukta_below,
    medial_before,
    medial_above,
    medial_below,
    medial_after,
    modifier_before,
    modifier_above,
    modifier_below,
    modifier_after,
    final_above,
    final_below,
    final_after,
    /// Ends a syllable after everything else.
    ending_above,
    ending_below,
    ending_after,
    symbol_above,
    symbol_below,
};

/// Slots of a syllable from left to right, as fonts expect them.
pub const Place = enum(u4) {
    start,
    reph,
    pre_matra,
    pre_base,
    base,
    after_main,
    above,
    before_sub,
    below,
    after_sub,
    before_post,
    post,
    after_post,
    modifier,
    end,
};

pub const Kind = enum(u4) {
    none,
    consonant,
    vowel,
    standalone,
    symbol,
    /// Marks without a letter to hold them.
    broken,
    other,
};

/// Tells a glyph's syllable from its neighbors.
pub const Syllable = packed struct(u8) {
    kind: Kind,
    /// Counts from 1 to 15, then starts over.
    serial: u4,

    pub const none: Syllable = .{ .kind = .none, .serial = 0 };
};

pub const Property = packed struct(u48) {
    first: u21,
    category: Category,
    place: Place,
    /// Combining class in the order that HarfBuzz sorts marks.
    class: u8,
    mark: bool,
    /// A mark that takes no space.
    nonspacing: bool,
    /// Part of a word, such as a letter or a mark.
    word: bool,
    /// Forms one character with some letters.
    combines: bool,
    /// Consists of two others. See `split`.
    splits: bool,
    reserved: u4,

    fn decode(bytes: [6]u8) Property {
        return @bitCast(std.mem.readInt(u48, &bytes, .little));
    }

    fn compare(scalar: u21, bytes: [6]u8) std.math.Order {
        return std.math.order(scalar, decode(bytes).first);
    }

    /// For the Indian scripts, Khmer and Burmese.
    pub fn of(scalar: u21) Property {
        return find(@embedFile("syllables.bin"), scalar);
    }

    /// The Universal Shaping Engine sorts characters in its own way.
    pub fn universal(scalar: u21) Property {
        return find(@embedFile("universal.bin"), scalar);
    }

    fn find(bytes: []const u8, scalar: u21) Property {
        const table = std.mem.bytesAsSlice([6]u8, bytes);
        const after = std.sort.upperBound([6]u8, table, scalar, compare);
        return decode(table[after - 1]);
    }
};

/// A character that consists of two others.
const Composite = packed struct(u72) {
    whole: u21,
    parts: u42,
    /// Fonts expect the parts, even if they have the whole.
    splits: bool,
    /// Fonts expect the whole if they have it.
    combines: bool,
    reserved: u7,

    const table = std.mem.bytesAsSlice([9]u8, @embedFile("syllable_splits.bin"));

    fn decode(bytes: [9]u8) Composite {
        return @bitCast(std.mem.readInt(u72, &bytes, .little));
    }

    fn compare(scalar: u21, bytes: [9]u8) std.math.Order {
        return std.math.order(scalar, decode(bytes).whole);
    }
};

/// The two characters that a letter or vowel sign consists of.
pub fn split(scalar: u21) ?[2]u21 {
    const i = std.sort.binarySearch(
        [9]u8,
        Composite.table,
        scalar,
        Composite.compare,
    ) orelse return null;
    const found: Composite = .decode(Composite.table[i]);
    if (!found.splits) return null;
    return .{ @truncate(found.parts), @intCast(found.parts >> 21) };
}

/// The character that a letter forms with a mark that `combines`.
pub fn combine(letter: u21, mark: u21) ?u21 {
    const parts = letter | @as(u42, mark) << 21;
    for (Composite.table) |bytes| {
        const entry: Composite = .decode(bytes);
        if (entry.combines and entry.parts == parts) return entry.whole;
    }
    return null;
}

pub const Match = struct { len: usize, kind: Kind, work: usize };

/// Which sequences make a syllable. Knows the categories below `width`.
pub const Grammar = struct {
    table: []const u8,
    width: usize,
    /// Belongs to the syllable before it and never ends one.
    passes: ?Category = null,

    pub const indic: Grammar = .{ .table = @embedFile("syllables_indic.bin"), .width = 20 };
    pub const khmer: Grammar = .{ .table = @embedFile("syllables_khmer.bin"), .width = 27 };
    pub const burmese: Grammar = .{ .table = @embedFile("syllables_burmese.bin"), .width = 35 };
    pub const universal: Grammar = .{
        .table = @embedFile("syllables_universal.bin"),
        .width = @typeInfo(Category).@"enum".field_names.len,
        .passes = .joiner,
    };
};

/// The longest syllable at the start of the items. `category` reads one of
/// them. Always takes at least one.
pub fn next(grammar: Grammar, items: anytype, category: anytype) Match {
    // Each state holds the kind of syllable that ends there, then the next
    // state for each category. State zero is a dead end.
    const row = grammar.width + 1;
    const table = grammar.table;
    var match: Match = .{ .len = 0, .kind = .none, .work = 0 };
    var state: usize = 1;
    for (items, 1..) |item, len| {
        const found: Category = category(item);
        if (found == grammar.passes) {
            if (match.len + 1 == len) match.len = len;
            if (len == 1) return .{ .len = 1, .kind = .none, .work = 1 };
            continue;
        }
        const known: usize = @backingInt(found);
        state = table[state * row + 1 + if (known < grammar.width) known else 0];
        if (state == 0) break;
        match.work = len;
        const kind: Kind = @fromBackingInt(@as(u4, @intCast(table[state * row])));
        if (kind != .none) {
            match.len = len;
            match.kind = kind;
        }
    }
    assert(match.len > 0);
    return match;
}

fn expectSyllables(
    grammar: Grammar,
    text: []const u8,
    expected: []const struct { Kind, usize },
) !void {
    var categories: [32]Category = undefined;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var count: usize = 0;
    while (it.nextCodepoint()) |scalar| : (count += 1) {
        const property: Property = if (grammar.passes != null) .universal(scalar) else .of(scalar);
        categories[count] = property.category;
    }
    var rest: []const Category = categories[0..count];
    for (expected) |want| {
        const match = next(grammar, rest, struct {
            fn itself(category: Category) Category {
                return category;
            }
        }.itself);
        try testing.expectEqual(want, .{ match.kind, match.len });
        rest = rest[match.len..];
    }
    try testing.expectEqual(0, rest.len);
}

test "syllables end where the next letter starts" {
    try expectSyllables(.indic, "हिन्दी", &.{ .{ .consonant, 2 }, .{ .consonant, 4 } });
    try expectSyllables(
        .indic,
        "র্ক্তিং ই",
        &.{ .{ .consonant, 7 }, .{ .other, 1 }, .{ .vowel, 1 } },
    );
    // A nonjoiner after the virama splits a conjunct, a joiner doesn't.
    try expectSyllables(.indic, "क्\u{200c}ष", &.{ .{ .consonant, 3 }, .{ .consonant, 1 } });
    try expectSyllables(.indic, "क्\u{200d}ष", &.{.{ .consonant, 4 }});
    // Digits and dashes can hold marks, spaces can't.
    try expectSyllables(.indic, "1\u{902}-\u{93e} \u{93e}", &.{
        .{ .standalone, 2 }, .{ .standalone, 2 }, .{ .other, 1 }, .{ .broken, 1 },
    });
    try expectSyllables(
        .indic,
        "ऽ\u{951}\u{25cc}\u{94d}",
        &.{ .{ .symbol, 2 }, .{ .standalone, 2 } },
    );
    // Two letters below, a sign on the left, then a sign without a letter.
    try expectSyllables(.khmer, "ស្ត្រី", &.{.{ .consonant, 6 }});
    try expectSyllables(.khmer, "កោះា", &.{ .{ .consonant, 3 }, .{ .broken, 1 } });
    // The small nga above belongs to the letter after it.
    try expectSyllables(
        .burmese,
        "အင်္ဂါ",
        &.{ .{ .consonant, 1 }, .{ .consonant, 5 } },
    );
    try expectSyllables(
        .burmese,
        "မြန်\u{93f}",
        &.{ .{ .consonant, 2 }, .{ .consonant, 2 }, .{ .other, 1 } },
    );
}

// From Microsoft's "Creating and Supporting OpenType Fonts for the Universal
// Shaping Engine".
test "one grammar finds the syllables of many scripts" {
    // A letter below, then signs before, above and after. The next one starts anew.
    try expectSyllables(
        .universal,
        "ක්\u{200d}රෝ\u{d82}ම",
        &.{ .{ .consonant, 6 }, .{ .consonant, 1 } },
    );
    // Tones and dots of N'Ko and Adlam, and selectors of Mongolian.
    try expectSyllables(.universal, "ߞ߫ߏ߲߬", &.{ .{ .consonant, 2 }, .{ .consonant, 3 } });
    try expectSyllables(
        .universal,
        "𞤀\u{1e944}\u{1e94a}𞤣",
        &.{ .{ .consonant, 3 }, .{ .consonant, 1 } },
    );
    try expectSyllables(
        .universal,
        "ᠭ\u{180b}ᠠ᠃",
        &.{ .{ .consonant, 2 }, .{ .consonant, 1 }, .{ .symbol, 1 } },
    );
    try expectSyllables(
        .universal,
        "\u{964}\u{dcf}\u{dcf}\u{dd9}",
        &.{ .{ .symbol, 3 }, .{ .broken, 1 } },
    );
    // Signs after a space stand on their own, but a no-break space holds them.
    try expectSyllables(.universal, " \u{dcf}\u{a0}\u{dcf}", &.{
        .{ .other, 1 }, .{ .broken, 1 }, .{ .consonant, 2 },
    });
}

test "vowel signs split into the parts that fonts draw" {
    try testing.expectEqual([2]u21{ 0xbc7, 0xbbe }, split(0xbcb));
    try testing.expectEqual([2]u21{ 0xcca, 0xcd5 }, split(0xccb));
    try testing.expectEqual(null, split(0xb94));
    try testing.expectEqual(null, split(0x0915));
}
