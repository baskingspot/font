//! Shapes Devanagari, Bengali, Gurmukhi, Gujarati, Odia, Tamil, Telugu,
//! Kannada and Malayalam. Fonts expect the glyphs of a syllable in another
//! order than the text, so this moves them between the stages of GSUB. Follows
//! HarfBuzz's Indic shaper, which records what Uniscribe did with each script.
//! Khmer, Burmese and the other scripts have an order and stages of their own.

const std = @import("std");

const arabic = @import("arabic.zig");
const Buffer = @import("buffer.zig").Buffer;
const Glyph = @import("buffer.zig").Glyph;
const burmese = @import("burmese.zig");
const gsub = @import("gsub.zig");
const khmer = @import("khmer.zig");
const layout = @import("layout.zig");
const Feature = layout.Feature;
const matcher = @import("matcher.zig");
const Error = matcher.Error;
const scriptTag = @import("script.zig").tag;
const syllable = @import("syllable.zig");
const Category = syllable.Category;
const Place = syllable.Place;
const universal = @import("universal.zig");

pub const Script = @import("text").unicode.Script;

pub const Property = syllable.Property;

pub const Engine = enum { indic, khmer, burmese, universal };

/// What orders the syllables of a script, or null if nothing has to.
pub fn engineOf(script: Script) ?Engine {
    return switch (script) {
        .Khmer => .khmer,
        .Myanmar => .burmese,
        else => if (tags(script) != null)
            .indic
        else if (universal.covers(script))
            .universal
        else
            null,
    };
}

/// The tags of a script in fonts, best first, or null if it has only one. Fonts
/// written for the newer tags expect a virama before the letter it joins.
pub fn tags(script: Script) ?[]const layout.Tag {
    return switch (script) {
        .Bengali => &.{ "bng3".*, "bng2".*, "beng".* },
        .Devanagari => &.{ "dev3".*, "dev2".*, "deva".* },
        .Gujarati => &.{ "gjr3".*, "gjr2".*, "gujr".* },
        .Gurmukhi => &.{ "gur3".*, "gur2".*, "guru".* },
        .Kannada => &.{ "knd3".*, "knd2".*, "knda".* },
        .Malayalam => &.{ "mlm3".*, "mlm2".*, "mlym".* },
        .Myanmar => &.{ "mym2".*, "mymr".* },
        .Oriya => &.{ "ory3".*, "ory2".*, "orya".* },
        .Tamil => &.{ "tml3".*, "tml2".*, "taml".* },
        .Telugu => &.{ "tel3".*, "tel2".*, "telu".* },
        else => null,
    };
}

const Config = struct {
    virama: u21,
    /// Where the hook of an initial ra goes.
    reph: enum { after_main, before_sub, after_sub, before_post, after_post },
    /// What asks for a reph: ra and virama, the same with a joiner, or a
    /// character of its own.
    reph_from: enum { pair, joiner, character } = .pair,
    /// Whether letters before the base can take their below-base form too.
    below_before_base: bool = true,

    fn of(script: Script) Config {
        return switch (script) {
            .Bengali => .{ .virama = 0x9cd, .reph = .after_sub },
            .Devanagari => .{ .virama = 0x94d, .reph = .before_post },
            .Gujarati => .{ .virama = 0xacd, .reph = .before_post },
            .Gurmukhi => .{ .virama = 0xa4d, .reph = .before_sub },
            .Kannada => .{ .virama = 0xccd, .reph = .after_post, .below_before_base = false },
            .Malayalam => .{ .virama = 0xd4d, .reph = .after_main, .reph_from = .character },
            .Oriya => .{ .virama = 0xb4d, .reph = .after_main },
            .Tamil => .{ .virama = 0xbcd, .reph = .after_post },
            .Telugu => .{
                .virama = 0xc4d,
                .reph = .after_post,
                .reph_from = .joiner,
                .below_before_base = false,
            },
            else => unreachable,
        };
    }
};

pub const Mask = struct {
    pub const rphf = 1 << 0;
    pub const pref = 1 << 1;
    pub const blwf = 1 << 2;
    pub const abvf = 1 << 3;
    const half = 1 << 4;
    pub const pstf = 1 << 5;
    const init = 1 << 6;
    /// Only in Khmer.
    pub const cfar = 1 << 7;
};

/// How rules pass over joiners and the end of a syllable.
pub const per_syllable: Feature.Past = .{ .syllable = false };
pub const manual: Feature.Past = .{ .nonjoiner = false, .joiner = false, .syllable = false };

const Stage = struct {
    /// The caller's features end here, together with locl and ccmp.
    const first_forms = 3;
    const rphf = 5;
    const pref = 7;
    const blwf = 8;
    const pstf = 11;
    const vatu = 12;
    const last_forms = 13;
};

/// Runs after the glyphs reach their final order.
const last_stage = 14;

pub fn lastStage(engine: Engine) u8 {
    return switch (engine) {
        .indic => last_stage,
        .khmer => khmer.last_stage,
        .burmese => burmese.last_stage,
        .universal => universal.Stage.last,
    };
}

/// The features that an engine adds to the caller's in stages 0 and 1.
pub fn featuresOf(engine: Engine) []const Feature {
    return switch (engine) {
        .indic => &features,
        .khmer => &khmer.features,
        .burmese => &burmese.features,
        .universal => &universal.features,
    };
}

const features = blk: {
    var list: []const Feature = &.{
        .{ .tag = "locl".*, .stage = 2, .past = per_syllable },
        .{ .tag = "ccmp".*, .stage = 2, .past = per_syllable },
    };
    const Form = struct { *const [4]u8, u8 };
    for ([_]Form{
        .{ "nukt", 0 },         .{ "akhn", 0 },
        .{ "rphf", Mask.rphf }, .{ "rkrf", 0 },
        .{ "pref", Mask.pref }, .{ "blwf", Mask.blwf },
        .{ "abvf", Mask.abvf }, .{ "half", Mask.half },
        .{ "pstf", Mask.pstf }, .{ "vatu", 0 },
        .{ "cjct", 0 },
    }, Stage.first_forms..) |form, stage| {
        list = list ++ .{Feature{
            .tag = form[0].*,
            .stage = stage,
            .mask = form[1],
            .past = manual,
        }};
    }
    for ([_]Form{
        .{ "init", Mask.init },
        .{ "pres", 0 },
        .{ "abvs", 0 },
        .{ "blws", 0 },
        .{ "psts", 0 },
        .{ "haln", 0 },
    }) |form| {
        list = list ++ .{Feature{
            .tag = form[0].*,
            .stage = last_stage,
            .mask = form[1],
            .past = manual,
        }};
    }
    break :blk list[0..list.len].*;
};

/// One character of text after spelling it for a font.
pub const Part = struct { scalar: u21, cluster: u32, property: Property };

/// Spell out letters and vowel signs in the parts that the font has, and order
/// their marks. Mark vowels that look like others with a dotted circle.
pub fn spell(font: anytype, script: Script, text: []const u8, parts: *std.ArrayList(Part)) !void {
    parts.clearRetainingCapacity();
    const engine = engineOf(script).?;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var cluster: u32 = 0;
    var earlier: u21 = 0;
    var previous: u21 = 0;
    var marked = false;
    while (it.i < text.len) {
        const offset: u32 = @intCast(it.i);
        const scalar = it.nextCodepoint().?;
        const property = propertyOf(engine, scalar);
        // A mark that starts the run has no letter to join.
        if (property.mark and offset != 0) marked = true;
        if (!property.mark and !extends(scalar)) cluster = offset;
        if (Glyph.Kind.of(scalar) != null) {
            // The letters around a joiner look the same without it.
        } else if (misleads(script, previous, scalar) or
            script == .Devanagari and earlier == 0x930 and previous == 0x94d and scalar == 0x907)
        {
            try parts.appendBounded(.{
                .scalar = 0x25cc,
                .cluster = cluster,
                .property = propertyOf(engine, 0x25cc),
            });
            previous = 0;
        } else {
            earlier = previous;
            previous = scalar;
        }
        if (property.splits and try splitInto(font, engine, scalar, cluster, parts)) {
            marked = true;
        } else {
            try parts.appendBounded(.{
                .scalar = scalar,
                .cluster = cluster,
                .property = property,
            });
        }
    }
    if (marked) {
        sortMarks(parts.items);
        parts.items.len = try combine(font, engine, parts.items);
    }
    if (engine == .universal) universal.passNonjoiners(parts.items);
}

fn propertyOf(engine: Engine, scalar: u21) Property {
    return if (engine == .universal) .universal(scalar) else .of(scalar);
}

// Whether a character that is no mark belongs to the one before it.
fn extends(scalar: u21) bool {
    return scalar == 0x200d or scalar >= 0x1f3fb and scalar <= 0x1f3ff;
}

// Splits as far as the font has the parts, even if it has the whole.
fn splitInto(
    font: anytype,
    engine: Engine,
    scalar: u21,
    cluster: u32,
    parts: *std.ArrayList(Part),
) !bool {
    const pair = syllable.split(scalar) orelse return false;
    if (try font.glyphIndex(pair[1]) == 0) return false;
    if (!try splitInto(font, engine, pair[0], cluster, parts)) {
        if (try font.glyphIndex(pair[0]) == 0) return false;
        try parts.appendBounded(.{
            .scalar = pair[0],
            .cluster = cluster,
            .property = propertyOf(engine, pair[0]),
        });
    }
    try parts.appendBounded(.{
        .scalar = pair[1],
        .cluster = cluster,
        .property = propertyOf(engine, pair[1]),
    });
    return true;
}

fn sortMarks(parts: []Part) void {
    var start: usize = 0;
    while (start < parts.len) : (start += 1) {
        const rest = parts[start..];
        const len = for (rest, 0..) |part, i| {
            if (part.property.class == 0) break i;
        } else rest.len;
        // HarfBuzz leaves longer stacks alone too.
        if (len <= 32) std.sort.insertion(Part, rest[0..len], {}, struct {
            fn lessThan(_: void, a: Part, b: Part) bool {
                return a.property.class < b.property.class;
            }
        }.lessThan);
        start += len;
    }
}

// Form the few letters that fonts draw whole. Returns how many parts remain.
fn combine(font: anytype, engine: Engine, parts: []Part) !usize {
    if (parts.len == 0) return 0;
    var starter: usize = 0;
    var kept: usize = 1;
    for (parts[1..]) |part| {
        if (part.property.combines and
            (starter == kept - 1 or parts[kept - 1].property.class < part.property.class))
        {
            if (syllable.combine(parts[starter].scalar, part.scalar)) |whole| {
                if (try font.glyphIndex(whole) != 0) {
                    parts[starter].scalar = whole;
                    parts[starter].property = propertyOf(engine, whole);
                    continue;
                }
            }
        }
        parts[kept] = part;
        if (part.property.class == 0) starter = kept;
        kept += 1;
    }
    return kept;
}

// Whether a letter and a sign look like another letter. See the tables of
// invalid sequences in Microsoft's Universal Shaping Engine specification.
fn misleads(script: Script, letter: u21, sign: u21) bool {
    return switch (script) {
        .Devanagari => switch (letter) {
            0x905 => switch (sign) {
                0x93a, 0x93b, 0x93e, 0x945, 0x946, 0x949...0x94c, 0x94f, 0x956, 0x957 => true,
                else => false,
            },
            0x906 => sign == 0x93a or sign >= 0x945 and sign <= 0x948,
            0x909 => sign == 0x941,
            0x90f => sign >= 0x945 and sign <= 0x947,
            else => false,
        },
        .Bengali => switch (letter) {
            0x985 => sign == 0x9be,
            0x98b => sign == 0x9c3,
            0x98c => sign == 0x9e2,
            else => false,
        },
        .Gurmukhi => switch (letter) {
            0xa05 => sign == 0xa3e or sign == 0xa48 or sign == 0xa4c,
            0xa72 => sign == 0xa3f or sign == 0xa40 or sign == 0xa47,
            0xa73 => sign == 0xa41 or sign == 0xa42 or sign == 0xa4b,
            else => false,
        },
        .Gujarati => switch (letter) {
            0xa85 => switch (sign) {
                0xabe, 0xac5, 0xac7...0xac9, 0xacb, 0xacc => true,
                else => false,
            },
            0xac5 => sign == 0xabe,
            else => false,
        },
        .Oriya => switch (letter) {
            0xb05 => sign == 0xb3e,
            0xb0f, 0xb13 => sign == 0xb57,
            else => false,
        },
        .Tamil => letter == 0xb85 and sign == 0xbc2,
        .Telugu => switch (letter) {
            0xc12 => sign == 0xc4c or sign == 0xc55,
            0xc3f, 0xc46, 0xc4a => sign == 0xc55,
            else => false,
        },
        .Kannada => switch (letter) {
            0xc89, 0xc8b => sign == 0xcbe,
            0xc92 => sign == 0xccc,
            else => false,
        },
        .Malayalam => switch (letter) {
            0xd07, 0xd09 => sign == 0xd57,
            0xd0e => sign == 0xd46,
            0xd12 => sign == 0xd3e or sign == 0xd57,
            else => false,
        },
        .Sinhala => switch (letter) {
            0xd85 => sign >= 0xdcf and sign <= 0xdd1,
            0xd8b, 0xd8f, 0xd94 => sign == 0xddf,
            0xd8d => sign == 0xdd8,
            0xd91 => sign == 0xdca or sign == 0xdd9 or sign == 0xdda or
                sign >= 0xddc and sign <= 0xdde,
            else => false,
        },
        else => false,
    };
}

/// What reordering needs to know about a font. Null glyphs are missing.
pub const Shaping = struct {
    script: Script,
    engine: Engine,
    /// Written for the script's first tag, with the virama after a letter.
    old: bool,
    virama: u16,
    circle: u16,
    rphf: bool,
    pref: bool,
    /// Whether syllables take a form from their place in the word.
    forms: bool,

    /// Returns null for a font that treats the script like Latin, or an Indian
    /// one that expects the Universal Shaping Engine.
    pub fn init(
        font: anytype,
        script: Script,
        table: ?layout.Table,
        plan: *const layout.Plan,
        requested: []const Feature,
    ) !?Shaping {
        const engine = engineOf(script).?;
        const own_tag = [1]layout.Tag{scriptTag(script)};
        const all = tags(script) orelse &own_tag;
        const chosen = if (table) |rules| try layout.chooseScript(rules, all) else null;
        if (chosen) |tag| {
            const ordered = if (engine == .indic) all[1..] else all[0..1];
            const known = for (ordered) |candidate| {
                if (std.mem.eql(u8, &tag, &candidate)) break true;
            } else script == .Khmer or std.mem.eql(u8, &tag, "dflt");
            if (!known) return null;
        }
        var self: Shaping = .{
            .script = script,
            .engine = engine,
            .old = if (chosen) |tag| tag[3] != '2' else true,
            .virama = if (engine == .indic) try font.glyphIndex(Config.of(script).virama) else 0,
            .circle = try font.glyphIndex(0x25cc),
            .rphf = false,
            .pref = false,
            .forms = false,
        };
        for (requested, 0..) |feature, i| {
            if (!plan.offered.isSet(i)) continue;
            if (std.mem.eql(u8, &feature.tag, "rphf")) self.rphf = true;
            if (std.mem.eql(u8, &feature.tag, "pref")) self.pref = true;
            // Scripts whose letters join have forms of their own.
            if (engine == .universal and feature.stage == universal.Stage.joined_forms and
                !arabic.joins(script))
            {
                self.forms = true;
            }
        }
        return self;
    }
};

/// Like gsub.apply, for glyphs that carry their categories and places.
/// `starts` tells whether the text before the run ends a word.
pub fn apply(
    shaping: *const Shaping,
    plan: *const layout.Plan,
    definitions: layout.Definitions,
    run: Buffer,
    starts: bool,
) Error!Buffer {
    var host: gsub.Substituter = .{ .matcher = .init(.gsub, plan, definitions, run) };
    try matcher.execute(&host, plan.stages(0, 1));
    switch (shaping.engine) {
        .khmer => {
            try findSyllables(&host.matcher, .khmer);
            try reorderOnce(&host.matcher.run, shaping.circle, 0, khmer.reorder);
            try matcher.execute(&host, plan.stages(2, khmer.last_stage));
            return host.matcher.run;
        },
        .burmese => {
            try findSyllables(&host.matcher, .burmese);
            try matcher.execute(&host, plan.stages(2, 2));
            try reorderOnce(&host.matcher.run, shaping.circle, 0, burmese.reorder);
            try matcher.execute(&host, plan.stages(3, burmese.last_stage));
            return host.matcher.run;
        },
        .universal => {
            const stage = universal.Stage;
            const buffer = &host.matcher.run;
            try findSyllables(&host.matcher, .universal);
            universal.selectReph(buffer);
            if (shaping.forms) universal.selectForms(buffer);
            try matcher.execute(&host, plan.stages(stage.first_forms, stage.first_forms));
            universal.forget(buffer.slice());
            try matcher.execute(&host, plan.stages(stage.rphf, stage.rphf));
            universal.recordReph(buffer);
            universal.forget(buffer.slice());
            try matcher.execute(&host, plan.stages(stage.pref, stage.pref));
            universal.recordPrebase(buffer);
            try matcher.execute(&host, plan.stages(stage.last_forms, stage.last_forms));
            try reorderOnce(buffer, shaping.circle, arabic.Form.masks, universal.reorder);
            try matcher.execute(&host, plan.stages(stage.joined_forms, stage.last));
            return buffer.*;
        },
        .indic => {},
    }
    try findSyllables(&host.matcher, .indic);
    try matcher.execute(&host, plan.stages(2, 2));
    var shaper: Shaper = .{
        .host = &host,
        .font = shaping,
        .config = .of(shaping.script),
        .starts = starts,
    };
    try shaper.reorder();
    try matcher.execute(&host, plan.stages(Stage.first_forms, Stage.last_forms));
    try shaper.finish();
    try matcher.execute(&host, plan.stages(last_stage, last_stage));
    return host.matcher.run;
}

fn findSyllables(m: *matcher.Matcher, grammar: syllable.Grammar) Error!void {
    var rest = m.run.slice();
    var serial: u4 = 1;
    while (rest.len > 0) {
        const found = syllable.next(grammar, rest, struct {
            fn category(glyph: Glyph) Category {
                return glyph.category;
            }
        }.category);
        try m.spend(found.work);
        const current = rest[0..found.len];
        rest = rest[found.len..];
        // A joiner that starts the run belongs to no syllable.
        if (found.kind == .none) continue;
        for (current) |*glyph| glyph.syllable = .{ .kind = found.kind, .serial = serial };
        serial = if (serial == 15) 1 else serial + 1;
    }
}

pub fn nextSyllable(glyphs: []const Glyph, start: usize) usize {
    for (glyphs[start..], start..) |glyph, i|
        if (glyph.syllable != glyphs[start].syllable) return i;
    return glyphs.len;
}

// Some steps take quadratic time. No word comes near this.
const syllable_max = 127;

fn reorderOnce(
    run: *Buffer,
    circle: u16,
    kept_masks: u16,
    comptime reorder: fn (*Buffer, usize, usize) void,
) Error!void {
    // The features of the first stages are done with their masks.
    for (run.slice()) |*glyph| glyph.mask &= kept_masks;
    try addCircles(run, circle);
    var start: usize = 0;
    while (start < run.len) {
        const end = nextSyllable(run.slice(), start);
        if (end - start > syllable_max) return error.LayoutTooComplex;
        if (run.items[start].syllable.kind != .other) reorder(run, start, end);
        start = end;
    }
    run.survey();
}

// Give each syllable that lacks a letter a circle to hold its signs.
fn addCircles(run: *Buffer, circle: u16) Error!void {
    if (circle == 0) return;
    for (run.slice()) |glyph| {
        if (glyph.syllable.kind == .broken) break;
    } else return;
    var last: syllable.Syllable = .none;
    while (run.index < run.len) {
        const glyph = run.current().*;
        if (glyph.syllable == last or glyph.syllable.kind != .broken) {
            run.step();
            continue;
        }
        last = glyph.syllable;
        while (run.index < run.len and run.current().syllable == last and
            run.current().category == .repha)
        {
            run.step();
        }
        // Without a class, so no rule skips it.
        try run.insert(.{
            .id = circle,
            .cluster = glyph.cluster,
            .mask = glyph.mask,
            .syllable = last,
            .category = .dotted_circle,
        });
    }
    run.finish();
}

// Rules can form a ligature of any category, so trust none of them.
fn is(glyph: *const Glyph, comptime categories: []const Category) bool {
    return !glyph.props.ligated and was(glyph, categories);
}

fn was(glyph: *const Glyph, comptime categories: []const Category) bool {
    return inline for (categories) |category| {
        if (glyph.category == category) break true;
    } else false;
}

/// Letters, and whatever can stand in for one.
pub fn isLetter(glyph: *const Glyph) bool {
    return is(
        glyph,
        &.{ .consonant, .stacked, .ra, .medial, .vowel, .placeholder, .dotted_circle },
    );
}

fn isJoiner(glyph: *const Glyph) bool {
    return is(glyph, &.{ .joiner, .nonjoiner });
}

fn isMatra(glyph: *const Glyph) bool {
    return was(glyph, &.{ .matra, .matra_post, .vowel_before });
}

fn formed(glyph: *const Glyph) bool {
    return glyph.props.ligated and !glyph.props.multiplied;
}

/// Move one glyph and shift those between.
pub fn move(glyphs: []Glyph, from: usize, to: usize) void {
    if (from < to) {
        std.mem.rotate(Glyph, glyphs[from .. to + 1], 1);
    } else {
        std.mem.rotate(Glyph, glyphs[to .. from + 1], from - to);
    }
}

/// Several signs on the left read from the letter outward. Keep the marks of
/// each one behind it.
pub fn flipMatras(glyphs: []Glyph) void {
    const first = for (glyphs, 0..) |*glyph, i| {
        if (glyph.place == .pre_matra) break i;
    } else return;
    var last = glyphs.len - 1;
    while (glyphs[last].place != .pre_matra) last -= 1;
    if (first == last) return;
    const signs = glyphs[first .. last + 1];
    std.mem.reverse(Glyph, signs);
    var start: usize = 0;
    for (signs, 1..) |*glyph, end| {
        if (!isMatra(glyph)) continue;
        std.mem.reverse(Glyph, signs[start..end]);
        start = end;
    }
}

fn before(a: Place, b: Place) bool {
    return @backingInt(a) < @backingInt(b);
}

const Shaper = struct {
    host: *gsub.Substituter,
    font: *const Shaping,
    config: Config,
    starts: bool,

    fn buffer(self: *Shaper) *Buffer {
        return &self.host.matcher.run;
    }

    // Put each syllable in the order that the font's basic forms expect.
    fn reorder(self: *Shaper) Error!void {
        const run = self.buffer();
        for (run.slice()) |*glyph| {
            // The features of the first stages are done with their masks.
            glyph.mask = 0;
            if (glyph.place == .base and self.font.virama != 0)
                glyph.place = try self.placeOf(glyph.id);
        }
        try addCircles(run, self.font.circle);
        var start: usize = 0;
        while (start < run.len) {
            const end = nextSyllable(run.slice(), start);
            if (end - start > syllable_max) return error.LayoutTooComplex;
            switch (run.items[start].syllable.kind) {
                .consonant, .vowel, .standalone, .broken => try self.reorderSyllable(start, end),
                .none, .symbol, .other => {},
            }
            start = end;
        }
        run.survey();
    }

    // Where a letter goes when it isn't the base, by what the font can make of
    // it. Some fonts keep the old order of virama and letter in new rules.
    fn placeOf(self: *Shaper, id: u16) Error!Place {
        const virama = self.font.virama;
        const pairs = [2][2]u16{ .{ virama, id }, .{ id, virama } };
        for ([_]struct { u8, Place }{
            .{ Stage.blwf, .below },
            .{ Stage.vatu, .below },
            .{ Stage.pstf, .post },
            .{ Stage.pref, .post },
        }) |form| {
            for (&pairs) |*pair| if (try self.would(form[0], pair)) return form[1];
        }
        return .base;
    }

    fn would(self: *Shaper, stage: u8, ids: []const u16) Error!bool {
        // Old fonts and Malayalam ones judge a letter by its surroundings.
        return self.host.would(stage, ids, !self.font.old and self.font.script != .Malayalam);
    }

    const Base = struct { index: usize, reph: bool };

    // The base is the last letter without a form below or after another.
    fn findBase(self: *Shaper, glyphs: []const Glyph) Error!Base {
        var base = glyphs.len;
        var limit: usize = 0;
        var reph = false;
        const from = self.config.reph_from;
        if (from == .character) {
            reph = glyphs[0].category == .repha;
            limit = @intFromBool(reph);
        } else if (self.font.rphf and glyphs.len >= 3 and
            (if (from == .pair) !isJoiner(&glyphs[2]) else glyphs[2].category == .joiner))
        {
            const ids = [3]u16{ glyphs[0].id, glyphs[1].id, glyphs[2].id };
            reph = try self.would(Stage.rphf, ids[0..2]) or
                from == .joiner and try self.would(Stage.rphf, &ids);
            if (reph) limit = 2;
        }
        if (reph) {
            while (limit < glyphs.len and isJoiner(&glyphs[limit])) limit += 1;
            base = 0;
        }
        var i = glyphs.len;
        var below = false;
        while (true) {
            i -= 1;
            const glyph = &glyphs[i];
            if (isLetter(glyph)) {
                base = i;
                if (glyph.place != .below and (glyph.place != .post or below)) break;
                if (glyph.place == .below) below = true;
            } else if (i > 0 and glyph.category == .joiner and glyphs[i - 1].category == .virama) {
                // This asks for a half form before it.
                break;
            }
            if (i <= limit) break;
        }
        // Without another letter, ra itself is the base.
        if (reph and base == 0 and limit <= 2) reph = false;
        return .{ .index = base, .reph = reph };
    }

    fn reorderSyllable(self: *Shaper, start: usize, end: usize) Error!void {
        const run = self.buffer();
        const glyphs = run.items[start..end];
        if (self.font.script == .Kannada and glyphs.len >= 3 and
            is(&glyphs[0], &.{.ra}) and is(&glyphs[1], &.{.virama}) and is(&glyphs[2], &.{.joiner}))
        {
            // Older text puts the joiner that prevents a reph last.
            run.merge(start + 1, start + 3);
            std.mem.swap(Glyph, &glyphs[1], &glyphs[2]);
        }
        const found = try self.findBase(glyphs);
        for (glyphs[0..found.index]) |*glyph| {
            if (before(.pre_base, glyph.place)) glyph.place = .pre_base;
        }
        if (found.index < glyphs.len) glyphs[found.index].place = .base;
        if (found.reph) glyphs[0].place = .reph;
        if (self.font.old) self.moveVirama(glyphs, found.index);
        attachMarks(glyphs, found.index);
        self.selectForms(glyphs, self.sort(start, end));
        if (self.font.pref) try self.selectPrebase(glyphs);
        for (glyphs[1..], 1..) |*glyph, i| {
            if (!is(glyph, &.{.nonjoiner})) continue;
            var j = i;
            while (true) {
                j -= 1;
                glyphs[j].mask &= ~@as(u16, Mask.half);
                if (j == 0 or isLetter(&glyphs[j])) break;
            }
        }
    }

    // Old fonts want the first virama after the base behind the last letter.
    fn moveVirama(self: *Shaper, glyphs: []Glyph, base: usize) void {
        const once = self.font.script == .Kannada;
        if (base >= glyphs.len) return;
        const from = for (glyphs[base + 1 ..], base + 1..) |*glyph, i| {
            if (glyph.category == .virama) break i;
        } else return;
        var to = glyphs.len - 1;
        while (to > from) : (to -= 1) {
            if (isLetter(&glyphs[to]) or once and glyphs[to].category == .virama) break;
        }
        if (to > from and glyphs[to].category != .virama) move(glyphs, from, to);
    }

    // Marks and joiners move with the glyph before them.
    fn attachMarks(glyphs: []Glyph, base: usize) void {
        var last: Place = .start;
        for (glyphs, 0..) |*glyph, i| {
            if (was(glyph, &.{ .joiner, .nonjoiner, .nukta, .register, .medial, .virama })) {
                glyph.place = last;
                if (glyph.category != .virama or last != .pre_matra) continue;
                // A virama stays behind when its vowel sign moves to the left.
                var j = i;
                while (j > 0) : (j -= 1) if (glyphs[j - 1].place != .pre_matra) {
                    glyph.place = glyphs[j - 1].place;
                    break;
                };
            } else if (glyph.place != .modifier) {
                if (glyph.category == .matra_post and i > 0 and
                    glyphs[i - 1].category == .modifier)
                {
                    glyphs[i - 1].place = glyph.place;
                }
                last = glyph.place;
            }
        }
        // Letters after the base own what comes between them.
        var after = base;
        for (base + 1..@max(glyphs.len, base + 1)) |i| {
            if (isLetter(&glyphs[i])) {
                for (glyphs[after + 1 .. i]) |*glyph| {
                    if (before(glyph.place, .modifier)) glyph.place = glyphs[i].place;
                }
                after = i;
            } else if (isMatra(&glyphs[i])) after = i;
        }
    }

    // Sort by place. Returns the new position of the base.
    fn sort(self: *Shaper, start: usize, end: usize) usize {
        const run = self.buffer();
        const glyphs = run.items[start..end];
        const own = glyphs[0].syllable;
        // Remember where each glyph came from.
        for (glyphs, 0..) |*glyph, i| glyph.syllable = @bitCast(@as(u8, @intCast(i)));
        std.sort.insertion(Glyph, glyphs, {}, struct {
            fn lessThan(_: void, a: Glyph, b: Glyph) bool {
                return before(a.place, b.place);
            }
        }.lessThan);
        const base = for (glyphs, 0..) |*glyph, i| {
            if (glyph.place == .base) break i;
        } else glyphs.len;
        flipMatras(glyphs[0..base]);
        // Glyphs that traded places after the base share a cluster. finish
        // does the same for the ones before.
        if (self.font.old) run.merge(start + base, end) else for (base..glyphs.len) |i| {
            var min = i;
            var max = i;
            var j: usize = @as(u8, @bitCast(glyphs[i].syllable));
            if (j == 255) continue;
            while (j != i) {
                min = @min(min, j);
                max = @max(max, j);
                const following: u8 = @bitCast(glyphs[j].syllable);
                glyphs[j].syllable = @bitCast(@as(u8, 255));
                j = following;
            }
            run.merge(start + @max(base, min), start + max + 1);
        }
        for (glyphs) |*glyph| glyph.syllable = own;
        return base;
    }

    fn selectForms(self: *Shaper, glyphs: []Glyph, base: usize) void {
        for (glyphs) |*glyph| {
            if (glyph.place != .reph) break;
            glyph.mask |= Mask.rphf;
        }
        const below = !self.font.old and self.config.below_before_base;
        for (glyphs[0..base]) |*glyph|
            glyph.mask |= if (below) Mask.half | Mask.blwf else Mask.half;
        if (base < glyphs.len) {
            for (glyphs[base + 1 ..]) |*glyph| glyph.mask |= Mask.blwf | Mask.abvf | Mask.pstf;
        }
        if (!self.font.old or self.font.script != .Devanagari) return;
        // Old fonts hang a ra below half letters too, unless a joiner asks for
        // its eyelash form.
        for (1..@max(base, 1)) |i| {
            if (glyphs[i - 1].category != .ra or glyphs[i].category != .virama) continue;
            if (i + 1 != base and glyphs[i + 1].category == .joiner) continue;
            glyphs[i - 1].mask |= Mask.blwf;
            glyphs[i].mask |= Mask.blwf;
        }
    }

    // Find a ra that the font draws before the base.
    fn selectPrebase(self: *Shaper, glyphs: []Glyph) Error!void {
        const base = for (glyphs, 0..) |*glyph, i| {
            if (glyph.place == .base) break i;
        } else return;
        if (base + 2 >= glyphs.len) return;
        for (base + 1..glyphs.len - 1) |i| {
            if (!try self.would(Stage.pref, &.{ glyphs[i].id, glyphs[i + 1].id })) continue;
            glyphs[i].mask |= Mask.pref;
            glyphs[i + 1].mask |= Mask.pref;
            return;
        }
    }

    // Move signs and reph to where the formed letters leave room for them.
    fn finish(self: *Shaper) Error!void {
        const run = self.buffer();
        var start: usize = 0;
        while (start < run.len) {
            const end = nextSyllable(run.slice(), start);
            try self.host.matcher.spend(end - start);
            self.finishSyllable(start, end);
            start = end;
        }
        run.survey();
    }

    fn finishSyllable(self: *Shaper, start: usize, end: usize) void {
        const run = self.buffer();
        const glyphs = run.items[start..end];
        if (self.font.virama != 0) for (glyphs) |*glyph| {
            // Fonts take ligatures apart again to get the virama back.
            if (glyph.id != self.font.virama or !glyph.props.ligated or !glyph.props.multiplied)
                continue;
            glyph.category = .virama;
            glyph.props.ligated = false;
            glyph.props.multiplied = false;
        };
        var prebase = self.font.pref;
        var base = self.findFinalBase(glyphs, &prebase);
        if (glyphs.len > 1 and base > 0) base = self.moveMatras(start, glyphs, base);
        if (glyphs.len > 1 and glyphs[0].place == .reph and
            (glyphs[0].category == .repha) != formed(&glyphs[0]))
        {
            const to = self.rephTarget(glyphs, base);
            run.merge(start, start + to + 1);
            move(glyphs, 0, to);
            if (base > 0 and base <= to) base -= 1;
        }
        if (prebase and base + 1 < glyphs.len) self.movePrebase(start, glyphs, base);
        const first = if (start == 0) self.starts else !run.items[start - 1].props.word;
        if (glyphs[0].place == .pre_matra and first) glyphs[0].mask |= Mask.init;
    }

    fn findFinalBase(self: *Shaper, glyphs: []Glyph, prebase: *bool) usize {
        const end = glyphs.len;
        var base = for (glyphs, 0..) |*glyph, i| {
            if (!before(glyph.place, .base)) break i;
        } else end;
        if (base < end) blk: {
            if (prebase.*) {
                const candidate = for (glyphs[base + 1 ..], base + 1..) |*glyph, i| {
                    if (glyph.mask & Mask.pref != 0) break i;
                } else end;
                if (candidate < end and !formed(&glyphs[candidate])) {
                    // The font left the ra alone, so it holds the base.
                    base = candidate;
                    while (base < end and is(&glyphs[base], &.{.virama})) base += 1;
                    prebase.* = false;
                    if (base == end) break :blk;
                    glyphs[base].place = .base;
                }
            }
            if (self.font.script == .Malayalam) base = skipBelow(glyphs, base);
            if (base > 0 and before(.base, glyphs[base].place)) base -= 1;
        }
        if (base == end and base > 0 and is(&glyphs[base - 1], &.{.joiner})) base -= 1;
        if (base < end) while (base > 0 and is(
            &glyphs[base],
            &.{ .nukta, .virama },
        )) : (base -= 1) {};
        return base;
    }

    // Pass over the letters after a virama that got no form below the base.
    fn skipBelow(glyphs: []Glyph, first: usize) usize {
        var base = first;
        var i = first + 1;
        while (i < glyphs.len) : (i += 1) {
            while (i < glyphs.len and isJoiner(&glyphs[i])) i += 1;
            if (i == glyphs.len or !is(&glyphs[i], &.{.virama})) break;
            i += 1;
            while (i < glyphs.len and isJoiner(&glyphs[i])) i += 1;
            if (i < glyphs.len and isLetter(&glyphs[i]) and glyphs[i].place == .below) {
                base = i;
                glyphs[base].place = .base;
            }
        }
        return base;
    }

    // These scripts write a visible virama as part of a letter.
    fn hasHalves(self: *const Shaper) bool {
        return self.font.script != .Malayalam and self.font.script != .Tamil;
    }

    // Bring vowel signs on the left next to the base, or to the last virama
    // that stays visible. Returns the new position of the base.
    fn moveMatras(self: *Shaper, start: usize, glyphs: []Glyph, first: usize) usize {
        const run = self.buffer();
        var base = first;
        var to = if (base == glyphs.len) base - 2 else base - 1;
        if (self.hasHalves()) while (true) {
            while (to > 0 and !is(&glyphs[to], &.{ .matra, .matra_post, .virama })) to -= 1;
            if (!is(&glyphs[to], &.{.virama}) or glyphs[to].place == .pre_matra) {
                to = 0;
                break;
            }
            // A joiner makes a half letter, so keep looking.
            if (to + 1 == glyphs.len or glyphs[to + 1].category != .joiner or to == 0) break;
            to -= 1;
        };
        const end = start + @min(glyphs.len, first + 1);
        if (to > 0 and glyphs[to].place != .pre_matra) {
            var i = to;
            while (i > 0) : (i -= 1) {
                if (glyphs[i - 1].place != .pre_matra) continue;
                if (i - 1 < base and base <= to) base -= 1;
                move(glyphs, i - 1, to);
                run.merge(start + to, start + @min(glyphs.len, base + 1));
                to -= 1;
            }
        } else for (glyphs[0..base], start..) |*glyph, i| if (glyph.place == .pre_matra) {
            run.merge(i, end);
            break;
        };
        return base;
    }

    // Behind the first visible virama and its joiner.
    fn afterVirama(glyphs: []const Glyph, base: usize) ?usize {
        for (1..@max(base, 1)) |i| {
            if (!is(&glyphs[i], &.{.virama})) continue;
            return if (i + 1 < base and isJoiner(&glyphs[i + 1])) i + 1 else i;
        }
        return null;
    }

    fn rephTarget(self: *const Shaper, glyphs: []const Glyph, base: usize) usize {
        if (afterVirama(glyphs, base)) |to| return to;
        var to = base;
        switch (self.config.reph) {
            .after_main => {
                while (to + 1 < glyphs.len and !before(.after_main, glyphs[to + 1].place)) to += 1;
                if (to < glyphs.len) return to;
            },
            .after_sub => {
                while (to + 1 < glyphs.len) : (to += 1) switch (glyphs[to + 1].place) {
                    .post, .after_post, .modifier => break,
                    else => {},
                };
                if (to < glyphs.len) return to;
            },
            .before_sub, .before_post, .after_post => {},
        }
        to = glyphs.len - 1;
        while (to > 0 and glyphs[to].place == .modifier) to -= 1;
        if (is(&glyphs[to], &.{.virama})) {
            // Stay before a virama that follows a vowel sign, so that the font
            // can join the reph with the sign.
            const last = to;
            for (base + 1..@max(last, base + 1)) |i| {
                if (i < to and isMatra(&glyphs[i])) to -= 1;
            }
        }
        return to;
    }

    fn movePrebase(self: *Shaper, start: usize, glyphs: []Glyph, base: usize) void {
        const from = for (glyphs[base + 1 ..], base + 1..) |*glyph, i| {
            if (glyph.mask & Mask.pref != 0) break i;
        } else return;
        if (!formed(&glyphs[from])) return;
        var to = base;
        if (self.hasHalves()) {
            while (to > 0 and !is(&glyphs[to - 1], &.{ .matra, .matra_post, .virama })) to -= 1;
        }
        if (to > 0 and is(&glyphs[to - 1], &.{.virama}) and isJoiner(&glyphs[to])) to += 1;
        self.buffer().merge(start + to, start + from + 1);
        move(glyphs, from, to);
    }
};
