//! Orders the glyphs of syllables for the scripts that Microsoft's Universal
//! Shaping Engine covers. Follows HarfBuzz's version of it.

const Script = @import("text").unicode.Script;

const arabic = @import("arabic.zig");
const Buffer = @import("buffer.zig").Buffer;
const Glyph = @import("buffer.zig").Glyph;
const indic = @import("indic.zig");
const Feature = @import("layout.zig").Feature;
const syllable = @import("syllable.zig");

/// Whether this engine orders the syllables of a script.
/// generate_syllables.py holds the same list.
pub fn covers(script: Script) bool {
    return switch (script) {
        .Adlam,
        .Ahom,
        .Balinese,
        .Batak,
        .Bhaiksuki,
        .Buginese,
        .Buhid,
        .Chakma,
        .Cham,
        .Chorasmian,
        .Dogra,
        .Duployan,
        .Elymaic,
        .Grantha,
        .Gunjala_Gondi,
        .Hanifi_Rohingya,
        .Hanunoo,
        .Javanese,
        .Kaithi,
        .Kawi,
        .Kayah_Li,
        .Kharoshthi,
        .Lepcha,
        .Limbu,
        .Mahajani,
        .Makasar,
        .Mandaic,
        .Manichaean,
        .Marchen,
        .Masaram_Gondi,
        .Medefaidrin,
        .Meetei_Mayek,
        .Miao,
        .Mongolian,
        .Multani,
        .Nag_Mundari,
        .Nandinagari,
        .Newa,
        .Nko,
        .Nyiakeng_Puachue_Hmong,
        .Old_Sogdian,
        .Old_Uyghur,
        .Pahawh_Hmong,
        .Phags_Pa,
        .Psalter_Pahlavi,
        .Rejang,
        .Saurashtra,
        .Sharada,
        .Siddham,
        .Sinhala,
        .Sogdian,
        .Soyombo,
        .Sundanese,
        .Syloti_Nagri,
        .Tagalog,
        .Tagbanwa,
        .Tai_Le,
        .Tai_Viet,
        .Tangsa,
        .Tibetan,
        .Tifinagh,
        .Toto,
        .Vithkuqi,
        .Wancho,
        .Yezidi,
        .Zanabazar_Square,
        => true,
        else => false,
    };
}

pub const Stage = struct {
    pub const first_forms = 2;
    pub const rphf = 3;
    pub const pref = 4;
    pub const last_forms = 5;
    pub const joined_forms = 6;
    pub const last = 7;
};

/// Shares a glyph with the bits of the joined forms.
const rphf = 1 << 7;

pub const features = blk: {
    const apart: Feature.Past = .{ .joiner = false, .syllable = false };
    var list: []const Feature = &.{
        .{ .tag = "locl".*, .stage = Stage.first_forms, .past = indic.per_syllable },
        .{ .tag = "ccmp".*, .stage = Stage.first_forms, .past = indic.per_syllable },
        .{ .tag = "nukt".*, .stage = Stage.first_forms, .past = indic.per_syllable },
        .{ .tag = "akhn".*, .stage = Stage.first_forms, .past = apart },
        .{ .tag = "rphf".*, .stage = Stage.rphf, .mask = rphf, .past = apart },
        .{ .tag = "pref".*, .stage = Stage.pref, .past = apart },
    };
    for ([_]*const [4]u8{ "rkrf", "abvf", "blwf", "half", "pstf", "vatu", "cjct" }) |tag| {
        list = list ++ .{Feature{ .tag = tag.*, .stage = Stage.last_forms, .past = apart }};
    }
    for ([_]arabic.Form{ .isol, .init, .medi, .fina }) |form| {
        list = list ++ .{Feature{
            .tag = @tagName(form).*,
            .stage = Stage.joined_forms,
            .mask = form.mask(),
        }};
    }
    for ([_]*const [4]u8{ "abvs", "blws", "haln", "pres", "psts" }) |tag| {
        list = list ++ .{Feature{
            .tag = tag.*,
            .stage = Stage.last,
            .past = .{ .joiner = false },
        }};
    }
    break :blk list[0..list.len].*;
};

/// A nonjoiner before a mark doesn't end a syllable, so treat it like a joiner.
pub fn passNonjoiners(parts: []indic.Part) void {
    var marked = false;
    var i = parts.len;
    while (i > 0) {
        i -= 1;
        const property = &parts[i].property;
        if (property.category == .joiner) continue;
        const passes = property.category == .nonjoiner and marked;
        marked = property.mark;
        if (passes) property.category = .joiner;
    }
}

/// The letters that can form a reph start each syllable.
pub fn selectReph(run: *Buffer) void {
    var last: syllable.Syllable = .none;
    var left: usize = 0;
    for (run.slice()) |*glyph| {
        if (glyph.syllable != last) left = if (glyph.category == .repha) 1 else 3;
        last = glyph.syllable;
        // The features of the first stages are done with their masks.
        glyph.mask &= arabic.Form.masks;
        if (left > 0) glyph.mask |= rphf;
        left -|= 1;
    }
    run.survey();
}

/// In scripts whose letters don't join, a syllable takes the form of its place
/// in the word. Runs after `selectReph`.
pub fn selectForms(run: *Buffer) void {
    const glyphs = run.slice();
    var last: []Glyph = &.{};
    var form: arabic.Form = .none;
    var start: usize = 0;
    while (start < glyphs.len) {
        const end = indic.nextSyllable(glyphs, start);
        const current = glyphs[start..end];
        if (joinsWord(current)) {
            const joined = form != .none;
            if (joined) setForm(last, if (form == .fina) .medi else .init);
            form = if (joined) .fina else .isol;
            setForm(current, form);
        } else form = .none;
        // A nonjoiner can stay in the syllable that it ends.
        for (current) |glyph| {
            if (glyph.kind == .nonjoiner) form = .none;
        }
        last = current;
        start = end;
    }
}

fn setForm(glyphs: []Glyph, form: arabic.Form) void {
    for (glyphs) |*glyph| glyph.mask = glyph.mask & ~@as(u16, arabic.Form.masks) | form.mask();
}

fn joinsWord(glyphs: []const Glyph) bool {
    const first = glyphs[0].category;
    const skip = (first == .repha or first == .stacked) and glyphs.len > 1;
    const base = if (skip) glyphs[1].category else first;
    // A no-break space or a dash can hold signs, but is no letter.
    if (base == .placeholder) return false;
    return switch (glyphs[0].syllable.kind) {
        .symbol => false,
        .other => first == .number,
        else => true,
    };
}

/// Clear the marks of earlier stages before the ones that `record` reads.
pub fn forget(glyphs: []Glyph) void {
    for (glyphs) |*glyph| {
        // HarfBuzz hides a ligature again here if it starts with a joiner.
        if (glyph.props.substituted and glyph.category == .joiner) glyph.kind = .joiner;
        glyph.props.substituted = false;
    }
}

/// Mark the reph that a stage formed.
pub fn recordReph(run: *Buffer) void {
    record(run, rphf, .repha);
}

/// Mark the letter that a stage formed to go before the others.
pub fn recordPrebase(run: *Buffer) void {
    record(run, 0, .vowel_before);
}

// Find what a stage replaced first in each syllable.
fn record(run: *Buffer, mask: u16, category: syllable.Category) void {
    var last: syllable.Syllable = .none;
    for (run.slice()) |*glyph| {
        if (glyph.syllable == last or glyph.mask & mask != mask or !glyph.props.substituted)
            continue;
        glyph.category = category;
        last = glyph.syllable;
    }
}

/// Move a reph behind the letters, and the signs on the left in front of them.
pub fn reorder(run: *Buffer, start: usize, end: usize) void {
    const glyphs = run.items[start..end];
    if (glyphs[0].category == .repha and glyphs.len > 1) {
        const to = for (glyphs[1..], 0..) |*glyph, i| {
            if (followsBase(glyph) or isVirama(glyph)) break i;
        } else glyphs.len - 1;
        run.merge(start, start + to + 1);
        indic.move(glyphs, 0, to);
    }
    var to: usize = 0;
    for (glyphs, 0..) |*glyph, i| {
        if (isVirama(glyph)) {
            to = i + 1;
        } else if (goesFirst(glyph) and glyph.owner() == 0 and to < i) {
            run.merge(start + to, start + i + 1);
            indic.move(glyphs, i, to);
        }
    }
}

fn followsBase(glyph: *const Glyph) bool {
    return switch (glyph.category) {
        .medial_before, .medial_above, .medial_below, .medial_after => true,
        .vowel_before, .vowel_above, .vowel_below, .vowel_after => true,
        .modifier_before, .modifier_above, .modifier_below, .modifier_after => true,
        .final_above, .final_below, .final_after => true,
        .ending_above, .ending_below, .ending_after => true,
        else => false,
    };
}

fn goesFirst(glyph: *const Glyph) bool {
    return glyph.category == .vowel_before or glyph.category == .modifier_before;
}

fn isVirama(glyph: *const Glyph) bool {
    return switch (glyph.category) {
        .virama, .virama_modifier, .stacker => !glyph.props.ligated,
        else => false,
    };
}
