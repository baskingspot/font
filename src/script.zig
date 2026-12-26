//! Logical script runs for one paragraph. No bidi reordering, paired bracket
//! matching or Script_Extensions tailoring. Offsets refer to the original bytes.

const std = @import("std");
const testing = std.testing;

const segment = @import("text").segment;
const unicode = @import("text").unicode;

const engineOf = @import("indic.zig").engineOf;

pub const Script = unicode.Script;

pub const Run = struct {
    start: usize,
    end: usize,
    script: Script,
    /// Conservative gate for the simple shaper, not a property of the font.
    /// Includes unsupported scripts, marks, format controls and sequences.
    complex: bool,
};

/// Whether letters of this script follow each other as written, with at most a
/// mark on top. HarfBuzz gives the others a shaping engine of their own.
pub fn isPlain(script: Script) bool {
    return switch (script) {
        .Anatolian_Hieroglyphs, .Armenian, .Avestan, .Bamum => true,
        .Bassa_Vah, .Bopomofo, .Braille => true,
        .Canadian_Aboriginal, .Carian, .Caucasian_Albanian, .Cherokee, .Common, .Coptic => true,
        .Cuneiform, .Cypriot, .Cyrillic, .Deseret => true,
        .Egyptian_Hieroglyphs, .Elbasan, .Elymaic, .Ethiopic => true,
        .Georgian, .Glagolitic, .Gothic, .Greek, .Han, .Hangul, .Hatran, .Hiragana => true,
        .Imperial_Aramaic, .Inscriptional_Pahlavi, .Inscriptional_Parthian, .Katakana => true,
        .Latin => true,
        .Linear_A, .Linear_B, .Lisu, .Lycian, .Lydian, .Medefaidrin, .Mende_Kikakui => true,
        .Meroitic_Cursive, .Meroitic_Hieroglyphs, .Mro, .Nabataean, .New_Tai_Lue, .Nushu => true,
        .Nyiakeng_Puachue_Hmong, .Ogham, .Ol_Chiki, .Old_Hungarian, .Old_Italic => true,
        .Old_North_Arabian, .Old_Permic, .Old_Persian, .Old_South_Arabian => true,
        .Old_Turkic, .Osage => true,
        .Osmanya, .Pahawh_Hmong, .Palmyrene, .Pau_Cin_Hau, .Phoenician, .Runic, .Samaritan => true,
        .Shavian, .SignWriting, .Sora_Sompeng, .Tai_Le => true,
        .Tangut, .Thaana, .Tifinagh, .Ugaritic => true,
        .Vai, .Vithkuqi, .Warang_Citi, .Yi => true,
        else => false,
    };
}

/// The traditional OpenType tag, not those of the versioned Indic models.
pub fn tag(script: Script) [4]u8 {
    return switch (script) {
        .Common, .Inherited, .Unknown => "DFLT".*,
        .Hiragana => "kana".*,
        .Lao => "lao ".*,
        .Nko => "nko ".*,
        .Vai => "vai ".*,
        .Yi => "yi  ".*,
        else => blk: {
            var code = unicode.scriptCode(script);
            code[0] = std.ascii.toLower(code[0]);
            break :blk code;
        },
    };
}

/// Whether HarfBuzz treats this character as a mark that takes no space.
/// Enclosing marks such as keycaps keep their own width.
pub fn isMark(scalar: u21) bool {
    return switch (scalar) {
        0x488, 0x489, 0x20dd...0x20e0, 0x20e2...0x20e4, 0xa670...0xa672 => false,
        else => unicode.isMark(scalar),
    };
}

pub const Iterator = struct {
    clusters: segment.Graphemes,
    pending: ?Run = null,

    /// Borrows text. Reject malformed input before returning any runs.
    pub fn init(text: []const u8) error{InvalidUtf8}!Iterator {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        return .{ .clusters = .init(text) };
    }

    /// Leading neutrals adopt the first strong script. Subsequent neutrals
    /// stay with the preceding script. A wholly neutral paragraph is Common.
    pub fn next(self: *Iterator) ?Run {
        var run = self.pending orelse self.cluster(0) orelse return null;
        self.pending = null;
        while (self.cluster(run.end)) |item| {
            if (run.script == .Common) run.script = item.script;
            if (item.script != .Common and item.script != run.script) {
                self.pending = item;
                break;
            }
            run.end = item.end;
            run.complex = run.complex or item.complex;
        }
        return run;
    }

    fn cluster(self: *Iterator, start: usize) ?Run {
        const bytes = self.clusters.next() orelse return null;
        const end = start + bytes.len;
        if (bytes.len == 1) return .{
            .start = start,
            .end = end,
            .script = if (std.ascii.isAlphabetic(bytes[0])) .Latin else .Common,
            .complex = false,
        };
        var scalars = std.unicode.Utf8View.initUnchecked(bytes).iterator();
        var script: Script = .Common;
        var sign: Script = .Common;
        var complex = false;
        while (scalars.nextCodepoint()) |scalar| {
            const own = unicode.script(scalar);
            const mark = unicode.isMark(scalar);
            const attached = mark or unicode.category(scalar) == .Cf;
            if (attached or scalars.i < bytes.len) complex = true;
            // Only its own script can shape a vowel sign that has no letter.
            if (mark) switch (own) {
                .Lao, .Thai => sign = own,
                else => if (engineOf(own) != null) {
                    sign = own;
                },
            };
            // A foreign mark never changes the script of its base. A neutral
            // prefix may still precede a strong scalar in this grapheme.
            if (attached or script != .Common) continue;
            switch (own) {
                .Common, .Inherited, .Unknown => {},
                else => script = own,
            }
        }
        if (script == .Common) script = sign;
        // Decomposed Hangul takes several scalars per grapheme, so it is
        // already complex.
        if (!isPlain(script)) complex = true;
        return .{ .start = start, .end = end, .script = script, .complex = complex };
    }
};

fn expectRuns(text: []const u8, expected: []const Run) !void {
    var it: Iterator = try .init(text);
    var offset: usize = 0;
    for (expected) |want| {
        const run = it.next() orelse return error.MissingRun;
        try testing.expectEqual(want, run);
        try testing.expectEqual(offset, run.start);
        try testing.expect(segment.isGraphemeBoundary(text, run.end));
        offset = run.end;
    }
    try testing.expectEqual(text.len, offset);
    try testing.expectEqual(null, it.next());
    try testing.expectEqual(null, it.next());
}

test "logical order, neutral attachment and original UTF-8 offsets" {
    try expectRuns(" (é,Ω Б!אب中あーアA", &.{
        .{ .start = 0, .end = 5, .script = .Latin, .complex = false },
        .{ .start = 5, .end = 8, .script = .Greek, .complex = false },
        .{ .start = 8, .end = 11, .script = .Cyrillic, .complex = false },
        .{ .start = 11, .end = 13, .script = .Hebrew, .complex = true },
        .{ .start = 13, .end = 15, .script = .Arabic, .complex = true },
        .{ .start = 15, .end = 18, .script = .Han, .complex = false },
        .{ .start = 18, .end = 24, .script = .Hiragana, .complex = false },
        .{ .start = 24, .end = 27, .script = .Katakana, .complex = false },
        .{ .start = 27, .end = 28, .script = .Latin, .complex = false },
    });
}

test "inherited, foreign and leading marks never detach or change the base script" {
    try expectRuns("\u{483}Ae\u{301}!Б\u{93e}A", &.{
        .{ .start = 0, .end = 7, .script = .Latin, .complex = true },
        .{ .start = 7, .end = 12, .script = .Cyrillic, .complex = true },
        .{ .start = 12, .end = 13, .script = .Latin, .complex = false },
    });
}

test "a prepended format control follows its grapheme across a script boundary" {
    try expectRuns("A\u{600}Б", &.{
        .{ .start = 0, .end = 1, .script = .Latin, .complex = false },
        .{ .start = 1, .end = 5, .script = .Cyrillic, .complex = true },
    });
}

test "emoji sequences, Indic conjuncts and Unicode 18 supplementary scripts" {
    try expectRuns("A👩‍💻क्ष\u{18e00}Z", &.{
        .{ .start = 0, .end = 12, .script = .Latin, .complex = true },
        .{ .start = 12, .end = 21, .script = .Devanagari, .complex = true },
        .{ .start = 21, .end = 25, .script = .Jurchen, .complex = true },
        .{ .start = 25, .end = 26, .script = .Latin, .complex = false },
    });
}

test "simple scripts stay simple until a grapheme needs several scalars" {
    try expectRuns("한글\u{1112}\u{1161}ქართ", &.{
        .{ .start = 0, .end = 12, .script = .Hangul, .complex = true },
        .{ .start = 12, .end = 24, .script = .Georgian, .complex = false },
    });
    try expectRuns("한글, ՀայերենአማርኛA", &.{
        .{ .start = 0, .end = 8, .script = .Hangul, .complex = false },
        .{ .start = 8, .end = 22, .script = .Armenian, .complex = false },
        .{ .start = 22, .end = 34, .script = .Ethiopic, .complex = false },
        .{ .start = 34, .end = 35, .script = .Latin, .complex = false },
    });
}

test "a vowel sign without a letter keeps its script" {
    try expectRuns("1 \u{93e}\u{25cc}\u{bbf}A", &.{
        .{ .start = 0, .end = 5, .script = .Devanagari, .complex = true },
        .{ .start = 5, .end = 11, .script = .Tamil, .complex = true },
        .{ .start = 11, .end = 12, .script = .Latin, .complex = false },
    });
}

test "neutral, unassigned, empty and invalid text" {
    try expectRuns("", &.{});
    try expectRuns("!?\u{10ffff}", &.{
        .{ .start = 0, .end = 6, .script = .Common, .complex = false },
    });
    try expectRuns("\u{301}", &.{
        .{ .start = 0, .end = 2, .script = .Common, .complex = true },
    });
    try testing.expectError(error.InvalidUtf8, Iterator.init("AБ\xf0\x90"));
}

test "OpenType default, shared kana and space-padded tags" {
    try testing.expectEqual("DFLT".*, tag(.Common));
    try testing.expectEqual("latn".*, tag(.Latin));
    try testing.expectEqual("kana".*, tag(.Hiragana));
    try testing.expectEqual("kana".*, tag(.Katakana));
    try testing.expectEqual("yi  ".*, tag(.Yi));
}
