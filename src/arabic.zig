//! Joins the letters of Arabic and of the scripts that work like it, in logical
//! order.

const std = @import("std");
const testing = std.testing;
const utf = std.unicode;

const unicode = @import("text").unicode;
const Script = unicode.Script;

/// Whether letters of this script take their form from their neighbors.
pub fn joins(script: Script) bool {
    return switch (script) {
        .Adlam, .Arabic, .Chorasmian, .Hanifi_Rohingya, .Mandaic, .Manichaean, .Mongolian => true,
        .Nko, .Old_Uyghur, .Phags_Pa, .Psalter_Pahlavi, .Sogdian, .Syriac => true,
        else => false,
    };
}

pub const Form = enum {
    none,
    isol,
    fina,
    medi,
    init,
    /// Three more for the Syriac letter alaph, which never joins the next one.
    fin2,
    fin3,
    med2,

    /// The bit of Glyph.mask that selects this form's feature.
    pub fn mask(self: Form) u16 {
        return if (self == .none) 0 else @as(u16, 1) << @intCast(@backingInt(self) - 1);
    }

    /// The bits of every form.
    pub const masks = 0x7f;
};

pub const Item = struct {
    scalar: u21,
    /// Absolute UTF-8 byte offset, not a grapheme boundary.
    cluster: u32,
    form: Form,
};

/// Whether HarfBuzz can see what joins this side of a range. It keeps five
/// scalars of context, while Paragraph.forms looks past any number of marks.
pub fn resolves(text: []const u8, comptime side: enum { before, after }) bool {
    var rest = text;
    for (0..5) |_| {
        if (rest.len == 0) return true;
        var start: usize = 0;
        if (side == .before) {
            start = rest.len - 1;
            while (!boundary(rest, start)) start -= 1;
        }
        var it = utf.Utf8View.initUnchecked(rest[start..]).iterator();
        if (joining(it.nextCodepoint().?) != .transparent) return true;
        rest = if (side == .before) rest[0..start] else rest[it.i..];
    }
    return false;
}

pub const Paragraph = struct {
    text: []const u8,

    /// Borrows the immutable context. Pass a shorter slice to force a break.
    pub fn init(text: []const u8) !Paragraph {
        if (text.len > std.math.maxInt(u32)) return error.TextTooLong;
        if (!utf.utf8ValidateSlice(text)) return error.InvalidUtf8;
        return .{ .text = text };
    }

    /// Emit one item per scalar in [start, end), including marks and controls.
    /// Look through transparent neighbors on both sides of the range. Invalid
    /// byte boundaries and insufficient capacity leave scratch untouched.
    pub fn forms(self: Paragraph, start: usize, end: usize, scratch: []Item) ![]const Item {
        const text = self.text;
        if (start > end or end > text.len) return error.InvalidRange;
        if (!boundary(text, start) or !boundary(text, end)) return error.InvalidRange;
        if (start == end) return scratch[0..0];
        const bytes = text[start..end];
        // The paragraph is valid UTF-8. Count starts without decoding every scalar twice.
        var count: usize = 0;
        for (bytes) |byte| count += @intFromBool(byte & 0xc0 != 0x80);
        if (count > scratch.len) return error.OutputTooSmall;

        var state = State.start.next(before(text[0..start])).state;
        var previous: ?*Item = null;
        var it = utf.Utf8View.initUnchecked(bytes).iterator();
        for (scratch[0..count]) |*item| {
            const offset = start + it.i;
            const scalar = it.nextCodepoint().?;
            item.* = .{ .scalar = scalar, .cluster = @intCast(offset), .form = .none };
            const kind = joining(scalar);
            if (kind == .transparent) continue;
            const step = state.next(kind);
            if (step.previous) |form| if (previous) |letter| {
                letter.form = form;
            };
            state = step.state;
            // Tatweels and joiners take a form like a letter.
            previous = item;
            item.form = step.form;
        }
        if (previous) |letter| {
            if (state.next(after(text[end..])).previous) |form| letter.form = form;
        }
        return scratch[0..count];
    }
};

/// What the last letter was, as far as the next one can tell.
const State = enum {
    /// Not a letter of a joining script.
    start,
    /// Joins no letter after it.
    closed,
    /// Joins the next letter, but not the one before.
    open,
    /// Joins both.
    middle,
    alaph_final,
    /// An alaph after a letter that doesn't join it.
    alaph_apart,
    dalath_rish,

    const Step = struct {
        /// The form of the new letter.
        form: Form,
        /// A new form for the letter before it, if that changes.
        previous: ?Form = null,
        state: State,
    };

    fn next(self: State, kind: Joining) Step {
        switch (kind) {
            .non, .transparent => return .{ .form = .none, .state = .start },
            .left_only => return .{ .form = .isol, .state = .open },
            else => {},
        }
        const joined = self == .open or self == .middle;
        const form: Form = if (joined) .fina else if (kind != .alaph) .isol else switch (self) {
            .start => .isol,
            .dalath_rish => .fin3,
            else => .fin2,
        };
        return .{
            .form = form,
            .previous = switch (self) {
                .open => .init,
                .middle => .medi,
                .alaph_final => .med2,
                .alaph_apart => .isol,
                else => null,
            },
            .state = switch (kind) {
                .dual, .causing => if (joined) .middle else .open,
                .dalath_rish => .dalath_rish,
                .alaph => switch (form) {
                    .fina => .alaph_final,
                    .isol => .closed,
                    else => .alaph_apart,
                },
                else => .closed,
            },
        };
    }
};

fn boundary(text: []const u8, index: usize) bool {
    return index == text.len or text[index] & 0xc0 != 0x80;
}

fn before(text: []const u8) Joining {
    var end = text.len;
    while (end > 0) {
        var start = end - 1;
        while (!boundary(text, start)) start -= 1;
        var it = utf.Utf8View.initUnchecked(text[start..end]).iterator();
        const kind = joining(it.nextCodepoint().?);
        if (kind != .transparent) return kind;
        end = start;
    }
    return .non;
}

fn after(text: []const u8) Joining {
    var it = utf.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |scalar| {
        const kind = joining(scalar);
        if (kind != .transparent) return kind;
    }
    return .non;
}

// Joining_Type of Unicode, where in RTL Arabic the preceding logical character
// is on the right.
const Joining = enum {
    non,
    right_only,
    left_only,
    dual,
    causing,
    transparent,
    // Syriac letters that join only the one before.
    alaph,
    dalath_rish,
};

fn joining(scalar: u21) Joining {
    return switch (scalar) {
        0...127 => .non,
        // These two groups change the letters around them.
        0x710 => .alaph,
        0x715, 0x716, 0x72a, 0x72f => .dalath_rish,
        else => switch (unicode.joiningType(scalar)) {
            .U => .non,
            .R => .right_only,
            .L => .left_only,
            .D => .dual,
            .C => .causing,
            .T => .transparent,
        },
    };
}

fn expectRanges(text: []const u8, expected: []const Form) !void {
    const paragraph: Paragraph = try .init(text);
    var whole: [16]Item = undefined;
    const items = try paragraph.forms(0, text.len, &whole);
    try testing.expectEqual(expected.len, items.len);
    var it = utf.Utf8View.initUnchecked(text).iterator();
    for (items, expected) |item, form| {
        try testing.expectEqual(it.i, item.cluster);
        try testing.expectEqual(it.nextCodepoint().?, item.scalar);
        try testing.expectEqual(form, item.form);
    }
    var scratch: [16]Item = undefined;
    for (0..items.len + 1) |i| {
        const start = if (i == items.len) text.len else items[i].cluster;
        for (i..items.len + 1) |j| {
            const end = if (j == items.len) text.len else items[j].cluster;
            const got = try paragraph.forms(start, end, scratch[0 .. j - i]);
            try testing.expectEqualSlices(Item, items[i..j], got);
        }
    }
}

test "Arabic joining is independent of range splits, including Unicode 18 crown letters" {
    try expectRanges("بباب ب", &.{ .init, .medi, .fina, .isol, .none, .isol });
    try expectRanges("ب\u{10ed9}با", &.{ .isol, .init, .medi, .fina });
    try expectRanges("ب\u{64e}\u{651}\u{61c}ب\u{301}\u{e0100}ب", &.{
        .init, .none, .none, .none, .medi, .none, .none, .fina,
    });
}

// The rules for alaph in "Syriac Shaping", chapter 9 of the Unicode Standard,
// under the names of the OpenType features.
test "a Syriac alaph looks at the letter before it and the end of the word" {
    // Joined at the end of a word, and inside it.
    try expectRanges("ܒܐ ܒܐܒ", &.{ .init, .fina, .none, .init, .med2, .isol });
    // After a letter that doesn't join, and after dalath or rish.
    try expectRanges(
        "ܘܐ ܕܐ ܪܐ",
        &.{ .isol, .fin2, .none, .isol, .fin3, .none, .isol, .fin3 },
    );
    try expectRanges("ܘܐܒ ܕܐܒ", &.{ .isol, .isol, .isol, .none, .isol, .isol, .isol });
    try expectRanges("ܐܒ ܕ\u{732}ܐ", &.{ .isol, .isol, .none, .isol, .none, .fin3 });
}

test "tatweel and joiners take a form, other controls take none" {
    try expectRanges("\u{200d}ب\u{200d}", &.{ .init, .medi, .fina });
    try expectRanges("بـا ـ", &.{ .init, .medi, .fina, .none, .isol });
    try expectRanges("ب\u{64e}\u{200c}\u{651}ب", &.{ .isol, .none, .none, .none, .isol });
    try expectRanges("ب\u{2067}ب\u{2069}ب", &.{ .isol, .none, .isol, .none, .isol });
}

test "validate context, range and storage before writing" {
    try testing.expectError(error.InvalidUtf8, Paragraph.init("ب\xed\xa0\x80"));
    const paragraph: Paragraph = try .init("با");
    const sentinel: Item = .{ .scalar = 'x', .cluster = 99, .form = .none };
    var scratch = [_]Item{sentinel};
    for ([_][2]usize{ .{ 1, 2 }, .{ 0, 3 }, .{ 4, 2 }, .{ 4, 5 }, .{ 1, 1 } }) |range| {
        try testing.expectError(error.InvalidRange, paragraph.forms(range[0], range[1], &scratch));
    }
    try testing.expectError(error.OutputTooSmall, paragraph.forms(0, 4, &scratch));
    try testing.expectEqual(sentinel, scratch[0]);
    try testing.expectEqual(Form.fina, (try paragraph.forms(2, 4, &scratch))[0].form);
}
