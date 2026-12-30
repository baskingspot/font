//! One horizontal run at a time. The caller owns run segmentation and bidi ordering.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const maxInt = std.math.maxInt;
const Allocator = std.mem.Allocator;
const readInt = std.mem.readInt;
const testing = std.testing;
const Utf8View = std.unicode.Utf8View;
const builtin = @import("builtin");

const bidi = @import("text").bidi;
const segment = @import("text").segment;
const unicode = @import("text").unicode;

const arabic = @import("arabic.zig");
const GlyphBuffer = @import("buffer.zig").Buffer;
const Item = @import("buffer.zig").Glyph;
const deltas = @import("deltas.zig");
const gposApply = @import("gpos.zig").apply;
const GposDirection = @import("gpos.zig").Direction;
const gposFinish = @import("gpos.zig").finish;
const GposPosition = @import("gpos.zig").Position;
const Scale = @import("gpos.zig").Scale;
const gposScaled = @import("gpos.zig").scaled;
const gsubApply = @import("gsub.zig").apply;
const gsubClassify = @import("gsub.zig").classify;
const indic = @import("indic.zig");
const kernApply = @import("kern.zig").apply;
const layout = @import("layout.zig");
const mark_fallback = @import("mark_fallback.zig");
const normalize = @import("normalize.zig");
const FontFace = @import("opentype.zig").Font;
const scriptIsMark = @import("script.zig").isMark;
const scriptIsPlain = @import("script.zig").isPlain;
const ScriptIterator = @import("script.zig").Iterator;
const scriptTag = @import("script.zig").tag;
const variation = @import("variation.zig");

pub const Language = @import("language.zig").Language;
pub const Script = @import("script.zig").Script;
pub const Axis = variation.Axis;

const Shaper = @This();

face: FontFace,
gsub: ?layout.Table,
gpos: ?layout.Table,
gdef: ?[]const u8,
kern: ?[]const u8,
/// The font also has Graphite or Apple rules, which we don't read.
other_rules: bool,
hvar: ?deltas.Hvar,
store: ?deltas.Store,
mvar: deltas.Mvar,
/// Set for a variable font with metrics that vary. unitMetrics reads the rest.
mvar_table: ?[]const u8,
axes: usize,
normalized: [variation.max_axes]i16,

glyphs: std.ArrayList(Item),
joining: std.ArrayList(arabic.Item),
parts: std.ArrayList(indic.Part),
positions: std.ArrayList(GposPosition),
// One line can mix kanji, both kana, Latin, digits and a second alphabet. Each
// plan allocates about 100 bytes per lookup on first use.
plans: [8]?*Plan,
next_plan: u3,

const Feature = layout.Feature;

/// Features that apply to some glyphs only. The first eight bits belong to the
/// features of a script.
const Mask = struct {
    const frac = 1 << 8;
    const numr = 1 << 9;
    const dnom = 1 << 10;
    /// Glyphs whose character has no mirror image.
    const rtlm = 1 << 11;
    /// Everything in Korean text except the parts of a syllable.
    const whole = 1 << 12;
};

fn features(
    comptime stage: u8,
    comptime past: Feature.Past,
    comptime tags: []const *const [4]u8,
) [tags.len]Feature {
    var list: [tags.len]Feature = undefined;
    for (&list, tags) |*feature, tag| feature.* = .{ .tag = tag.*, .stage = stage, .past = past };
    return list;
}

fn masked(
    comptime stage: u8,
    comptime past: Feature.Past,
    comptime tag: *const [4]u8,
    comptime mask: u16,
) [1]Feature {
    return .{.{ .tag = tag.*, .stage = stage, .mask = mask, .past = past }};
}

// HarfBuzz's horizontal defaults. GSUB runs rvrn in a stage of its own.
fn leading(comptime direction: Direction) []const Feature {
    const mirrors = if (direction == .ltr)
        features(1, .{}, &.{ "ltra", "ltrm" })
    else
        features(1, .{}, &.{"rtla"}) ++ masked(1, .{}, "rtlm", Mask.rtlm);
    return &(features(0, .{}, &.{"rvrn"}) ++ mirrors ++
        masked(
            1,
            .{},
            "frac",
            Mask.frac,
        ) ++ masked(1, .{}, "numr", Mask.numr) ++ masked(1, .{}, "dnom", Mask.dnom) ++
        [_]Feature{.{ .tag = "rand".*, .stage = 1, .value = Feature.random }} ++
        features(1, .{}, &.{ "trak", "Harf", "HARF" }));
}

fn trailing(comptime stage: u8) []const Feature {
    return &(features(
        stage,
        .{},
        &.{ "Buzz", "BUZZ", "abvm", "blwm", "curs", "dist", "kern", "rclt" },
    ) ++
        features(stage, .{ .nonjoiner = false, .joiner = false }, &.{ "mark", "mkmk" }));
}

fn defaults(comptime direction: Direction) []const Feature {
    return leading(direction) ++ trailing(1) ++ features(
        1,
        .{},
        &.{ "ccmp", "locl", "rlig", "clig", "liga", "calt" },
    );
}

// Korean fonts can repeat their rules for the parts of a syllable in calt.
// HarfBuzz keeps it from those parts.
fn hangulDefaults(comptime direction: Direction) []const Feature {
    const all = defaults(direction);
    return all[0 .. all.len - 1] ++ masked(1, .{}, "calt", Mask.whole);
}

fn isJamo(scalar: u21) bool {
    return switch (scalar) {
        0x1100...0x11ff, 0xa960...0xa97c, 0xd7b0...0xd7c6, 0xd7cb...0xd7fb => true,
        else => false,
    };
}

// HarfBuzz turns liga off, because the rules of most of these scripts do its
// work.
fn syllableDefaults(
    comptime direction: Direction,
    comptime engine: indic.Engine,
) []const Feature {
    const last = indic.lastStage(engine);
    const list = leading(direction) ++ indic.featuresOf(engine) ++ trailing(last) ++
        features(last, .{}, &.{ "rlig", "clig", "calt", "liga" });
    return if (engine == .burmese or engine == .universal) list else list[0 .. list.len - 1];
}

// Arabic applies its features one after the other. A joiner also keeps
// ligatures apart. HarfBuzz groups calt with the final stage if the font has
// rclt, and with rlig for Syriac.
fn arabicDefaults(
    comptime direction: Direction,
    comptime script: Script,
    comptime has_rclt: bool,
) []const Feature {
    const apart: Feature.Past = .{ .joiner = false };
    var list: []const Feature = leading(direction) ++ features(1, .{}, &.{"stch"}) ++
        features(2, apart, &.{ "ccmp", "locl" });
    var stage = 3;
    for ([_]arabic.Form{ .isol, .fina, .fin2, .fin3, .medi, .med2, .init }) |form| {
        // Only a Syriac letter takes fin2, fin3 or med2.
        if (script == .Arabic and @tagName(form)[3] < 'a') continue;
        list = list ++ masked(stage, apart, @tagName(form), form.mask());
        stage += 1;
    }
    const calt = if (script == .Arabic) stage + 1 else stage;
    const final = if (has_rclt) calt else calt + 1;
    return list ++ features(stage, apart, &.{"rlig"}) ++ features(calt, apart, &.{"calt"}) ++
        features(final, apart, &.{ "liga", "clig", "mset" }) ++ trailing(final);
}

/// One of a font's optional features for a whole run. Zero turns it off. For
/// a feature with several forms, choose one of them from one.
// ast-grep-ignore: public-struct-field-default -- options bag: feature setting
pub const Setting = struct { tag: [4]u8, value: u8 = 1 };

/// Choices that text leaves open. The default adds no work.
// ast-grep-ignore: public-struct-field-default -- options bag: shaping choices
pub const Style = struct {
    /// Borrowed while shaping. The last setting of a feature wins.
    features: []const Setting = &.{},
    language: Language = .empty,

    /// More features than a run can set.
    pub const features_max = 16;

    pub fn eql(a: Style, b: Style) bool {
        if (a.features.len != b.features.len or !std.meta.eql(a.language, b.language)) return false;
        for (a.features, b.features) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};

fn withoutLiga(script: Script) bool {
    const engine = indic.engineOf(script) orelse return false;
    return engine == .indic or engine == .khmer;
}

// Like HarfBuzz, let a setting replace a default for every glyph, but keep the
// stage it runs in. Others join the last stage.
fn customize(
    storage: *[128]Feature,
    standard: []const Feature,
    script: Script,
    settings: []const Setting,
) []const Feature {
    @memcpy(storage[0..standard.len], standard);
    var count = standard.len;
    const last = standard[count - 1].stage;
    for (settings) |setting| {
        if (withoutLiga(script) and std.mem.eql(u8, &setting.tag, "liga")) continue;
        const feature = for (storage[0..count]) |*feature| {
            if (std.mem.eql(u8, &feature.tag, &setting.tag)) break feature;
        } else new: {
            storage[count] = .{ .tag = setting.tag, .stage = last };
            count += 1;
            break :new &storage[count - 1];
        };
        if (feature.mask != Mask.whole) feature.mask = 0;
        feature.value = @min(setting.value, Feature.random - 1);
    }
    var kept: usize = 0;
    for (storage[0..count]) |feature| {
        if (feature.value == 0) continue;
        storage[kept] = feature;
        kept += 1;
    }
    return storage[0..kept];
}

// Common punctuation can use either direction on the same face. Sizes,
// marks and joining context affect execution only.
const Plan = struct {
    script: Script,
    direction: Direction,
    style: Style,
    settings: [Style.features_max]Setting,
    gsub: layout.Plan,
    /// Null when the face positions nothing in this script.
    gpos: ?layout.Plan,
    /// Without rules of the font's own, HarfBuzz builds marked Hebrew letters
    /// from presentation forms and Thai ones from private characters.
    places_marks: bool,
    /// GPOS leaves kerning to the kern table. Like HarfBuzz, never use it for
    /// Thai, Lao or the scripts that order syllables.
    legacy_kern: bool,
    /// The font has parts that stretch over other letters.
    stretches: bool,
    /// Set for the scripts whose syllables need another order of glyphs.
    indic: ?indic.Shaping,

    fn deinit(self: *Plan, gpa: Allocator) void {
        self.gsub.deinit(gpa);
        if (self.gpos) |*gpos| gpos.deinit(gpa);
        self.* = undefined;
    }
};

fn planFor(self: *Shaper, gpa: Allocator, run: Run) !*const Plan {
    const script = run.script;
    for (self.plans) |entry| {
        const plan = entry orelse continue;
        if (plan.script == script and plan.direction == run.direction and plan.style.eql(run.style))
            return plan;
    }
    const own_tag = [1][4]u8{scriptTag(script)};
    const engine = if (try self.likeLatin(script)) null else indic.engineOf(script);
    const locale: layout.Locale = .{
        .scripts = indic.tags(script) orelse &own_tag,
        .languages = run.style.language.slice(),
    };
    const standard: []const Feature = switch (run.direction) {
        inline else => |direction| switch (script) {
            inline .Arabic, .Syriac => |s| if (try self.offers(locale, "rclt"))
                comptime arabicDefaults(direction, s, true)
            else
                comptime arabicDefaults(direction, s, false),
            .Hangul => comptime hangulDefaults(direction),
            else => if (engine) |known| switch (known) {
                inline else => |e| comptime syllableDefaults(direction, e),
            } else comptime defaults(direction),
        },
    };
    if (script == .Arabic) {
        // Without these, HarfBuzz builds the joined letters from their own
        // code points.
        for ([_]*const [4]u8{ "isol", "fina", "medi", "init" }) |form| {
            if (try self.offers(locale, form)) break;
        } else return error.UnsupportedLayout;
    }
    // Rules for other scripts would leave the letters apart.
    if (script == .Syriac and !try writtenFor(self.gsub, script)) return error.UnsupportedLayout;
    var storage: [128]Feature = undefined;
    const requested = customize(&storage, standard, script, run.style.features);
    var plan: Plan = .{
        .script = script,
        .direction = run.direction,
        .style = undefined,
        .settings = undefined,
        .gsub = if (self.gsub) |table| try .init(gpa, .gsub, table, locale, requested) else .empty,
        .gpos = null,
        .places_marks = switch (script) {
            .Hebrew => requests(requested, "mark") and try self.offers(locale, "mark"),
            .Thai => try writtenFor(self.gsub, script),
            else => true,
        },
        .legacy_kern = self.kern != null and engine == null and
            script != .Thai and script != .Lao and
            requests(requested, "kern"),
        .stretches = arabic.joins(script) and requests(
            requested,
            "stch",
        ) and try self.offers(locale, "stch"),
        .indic = null,
    };
    errdefer plan.deinit(gpa);
    if (engine != null) {
        plan.indic = try .init(&self.face, script, self.gsub, &plan.gsub, requested);
    }
    // Like HarfBuzz, position Hebrew only with rules written for it.
    const positions = if (engine != null)
        plan.indic != null
    else
        script != .Hebrew or try writtenFor(self.gpos, script);
    if (self.gpos) |table| if (positions) {
        plan.gpos = try .init(gpa, .gpos, table, locale, requested);
        if (try layout.offers(table, locale, "kern".*)) plan.legacy_kern = false;
    };
    const slot = &self.plans[self.next_plan];
    const entry = slot.* orelse try gpa.create(Plan);
    if (slot.* != null) entry.deinit(gpa);
    entry.* = plan;
    // The caller's settings can change or go away.
    const settings = entry.settings[0..run.style.features.len];
    @memcpy(settings, run.style.features);
    entry.style = .{ .features = settings, .language = run.style.language };
    slot.* = entry;
    self.next_plan +%= 1;
    return entry;
}

// Whether a table names this script, rather than falling back to another.
fn writtenFor(table: ?layout.Table, script: Script) !bool {
    const own_tag = [1][4]u8{scriptTag(script)};
    const tags = indic.tags(script) orelse &own_tag;
    const chosen = try layout.chooseScript(table orelse return false, tags) orelse return false;
    for (tags) |tag| if (std.mem.eql(u8, &chosen, &tag)) return true;
    return false;
}

// Whether a font treats a script like Latin that some fonts order in syllables.
fn likeLatin(self: *const Shaper, script: Script) !bool {
    if (!scriptIsPlain(script)) return false;
    const gsub = self.gsub orelse return false;
    const chosen = try layout.chooseScript(gsub, &.{scriptTag(script)}) orelse return false;
    return std.mem.eql(u8, &chosen, "DFLT") or std.mem.eql(u8, &chosen, "latn");
}

// Whether a font keeps the rules that this script can't do without in tables
// that we don't read. Another font can draw the text better then.
fn rulesElsewhere(self: *const Shaper, script: Script) !bool {
    if (!self.other_rules) return false;
    return switch (script) {
        .Arabic, .Syriac, .Hebrew, .Thai, .Lao => !try writtenFor(self.gsub, script) and
            !try writtenFor(self.gpos, script),
        // Syllables need substitutions.
        else => indic.engineOf(script) != null and !scriptIsPlain(script) and
            !try writtenFor(self.gsub, script),
    };
}

fn requests(list: []const Feature, tag: *const [4]u8) bool {
    for (list) |feature| if (std.mem.eql(u8, &feature.tag, tag)) return true;
    return false;
}

fn offers(self: *const Shaper, locale: layout.Locale, tag: *const [4]u8) !bool {
    for ([_]?layout.Table{ self.gsub, self.gpos }) |entry| {
        if (entry) |table| if (try layout.offers(table, locale, tag.*)) return true;
    }
    return false;
}

// Leave room for a nominal advance plus 256 individually scaled i16 adjustments.
const scale_max = 128;

fn openFace(bytes: []const u8, index: u32) !FontFace {
    if (bytes.len > maxInt(c_int)) return error.FontTooLarge;
    const member: u16 = @truncate(index);
    return FontFace.initIndex(bytes, member) catch |err| switch (err) {
        error.UnsupportedCff => FontFace.initCffMetrics(bytes, member),
        error.UnsupportedCff2 => FontFace.initCff2Metrics(bytes, member),
        error.MissingTable => FontFace.initBitmapMetrics(bytes, member),
        else => err,
    };
}

/// Keep font_bytes alive and unchanged until deinit. Only shaping allocates: scratch
/// space that later calls reuse, and what a script needs on its first use. Pass the same
/// allocator to every call. Shaping frees and replaces that memory as text changes, so an
/// arena would keep growing. If the shaper moves to another thread, the allocator must be
/// thread-safe. As initWithAxes with no axis overrides.
pub fn init(font_bytes: []const u8, face_index: u32) !Shaper {
    return initWithAxes(font_bytes, face_index, &.{});
}

/// As init, overriding named instance coordinates in order. Values must be
/// finite. Clamp to the face range and ignore unsupported tags. The low 16 bits
/// of index select a collection face and the bits above select a named
/// instance, counted from one with zero for the default.
pub fn initWithAxes(bytes: []const u8, index: u32, axes: []const Axis) !Shaper {
    var face = try openFace(bytes, index);
    if (try optional(&face, "VARC") != null) return error.UnsupportedFont;
    const gpos = try optional(&face, "GPOS");
    const kern = try optional(&face, "kern");
    try preferTypographicMetrics(&face);
    var result: Shaper = .{
        .face = face,
        .gsub = null,
        .gpos = null,
        .gdef = try optional(&face, "GDEF"),
        .kern = kern,
        .other_rules = false,
        .hvar = null,
        .store = null,
        .mvar = .zero,
        .mvar_table = null,
        .axes = 0,
        .normalized = undefined,
        .glyphs = .empty,
        .joining = .empty,
        .parts = .empty,
        .positions = .empty,
        .plans = @splat(null),
        .next_plan = 0,
    };
    for ([_]*const [4]u8{ "Silf", "morx", "mort", "kerx" }) |tag| {
        if (try optional(&face, tag) != null) result.other_rules = true;
    }
    const instance = index >> 16;
    const coords = try variation.resolve(&face, instance, axes);
    const normalized = coords.normalized[0..coords.count];
    if (try optional(&face, "GSUB")) |table| result.gsub = try .init(table, normalized);
    if (gpos) |table| result.gpos = try .init(table, normalized);
    if (coords.count == 0) return result;
    if (try optional(&face, "MVAR")) |mvar| {
        result.mvar = try .init(mvar, normalized);
        result.mvar_table = mvar;
        result.axes = coords.count;
        result.normalized = coords.normalized;
    }
    // Like HarfBuzz, use advances and anchors as they are at the default
    // coordinates, even if a region there claims a constant change.
    if (std.mem.allEqual(i16, normalized, 0)) return result;
    // Without HVAR, the advance may depend on gvar phantom points.
    const hvar = try optional(&face, "HVAR") orelse return error.UnsupportedFont;
    result.hvar = try .init(hvar, normalized);
    if (result.gdef) |gdef| result.store = try deltas.Store.gdef(gdef, normalized);
    return result;
}

fn optional(face: *const FontFace, tag: *const [4]u8) !?[]const u8 {
    return face.table(tag) catch |err| switch (err) {
        error.MissingTable => null,
        else => return err,
    };
}

fn preferTypographicMetrics(face: *FontFace) !void {
    const os = try optional(face, "OS/2") orelse return;
    if (os.len < 64) return error.UnsupportedFont;
    if (os[63] & 0x80 == 0) return; // USE_TYPO_METRICS
    // HarfBuzz discards the whole table if a versioned tail is truncated.
    if (!complete(os)) return error.UnsupportedFont;
    if (blank(os)) return;
    face.ascender = readInt(i16, os[68..70], .big);
    face.descender = readInt(i16, os[70..72], .big);
    face.line_gap = readInt(i16, os[72..74], .big);
}

// Whether OS/2 has a known version and every field of it.
fn complete(os: []const u8) bool {
    if (os.len < 2) return false;
    const size: usize = switch (readInt(u16, os[0..2], .big)) {
        0 => 78,
        1 => 86,
        2...4 => 96,
        5 => 100,
        else => return false,
    };
    return os.len >= size;
}

// HarfBuzz treats zero weight, width and character bounds as an absent table.
fn blank(os: []const u8) bool {
    return readInt(u32, os[4..8], .big) == 0 and readInt(u32, os[64..68], .big) == 0;
}

fn pixelScale(self: *const Shaper, ppem: u16) f32 {
    return @as(f32, @floatFromInt(ppem)) * 64 / @as(f32, @floatFromInt(self.face.units_per_em));
}

/// Clusters are UTF-8 byte offsets. Positions are signed 26.6 pixels, y up.
pub const Glyph = struct {
    id: u32,
    cluster: u32,
    x_advance: i32,
    y_advance: i32,
    x_offset: i32,
    y_offset: i32,
};

pub fn deinit(self: *Shaper, gpa: Allocator) void {
    self.glyphs.deinit(gpa);
    self.joining.deinit(gpa);
    self.parts.deinit(gpa);
    self.positions.deinit(gpa);
    for (self.plans) |entry| if (entry) |plan| {
        plan.deinit(gpa);
        gpa.destroy(plan);
    };
    self.* = undefined;
}

/// Signed 26.6 pixels, y up. Baseline spacing is ascender - descender + line_gap.
pub const Metrics = struct { ascender: i32, descender: i32, line_gap: i32 };

pub fn metrics(self: *const Shaper, ppem: u16) !Metrics {
    if (ppem == 0) return error.InvalidPpem;
    const scale = self.pixelScale(ppem);
    // Normalize before rounding. The magnitude of -32768 needs more than an i16.
    if (scale > scale_max) return error.UnsupportedPpem;
    const line = self.lineUnits();
    return .{
        .ascender = try scaled(line.ascender, scale),
        .descender = try scaled(line.descender, scale),
        .line_gap = try scaled(line.line_gap, scale),
    };
}

/// Font units with y up, for the chosen axes and before any rounding. Divide by
/// face.units_per_em for a fraction of the em. Null marks what the font doesn't
/// say. A zero comes from the font.
pub const UnitMetrics = struct {
    /// The same line as Metrics.
    line: Line,
    underline: ?Rule,
    strikeout: ?Rule,
    x_height: ?f32,
    cap_height: ?f32,
    subscript: ?Offset,
    superscript: ?Offset,

    pub const Line = struct { ascender: f32, descender: f32, line_gap: f32 };
    /// The top edge above the baseline, negative below it, and the thickness.
    pub const Rule = struct { position: f32, thickness: f32 };
    /// As OS/2 stores it: how far to move right, and away from the baseline. So
    /// a positive y moves a subscript down and a superscript up.
    pub const Offset = struct { x: f32, y: f32 };
};

/// A missing OS/2 or post table counts as missing. init refuses an OS/2 table
/// under 64 bytes, or one that asks for typographic metrics and has an incomplete
/// versioned tail. Damaged variations are an error, although metrics still works
/// if its own three are intact.
pub fn unitMetrics(self: *const Shaper) !UnitMetrics {
    const change: deltas.Mvar = if (self.mvar_table) |table|
        try .initAll(table, self.normalized[0..self.axes])
    else
        .zero;
    var result: UnitMetrics = .{
        .line = self.lineUnits(),
        .underline = null,
        .strikeout = null,
        .x_height = null,
        .cap_height = null,
        .subscript = null,
        .superscript = null,
    };
    // Every version of post starts with the same 32 bytes.
    if (try optional(&self.face, "post")) |post| if (post.len >= 32) {
        result.underline = .{
            .position = varied(post, 8, change.underline_position),
            .thickness = varied(post, 10, change.underline_thickness),
        };
    };
    const os = try optional(&self.face, "OS/2") orelse return result;
    if (!complete(os) or blank(os)) return result;
    result.subscript = .{
        .x = varied(os, 14, change.subscript_x),
        .y = varied(os, 16, change.subscript_y),
    };
    result.superscript = .{
        .x = varied(os, 22, change.superscript_x),
        .y = varied(os, 24, change.superscript_y),
    };
    result.strikeout = .{
        .position = varied(os, 28, change.strikeout_position),
        .thickness = varied(os, 26, change.strikeout_thickness),
    };
    if (readInt(u16, os[0..2], .big) >= 2) {
        result.x_height = varied(os, 86, change.x_height);
        result.cap_height = varied(os, 88, change.cap_height);
    }
    return result;
}

fn varied(table: []const u8, comptime offset: usize, change: f32) f32 {
    return @as(f32, @floatFromInt(readInt(i16, table[offset..][0..2], .big))) + change;
}

fn lineUnits(self: *const Shaper) UnitMetrics.Line {
    const face = &self.face;
    return .{
        .ascender = @abs(@as(f32, @floatFromInt(face.ascender)) + self.mvar.ascender),
        .descender = -@abs(@as(f32, @floatFromInt(face.descender)) + self.mvar.descender),
        .line_gap = @as(f32, @floatFromInt(face.line_gap)) + self.mvar.line_gap,
    };
}

fn scaled(value: f32, scale: f32) !i32 {
    const rounded = @floor(value * scale + 0.5);
    // 2^31 is one past maxInt(i32), and the largest f32 below it still fits.
    const limit: f32 = 2147483648.0;
    if (!std.math.isFinite(rounded) or rounded >= limit or rounded < -limit)
        return error.UnsupportedPpem;
    return @intFromFloat(rounded);
}

/// Returns the visual-order prefix of out. Errors leave out untouched.
/// Unsupported runs return error.UnsupportedShaping without approximating glyphs.
/// Printable ASCII that exhausts the font's work limits loses ligatures and
/// kerning instead, so a caller's ASCII retry can still draw.
pub fn shape(
    self: *Shaper,
    gpa: Allocator,
    text: []const u8,
    ppem: u16,
    out: []Glyph,
) ![]const Glyph {
    if (ppem == 0) return error.InvalidPpem;
    if (text.len > maxInt(c_int)) return error.TextTooLong;
    if (text.len == 0) return out[0..0];
    var it = (try Utf8View.init(text)).iterator();
    const run: Run = .next(&it, ppem);
    if (it.i != text.len) return error.MixedScripts;
    return self.shapeRun(gpa, text, run, out);
}

/// Shape a validated slice of the original run, even if only neutrals remain.
pub fn shapeRun(
    self: *Shaper,
    gpa: Allocator,
    text: []const u8,
    run: Run,
    out: []Glyph,
) ![]const Glyph {
    return self.shapeRange(gpa, text, .{ .start = 0, .end = text.len }, run, out);
}

pub const Range = struct { start: usize, end: usize };

/// Shape a validated UTF-8 byte range with surrounding text for joining.
/// Clusters are relative to text, not the start of the range.
pub fn shapeRange(
    self: *Shaper,
    gpa: Allocator,
    text: []const u8,
    range: Range,
    run: Run,
    out: []Glyph,
) ![]const Glyph {
    assert(range.start <= range.end);
    assert(range.end <= text.len);
    if (run.ppem == 0) return error.InvalidPpem;
    if (text.len > maxInt(c_int)) return error.TextTooLong;
    if (run.style.features.len > Style.features_max) return error.TooManyFeatures;
    if (range.start == range.end) return out[0..0];
    const supported = switch (run.script) {
        .Arabic => if (run.direction == .rtl)
            plainRtl(text, range, .Arabic)
        else
            arabicNumber(text[range.start..range.end]),
        .Hebrew, .Syriac => run.direction == .rtl and plainRtl(text, range, run.script),
        .Thai, .Lao => run.direction == .ltr and plainLtr(text[range.start..range.end], run.script),
        .Common => run.direction == .ltr or plainRtl(text, range, .Common),
        // Mapping refuses the clusters that these scripts can't shape yet.
        else => if (scriptIsPlain(run.script))
            run.direction == Direction.of(run.script) and (run.direction == .ltr or plainRtl(
                text,
                range,
                run.script,
            ))
        else
            indic.engineOf(run.script) != null and run.direction == Direction.of(run.script) and
                if (run.direction == .rtl)
                    plainRtl(text, range, run.script)
                else
                    plainLtr(text[range.start..range.end], run.script),
    };
    if (arabic.joins(run.script) and run.direction == Direction.of(run.script)) {
        if (!arabic.resolves(text[0..range.start], .before)) return error.UnsupportedShaping;
        if (!arabic.resolves(text[range.end..], .after)) return error.UnsupportedShaping;
    }
    if (!supported) return error.UnsupportedShaping;
    return self.layoutRun(gpa, text, range, run, out, .font) catch |err| {
        const ascii = printable(text[range.start..range.end]);
        const failure = if (err == error.LayoutTooComplex and ascii)
            if (self.layoutRun(
                gpa,
                text,
                range,
                run,
                out,
                .none,
            )) |plain| return plain else |plain| plain
        else
            err;
        return switch (failure) {
            error.OutOfMemory, error.OutputTooSmall, error.InvalidRange => |e| e,
            // Init accepts damage it has not read yet. It costs this run its
            // face, not the caller its layout.
            else => error.UnsupportedShaping,
        };
    };
}

fn nominalAdvance(self: *const Shaper, id: u16) !u16 {
    const width = try self.face.advance(id);
    // Returning this directly costs 10% on long text: Zig 0.17.1 then stores the
    // result in two parts and loads both at once, which stalls the CPU.
    const advance = if (self.hvar) |*hvar| try hvar.advance(id, width) else width;
    return advance;
}

/// Stands for a cluster that no face can shape.
pub fn missingGlyph(self: *const Shaper, cluster: u32, ppem: u16) !Glyph {
    if (ppem == 0) return error.InvalidPpem;
    const scale = self.pixelScale(ppem);
    if (scale > scale_max) return error.UnsupportedShaping;
    const advance = self.nominalAdvance(0) catch return error.UnsupportedShaping;
    return .{
        .id = 0,
        .cluster = cluster,
        .x_advance = gposScaled(advance, scale),
        .y_advance = 0,
        .x_offset = 0,
        .y_offset = 0,
    };
}

// Callers retry in ASCII and mark their elisions with an ellipsis.
fn printable(bytes: []const u8) bool {
    var it = Utf8View.initUnchecked(bytes).iterator();
    while (it.nextCodepoint()) |scalar| {
        if ((scalar < ' ' or scalar > '~') and scalar != 0x2026) return false;
    }
    return true;
}

// Arabic numbers read from left to right. They hold no letters to join.
fn arabicNumber(bytes: []const u8) bool {
    var it = Utf8View.initUnchecked(bytes).iterator();
    while (it.nextCodepoint()) |scalar| switch (scalar) {
        ' ', '%', '+', ',', '-', '.', '/', '0'...':' => {},
        0x660...0x66c, 0x6f0...0x6f9, 0x200e, 0x200f => {},
        else => return false,
    };
    return true;
}

// Admit the script's own characters that we know how to map, and symbols and
// punctuation of every kind. bidi.mirror swaps those that depend on direction.
fn plainRtl(text: []const u8, range: Range, script: Script) bool {
    var it = Utf8View.initUnchecked(text[range.start..range.end]).iterator();
    while (it.nextCodepoint()) |scalar| {
        const own = unicode.script(scalar);
        const known = switch (scalar) {
            // Joiners belong to the letter before them. So do these signs, tags
            // and half flags, which the reversal of neutral text would part.
            0x200c, 0x200d => script != .Common,
            0x1ce1, 0x1cf7, 0x1d165...0x1d172, 0x1f1e6...0x1f1ff, 0xe0000...0xe0fff => false,
            // Selectors, and private use such as icons.
            0xfe00...0xfe0f, 0xe000...0xf8ff, 0xf0000...0x10ffff => true,
            // Signs that enclose a number, then vowels of Unicode's Inherited script.
            0x0600...0x0605, 0x08e2 => script == .Arabic,
            // Two dots above mark a Syriac plural.
            0x0300...0x0341, 0x0343, 0x0344 => script == .Syriac,
            0x064b...0x0655, 0x0670 => script == .Arabic or script == .Syriac,
            else => own == .Common or own == script,
        };
        if (!known) return false;
    }
    return true;
}

// Both reordering engines admit the same spaces, controls and punctuation.
fn plainLtr(bytes: []const u8, script: Script) bool {
    const thai = script == .Thai or script == .Lao;
    var it = Utf8View.initUnchecked(bytes).iterator();
    while (it.nextCodepoint()) |scalar| switch (scalar) {
        ' '...'~', 0xa0...0xbf, 0xd7, 0xf7 => {},
        0x2000...0x200f, 0x202a...0x202f, 0x205f, 0x2060, 0x2066...0x2069, 0x3000, 0xfeff => {},
        0x2010...0x2027, 0x2030...0x2043, 0x20a0...0x20c0, 0x2100...0x2125 => {},
        0x0e00...0x0eff => if (!thai) return false,
        0x0900...0x0dff, 0x1cd0...0x1cff, 0xa8e0...0xa8ff => if (thai) return false,
        0xfe00...0xfe0f, 0x25cc => if (thai) return false,
        else => {
            const own = unicode.script(scalar);
            if (thai or own != script and (own != .Common or scalar > 0xfdff)) return false;
        },
    };
    return true;
}

// Zero when the font lacks the character, which draws .notdef in its place.
// HarfBuzz builds some characters from others the font may have. Refuse the
// ones we can't build. A space takes the width of its kind later.
fn nominal(face: *const FontFace, scalar: u21) !u16 {
    const id = try face.glyphIndex(scalar);
    if (id != 0) return id;
    switch (scalar) {
        // Wide quads are copies of the en and em space.
        0x2000, 0x2001 => {
            const copy = try face.glyphIndex(scalar + 2);
            return if (copy != 0) copy else face.glyphIndex(' ');
        },
        0x2011 => return face.glyphIndex(0x2010),
        0xac00...0xd7a3 => {
            // HarfBuzz spells a missing syllable in parts if it has them all.
            const index = scalar - 0xac00;
            const tail: u21 = @intCast(index % 28);
            if (tail != 0 and try face.glyphIndex(scalar - tail) != 0 and
                try face.glyphIndex(0x11a7 + tail) != 0)
                return error.UnsupportedLayout;
            if (try face.glyphIndex(0x1100 + index / 588) == 0) return 0;
            if (try face.glyphIndex(0x1161 + index % 588 / 28) == 0) return 0;
            if (tail != 0 and try face.glyphIndex(0x11a7 + tail) == 0) return 0;
            return error.UnsupportedLayout;
        },
        else => if (Space.named(scalar) != null) return face.glyphIndex(' '),
    }
    if (normalize.original(scalar)) |same| return nominal(face, same);
    if (normalize.decomposes(scalar)) return error.MissingComposite;
    // Characters that decompose went to MissingComposite above; only
    // characters that cannot be spelled in parts are refused here.
    return switch (scalar) {
        0x80...0x9f, 0x385 => error.UnsupportedLayout,
        0x1f71...0x1fff => error.UnsupportedLayout,
        0x2028, 0x2029, 0x2065 => error.UnsupportedLayout,
        0xfff9...0xfffb => error.UnsupportedLayout,
        0x11000...0x16fff,
        0x1bca0...0x1bca3,
        0x1d15e...0x1d1c0,
        0xe0000...0xe0fff,
        => {
            return error.UnsupportedLayout;
        },
        else => 0,
    };
}

/// Widths of the spaces that a font can leave out.
const Space = union(enum) {
    /// The font's own space.
    plain,
    /// A fraction of an em, rounded.
    em: u5,
    /// 4/18 of an em.
    math,
    /// As wide as a digit.
    figure,
    /// As wide as a period.
    punctuation,
    /// Half a space.
    narrow,

    const scalars = [_]u21{
        0xa0,   0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007,
        0x2008, 0x2009, 0x200a, 0x202f, 0x205f, 0x3000,
    };
    const first_kind = @backingInt(Item.Kind.visible) + 1;

    // Remember which space a glyph stands for until it gets a width.
    fn kindOf(face: *const FontFace, scalar: u21) !Item.Kind {
        const index = std.mem.findScalar(u21, &scalars, scalar) orelse return .visible;
        if (try face.glyphIndex(scalar) != 0) return .visible;
        if ((scalar == 0x2000 or scalar == 0x2001) and try face.glyphIndex(scalar + 2) != 0)
            return .visible;
        return @fromBackingInt(@as(u8, @intCast(first_kind + index)));
    }

    fn of(kind: Item.Kind) ?Space {
        const value = @backingInt(kind);
        return if (value < first_kind) null else named(scalars[value - first_kind]).?;
    }

    fn named(scalar: u21) ?Space {
        return switch (scalar) {
            0xa0 => .plain,
            0x2001, 0x2003, 0x3000 => .{ .em = 1 },
            0x2000, 0x2002 => .{ .em = 2 },
            0x2004 => .{ .em = 3 },
            0x2005 => .{ .em = 4 },
            0x2006 => .{ .em = 6 },
            0x2007 => .figure,
            0x2008 => .punctuation,
            0x2009 => .{ .em = 5 },
            0x200a => .{ .em = 16 },
            0x202f => .narrow,
            0x205f => .math,
            else => null,
        };
    }

    fn width(self: Space, shaper: *const Shaper, ppem: u16, own: i32) !i32 {
        const em = @as(i32, ppem) * 64;
        const stand_ins: []const u8 = switch (self) {
            .plain => return own,
            .em => |parts| return @divFloor(em + parts / 2, parts),
            .math => return @divFloor(em * 4, 18),
            .narrow => return @divTrunc(own, 2),
            .figure => "0123456789",
            .punctuation => ".,",
        };
        for (stand_ins) |byte| {
            const id = try shaper.face.glyphIndex(byte);
            if (id != 0) return gposScaled(
                try shaper.nominalAdvance(id),
                shaper.pixelScale(ppem),
            );
        }
        return own;
    }
};

/// An isolate or a direction mark. It takes no room, nor a row of its own.
pub fn isIsolate(scalar: u21) bool {
    return switch (scalar) {
        0x200e, 0x200f, 0x2066...0x2069 => true,
        else => false,
    };
}

/// Whether text can hold this character without any glyph to show for it.
pub fn isInvisible(scalar: u21) bool {
    return Item.Kind.of(scalar) != null;
}

// Joiners, selectors, tags and halfwidth voicing belong to the character before them.
fn continues(scalar: u21) bool {
    return switch (scalar) {
        0x34f, 0x200d, 0xfe00...0xfe0f, 0xff9e, 0xff9f => true,
        0xe0020...0xe007f, 0xe0100...0xe01ef => true,
        else => false,
    };
}

fn isSelector(scalar: u21) bool {
    return (scalar >= 0xfe00 and scalar <= 0xfe0f) or (scalar >= 0xe0100 and scalar <= 0xe01ef);
}

fn scalarAt(bytes: []const u8, offset: usize) u21 {
    var it = Utf8View.initUnchecked(bytes[offset..]).iterator();
    return it.nextCodepoint().?;
}

fn isSkinTone(scalar: u21) bool {
    return scalar >= 0x1f3fb and scalar <= 0x1f3ff;
}

// A skin tone or selector joins whatever precedes it. Both share the later text edge.
fn extendCluster(glyphs: []Item, previous: usize) void {
    const last = glyphs[glyphs.len - 1].cluster;
    var i = glyphs.len - 1;
    while (i > 0 and glyphs[i - 1].cluster == previous) : (i -= 1) glyphs[i - 1].cluster = last;
}

fn reverseClusters(glyphs: []Item) void {
    std.mem.reverse(Item, glyphs);
    var start: usize = 0;
    for (glyphs, 1..) |glyph, end| {
        if (end < glyphs.len and glyphs[end].cluster == glyph.cluster) continue;
        std.mem.reverse(Item, glyphs[start..end]);
        start = end;
    }
}

const Mapping = struct {
    glyphs: []Item,
    marked: bool = false,
};

/// How a run orders its marks. Null for those whose graphemes mapLatin takes
/// one at a time.
fn markOrder(run: Run) ?normalize.Order {
    return switch (run.script) {
        .Arabic, .Syriac => .arabic,
        .Hebrew => .hebrew,
        .Thai, .Lao => .thai,
        .Common => null,
        else => if (run.direction == .rtl) .plain else null,
    };
}

fn mapGlyphs(self: *Shaper, gpa: Allocator, bytes: []const u8, run: Run) !Mapping {
    // The font can lack a two-byte letter but have it in three parts. Rules
    // that split letters further can use all the room there is.
    try self.glyphs.ensureTotalCapacity(gpa, bytes.len + bytes.len / 2 + 1);
    self.glyphs.expandToCapacity();
    const glyphs = self.glyphs.items;
    const face = &self.face;
    const order = markOrder(run);
    const check_clusters = run.complex and run.direction == .ltr and order == null;
    var it = Utf8View.initUnchecked(bytes).iterator();
    var count: usize = 0;
    var marked = false;
    // Glyphs keep the offset of their own character until finishClusters.
    var sequences = false;
    var fractions = false;
    const backwards = run.backwards();
    while (it.i < bytes.len) {
        const offset: u32 = @intCast(it.i);
        const byte = bytes[it.i];
        const scalar = if (byte < 128) ascii: {
            it.i += 1;
            break :ascii byte;
        } else it.nextCodepoint().?;
        const cluster: u32 = if (backwards) @intCast(bytes.len - it.i) else offset;
        if (scalar >= 128) if (Item.Kind.of(scalar)) |kind| {
            const holds = startsMark(bytes[it.i..]);
            if (check_clusters and !holds and it.i < segment.graphemeEnd(bytes, offset) and
                Item.Kind.of(scalarAt(bytes, it.i)) == null) return error.UnsupportedLayout;
            sequences = sequences or continues(scalar);
            glyphs[count] = Item.init(cluster, try face.glyphIndex(scalar));
            glyphs[count].kind = kind;
            count += 1;
            if (backwards and isSelector(scalar)) extendCluster(
                glyphs[0..count],
                bytes.len - offset,
            );
            if (holds) {
                // The font can still place these marks on the letter before.
                const marks = try self.mapMarks(
                    order orelse .plain,
                    scalar,
                    offset,
                    &it,
                    glyphs[count - 1 ..],
                );
                glyphs[count - 1].kind = kind;
                count += marks - 1;
                marked = true;
            }
            continue;
        };
        if (check_clusters) {
            const end = segment.graphemeEnd(bytes, offset);
            if (scriptIsMark(scalar)) {
                // Without a letter it needs a dotted circle, as in HarfBuzz.
                var marks: std.unicode.Utf8Iterator = .{ .bytes = bytes[0..end], .i = offset };
                const alone = try self.mapLatin(0x25cc, offset, &marks, glyphs[count..]);
                if (alone.glyphs[0].id == 0) return error.UnsupportedLayout;
                it.i = end;
                count += alone.glyphs.len;
                marked = marked or alone.marked;
                continue;
            }
            if (it.i < end) {
                var chars = it;
                chars.bytes = bytes[0..end];
                it.i = end;
                if (controlAfterMarks(bytes[offset..end])) |size| {
                    // Take the controls one by one after the marked letter.
                    it.i = offset + size;
                    chars.bytes = bytes[0..it.i];
                } else if (isSequence(bytes[offset..end])) {
                    count += try mapSequence(face, bytes[0..end], offset, glyphs[count..]);
                    sequences = true;
                    continue;
                }
                const latin = try self.mapLatin(scalar, offset, &chars, glyphs[count..]);
                count += latin.glyphs.len;
                marked = marked or latin.marked;
                continue;
            }
            if (scalar >= 128) {
                var scripts: ScriptIterator = .{ .clusters = .init(bytes[offset..end]) };
                if (scripts.next().?.complex) return error.UnsupportedLayout;
            }
        }
        var mapped = if (run.direction == .rtl) bidi.mirror(scalar) orelse scalar else scalar;
        // A font without the mirrored form keeps the original.
        if (mapped != scalar and try face.glyphIndex(mapped) == 0) mapped = scalar;
        if (order) |o| if (scalar == 0xe33 or scalar == 0xeb3 or startsMark(bytes[it.i..])) {
            const first = count;
            count += try self.mapMarks(o, mapped, offset, &it, glyphs[count..]);
            marked = true;
            for (glyphs[first..count]) |*glyph| {
                if (run.direction == .rtl and mapped == scalar) glyph.mask = Mask.rtlm;
            }
            continue;
        };
        // Like HarfBuzz, never respell a character that has a selector.
        const selected = it.i < bytes.len and bytes[it.i] >= 128 and
            isSelector(scalarAt(bytes, it.i));
        const spelled = if (selected) face.glyphIndex(mapped) else nominal(face, mapped);
        const id = spelled catch |err| {
            if (err != error.MissingComposite) return err;
            var none: std.unicode.Utf8Iterator = .{ .bytes = "", .i = 0 };
            const parts = try self.mapLatin(scalar, cluster, &none, glyphs[count..]);
            count += parts.glyphs.len;
            marked = marked or parts.marked;
            continue;
        };
        if (isSkinTone(scalar)) sequences = true;
        if (scalar == 0x2044) fractions = true;
        glyphs[count] = Item.init(cluster, id);
        if (scalar >= 128) {
            if (id != 0) glyphs[count].kind = try Space.kindOf(face, scalar);
            glyphs[count].props.mark = scriptIsMark(scalar);
        }
        // A character with a mirror image must not get another from the font.
        if (run.direction == .rtl and mapped == scalar) glyphs[count].mask = Mask.rtlm;
        count += 1;
        if (backwards and isSkinTone(scalar)) extendCluster(glyphs[0..count], bytes.len - offset);
    }
    if (backwards) {
        // Skin tones already share a cluster. Nothing else needs finishing.
        sequences = false;
        reverseClusters(glyphs[0..count]);
    }
    if (fractions) maskFractions(bytes, glyphs[0..count], run);
    if (run.script == .Hangul) for (glyphs[0..count]) |*glyph| {
        if (glyph.props.mark or !isJamo(scalarAt(bytes, glyph.cluster))) glyph.mask |= Mask.whole;
    };
    if (sequences) finishClusters(bytes, glyphs[0..count]);
    return .{ .glyphs = glyphs[0..count], .marked = marked };
}

// Map text whose syllables the font wants in another order. Clusters follow
// HarfBuzz, which leaves the letters of a conjunct apart until glyphs move.
fn mapSyllables(self: *Shaper, gpa: Allocator, bytes: []const u8, run: Run) !Mapping {
    const face = &self.face;
    // The longest vowel sign takes three bytes and splits into three parts,
    // and can follow a dotted circle.
    try self.parts.ensureTotalCapacity(gpa, bytes.len + bytes.len / 3 + 1);
    try indic.spell(face, run.script, bytes, &self.parts);
    const parts = self.parts.items;
    // Broken syllables get a circle each.
    try self.glyphs.ensureTotalCapacity(gpa, 2 * parts.len);
    self.glyphs.expandToCapacity();
    const glyphs = self.glyphs.items[0..parts.len];
    var fractions = false;
    for (parts, glyphs) |*part, *glyph| {
        var mask: u16 = 0;
        if (run.direction == .rtl) {
            const mirrored = bidi.mirror(part.scalar) orelse 0;
            if (mirrored != 0 and try face.glyphIndex(mirrored) != 0) {
                part.scalar = mirrored;
                part.property = .universal(mirrored);
            } else mask = Mask.rtlm;
        }
        const id = if (part.scalar == 0x2000 or part.scalar == 0x2001) copy: {
            // HarfBuzz spells these as the characters they copy.
            const copy = try face.glyphIndex(part.scalar + 2);
            break :copy if (copy != 0) copy else try nominal(face, part.scalar);
        } else try nominal(face, part.scalar);
        const kind = Item.Kind.of(part.scalar);
        glyph.* = Item.init(part.cluster, id);
        glyph.mask = mask;
        glyph.kind = kind orelse if (id != 0) try Space.kindOf(face, part.scalar) else .visible;
        glyph.category = part.property.category;
        glyph.place = part.property.place;
        glyph.props.word = part.property.word;
        glyph.props.mark = part.property.nonspacing and kind == null;
        fractions = fractions or part.scalar == 0x2044;
    }
    if (fractions) maskFractions(bytes, glyphs, run);
    return .{ .glyphs = glyphs };
}

// Digits around a fraction slash become its numerator and denominator.
fn maskFractions(bytes: []const u8, glyphs: []Item, run: Run) void {
    const backwards = run.backwards();
    const forward = run.direction == .ltr or backwards;
    const before: u16 = if (forward) Mask.numr else Mask.dnom;
    const after: u16 = if (forward) Mask.dnom else Mask.numr;
    var i: usize = 0;
    while (i < glyphs.len) : (i += 1) {
        if (scalarOf(bytes, glyphs[i], backwards) != 0x2044) continue;
        var start = i;
        while (start > 0 and isDigitAt(bytes, glyphs[start - 1], backwards)) start -= 1;
        var end = i + 1;
        while (end < glyphs.len and isDigitAt(bytes, glyphs[end], backwards)) end += 1;
        if (start == i or end == i + 1) continue;
        for (glyphs[start..end]) |*glyph| glyph.mask |= Mask.frac;
        for (glyphs[start..i]) |*glyph| glyph.mask |= before;
        for (glyphs[i + 1 .. end]) |*glyph| glyph.mask |= after;
        i = end - 1;
    }
}

fn scalarOf(bytes: []const u8, glyph: Item, backwards: bool) u21 {
    return scalarAt(
        bytes,
        if (backwards) previousOffset(bytes, bytes.len - glyph.cluster) else glyph.cluster,
    );
}

fn isDigitAt(bytes: []const u8, glyph: Item, backwards: bool) bool {
    return !glyph.props.mark and isDigit(scalarOf(bytes, glyph, backwards));
}

fn isDigit(scalar: u21) bool {
    return switch (scalar) {
        '0'...'9', 0x660...0x669, 0x6f0...0x6f9, 0xff10...0xff19 => true,
        // Every Indian block has its digits in the same place.
        0x900...0xd7f => scalar & 0x7f >= 0x66 and scalar & 0x7f <= 0x6f,
        else => false,
    };
}

// Whether a mark comes next, or the Thai and Lao vowel that starts with one.
fn startsMark(bytes: []const u8) bool {
    if (bytes.len == 0 or bytes[0] < 128) return false;
    const scalar = scalarAt(bytes, 0);
    return scalar == 0xe33 or scalar == 0xeb3 or scriptIsMark(scalar) and !isSelector(scalar);
}

// Map a character with the marks after it, in their script's own order.
// Return how many glyphs that takes.
fn mapMarks(
    self: *const Shaper,
    order: normalize.Order,
    first: u21,
    offset: u32,
    it: *std.unicode.Utf8Iterator,
    out: []Item,
) !usize {
    const face = &self.face;
    var cluster: normalize.Cluster = undefined;
    const parts = try normalize.mapCluster(face, order, first, it, &cluster);
    if (parts.len > out.len) return error.NoRoom;
    for (parts, out[0..parts.len]) |part, *glyph| {
        glyph.* = mapPart(part, offset);
    }
    if (parts[0].id == 0 and parts[0].scalar >= 128) {
        out[0].id = try nominal(face, parts[0].scalar);
        if (out[0].id != 0) out[0].kind = try Space.kindOf(face, parts[0].scalar);
    }
    return parts.len;
}

fn mapPart(part: normalize.Part, offset: u32) Item {
    // Rules look past a grapheme joiner, unless marks can't move past it.
    const joiner = part.scalar == 0x34f;
    var glyph: Item = .init(offset, part.id);
    glyph.kind = if (!joiner) .visible else if (part.blocks) .barrier else .skipped;
    glyph.props = .{ .mark = !joiner and scriptIsMark(part.scalar) };
    return glyph;
}

fn mapLatin(
    self: *const Shaper,
    base: u21,
    offset: u32,
    it: *std.unicode.Utf8Iterator,
    out: []Item,
) !Mapping {
    const face = &self.face;
    var cluster: normalize.Cluster = undefined;
    var peek = it.*;
    const mark = peek.nextCodepoint() orelse 0;
    const pair = base < 128 and mark != 0 and peek.i == peek.bytes.len;
    // Thai and Lao spacing vowels keep their own advance, even as .notdef.
    if (pair and (mark == 0xe33 or mark == 0xeb3)) {
        out[0] = .init(offset, try face.glyphIndex(base));
        out[1] = .init(@intCast(it.i), try face.glyphIndex(mark));
        return .{ .glyphs = out[0..2] };
    }
    // Preserve non-composing pairs even when reshaping a line break.
    const separate = pair and switch (mark) {
        0x483...0x487 => std.ascii.isAlphabetic(@intCast(base)) or base == ' ',
        0x300...0x33f => base == ' ',
        else => false,
    };
    const parts = if (separate) blk: {
        cluster[0] = normalize.Part.init(base, try face.glyphIndex(base), 0);
        cluster[1] = normalize.Part.init(mark, try face.glyphIndex(mark), 0);
        it.* = peek;
        break :blk cluster[0..2];
    } else try normalize.mapCluster(face, .canonical, base, it, &cluster);
    if (it.i != it.bytes.len) return error.UnsupportedLayout;
    var marked = false;
    if (parts.len > out.len) return error.NoRoom;
    for (parts, 0..) |part, i| {
        const id = part.id;
        // Without GPOS the fallback shaper may reposition even a missing mark.
        out[i] = mapPart(part, offset);
        if (i == 0) {
            out[i].props.mark = false;
            // Spaces and hyphens can hold marks. Only some fonts have every kind.
            if (Space.named(part.scalar) != null or part.scalar == 0x2011) {
                out[i].id = try nominal(face, part.scalar);
                if (out[i].id != 0) out[i].kind = try Space.kindOf(face, part.scalar);
            }
        } else if (id != 0) {
            marked = true;
        } else if (self.gpos == null and !out[i].kind.hidden()) return error.UnsupportedLayout;
    }
    return .{ .glyphs = out[0..parts.len], .marked = marked };
}

fn pictograph(scalar: u21) bool {
    return switch (scalar) {
        // Flags and skin tones too.
        0x2600...0x27bf, 0x1f000...0x1faff => true,
        // Sequences also join arrows and squares, as in a black cat.
        else => segment.isExtendedPictographic(scalar),
    };
}

// Where hidden controls start, if a marked letter comes before them.
fn controlAfterMarks(cluster: []const u8) ?usize {
    var it = Utf8View.initUnchecked(cluster).iterator();
    if (pictograph(it.nextCodepoint().?)) return null;
    const second = it.i;
    while (it.i < cluster.len) {
        const start = it.i;
        const scalar = it.nextCodepoint().?;
        if (scalar == 0x20e3) return null;
        // A grapheme joiner takes its place among the marks.
        if (Item.Kind.of(scalar) != null and scalar != 0x34f)
            return if (start == second) null else start;
    }
    return null;
}

fn isVoicing(scalar: u21) bool {
    return scalar == 0xff9e or scalar == 0xff9f;
}

// Emoji, keycaps, halfwidth kana with voicing, and characters with joiners or
// selectors, not marks alone.
fn isSequence(cluster: []const u8) bool {
    var it = Utf8View.initUnchecked(cluster).iterator();
    const picture = pictograph(it.nextCodepoint().?);
    while (it.nextCodepoint()) |scalar| {
        if (scalar == 0x34f) continue;
        if (picture and pictograph(scalar)) return true;
        if (Item.Kind.of(scalar) != null or scalar == 0x20e3 or isVoicing(scalar)) return true;
    }
    return false;
}

// Selectors that pick a variant disappear. The rest keep their own offsets
// until finishClusters.
fn mapSequence(face: *const FontFace, bytes: []const u8, offset: usize, out: []Item) !usize {
    var it: std.unicode.Utf8Iterator = .{ .bytes = bytes, .i = offset };
    const first = it.nextCodepoint().?;
    var scripts: ScriptIterator = .{ .clusters = .init(bytes[offset..it.i]) };
    if (scripts.next().?.complex) return error.UnsupportedLayout;
    const second = it.i;
    // Like HarfBuzz, never respell a character that has a selector.
    const selected = while (it.nextCodepoint()) |scalar| {
        if (isSelector(scalar)) break true;
    } else false;
    it.i = second;
    const id = if (selected) try face.glyphIndex(first) else try nominal(face, first);
    // A space can hold a joiner too.
    const space: Item.Kind = if (id != 0 and first >= 128) try Space.kindOf(
        face,
        first,
    ) else .visible;
    out[0] = .init(@intCast(offset), id);
    out[0].kind = space;
    var previous = first;
    var count: usize = 1;
    while (it.i < bytes.len) {
        const start = it.i;
        const scalar = it.nextCodepoint().?;
        if (isSelector(scalar) and !isSelector(previous)) {
            if (try face.variationGlyph(previous, scalar)) |variant| {
                out[count - 1].id = variant;
                previous = scalar;
                continue;
            }
        }
        const kind = Item.Kind.of(scalar);
        const joins = scalar == 0x20e3 or isVoicing(scalar) or pictograph(scalar);
        if (kind == null and !joins) return error.UnsupportedLayout;
        out[count] = .init(@intCast(start), try face.glyphIndex(scalar));
        out[count].kind = kind orelse .visible;
        count += 1;
        previous = scalar;
    }
    return count;
}

// Arabic and Syriac signs that font rules draw around or over what follows.
fn spansText(scalar: u21) bool {
    return switch (scalar) {
        0x0600...0x0605, 0x06dd, 0x070f, 0x0890, 0x0891, 0x08e2 => true,
        else => false,
    };
}

// Give joiners, selectors and emoji parts to the character they extend.
fn finishClusters(bytes: []const u8, glyphs: []Item) void {
    var start: usize = 0;
    var end: usize = 0;
    var owner: ?u32 = null;
    for (glyphs) |*glyph| {
        while (glyph.cluster >= end) {
            start = end;
            end = segment.graphemeEnd(bytes, start);
            // The letter after such a sign has its own offset in HarfBuzz.
            const first = scalarAt(bytes, start);
            if (spansText(first))
                end = start + (std.unicode.utf8CodepointSequenceLength(first) catch unreachable);
        }
        const scalar = scalarAt(bytes, glyph.cluster);
        // Only a surviving starter takes ownership. If GSUB consumed alef,
        // its missing mark keeps lam's cluster without losing its advance.
        if (glyph.cluster == start or scalar == 0x200c) {
            // HarfBuzz joins a pictograph after any ZWJ, even without the
            // preceding pictograph required for an editor grapheme by GB11.
            const joined = continues(scalar) or std.mem.endsWith(
                u8,
                bytes[0..start],
                "\u{200d}",
            ) and
                segment.isExtendedPictographic(scalar);
            if (!joined or owner == null) owner = glyph.cluster;
        }
        glyph.cluster = owner orelse glyph.cluster;
    }
}

const Rules = enum { font, none };

/// Double the glyph storage for a font that splits letters into more parts
/// than a run has room for.
fn layoutRun(
    self: *Shaper,
    gpa: Allocator,
    text: []const u8,
    range: Range,
    run: Run,
    out: []Glyph,
    rules: Rules,
) ![]const Glyph {
    while (true) {
        return self.layoutOnce(gpa, text, range, run, out, rules) catch |err| {
            const room = self.glyphs.capacity;
            if (err != error.NoRoom or room > 64 * (range.end - range.start + 1)) return err;
            try self.glyphs.ensureTotalCapacity(gpa, 2 * room);
            continue;
        };
    }
}

fn layoutOnce(
    self: *Shaper,
    gpa: Allocator,
    text: []const u8,
    range: Range,
    run: Run,
    out: []Glyph,
    rules: Rules,
) ![]const Glyph {
    const scale = self.pixelScale(run.ppem);
    if (scale > scale_max) return error.UnsupportedLayout;
    if (try self.rulesElsewhere(run.script)) return error.UnsupportedLayout;
    const bytes = text[range.start..range.end];
    const ordered = indic.engineOf(run.script) != null;
    if (!ordered and arabic.joins(run.script) and self.gsub == null)
        return error.UnsupportedLayout;
    const ruled = ordered or rules == .font and
        (self.gsub != null or self.gpos != null or self.kern != null);
    const plan = if (ruled) try self.planFor(gpa, run) else null;
    const has_indic = if (plan) |p| p.indic != null else false;
    // Keep a face's refusal in the same cache: fallback retries each grapheme.
    if (ordered and !has_indic and !scriptIsPlain(run.script)) return error.UnsupportedLayout;
    const definitions: layout.Definitions = try .init(self.gdef);
    const mapped = try if (has_indic) self.mapSyllables(
        gpa,
        bytes,
        run,
    ) else self.mapGlyphs(gpa, bytes, run);
    if (arabic.joins(run.script)) try self.join(gpa, text, range, mapped.glyphs);
    // HarfBuzz places these marks by their ink when the font has no rules.
    if (mapped.marked and markOrder(run) != null) {
        const p = plan orelse return error.UnsupportedLayout;
        if (p.gpos == null or !p.places_marks) return error.UnsupportedLayout;
    }
    var glyphs = mapped.glyphs;
    for (glyphs) |*glyph| {
        // Without glyph classes, HarfBuzz tells marks by their characters.
        glyph.props.base = !glyph.props.mark;
        try gsubClassify(&definitions, glyph);
    }
    if (plan) |p| if (has_indic or p.gsub.entries.len != 0) {
        const items = self.glyphs.items;
        const input: GlyphBuffer = .init(items, glyphs.len);
        const output = try if (p.indic) |*shaping| ruled: {
            const starts = range.start == 0 or
                !indic.Property.of(scalarAt(text, previousOffset(text, range.start))).word;
            break :ruled indic.apply(shaping, &p.gsub, definitions, input, starts);
        } else gsubApply(&p.gsub, definitions, input);
        glyphs = items[0..output.len];
        // Fonts split such a sign or the letter after it into parts to repeat.
        if (p.stretches) {
            var splits = false;
            var spans = false;
            for (glyphs) |glyph| {
                splits = splits or glyph.props.multiplied;
                spans = spans or spansText(scalarAt(bytes, glyph.cluster));
            }
            if (splits and spans) return error.UnsupportedLayout;
        }
    };
    try self.position(gpa, bytes, run, plan, definitions, glyphs, mapped.marked);
    if (glyphs.len > out.len) return error.OutputTooSmall;
    const backwards = run.backwards();
    if (backwards) {
        // Each cluster ends where the next begins, so its distance from the
        // end of the text gives the offset of its first logical byte.
        var next = bytes.len;
        var i = glyphs.len;
        while (i > 0) {
            const cluster = glyphs[i - 1].cluster;
            const offset: u32 = @intCast(bytes.len - next);
            while (i > 0 and glyphs[i - 1].cluster == cluster) : (i -= 1)
                glyphs[i - 1].cluster = offset;
            next = cluster;
        }
    }
    for (glyphs, self.positions.items, 0..) |glyph, pos, i| {
        const dest = &out[if (run.direction == .rtl and !backwards) glyphs.len - 1 - i else i];
        dest.* = .{
            .id = glyph.id,
            .cluster = @intCast(range.start + glyph.cluster),
            .x_advance = pos.x_advance,
            .y_advance = 0,
            .x_offset = pos.x_offset,
            .y_offset = pos.y_offset,
        };
    }
    return out[0..glyphs.len];
}

// Select the form each letter takes.
fn join(self: *Shaper, gpa: Allocator, text: []const u8, range: Range, glyphs: []Item) !void {
    const paragraph: arabic.Paragraph = .{ .text = text };
    try self.joining.resize(gpa, range.end - range.start);
    const items = try paragraph.forms(range.start, range.end, self.joining.items);
    // Marks can combine with their letter, which keeps its offset and form.
    var i: usize = 0;
    var next: usize = 0;
    var last: u16 = 0;
    for (glyphs) |*glyph| {
        if (glyph.kind == .barrier) {
            // A Mongolian variation selector shares the features of its letter.
            glyph.mask |= last;
            continue;
        }
        last = 0;
        if (glyph.props.mark or glyph.kind.hidden() and glyph.kind != .joiner) continue;
        if (glyph.kind == .joiner) {
            // This one can share the offset of the letter before it too.
            i = next;
            while (items[i].scalar != 0x200d) i += 1;
        } else while (items[i].cluster < range.start + glyph.cluster) i += 1;
        next = i + 1;
        last = items[i].form.mask();
        glyph.mask |= last;
    }
}

fn position(
    self: *Shaper,
    gpa: Allocator,
    bytes: []const u8,
    run: Run,
    plan: ?*const Plan,
    definitions: layout.Definitions,
    glyphs: []Item,
    marked: bool,
) !void {
    const scale = self.pixelScale(run.ppem);
    // Marks take no space of their own. Fonts for Indian scripts, Khmer and
    // Korean give them the width they need. Others widen some with rules.
    const Moment = enum { never, before_rules, after_rules };
    const shaping = if (plan) |p| p.indic else null;
    const zero_width: Moment = if (shaping) |known| switch (known.engine) {
        .indic, .khmer => .never,
        .burmese, .universal => .before_rules,
    } else if (run.script == .Hangul) .never else .after_rules;
    const gpos = if (plan) |p| if (p.gpos) |*g| g else null else null;
    // Neutral right-to-left text was reversed before substitution.
    const rtl = run.direction == .rtl and !run.backwards();
    const direction: GposDirection = if (rtl) .rtl else .ltr;
    try self.positions.resize(gpa, glyphs.len);
    const positions = self.positions.items;
    for (glyphs, positions) |glyph, *pos| {
        const own = gposScaled(try self.nominalAdvance(glyph.id), scale);
        pos.* = GposPosition.init(if (Space.of(glyph.kind)) |space| try space.width(
            self,
            run.ppem,
            own,
        ) else own);
        if (zero_width == .before_rules and glyph.props.mark) {
            if (gpos == null and direction == .ltr) pos.x_offset -= pos.x_advance;
            pos.x_advance = 0;
        }
    }
    if (gpos) |rules| {
        const store = if (self.store) |*s| s else null;
        const units: Scale = .{ .factor = scale, .ppem = run.ppem, .store = store };
        try gposApply(rules, definitions, glyphs, positions, units, direction);
    }
    if (plan) |p| if (p.legacy_kern) try kernApply(
        self.kern.?,
        glyphs,
        positions,
        scale,
        direction,
    );
    var hidden = false;
    for (glyphs, positions) |glyph, *pos| {
        if (glyph.kind.hidden()) {
            hidden = true;
            // HarfBuzz keeps the height, although nothing shows there.
            pos.x_advance = 0;
            pos.x_offset = 0;
        } else if (glyph.props.mark and zero_width == .after_rules) {
            // Without GPOS, a mark hangs over the glyph before it.
            if (gpos == null and direction == .ltr) pos.x_offset -= pos.x_advance;
            pos.x_advance = 0;
        }
    }
    try gposFinish(positions, direction);
    if (gpos == null and marked) {
        if (self.gsub != null) return error.UnsupportedLayout;
        try mark_fallback.apply(
            &self.face,
            self.gdef,
            bytes,
            glyphs,
            positions,
            run.ppem,
            scale,
        );
    }
    if (!hidden) return;
    // HarfBuzz draws hidden characters as spaces without a width.
    const space = try self.face.glyphIndex(' ');
    if (space == 0) return error.UnsupportedLayout;
    for (glyphs) |*glyph| {
        if (glyph.kind.hidden()) glyph.id = space;
    }
}

// Offset of the character that ends at this one.
fn previousOffset(bytes: []const u8, end: usize) usize {
    var start = end - 1;
    while (bytes[start] & 0xc0 == 0x80) start -= 1;
    return start;
}

pub const Run = struct {
    script: Script,
    complex: bool,
    direction: Direction,
    ppem: u16,
    style: Style,

    // Neutral text has no right-to-left forms. Like HarfBuzz, shape it from
    // the end of the text in visual order. Clusters count bytes from the end
    // until output, so ligatures and isolates follow the left-to-right rules.
    fn backwards(run: Run) bool {
        return run.script == .Common and run.direction == .rtl;
    }

    /// Leading neutrals join the first strong script, later ones the preceding script.
    /// Reads valid UTF-8 up to one grapheme past the run, so taking every run of a
    /// text takes linear time.
    pub fn next(it: *std.unicode.Utf8Iterator, ppem: u16) Run {
        const bytes = it.bytes[it.i..];
        var scripts: ScriptIterator = .{ .clusters = .init(bytes) };
        const run = scripts.next().?;
        it.i += run.end;
        return .{
            .script = run.script,
            .complex = run.complex,
            // Script-only default. A caller with bidi levels overrides this.
            .direction = .of(run.script),
            .ppem = ppem,
            .style = .{},
        };
    }
};

const Direction = enum(c_uint) {
    ltr = 4,
    rtl = 5,

    fn of(script: Script) Direction {
        return switch (script) {
            .Adlam,
            .Arabic,
            .Avestan,
            .Chorasmian,
            .Cypriot,
            .Elymaic,
            .Garay,
            .Hanifi_Rohingya,
            .Hatran,
            .Hebrew,
            .Imperial_Aramaic,
            .Inscriptional_Pahlavi,
            .Inscriptional_Parthian,
            .Kharoshthi,
            .Lydian,
            .Mandaic,
            .Manichaean,
            .Mende_Kikakui,
            .Meroitic_Cursive,
            .Meroitic_Hieroglyphs,
            .Nabataean,
            .Nko,
            .Old_Hungarian,
            .Old_North_Arabian,
            .Old_Sogdian,
            .Old_South_Arabian,
            .Old_Turkic,
            .Old_Uyghur,
            .Palmyrene,
            .Phoenician,
            .Psalter_Pahlavi,
            .Samaritan,
            .Sidetic,
            .Sogdian,
            .Syriac,
            .Thaana,
            .Yezidi,
            => .rtl,
            else => .ltr,
        };
    }
};

const Reference = if (builtin.is_test) struct {
    api: Api,
    font: *Font,
    buffer: *HbBuffer,
    language: *const Tongue,

    fn setSize(self: *const Reference, ppem: u16) void {
        const scale = @as(i32, ppem) * 64;
        self.api.hb_font_set_scale(self.font, scale, scale);
        self.api.hb_font_set_ppem(self.font, ppem, ppem);
    }
    fn open(font_bytes: []const u8, face_index: u32, axes: []const Axis) !Reference {
        const source = try openFace(font_bytes, face_index);
        var api: Api = undefined;
        inline for (@typeInfo(Api).@"struct".field_names) |name| {
            @field(api, name) = @extern(@FieldType(Api, name), .{ .name = name });
        }
        if (api.hb_version_atleast(15, 2, 0) == 0) {
            print(
                "The tests need HarfBuzz 15.2.0 or later. nix/harfbuzz.nix builds it.\n",
                .{},
            );
            return error.HarfBuzzTooOld;
        }
        const blob = api.hb_blob_create_or_fail(
            font_bytes.ptr,
            @intCast(font_bytes.len),
            .readonly,
            null,
            null,
        ) orelse
            return error.OutOfMemory;
        defer api.hb_blob_destroy(blob);
        const face = api.hb_face_create(blob, face_index & 0xffff);
        defer api.hb_face_destroy(face);
        const font = api.hb_font_create(face);
        errdefer api.hb_font_destroy(font);
        if (font == api.hb_font_get_empty()) return error.OutOfMemory;
        const coords = try variation.resolve(&source, face_index >> 16, axes);
        api.hb_font_set_var_coords_design(font, &coords.design, @intCast(coords.count));
        const buffer = api.hb_buffer_create();
        errdefer api.hb_buffer_destroy(buffer);
        if (api.hb_buffer_allocation_successful(buffer) == 0) return error.OutOfMemory;
        const language = api.hb_language_from_string("und", 3) orelse return error.OutOfMemory;
        return .{ .api = api, .font = font, .buffer = buffer, .language = language };
    }

    fn deinit(self: *Reference) void {
        self.api.hb_buffer_destroy(self.buffer);
        self.api.hb_font_destroy(self.font);
        self.* = undefined;
    }
    fn metrics(native: *Reference, ppem: u16) !Metrics {
        native.setSize(ppem);
        var extents: Extents = undefined;
        if (native.api.hb_font_get_h_extents(
            native.font,
            &extents,
        ) == 0) return error.MissingMetrics;
        return .{
            .ascender = extents.ascender,
            .descender = extents.descender,
            .line_gap = extents.line_gap,
        };
    }

    fn unitMetrics(native: *Reference, units_per_em: u16) UnitMetrics {
        const scale = @as(i32, units_per_em) * precision;
        native.api.hb_font_set_scale(native.font, scale, scale);
        return .{
            .line = .{
                .ascender = native.metric("hasc").?,
                .descender = native.metric("hdsc").?,
                .line_gap = native.metric("hlgp").?,
            },
            .underline = if (native.metric("undo")) |top| .{
                .position = top,
                .thickness = native.metric("unds").?,
            } else null,
            .strikeout = if (native.metric("stro")) |top| .{
                .position = top,
                .thickness = native.metric("strs").?,
            } else null,
            .x_height = native.metric("xhgt"),
            .cap_height = native.metric("cpht"),
            .subscript = if (native.metric("sbxo")) |x| .{
                .x = x,
                .y = native.metric("sbyo").?,
            } else null,
            .superscript = if (native.metric("spxo")) |x| .{
                .x = x,
                .y = native.metric("spyo").?,
            } else null,
        };
    }

    // HarfBuzz rounds positions, so ask for them in small parts of a font unit.
    const precision = 1024;

    fn metric(native: *Reference, tag: *const [4]u8) ?f32 {
        var value: i32 = undefined;
        const number = readInt(u32, tag, .big);
        if (native.api.hb_ot_metrics_get_position(native.font, number, &value) == 0) return null;
        return @as(f32, @floatFromInt(value)) / precision;
    }

    fn shape(self: *Reference, text: []const u8, ppem: u16, out: []Glyph) ![]const Glyph {
        var it = (try Utf8View.init(text)).iterator();
        const run: Run = .next(&it, ppem);
        if (it.i != text.len) return error.MixedScripts;
        return self.shapeRange(text, .{ .start = 0, .end = text.len }, run, out);
    }
    fn shapeRange(
        native: *Reference,
        text: []const u8,
        range: Range,
        run: Run,
        out: []Glyph,
    ) ![]const Glyph {
        native.setSize(run.ppem);
        const api = &native.api;
        const buffer = native.buffer;
        api.hb_buffer_clear_contents(buffer);
        const len: c_int = @intCast(range.end - range.start);
        api.hb_buffer_add_utf8(buffer, text.ptr, @intCast(text.len), @intCast(range.start), len);
        if (api.hb_buffer_allocation_successful(buffer) == 0) return error.OutOfMemory;
        api.hb_buffer_set_language(buffer, native.language);
        api.hb_buffer_set_script(buffer, readInt(u32, &unicode.scriptCode(run.script), .big));
        api.hb_buffer_set_direction(buffer, run.direction);
        var settings: [Style.features_max]Api.Choice = undefined;
        for (run.style.features, 0..) |setting, i| {
            settings[i] = .{ .tag = readInt(u32, &setting.tag, .big), .value = setting.value };
        }
        const shaped = api.hb_shape_full(
            native.font,
            buffer,
            &settings,
            @intCast(run.style.features.len),
            null,
        );
        if (api.hb_buffer_allocation_successful(buffer) == 0) return error.OutOfMemory;
        if (shaped == 0) return error.ShapingFailed;

        const count = api.hb_buffer_get_length(buffer);
        if (count > out.len) return error.OutputTooSmall;
        if (count == 0) return out[0..0];
        const infos = api.hb_buffer_get_glyph_infos(buffer, null);
        const positions = api.hb_buffer_get_glyph_positions(buffer, null);
        for (out[0..count], infos[0..count], positions[0..count]) |*glyph, info, pos| {
            glyph.* = .{
                .id = info.codepoint,
                .cluster = info.cluster,
                .x_advance = pos.x_advance,
                .y_advance = pos.y_advance,
                .x_offset = pos.x_offset,
                .y_offset = pos.y_offset,
            };
        }
        return out[0..count];
    }

    // HarfBuzz public ABI. The private words preserve the stride of both arrays.
    const Font = opaque {};
    const HbBuffer = opaque {};
    const Tongue = opaque {};
    const Extents = extern struct {
        ascender: i32,
        descender: i32,
        line_gap: i32,
        reserved: [9]i32,
    };
    const Info = extern struct { codepoint: u32, mask: u32, cluster: u32, private: [2]u32 };
    const HbPosition = extern struct {
        x_advance: i32,
        y_advance: i32,
        x_offset: i32,
        y_offset: i32,
        private: u32,
    };

    const Api = struct {
        pub const Face = opaque {};
        const Blob = opaque {};
        const Choice = extern struct {
            tag: u32,
            value: u32,
            start: c_uint = 0,
            end: c_uint = maxInt(c_uint),
        };
        const MemoryMode = enum(c_uint) { readonly = 1 };
        // Glyphs differ between versions, so an old library would fail many tests
        // without a word about the cause.
        hb_version_atleast: *const fn (c_uint, c_uint, c_uint) callconv(.c) c_int,
        hb_blob_create_or_fail: *const fn (
            [*]const u8,
            c_uint,
            MemoryMode,
            ?*anyopaque,
            ?*const fn (?*anyopaque) callconv(.c) void,
        ) callconv(.c) ?*Blob,
        hb_blob_destroy: *const fn (*Blob) callconv(.c) void,
        hb_face_create: *const fn (*Blob, c_uint) callconv(.c) *Face,
        hb_face_destroy: *const fn (*Face) callconv(.c) void,
        hb_font_set_var_coords_design: *const fn (*Font, [*]const f32, c_uint) callconv(.c) void,
        hb_font_create: *const fn (*Face) callconv(.c) *Font,
        hb_font_get_empty: *const fn () callconv(.c) *Font,
        hb_font_destroy: *const fn (*Font) callconv(.c) void,
        hb_font_set_scale: *const fn (*Font, c_int, c_int) callconv(.c) void,
        hb_font_set_ppem: *const fn (*Font, c_uint, c_uint) callconv(.c) void,
        hb_ot_metrics_get_position: *const fn (*Font, u32, *i32) callconv(.c) c_int,
        hb_font_get_h_extents: *const fn (*Font, *Extents) callconv(.c) c_int,
        hb_language_from_string: *const fn ([*]const u8, c_int) callconv(.c) ?*const Tongue,
        hb_buffer_create: *const fn () callconv(.c) *HbBuffer,
        hb_buffer_destroy: *const fn (*HbBuffer) callconv(.c) void,
        hb_buffer_allocation_successful: *const fn (*HbBuffer) callconv(.c) c_int,
        hb_buffer_clear_contents: *const fn (*HbBuffer) callconv(.c) void,
        hb_buffer_add_utf8: *const fn (
            *HbBuffer,
            [*]const u8,
            c_int,
            c_uint,
            c_int,
        ) callconv(.c) void,
        hb_buffer_set_language: *const fn (*HbBuffer, *const Tongue) callconv(.c) void,
        hb_buffer_set_script: *const fn (*HbBuffer, u32) callconv(.c) void,
        hb_buffer_set_direction: *const fn (*HbBuffer, Direction) callconv(.c) void,
        hb_shape_full: *const fn (
            *Font,
            *HbBuffer,
            ?[*]const Choice,
            c_uint,
            ?[*]const ?[*:0]const u8,
        ) callconv(.c) c_int,
        hb_buffer_get_length: *const fn (*HbBuffer) callconv(.c) c_uint,
        hb_buffer_get_glyph_infos: *const fn (*HbBuffer, ?*c_uint) callconv(.c) [*]const Info,
        hb_buffer_get_glyph_positions: *const fn (
            *HbBuffer,
            ?*c_uint,
        ) callconv(.c) [*]const HbPosition,
    };
} else void;

/// A file under fonts/truetype of the Debian packages in nix/fonts.nix. Set
/// TEST_FONTS to use other copies.
fn readFont(name: []const u8) ![]u8 {
    const root = testing.environ.getPosix("TEST_FONTS") orelse "/usr/share/fonts/truetype";
    const dir = try Io.Dir.cwd().openDir(testing.io, root, .{});
    defer dir.close(testing.io);
    return dir.readFileAlloc(testing.io, name, testing.allocator, .limited(32 << 20)) catch |err| {
        print("cannot read {s}/{s}\n", .{ root, name });
        return err;
    };
}

fn testFont() ![]u8 {
    return readFont("dejavu/DejaVuSans.ttf");
}

fn cffFixture() [290]u8 {
    // Three empty charstrings. A and B share an advance but have distinct bearings.
    var bytes: [290]u8 = @splat(0);
    @memcpy(bytes[0..6], "OTTO\x00\x06");
    const tags = [_]*const [4]u8{ "CFF ", "cmap", "head", "hhea", "hmtx", "maxp" };
    const offsets = [_]u32{ 108, 140, 180, 236, 272, 284 };
    const lengths = [_]u32{ 31, 40, 54, 36, 10, 6 };
    for (tags, offsets, lengths, 0..) |tag, offset, length, i| {
        const entry = bytes[12 + i * 16 ..];
        @memcpy(entry[0..4], tag);
        std.mem.writeInt(u32, entry[8..12], offset, .big);
        std.mem.writeInt(u32, entry[12..16], length, .big);
    }
    @memcpy(bytes[108..139], "\x01\x00\x04\x01\x00\x01\x01\x01\x02A" ++
        "\x00\x01\x01\x01\x03\xa0\x11\x00\x00\x00\x00" ++
        "\x00\x03\x01\x01\x02\x03\x04\x0e\x0e\x0e");
    @memcpy(bytes[140..154], "\x00\x00\x00\x01\x00\x03\x00\x0a\x00\x00\x00\x0c\x00\x0c");
    bytes[159] = 28;
    bytes[167] = 1;
    bytes[171] = 'A';
    bytes[175] = 'B';
    bytes[179] = 1;
    bytes[181] = 1; // head version 1.0.
    @memcpy(bytes[198..200], "\x03\xe8");
    bytes[237] = 1; // hhea version 1.0.
    @memcpy(bytes[240..244], "\x03\x20\xff\x38");
    bytes[271] = 2;
    @memcpy(bytes[272..282], "\x01\x90\x00\x00\x02\x58\x00\x03\xff\xf9");
    @memcpy(bytes[284..290], "\x00\x00\x50\x00\x00\x03");
    return bytes;
}

test "CFF1 shapes from cmap and shared hmtx advances without quadratic outlines" {
    const bytes = cffFixture();
    try testing.expectError(error.UnsupportedCff, FontFace.init(&bytes));
    var unsupported = bytes;
    @memcpy(unsupported[12..16], "CFF2");
    try testing.expectError(error.UnsupportedCff2, init(&unsupported, 0));
    unsupported = bytes;
    @memcpy(unsupported[28..32], "fvar");
    try testing.expectError(error.UnsupportedCff, init(&unsupported, 0));
    unsupported = bytes;
    unsupported[289] = 2; // maxp disagrees with the CharStrings INDEX.
    try testing.expectError(error.InvalidFont, init(&unsupported, 0));
    unsupported = bytes;
    unsupported[91] = 9; // Truncated trailing bearing in hmtx.
    try testing.expectError(error.InvalidFont, init(&unsupported, 0));

    var shaper = try init(&bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(&bytes, 0, &.{});
    defer reference.deinit();
    var actual: [2]Glyph = undefined;
    var expected: [2]Glyph = undefined;
    try testing.expectEqual(try reference.metrics(13), try shaper.metrics(13));
    const want = try reference.shape("BA", 13, &expected);
    try testing.expectEqualSlices(
        Glyph,
        want,
        try shaper.shape(testing.allocator, "BA", 13, &actual),
    );
    try testing.expectEqual(2, actual[0].id);
    try testing.expectEqual(499, actual[0].x_advance);
    const face = &shaper.face;
    try testing.expectEqual(-7, try face.rawBearing(2));
    try testing.expectError(error.InvalidGlyph, face.advance(3));
    try testing.expectError(error.UnsupportedCff, face.outline(1, &.{}));
}

fn variableFont(bytes: []u8, table: enum { HVAR, MVAR }, peak: u16) !void {
    const face: FontFace = try .init(bytes);
    // Reuse two unused tables in directory order.
    const fvar = @constCast(try face.table("fpgm"));
    const data = @constCast(try face.table("MATH"));
    for (0..face.directory.len / 16) |i| {
        const tag = @constCast(face.directory[i * 16 ..][0..4]);
        if (std.mem.eql(u8, tag, "fpgm")) @memcpy(tag, "fvar");
        if (std.mem.eql(u8, tag, "MATH")) @memcpy(tag, @tagName(table));
    }
    const axes = [_]u16{ 1, 0, 16, 2, 2, 20, 1, 12 } ++
        [_]u16{ 0x7767, 0x6874, 100, 0, 400, 0, 900, 0, 0, 256 } ++ // wght
        [_]u16{ 0x7764, 0x7468, 50, 0, 100, 0, 200, 0, 0, 257 } ++ // wdth
        [_]u16{ 258, 0, 900, 0, 150, 0 };
    // Both headers select the same -202 delta. A zero peak makes it constant.
    const header: [10]u16 = switch (table) {
        .HVAR => .{ 1, 0, 0, 20, 0, 58, 0, 0, 0, 0 }, // Repeated for every glyph, including fi.
        .MVAR => .{ 1, 0, 0, 8, 1, 20, 0x6861, 0x7363, 0, 0 }, // hasc
    };
    const deltas_table = header ++
        [_]u16{ 1, 0, 12, 1, 0, 28, 2, 1, 0, peak, 16384, 0, peak, 16384 } ++
        [_]u16{ 1, 1, 1, 0, 0xff36, 0, 1, 0 };
    for (axes, 0..) |value, i| std.mem.writeInt(u16, fvar[2 * i ..][0..2], value, .big);
    for (deltas_table, 0..) |value, i| std.mem.writeInt(u16, data[2 * i ..][0..2], value, .big);
}

test "advances use all 16 bits, before and after a variation" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    const face: FontFace = try .init(bytes);
    const offset = 4 * @as(usize, try face.glyphIndex('A'));
    const advance = @constCast(face.hmtx[offset..][0..2]);
    for ([_]u16{ 0, 101 }) |reduction| {
        if (reduction != 0) try variableFont(bytes, .HVAR, 16384);
        const axes = [_]Axis{
            .{ .tag = "wght".*, .value = 650 },
            .{ .tag = "wdth".*, .value = 200 },
        };
        for ([_]u16{ 32767, 32768, 65535 }) |width| {
            std.mem.writeInt(u16, advance, width, .big);
            var shaper = try initWithAxes(bytes, 0, &axes);
            defer shaper.deinit(testing.allocator);
            var reference = try Reference.open(bytes, 0, &axes);
            defer reference.deinit();
            var out: [1]Glyph = undefined;
            const expected = (try reference.shape("A", 32, &out))[0];
            // 2048 units per em.
            try testing.expectEqual(width - reduction, expected.x_advance);
            try testing.expectEqual(
                expected,
                (try shaper.shape(testing.allocator, "A", 32, &out))[0],
            );
        }
    }
}

test "default coordinates leave advances alone, whether a caller names them or not" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    // Claims a change of -202 units everywhere.
    try variableFont(bytes, .HVAR, 0);
    const axes = [_]Axis{.{ .tag = "wght".*, .value = 400 }};
    for (0..2) |count| {
        var shaper = try initWithAxes(bytes, 0, axes[0..count]);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, axes[0..count]);
        defer reference.deinit();
        var out: [1]Glyph = undefined;
        try testing.expectEqual(1401, (try reference.shape("A", 32, &out))[0].x_advance);
        try testing.expectEqual(
            1401,
            (try shaper.shape(testing.allocator, "A", 32, &out))[0].x_advance,
        );
    }
}

test "MVAR affects line metrics even without an explicit instance" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    try variableFont(bytes, .MVAR, 0);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    try testing.expectEqual(1699, (try shaper.metrics(32)).ascender);
}

test "metrics only reject scaled values outside i32" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    // At scale 128, 16,777,215 font units is the largest integer whose 26.6
    // result fits i32; 16,777,216 rounds to 2^31 and does not.
    shaper.mvar.ascender = 16_777_215 - 1901;
    try testing.expectEqual(@as(i32, 2_147_483_520), (try shaper.metrics(4096)).ascender);
    shaper.mvar.ascender = 16_777_216 - 1901;
    try testing.expectError(error.UnsupportedPpem, shaper.metrics(4096));

    shaper.mvar.ascender = 0;
    shaper.mvar.descender = -16_776_733; // line magnitude 16,777,216: -2^31 fits.
    try testing.expectEqual(@as(i32, -2_147_483_648), (try shaper.metrics(4096)).descender);
    shaper.mvar.descender = -16_776_735; // line magnitude 16,777,218: outside i32.
    try testing.expectError(error.UnsupportedPpem, shaper.metrics(4096));
}

test "MVAR keeps fractional named instance deltas until scaling" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    try variableFont(bytes, .MVAR, 16384);
    const face: FontFace = try .init(bytes);
    // Supply HVAR for non-default advances using the same two-axis store.
    const hvar = @constCast(try face.table("GSUB"));
    const mvar = try face.table("MVAR");
    const header = [_]u16{ 1, 0, 0, 20, 0, 58, 0, 0, 0, 0 };
    for (header, 0..) |value, i| std.mem.writeInt(u16, hvar[2 * i ..][0..2], value, .big);
    @memcpy(hvar[20..64], mvar[20..64]);
    for (0..face.directory.len / 16) |i| {
        const tag = @constCast(face.directory[i * 16 ..][0..4]);
        if (std.mem.eql(u8, tag, "GSUB")) @memcpy(tag, "HVAR");
    }
    // Named width contributes 1/2, overriding weight multiplies that by 1/2.
    const axes = [_]Axis{.{ .tag = "wght".*, .value = 650 }};
    for ([_]i32{ 3600, 3701 }, 0..) |expected, count| {
        var shaper = try initWithAxes(bytes, 1 << 16, axes[0..count]);
        defer shaper.deinit(testing.allocator);
        try testing.expectEqual(expected, (try shaper.metrics(64)).ascender);
    }
}

test "named instance and override determine variable advances" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    try variableFont(bytes, .HVAR, 16384);
    for ([_]f32{ 900, 650 }, [_]i32{ 1169, 1220 }) |weight, expected| {
        var override = [_]Axis{.{ .tag = "wght".*, .value = weight }};
        const settings = override[0..@intFromBool(weight != 900)];
        var shaper = try initWithAxes(bytes, 1 << 16, settings);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 1 << 16, settings);
        defer reference.deinit();
        override[0].value = 400;
        var actual: [8]Glyph = undefined;
        var wanted: [8]Glyph = undefined;
        try testing.expectEqual(try reference.metrics(19), try shaper.metrics(19));
        const latin = try shaper.shape(testing.allocator, "AVfi", 32, &actual);
        try testing.expectEqual(expected, latin[0].x_advance);
        try testing.expectEqualSlices(Glyph, try reference.shape("AVfi", 32, &wanted), latin);
        const mixed = "AVX\u{301}\u{301}\u{301}";
        try testing.expectError(
            error.UnsupportedShaping,
            shaper.shape(testing.allocator, mixed, 19, &actual),
        );
    }
}

test "the first matching range replaces features, and rvrn runs before the rest" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    try variableFont(bytes, .HVAR, 16384);
    const face: FontFace = try .init(bytes);
    var id: [4]u16 = undefined;
    for (&id, "abcd") |*glyph, char| glyph.* = try face.glyphIndex(char);
    const a, const b, const c, const d = id;
    const words = [_]u16{ 1, 1, 14, 36, 60, 0, 130 } ++
        // Header: scripts, features, lookups, variations.
        [_]u16{ 1, 0x4446, 0x4c54, 8, 4, 0, 0, 0xffff, 2, 0, 1 } ++ // DFLT
        [_]u16{ 2, 0x6361, 0x6c74, 14, 0x7276, 0x726e, 20, 0, 1, 0, 0, 0 } ++
        // calt: b to c. rvrn: nothing.
        [_]u16{ 3, 8, 28, 48 } ++
        [_]u16{ 1, 0, 1, 8, 1, 6, c -% b, 1, 1, b } ++
        [_]u16{ 1, 0, 1, 8, 1, 6, b -% a, 1, 1, a } ++
        [_]u16{ 1, 0, 1, 8, 1, 6, d -% a, 1, 2, a, d } ++ // Running this twice changes a again.
        [_]u16{ 1, 0, 0, 2, 0, 24, 0, 64, 0, 50, 0, 82 } ++ // Two ranges that share wght 0.25.
        [_]u16{ 2, 0, 10, 0, 18, 1, 0, 0, 0x1000, 1, 1, 0, 0x2000 } ++
        // wght 0 to 0.25, wdth 0 to 0.5.
        [_]u16{ 1, 0, 6, 1, 0, 0x1000, 0x4000 } ++ // wght 0.25 to 1.
        [_]u16{ 1, 0, 1, 1, 0, 12, 0, 1, 1 } ++ // rvrn: a to b.
        [_]u16{ 1, 0, 2, 0, 0, 18, 1, 0, 22, 0, 0, 0, 1, 2 }; // calt: nothing. rvrn: a to d.
    const gsub = @constCast(try face.table("GSUB"));
    for (words, 0..) |word, i| std.mem.writeInt(u16, gsub[2 * i ..][0..2], word, .big);

    const Case = struct { wght: f32, wdth: f32 = 100, count: usize = 2, want: [2]u16 };
    for ([_]Case{
        // The implicit default is in the first range.
        .{ .wght = 0, .count = 0, .want = .{ c, c } },
        .{ .wght = 399, .want = .{ a, c } },
        .{ .wght = 400, .want = .{ c, c } },
        .{ .wght = 525, .want = .{ c, c } },
        .{ .wght = 526, .want = .{ d, b } },
        .{ .wght = 400, .wdth = 151, .want = .{ a, c } }, // Every condition must hold.
        .{ .wght = 525, .wdth = 151, .want = .{ d, b } },
    }) |case| {
        const axes = [_]Axis{
            .{ .tag = "wght".*, .value = case.wght },
            .{ .tag = "wdth".*, .value = case.wdth },
        };
        var shaper = try initWithAxes(bytes, 0, axes[0..case.count]);
        defer shaper.deinit(testing.allocator);
        var out: [2]Glyph = undefined;
        const result = try shaper.shape(testing.allocator, "ab", 32, &out);
        for (case.want, result) |want, glyph| try testing.expectEqual(want, glyph.id);
        var reference = try Reference.open(bytes, 0, axes[0..case.count]);
        defer reference.deinit();
        var expected: [2]Glyph = undefined;
        try testing.expectEqualSlices(Glyph, try reference.shape("ab", 32, &expected), result);
    }

    gsub[165] = 9; // An unknown condition format never matches.
    var unknown = try init(bytes, 0);
    defer unknown.deinit(testing.allocator);
    var out: [1]Glyph = undefined;
    try testing.expectEqual(a, (try unknown.shape(testing.allocator, "a", 32, &out))[0].id);
    gsub[10] = 0xff; // The variations start past the end of the table.
    try testing.expectError(error.InvalidFont, init(bytes, 0));
}

test "Hebrew ignores kerning from a font without Hebrew positioning rules" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    const face: FontFace = try .init(bytes);
    const gpos = @constCast(try face.table("GPOS"));
    // Kern two closing parentheses by -100. Right-to-left text mirrors them.
    // DejaVu's kern table has no such pair.
    const paren = try face.glyphIndex('(');
    for ([_][2]u16{ .{ 0x4446, 0x4c54 }, .{ 0x6865, 0x6272 } }, [_]i32{ 0, -100 }) |tag, kerning| {
        const words = [_]u16{ 1, 0, 10, 30, 44, 1, tag[0], tag[1], 8, 4, 0, 0, 0xffff, 1, 0 } ++
            [_]u16{ 1, 0x6b65, 0x726e, 8, 0, 1, 0, 1, 4, 2, 0, 1, 8 } ++ // One kern lookup.
            [_]u16{ 1, 12, 4, 0, 1, 18, 1, 1, paren, 1, paren, 0xff9c };
        for (words, 0..) |word, i| std.mem.writeInt(u16, gpos[2 * i ..][0..2], word, .big);
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        var actual: [3]Glyph = undefined;
        var expected: [3]Glyph = undefined;
        // Visual order, so the pair comes first. One font unit is one step at 32 ppem.
        const result = try shaper.shape(testing.allocator, "א))", 32, &actual);
        try testing.expectEqual(kerning, result[1].x_advance - result[0].x_advance);
        try testing.expectEqualSlices(Glyph, try reference.shape("א))", 32, &expected), result);
    }

    // Without Hebrew rules, a pair in the kern table applies. So it does
    // without any GPOS, also to Latin.
    std.mem.writeInt(u32, gpos[12..16], readInt(u32, "DFLT", .big), .big);
    const kern = @constCast(try face.table("kern"));
    const only = [_]u16{ 20, 1, 1, 0, 0, 0, paren, paren, 0xff9c }; // One subtable with one pair.
    for (only, 3..) |word, i| std.mem.writeInt(u16, kern[2 * i ..][0..2], word, .big);
    for ([_]bool{ true, false }) |positioned| {
        if (!positioned) @memcpy(
            @constCast(bytes[std.mem.find(u8, bytes, "GPOS").?..][0..4]),
            "none",
        );
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        var actual: [3]Glyph = undefined;
        var expected: [3]Glyph = undefined;
        for ([_][]const u8{ "א))", "A((" }) |text| {
            const result = try shaper.shape(testing.allocator, text, 32, &actual);
            const pair = if (text[0] == 'A') result[1..3] else result[0..2];
            const kerned = !positioned or text[0] != 'A';
            try testing.expectEqual(if (kerned) @as(i32, -50) else 0, pair[1].x_offset);
            try testing.expectEqualSlices(Glyph, try reference.shape(text, 32, &expected), result);
        }
    }
}

test "Thai, Lao and Khmer ignore an old kern table" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    // Hide the rules that take the place of the table.
    const directory = @constCast((try FontFace.init(bytes)).directory);
    @memcpy(directory[std.mem.find(u8, directory, "GPOS").?..][0..4], "GPOT");
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [2]Glyph = undefined;
    var actual: [2]Glyph = undefined;
    for ([_]Script{ .Latin, .Thai, .Lao, .Khmer }) |script| {
        const kerns = script == .Latin;
        const run: Run = .{
            .script = script,
            .direction = .ltr,
            .complex = false,
            .ppem = 64,
            .style = .{},
        };
        const want = try reference.shapeRange("-T", .{ .start = 0, .end = 2 }, run, &expected);
        try testing.expectEqual(kerns, want[1].x_offset != 0);
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shapeRun(testing.allocator, "-T", run, &actual),
        );
    }
}

test "a hidden character keeps the height that a rule gives it" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    const face: FontFace = try .init(bytes);
    const mark = try face.glyphIndex(0x200e);
    const words = [_]u16{ 1, 0, 10, 30, 44 } ++ // Header: script, feature and lookup lists.
        [_]u16{ 1, 0x4446, 0x4c54, 8, 4, 0, 0, 0xffff, 1, 0 } ++ // DFLT
        [_]u16{ 1, 0x6b65, 0x726e, 8, 0, 1, 0 } ++ // kern
        // Move U+200E right, up and apart.
        [_]u16{ 1, 4, 1, 0, 1, 8, 1, 12, 7, 100, 200, 300, 1, 1, mark };
    const gpos = @constCast(try face.table("GPOS"));
    for (words, 0..) |word, i| std.mem.writeInt(u16, gpos[2 * i ..][0..2], word, .big);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [3]Glyph = undefined;
    var actual: [3]Glyph = undefined;
    const want = try reference.shape("a\u{200e}b", 32, &expected);
    try testing.expectEqual(
        [3]i32{ 0, 0, 200 },
        .{ want[1].x_advance, want[1].x_offset, want[1].y_offset },
    );
    try testing.expectEqualSlices(
        Glyph,
        want,
        try shaper.shape(testing.allocator, "a\u{200e}b", 32, &actual),
    );
}

test "composition requires the resulting glyph, not the separate input glyphs" {
    const bytes = cffFixture();
    var shaper = try init(&bytes, 0);
    defer shaper.deinit(testing.allocator);
    var actual: [2]Glyph = undefined;
    var expected: [2]Glyph = undefined;
    // This cmap has A but neither Á nor the accent. Without positioning rules,
    // HarfBuzz would place the missing accent itself.
    const accent = "A\u{301}";
    try testing.expectError(
        error.UnsupportedShaping,
        shaper.shape(testing.allocator, accent, 13, &actual),
    );

    // Conversely, a font with only À and Á needs neither input glyph nor GPOS.
    var composed = bytes;
    composed[171] = 'À';
    composed[175] = 'Á';
    var mapped = try init(&composed, 0);
    defer mapped.deinit(testing.allocator);
    var hb = try Reference.open(&composed, 0, &.{});
    defer hb.deinit();
    const combined = try hb.shape(accent, 13, &expected);
    try testing.expectEqualSlices(
        Glyph,
        combined,
        try mapped.shape(testing.allocator, accent, 13, actual[0..1]),
    );
    try testing.expectEqual(2, actual[0].id);
    try testing.expectEqual(499, actual[0].x_advance);
}

test "decomposed text and missing composites match HarfBuzz" {
    const bytes = try readFont("jetbrains-mono/JetBrainsMono-Regular.ttf");
    defer testing.allocator.free(bytes);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [32]Glyph = undefined;
    var actual: [32]Glyph = undefined;
    // The font spells U+0231 in three glyphs, more than its bytes.
    for ([_][]const u8{
        "\u{231}\u{231}",
        "и\u{306}е\u{308}Й",
        "ι\u{308}\u{301}ς",
        "a\u{301}\u{323}",
    }) |text| {
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        const want = try reference.shape(text, 16, &expected);
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shape(testing.allocator, text, 16, &actual),
        );
        if (text.len == 4) try testing.expectEqual(6, want.len);
    }
}

// More marks than HarfBuzz puts in order.
const endless = "X" ++ @as([66]u8, @bitCast(@as([33][2]u8, @splat("\u{301}".*))));

test "unsupported mark stacks leave simple Latin usable" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var out: [3]Glyph = undefined;
    try testing.expectEqual(1901, (try shaper.metrics(32)).ascender);
    const latin = try shaper.shape(testing.allocator, "AVfi", 32, &out);
    try testing.expectEqual(3, latin.len);
    try testing.expectEqual(1270, latin[0].x_advance);
    try testing.expectEqual(2, latin[2].cluster);
    const before = out;
    // At 16 ppem the below-base anchor delta is -214.5 in 26.6 units.
    const below = try shaper.shape(testing.allocator, "J\u{323}", 16, &out);
    try testing.expectEqual(-214, below[1].y_offset);
    const before_fallback = out;
    try testing.expectError(
        error.UnsupportedShaping,
        shaper.shape(testing.allocator, endless, 16, &out),
    );
    try testing.expectEqualSlices(Glyph, &before_fallback, &out);
    try testing.expectEqualSlices(
        Glyph,
        &before,
        try shaper.shape(testing.allocator, "AVfi", 32, &out),
    );
}

test "missing scalars keep .notdef advances" {
    const bytes = cffFixture();
    var shaper = try init(&bytes, 0);
    defer shaper.deinit(testing.allocator);
    var out: [3]Glyph = undefined;
    const glyphs = try shaper.shape(testing.allocator, "A\u{10ffff}B", 13, &out);
    try testing.expectEqual(3, glyphs.len);
    try testing.expectEqual(0, glyphs[1].id);
    try testing.expectEqual(333, glyphs[1].x_advance);
    try testing.expectEqual(5, glyphs[2].cluster);
    var reference = try Reference.open(&bytes, 0, &.{});
    defer reference.deinit();
    var expected: [3]Glyph = undefined;
    // Neither an arrow, an ellipsis nor an ideograph has another spelling, and
    // this font lacks the acute accent for another "Á".
    for ([_][]const u8{
        "A→B",
        "A⇒B",
        "A∈B",
        "B…",
        "A№A",
        "漢字",
        "漢A",
        "A\u{2003}",
        "Á",
        "й",
    }) |text| {
        var it = (try Utf8View.init(text)).iterator();
        while (it.i < text.len) {
            const start = it.i;
            const run: Run = .next(&it, 13);
            const range: Range = .{ .start = start, .end = it.i };
            const want = try reference.shapeRange(text, range, run, &expected);
            try testing.expectEqualSlices(
                Glyph,
                want,
                try shaper.shapeRange(testing.allocator, text, range, run, &out),
            );
        }
    }
    const before = out;
    try testing.expectError(
        error.UnsupportedShaping,
        shaper.shape(testing.allocator, "\u{11013}", 13, &out),
    );
    try testing.expectEqualSlices(Glyph, &before, &out);
    try testing.expectError(error.UnsupportedPpem, shaper.metrics(2001));
}

test "missingGlyph reports invalid ppem and the .notdef advance" {
    const bytes = cffFixture();
    var shaper = try init(&bytes, 0);
    defer shaper.deinit(testing.allocator);
    try testing.expectError(error.InvalidPpem, shaper.missingGlyph(7, 0));
    const missing = try shaper.missingGlyph(7, 13);
    try testing.expectEqual(Glyph{
        .id = 0,
        .cluster = 7,
        .x_advance = 333,
        .y_advance = 0,
        .x_offset = 0,
        .y_offset = 0,
    }, missing);
    try testing.expectError(error.UnsupportedShaping, shaper.missingGlyph(7, 2001));
}

test "isolate and invisible character queries" {
    try testing.expect(isIsolate(0x2067));
    try testing.expect(!isIsolate(0x00ad));
    try testing.expect(!isIsolate('a'));
    try testing.expect(isInvisible(0x2067));
    try testing.expect(isInvisible(0x00ad));
    try testing.expect(!isInvisible('a'));
}

test "a missing mark has no width unless the font classifies its glyphs" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    const face: FontFace = try .init(bytes);
    const classes = @constCast((try face.table("GDEF"))[4..6]);
    for ([_]bool{ true, false }) |classified| {
        if (!classified) @memset(classes, 0);
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        var actual: [3]Glyph = undefined;
        var expected: [3]Glyph = undefined;
        const got = try shaper.shape(testing.allocator, "X\u{1ab0}", 16, &actual);
        try testing.expectEqual(0, got[1].id);
        try testing.expectEqual(classified, got[1].x_advance != 0);
        try testing.expectEqualSlices(Glyph, try reference.shape("X\u{1ab0}", 16, &expected), got);
    }
}

test "emoji ligatures, variants and unresolved sequences match HarfBuzz" {
    for ([_][]const u8{ "dejavu/DejaVuSans.ttf", "noto/NotoColorEmoji.ttf" }) |name| {
        const bytes = try readFont(name);
        defer testing.allocator.free(bytes);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var expected: [16]Glyph = undefined;
        var actual: [16]Glyph = undefined;
        for ([_][]const u8{
            "😀",
            "🇨🇦",
            "🇨\u{200d}😄",
            "🏻\u{200d}👩",
            "😀🇨\u{200d}😄‍👩😀",
            "👍🏽",
            "👩🏽‍💻",
            "❤️",
            "😶‍🌫️",
            "a😶‍🌫️b",
            "🐈‍⬛🐦‍⬛",
            "🙂‍↔️🙂‍↕",
            "↔️⭕️",
        }) |input| {
            const want = try reference.shape(input, 16, &expected);
            try testing.expectEqualSlices(
                Glyph,
                want,
                try shaper.shape(testing.allocator, input, 16, &actual),
            );
        }
    }
}

test "hidden controls part letters only where HarfBuzz lets them" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    const ligature = try shaper.face.glyphIndex('ﬁ');
    var expected: [64]Glyph = undefined;
    var actual: [64]Glyph = undefined;
    // Only the non-joiner stops a ligature. All of them let kerning through.
    for ([_][]const u8{
        "\u{ad}",
        "\u{200b}",
        "\u{200c}",
        "\u{200d}",
        "\u{fe0f}",
        "\u{34f}",
    }) |control| {
        var buffer: [8]u8 = undefined;
        const joined = try shaper.shape(
            testing.allocator,
            try std.mem.print(&buffer, "f{s}i", .{control}),
            16,
            &actual,
        );
        try testing.expectEqual(!std.mem.eql(u8, control, "\u{200c}"), joined[0].id == ligature);
        try testing.expectEqual(0, joined[1].x_advance);
        const kerned = try shaper.shape(
            testing.allocator,
            try std.mem.print(&buffer, "A{s}V", .{control}),
            32,
            &actual,
        );
        try testing.expectEqual(1270, kerned[0].x_advance);
    }
    for ([_][]const u8{
        "f\u{ad}i A\u{200c}V\u{200c}f\u{200c}\u{200b}i\u{200d}",
        "X\u{301}\u{200e}X\u{323}\u{200c}\u{feff}fi\u{34f}x",
        "©\u{fe0f}™\u{fe0e} 1\u{fe0f}\u{20e3}#\u{20e3}*\u{fe0f}",
        "а\u{200b}б\u{2060}в\u{200c}г",
        "字\u{e0100}\u{200b}体\u{fe00}、",
        "🏴\u{e0067}\u{e0062}\u{e007f}❤\u{fe0f}\u{200d}🔥",
        "می\u{200c}خواهم",
        "لَ\u{200e}ا\u{64f} ل\u{200d}ا",
        "\u{ad}\u{ad}\u{ad}f\u{ad}\u{ad}i\u{ad}\u{200c}\u{200c}",
        "\u{200f}لَ\u{200c}\u{200c}ا\u{200d}\u{200e}ل\u{ad}ا",
        "ש\u{200d}ל\u{200c}ו\u{200f}ם",
        // Marks behind a control can still hang from the letter before it.
        "Ƹ\u{2060}\u{300}. e\u{34f}\u{301} e\u{301}\u{34f}\u{323}",
        "\u{200d}\u{301}a\u{200b}\u{308}\u{200d}\u{323}",
        "ل\u{2066}\u{64e}ا\u{2069}",
    }) |text| {
        const want = try reference.shape(text, 16, &expected);
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shape(testing.allocator, text, 16, &actual),
        );
    }
}

test "a contextual rule names a hidden control or looks past it" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    const face: FontFace = try .init(bytes);
    const a = try face.glyphIndex('a');
    const gsub = @constCast(try face.table("GSUB"));
    const words = [_]u16{ 1, 0, 10, 30, 44 } ++ // Header: script, feature and lookup lists.
        [_]u16{ 1, 0x4446, 0x4c54, 8, 4, 0, 0, 0xffff, 1, 0 } ++ // DFLT
        [_]u16{ 1, 0x6361, 0x6c74, 8, 0, 1, 0 } ++ // calt
        [_]u16{ 2, 6, 72, 6, 0, 2, 10, 36 } ++
        // Leave "a" alone before "b", but replace it before a soft hyphen.
        [_]u16{ 3, 0, 1, 14, 1, 20, 0, 1, 1, a, 1, 1, try face.glyphIndex('b') } ++
        [_]u16{ 3, 0, 1, 18, 1, 24, 1, 0, 1, 1, 1, a, 1, 1, try face.glyphIndex(0xad) } ++
        [_]u16{ 1, 0, 1, 8, 1, 6, 1, 1, 1, a };
    for (words, 0..) |word, i| std.mem.writeInt(u16, gsub[2 * i ..][0..2], word, .big);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var expected: [4]Glyph = undefined;
    var actual: [4]Glyph = undefined;
    for ([_]struct { []const u8, u16 }{
        .{ "a\u{ad}c", a + 1 },
        .{ "a\u{ad}b", a },
        .{ "a\u{200c}b", a },
        .{ "a\u{200c}\u{ad}c", a + 1 },
        .{ "a\u{200b}c", a },
    }) |case| {
        const text, const id = case;
        const got = try shaper.shape(testing.allocator, text, 16, &actual);
        try testing.expectEqual(id, got[0].id);
        try testing.expectEqualSlices(Glyph, try reference.shape(text, 16, &expected), got);
    }
}

test "a font without a kind of space gets one of the right width" {
    const bytes = try readFont("noto/NotoSansThai-Regular.ttf");
    defer testing.allocator.free(bytes);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var expected: [16]Glyph = undefined;
    var actual: [16]Glyph = undefined;
    try testing.expectEqual(0, try shaper.face.glyphIndex(0x2003));
    try testing.expectEqual(
        13 * 64,
        (try shaper.shape(testing.allocator, "\u{2003}", 13, &actual))[0].x_advance,
    );
    const text = "\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}" ++
        "\u{2007}\u{2008}\u{2009}\u{200a}\u{202f}\u{205f}\u{3000}";
    for ([_]Direction{ .ltr, .rtl }) |direction| {
        const run: Run = .{
            .script = .Common,
            .direction = direction,
            .complex = false,
            .ppem = 13,
            .style = .{},
        };
        const want = try reference.shapeRange(
            text,
            .{ .start = 0, .end = text.len },
            run,
            &expected,
        );
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shapeRun(testing.allocator, text, run, &actual),
        );
    }
    // The same with a joiner or a mark on it.
    for ([_][]const u8{ "\u{200a}\u{200d}", "x\u{2003}\u{308}x" }) |joined| {
        const want = try reference.shape(joined, 13, &expected);
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shape(testing.allocator, joined, 13, &actual),
        );
    }
}

test "Latin isolates preserve kerning and contracted clusters including missing marks" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var expected: [16]Glyph = undefined;
    var actual: [16]Glyph = undefined;
    for ([_][]const u8{
        "fi\u{1ab0}",                          "A\u{2069}V",
        "\u{2066}f\u{2069}f\u{2068}i\u{2069}", "f\u{2067}\u{2069}i\u{1ab0}",
        // Marks stay on their own letter of a ligature, or join a stack.
        "f\u{2069}i\u{331}",                   "ff\u{301}",
        "f\u{331}fi",                          "X\u{301}\u{323}",
    }) |input| {
        const want = try reference.shape(input, 16, &expected);
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shape(testing.allocator, input, 16, &actual),
        );
    }
}

test "mirrors, isolates, missing marks and trailing joiners match HarfBuzz" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var expected: [16]Glyph = undefined;
    var actual: [16]Glyph = undefined;
    for ([_][]const u8{
        "(אב)",
        "א\u{200d}",
        "א\u{2066}\u{200d}",
        "א\u{2067}\u{200d}",
        "א\u{2068}\u{200d}",
        "א\u{2069}\u{200d}",
        "a(b\u{2067}",
        "ﾊﾞﾊﾟ",
        "\u{2069}",
        "e\u{301}X\u{1ab0}",
        "A\u{483}",
    }) |input| {
        const want = try reference.shape(input, 16, &expected);
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shape(testing.allocator, input, 16, &actual),
        );
    }
    const punctuation = "[!(>{";
    for ([_]Direction{ .ltr, .rtl, .ltr }) |direction| {
        const run: Run = .{
            .script = .Common,
            .direction = direction,
            .complex = false,
            .ppem = 16,
            .style = .{},
        };
        const range: Range = .{ .start = 0, .end = punctuation.len };
        const want = try reference.shapeRange(punctuation, range, run, &expected);
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shapeRun(testing.allocator, punctuation, run, &actual),
        );
    }
}

// DejaVu Sans with one rule in every script: a comma, then a period form "X".
fn ligatureFont() ![]u8 {
    const bytes = try testFont();
    errdefer testing.allocator.free(bytes);
    const face: FontFace = try .initIndex(bytes, 0);
    const words = [_]u16{ 1, 0, 10, 30, 44 } ++ // Header: script, feature and lookup lists.
        [_]u16{ 1, 0x4446, 0x4c54, 8, 4, 0, 0, 0xffff, 1, 0 } ++ // DFLT
        [_]u16{ 1, 0x6c69, 0x6761, 8, 0, 1, 0 } ++ // liga
        [_]u16{ 1, 4, 4, 0, 1, 8 } ++ // One ligature lookup.
        [_]u16{ 1, 8, 1, 14, 1, 1, try face.glyphIndex(',') } ++
        [_]u16{ 1, 4, try face.glyphIndex('X'), 2, try face.glyphIndex('.') };
    const table = @constCast(try face.table("GSUB"));
    for (words, 0..) |word, i| std.mem.writeInt(u16, table[2 * i ..][0..2], word, .big);
    return bytes;
}

fn expectRuns(
    texts: []const []const u8,
    script: Script,
    direction: Direction,
    ligated: []const bool,
) !void {
    const bytes = try ligatureFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    const x = try shaper.face.glyphIndex('X');
    var expected: [16]Glyph = undefined;
    var actual: [16]Glyph = undefined;
    for (texts, ligated) |input, joined| {
        const run: Run = .{
            .script = script,
            .direction = direction,
            .complex = false,
            .ppem = 16,
            .style = .{},
        };
        const found = for (try shaper.shapeRun(testing.allocator, input, run, &actual)) |glyph| {
            if (glyph.id == x) break true;
        } else false;
        try testing.expectEqual(joined, found);
    }
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    for (texts) |input| {
        const run: Run = .{
            .script = script,
            .direction = direction,
            .complex = false,
            .ppem = 16,
            .style = .{},
        };
        const want = try reference.shapeRange(
            input,
            .{ .start = 0, .end = input.len },
            run,
            &expected,
        );
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shapeRun(testing.allocator, input, run, &actual),
        );
    }
}

test "marks that set a direction are invisible in every script" {
    const Case = struct { []const u8, Script, Direction, []const []const u8 };
    for ([_]Case{
        .{
            "dejavu/DejaVuSans",
            .Hebrew,
            .rtl,
            &.{ "\u{202b}\u{5d0}\u{202c}", "\u{5d0}\u{202a}\u{202d}\u{202e}\u{5d1}" },
        },
        .{
            "dejavu/DejaVuSans",
            .Arabic,
            .rtl,
            &.{ "\u{202b}سلام\u{202c}", "سل\u{202c}ام", "\u{202e}لا" },
        },
        .{ "dejavu/DejaVuSans", .Common, .rtl, &.{ "\u{202c}", ".\u{202b}(" } },
        .{
            "noto/NotoSansThai-Regular",
            .Thai,
            .ltr,
            &.{ "\u{202a}ไทย\u{202c}", "\u{2068}ที่\u{2069}" },
        },
        .{
            "noto/NotoSansDevanagari-Regular",
            .Devanagari,
            .ltr,
            &.{
                "\u{2068}हिन्दी\u{2069}",
                "\u{202a}क्ष\u{202c}",
                "\u{202b}कि\u{2069}",
            },
        },
    }) |case| {
        const name, const script, const direction, const texts = case;
        var path: [96]u8 = undefined;
        const bytes = try readFont(try std.mem.print(&path, "{s}.ttf", .{name}));
        defer testing.allocator.free(bytes);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var expected: [32]Glyph = undefined;
        var actual: [32]Glyph = undefined;
        for (texts) |text| {
            errdefer print("{s} {f}\n", .{ name, std.ascii.hexEscape(text, .lower) });
            const run: Run = .{
                .script = script,
                .direction = direction,
                .complex = script != .Common,
                .ppem = 16,
                .style = .{},
            };
            const want = try reference.shapeRange(
                text,
                .{ .start = 0, .end = text.len },
                run,
                &expected,
            );
            try testing.expectEqualSlices(
                Glyph,
                want,
                try shaper.shapeRun(testing.allocator, text, run, &actual),
            );
        }
    }
}

test "right-to-left punctuation takes ligatures in visual order like HarfBuzz" {
    try expectRuns(&.{
        ".,", // Reads ", ." from left to right.
        ",.",
        "!.,-",
        ".,.,",
        "\u{2067}.\u{2066}\u{2069},!\u{2069}",
        ".,\u{1f600}\u{1f3fd}.,",
        "(.,)",
    }, .Common, .rtl, &.{ true, false, true, true, true, true, true });
}

test "isolates do not break ligatures in punctuation or Hebrew" {
    const inputs = [_][]const u8{
        ",\u{2069}.",
        "\u{2067},\u{2066}\u{2069}.\u{2069}!",
        ".\u{2066},",
        ",.\u{2068},",
    };
    try expectRuns(&inputs, .Common, .ltr, &.{ true, true, false, true });
    try expectRuns(&inputs, .Greek, .ltr, &.{ true, true, false, true });
    // Hebrew rules match in logical order.
    try expectRuns(&.{
        "א,\u{2066}.\u{2069}ב",
        "א.\u{2066},",
        "א,\u{2068}.\u{200d}",
        "א,.\u{2069}\u{200d}",
    }, .Hebrew, .rtl, &.{ true, false, true, true });
}

test "HarfBuzz normalizes metric signs before scaling and ignores empty OS/2" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    const face: FontFace = try .initIndex(bytes, 0);
    const os = @constCast(try face.table("OS/2"));
    const hhea = @constCast(try face.table("hhea"));
    std.mem.writeInt(i16, hhea[4..6], -1201, .big);
    std.mem.writeInt(i16, hhea[6..8], 701, .big);
    os[63] |= 0x80;
    try checkMetrics(bytes, 410);
    std.mem.writeInt(i16, os[72..74], -31, .big);
    for ([_]i16{ -1001, -32768 }, [_]i16{ 501, -32768 }) |ascender, descender| {
        std.mem.writeInt(i16, os[68..70], ascender, .big);
        std.mem.writeInt(i16, os[70..72], descender, .big);
        try checkMetrics(bytes, -31);
    }
    @memset(os[4..8], 0);
    @memset(os[64..68], 0);
    try checkMetrics(bytes, 0);
    for ([_]usize{ 5, 7, 65, 67 }) |field| {
        os[field] = 1;
        try checkMetrics(bytes, -31);
        os[field] = 0;
    }
}

fn checkMetrics(bytes: []const u8, line_gap: i32) !void {
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    try testing.expectEqual(line_gap, (try reference.metrics(32)).line_gap);
    for ([_]u16{ 32, 16, 13 }) |ppem| {
        try testing.expectEqual(try reference.metrics(ppem), try shaper.metrics(ppem));
    }
}

test "font-unit metrics follow the axes of a variable font like in HarfBuzz" {
    const bytes = try readFont("roboto-flex/RobotoFlex.subset.ttf");
    defer testing.allocator.free(bytes);
    var seen: [3]f32 = undefined;
    // This font varies the heights of capitals and small letters. These values are
    // halfway along each axis, because HarfBuzz rounds others later than we do.
    for (&seen, [_][]const Axis{
        &.{},
        &.{ .{ .tag = "YTUC".*, .value = 620 }, .{ .tag = "YTLC".*, .value = 465 } },
        &.{
            .{ .tag = "wght".*, .value = 700 },
            .{ .tag = "YTUC".*, .value = 736 },
            .{ .tag = "YTLC".*, .value = 542 },
        },
    }) |*height, axes| {
        var shaper = try initWithAxes(bytes, 0, axes);
        defer shaper.deinit(testing.allocator);
        try expectUnits(bytes, axes, try shaper.unitMetrics());
        height.* = (try shaper.unitMetrics()).x_height.?;
    }
    try testing.expectEqual(1052, seen[0]);
    try testing.expect(seen[1] < 1000 and seen[2] > 1100);
}

fn expectUnits(bytes: []const u8, axes: []const Axis, actual: UnitMetrics) !void {
    var reference = try Reference.open(bytes, 0, axes);
    defer reference.deinit();
    const face = try openFace(bytes, 0);
    var rounded = actual;
    roundUnits(&rounded);
    try testing.expectEqual(reference.unitMetrics(face.units_per_em), rounded);
}

fn roundUnits(group: anytype) void {
    switch (@typeInfo(@TypeOf(group.*))) {
        .optional => if (group.*) |*value| roundUnits(value),
        .@"struct" => |info| inline for (info.field_names) |name| roundUnits(&@field(group, name)),
        else => group.* = @round(group.* * Reference.precision) / Reference.precision,
    }
}

test "every font-unit metric takes its own delta, and a missing one is not zero" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    try variableFont(bytes, .MVAR, 0);
    const face: FontFace = try .init(bytes);
    const data = @constCast(try face.table("MVAR"));
    const tags = [_]*const [4]u8{
        "cpht", "hasc", "hdsc", "hlgp", "sbxo", "sbyo", "spxo",
        "spyo", "stro", "strs", "undo", "unds", "xhgt",
    };
    // One word per tag, all different, in a region that covers every instance.
    const store = 12 + 8 * tags.len;
    const header = [_]u16{ 1, 0, 0, 8, tags.len, store };
    const regions = [_]u16{ 1, 0, 12, 1, 0, 28, 2, 1, 0, 0, 16384, 0, 0, 16384, tags.len, 1, 1, 0 };
    for (header, 0..) |value, i| std.mem.writeInt(u16, data[2 * i ..][0..2], value, .big);
    for (regions, 0..) |value, i| std.mem.writeInt(u16, data[store + 2 * i ..][0..2], value, .big);
    for (tags, 0..) |tag, i| {
        const record = data[12 + 8 * i ..][0..8];
        @memcpy(record[0..4], tag);
        std.mem.writeInt(u32, record[4..8], @intCast(i), .big);
        const row = data[store + 2 * regions.len + 2 * i ..][0..2];
        std.mem.writeInt(i16, row, 7 + 10 * @as(i16, @intCast(i)), .big);
    }
    // Version 2 needs more room than the font's own table has.
    const os = data[512..][0..96];
    @memset(os, 0);
    const original = try face.table("OS/2");
    @memcpy(os[0..original.len], original);
    os[1] = 2;
    const directory = @constCast(face.directory);
    for (0..directory.len / 16) |i| {
        const record = directory[16 * i ..][0..16];
        if (!std.mem.eql(u8, record[0..4], "OS/2")) continue;
        std.mem.writeInt(u32, record[8..12], @intCast(os.ptr - bytes.ptr), .big);
        std.mem.writeInt(u32, record[12..16], os.len, .big);
    }
    for ([_]usize{ 14, 16, 22, 24, 26, 28, 86, 88 }, 0..) |field, i| {
        std.mem.writeInt(i16, os[field..][0..2], 1000 + 100 * @as(i16, @intCast(i)), .big);
    }
    // The last delta takes this height to zero, which still is a value.
    std.mem.writeInt(i16, os[86..88], -127, .big);
    const all = try checkUnits(bytes);
    try testing.expectEqual(0, all.x_height);
    try testing.expect(all.underline != null and all.superscript != null);

    // A row that doesn't exist costs the metrics that read it, not the face.
    const row = data[12 + 8 * 12 + 7 ..][0..1];
    row[0] = tags.len;
    var damaged = try init(bytes, 0);
    defer damaged.deinit(testing.allocator);
    _ = try damaged.metrics(16);
    try testing.expectError(error.InvalidFont, damaged.unitMetrics());
    row[0] = 12;

    os[1] = 1;
    const old = try checkUnits(bytes);
    try testing.expectEqual(null, old.x_height);
    try testing.expectEqual(null, old.cap_height);
    try testing.expectEqual(all.strikeout, old.strikeout);
    os[1] = 2;

    for (0..directory.len / 16) |i| {
        const record = directory[16 * i ..][0..16];
        // Cut each table short, then hide it.
        const size: u32 = if (std.mem.eql(u8, record[0..4], "OS/2"))
            95
        else if (std.mem.eql(u8, record[0..4], "post"))
            31
        else
            continue;
        const saved = record.*;
        std.mem.writeInt(u32, record[12..16], size, .big);
        const short = try checkUnits(bytes);
        record.* = saved;
        record[0] = 'x';
        const absent = try checkUnits(bytes);
        record.* = saved;
        try testing.expectEqual(short, absent);
        if (size == 31) {
            try testing.expectEqual(null, absent.underline);
            try testing.expectEqual(all.strikeout, absent.strikeout);
        } else {
            try testing.expectEqual(null, absent.strikeout);
            try testing.expectEqual(null, absent.x_height);
            try testing.expectEqual(null, absent.subscript);
            try testing.expectEqual(all.underline, absent.underline);
        }
    }
}

fn checkUnits(bytes: []const u8) !UnitMetrics {
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    const actual = try shaper.unitMetrics();
    try expectUnits(bytes, &.{}, actual);
    return actual;
}

test "simple ranges match HarfBuzz" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [32]Glyph = undefined;
    var actual: [32]Glyph = undefined;
    for ([_]u16{ 4, 13, 16, 19, 32 }) |ppem| {
        try testing.expectEqual(try reference.metrics(ppem), try shaper.metrics(ppem));
        for ([_][]const u8{ "éAV ffi office To", "Ωμέγα", "Москва", "123!" }) |text| {
            const want = try reference.shape(text, ppem, &expected);
            const got = try shaper.shape(testing.allocator, text, ppem, actual[0..want.len]);
            try testing.expectEqualSlices(Glyph, want, got);
        }
    }
    const text = "éfiAV";
    var it = Utf8View.initUnchecked(text).iterator();
    const run: Run = .next(&it, 16);
    const range: Range = .{ .start = 2, .end = text.len };
    try testing.expectEqualSlices(
        Glyph,
        try reference.shapeRange(text, range, run, &expected),
        try shaper.shapeRange(testing.allocator, text, range, run, &actual),
    );
}

test "Latin marks without GPOS match HarfBuzz inside a range and defer unsupported classes" {
    for ([_][]const u8{
        "jetbrains-mono/JetBrainsMonoNL-Regular.ttf",
        "noto/NotoMono-Regular.ttf",
    }) |name| {
        const bytes = try readFont(name);
        defer testing.allocator.free(bytes);
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        var expected: [16]Glyph = undefined;
        var actual: [16]Glyph = undefined;
        const text = "éA\u{301}\u{323}q\u{301}\u{301}éq\u{323}X\u{301}\u{323}VZ";
        const range: Range = .{ .start = 2, .end = text.len - 1 };
        for ([_]u16{ 4, 13, 19, 32 }) |ppem| {
            var it = Utf8View.initUnchecked(text).iterator();
            const run: Run = .next(&it, ppem);
            const want = try reference.shapeRange(text, range, run, &expected);
            const got = try shaper.shapeRange(
                testing.allocator,
                text,
                range,
                run,
                actual[0..want.len],
            );
            try testing.expectEqualSlices(Glyph, want, got);
        }
        const unsupported = "q\u{301}q\u{327}";
        try testing.expectError(
            error.UnsupportedShaping,
            shaper.shape(testing.allocator, unsupported, 13, &actual),
        );

        // A mark follows its letter when kerning moves it, before or after.
        const q = try shaper.face.glyphIndex('q');
        const records = std.mem.bytesAsSlice(
            [16]u8,
            bytes[12..][0 .. 16 * readInt(u16, bytes[4..6], .big)],
        );
        // HarfBuzz needs the directory in order, so move the names of the
        // glyphs between hmtx and loca.
        const loca = for (records, 0..) |record, i| {
            if (std.mem.startsWith(u8, &record, "loca")) break i;
        } else unreachable;
        const post = for (records, 0..) |record, i| {
            if (std.mem.startsWith(u8, &record, "post")) break i;
        } else unreachable;
        std.mem.rotate([16]u8, records[loca .. post + 1], post - loca);
        @memcpy(records[loca][0..4], "kern");
        const table = @constCast(try (try FontFace.init(bytes)).table("kern"));
        for ([_]u16{ 0, 1, 0, 20, 1, 1, 0, 0, 0, q, q, 0xff00 }, 0..) |word, i| {
            std.mem.writeInt(u16, table[2 * i ..][0..2], word, .big);
        }
        var kerned = try init(bytes, 0);
        defer kerned.deinit(testing.allocator);
        var kerned_reference = try Reference.open(bytes, 0, &.{});
        defer kerned_reference.deinit();
        for ([_][]const u8{ "q\u{301}q", "qq\u{301}" }, [_]usize{ 2, 1 }) |pair, moved| {
            const want = try kerned_reference.shape(pair, 32, &expected);
            try testing.expect(want[moved].x_offset < 0);
            try testing.expectEqualSlices(
                Glyph,
                want,
                try kerned.shape(testing.allocator, pair, 32, &actual),
            );
        }
    }
}

test "FreeSans multiple substitution matches HarfBuzz in a byte range" {
    const bytes = try readFont("freefont/FreeSans.ttf");
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [16]Glyph = undefined;
    var actual: [16]Glyph = undefined;
    for ([_][]const u8{
        "éAV",
        "éÅ",
        "éVÅĂV",
        "éẤ",
        "éA\u{30a}",
        "éÅX\u{301}",
    }) |text| {
        const range: Range = .{ .start = 2, .end = text.len };
        for ([_]u16{ 13, 32 }) |ppem| {
            var it = Utf8View.initUnchecked(text).iterator();
            const run: Run = .next(&it, ppem);
            const want = try reference.shapeRange(text, range, run, &expected);
            const got = try shaper.shapeRange(
                testing.allocator,
                text,
                range,
                run,
                actual[0..want.len],
            );
            try testing.expectEqualSlices(Glyph, want, got);
        }
    }
    // U+0929 splits in two, and the font has a rule for the whole letter only.
    try expectReference(&shaper, &reference, "\u{929}");
    // U+01FA expands to three glyphs from two input bytes.
    const want = try reference.shape("Ǻ", 13, &expected);
    try testing.expectEqual(3, want.len);
    try testing.expectEqualSlices(
        Glyph,
        want,
        try shaper.shape(testing.allocator, "Ǻ", 13, &actual),
    );
}

test "Latin mark anchors and capital substitutions match HarfBuzz without fallback" {
    for ([_][]const u8{ "dejavu/DejaVuSans.ttf", "dejavu/DejaVuSerif.ttf" }) |name| {
        const bytes = try readFont(name);
        defer testing.allocator.free(bytes);
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        var expected: [16]Glyph = undefined;
        var actual: [16]Glyph = undefined;
        for ([_][]const u8{
            "éÅVX\u{301}x\u{301}Tö",
            "éfiX\u{301}",
            "éX\u{301}fi",
            "éA\u{30a}\u{301}e\u{301}X\u{307}Å\u{301}fi",
            "ée\u{301}X\u{30b}x\u{301}\u{301}V",
            "éX\u{301} A\u{302}\u{323} Â\u{323}",
            "éé\u{323} A\u{301}\u{323}",
        }) |text| {
            const range: Range = .{ .start = 2, .end = text.len };
            for ([_]u16{ 4, 13, 16, 19, 32 }) |ppem| {
                var it = Utf8View.initUnchecked(text).iterator();
                const run: Run = .next(&it, ppem);
                const want = try reference.shapeRange(text, range, run, &expected);
                const got = try shaper.shapeRange(
                    testing.allocator,
                    text,
                    range,
                    run,
                    actual[0..want.len],
                );
                try testing.expectEqualSlices(Glyph, want, got);
            }
        }
    }
}

test "characters that composition never makes match HarfBuzz" {
    var actual: [64]Glyph = undefined;
    var expected: [64]Glyph = undefined;
    for ([_][]const u8{
        "dejavu/DejaVuSans.ttf",
        "jetbrains-mono/JetBrainsMono-Regular.ttf",
        "noto/NotoSans-Regular.ttf",
        "noto/NotoSansHebrew-Regular.ttf",
    }) |name| {
        const bytes = try readFont(name);
        defer testing.allocator.free(bytes);
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        const hebrew = std.mem.find(u8, name, "Hebrew") != null;
        for ([_][]const u8{
            // Marks alone in a stack, before and after others, and as a pair.
            "a\u{340}b\u{341}",
            "α\u{343}ι\u{344}",
            "a\u{323}\u{344}\u{327}",
            // From resvg's zalgo.svg.
            "l\u{368}\u{357}\u{30d}\u{340}\u{30d}\u{314}\u{340}g\u{327}\u{354}",
            // Letters that repeat others, with a mark and without.
            "\u{1f71}\u{345}\u{1fd3}\u{323}\u{2126}\u{301}",
            "\u{212a}\u{327}\u{212b}\u{301}",
            "\u{1f71}\u{2126}\u{212b}\u{37e}\u{387}\u{1fef}",
            "\u{37e}\u{301}",
            "\u{f900}\u{2f800}",
            // A selector keeps the character as it is.
            "\u{1f71}\u{fe00}\u{212a}\u{fe00}",
            // Letters with points, which HarfBuzz takes apart.
            "\u{fb2c}\u{5b8}\u{fb4b}\u{fb1d}",
        }) |text| {
            errdefer print("{s} {s}\n", .{ name, text });
            var it = (try Utf8View.init(text)).iterator();
            while (it.i < text.len) {
                const start = it.i;
                const run: Run = .next(&it, 32);
                if (run.script == .Hebrew and !hebrew) continue;
                const range: Range = .{ .start = start, .end = it.i };
                const want = try reference.shapeRange(text, range, run, &expected);
                const got = try shaper.shapeRange(testing.allocator, text, range, run, &actual);
                try testing.expectEqualSlices(Glyph, want, got);
            }
        }
    }
}

test "symbols hold marks like in HarfBuzz" {
    var actual: [64]Glyph = undefined;
    var expected: [64]Glyph = undefined;
    for ([_][]const u8{
        "dejavu/DejaVuSans.ttf",
        "jetbrains-mono/JetBrainsMono-Regular.ttf",
        "noto/NotoMusic-Regular.ttf",
        "znamenny/NotoZnamennyMusicalNotation-Regular.ttf",
    }) |name| {
        const bytes = try readFont(name);
        defer testing.allocator.free(bytes);
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        for ([_][]const u8{
            // From resvg's colrv0.svg.
            "\u{1cf5c}\u{1cf3d} \u{1cf71} \u{1cf72}\u{1cf06} \u{1cf73} " ++
                "\u{1cf6f}\u{1cf3c}\u{1cf05} " ++
                "\u{1cf92}\u{1cf30}\u{1cf3b}\u{1cf05}\u{1cf22}\u{1cf2a}",
            // Whole, in parts, and with another mark that parts them.
            "=\u{338}≠≮\u{338}≠\u{323}\u{301}",
            // Decomposing math symbols from U+219A to U+22ED.
            "↚↛↮⇍⇎⇏∄∉∤∦≢≰⊈⊉",
            // Symbols that emoji sequences can start with too.
            "★\u{301}©\u{338}😀\u{323}",
            "\u{2011}\u{301}∑\u{20dd}",
            // Notes come apart into a head and a stem, which is no ordinary mark.
            "\u{1d15e}\u{1d161}\u{301}\u{1d1bf}\u{1d167}",
        }) |text| {
            errdefer print("{s} {s}\n", .{ name, text });
            const want = try reference.shape(text, 32, &expected);
            const got = try shaper.shape(testing.allocator, text, 32, &actual);
            try testing.expectEqualSlices(Glyph, want, got);
        }
    }
}

test "endless mark stacks reject the whole run" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var actual: [16]Glyph = undefined;
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    try testing.expectError(
        error.UnsupportedShaping,
        shaper.shape(testing.allocator, endless, 16, &actual),
    );
}

test "exhausted rules leave ASCII drawable and defer other text to the caller" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    // Every rule starts with an "a" and needs a second glyph that never follows.
    const count = 32000;
    const words = [_]u16{ 1, 0, 10, 30, 44 } ++ // Header: script, feature and lookup lists.
        [_]u16{ 1, 0x4446, 0x4c54, 8, 4, 0, 0, 0xffff, 1, 0 } ++ // DFLT
        [_]u16{ 1, 0x6c69, 0x6761, 8, 0, 1, 0 } ++ // liga
        [_]u16{ 1, 4, 4, 0, 4, 14, 14, 14, 14 } ++ // One ligature lookup that repeats its rules.
        [_]u16{ 1, 8, 1, 14, 1, 1, try shaper.face.glyphIndex('a') } ++
        [_]u16{count} ++ @as([count]u16, @splat(2 + 2 * count)) ++ [_]u16{ 5, 2, 0xfff0 };
    var table: [2 * words.len]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u16, table[2 * i ..][0..2], word, .big);
    shaper.gsub = .{ .bytes = &table };
    var out: [8]Glyph = undefined;
    // DejaVu Sans has 2048 units per em. At 32 ppem one unit is one 26.6 step.
    for ([_][]const u8{ "faa", "fa…" }) |text| {
        const result = try shaper.shape(testing.allocator, text, 32, &out);
        try testing.expectEqual(3, result.len);
        for (result, [_]u32{ 0, 1, 2 }) |glyph, cluster|
            try testing.expectEqual(cluster, glyph.cluster);
        try testing.expectEqual(721, result[0].x_advance);
        try testing.expectEqual(1255, result[1].x_advance);
    }
    try testing.expectError(
        error.UnsupportedShaping,
        shaper.shape(testing.allocator, "aé", 32, &out),
    );
    // Text without the glyph never reaches the rules.
    try testing.expectEqual(1, (try shaper.shape(testing.allocator, "é", 32, &out)).len);
}

test "rules without lists match HarfBuzz, and damaged ones defer the run" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    const face: FontFace = try .init(bytes);
    const gsub = @constCast(try face.table("GSUB"));
    {
        // A required feature past the end of the list counts as none.
        const scripts = gsub[readInt(u16, gsub[4..6], .big)..];
        const record = std.mem.find(u8, scripts, "latn").?;
        const latin = scripts[readInt(u16, scripts[record + 4 ..][0..2], .big)..];
        const language = latin[readInt(u16, latin[0..2], .big)..];
        try testing.expectEqual(0xffff, readInt(u16, language[2..4], .big));
        language[2..4].* = .{ 0xff, 0xf0 };
        defer language[2..4].* = .{ 0xff, 0xff };
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        try expectReference(&shaper, &reference, "AVfi");
    }
    @memset(gsub[4..10], 0);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [4]Glyph = undefined;
    var actual: [4]Glyph = undefined;
    const want = try reference.shape("AVfi", 16, &expected);
    try testing.expectEqual(4, want.len); // The ligature is gone, kerning isn't.
    try testing.expectEqualSlices(
        Glyph,
        want,
        try shaper.shape(testing.allocator, "AVfi", 16, &actual),
    );

    @memset(gsub[4..10], 0xff); // Every list starts past the end of the table.
    var damaged = try init(bytes, 0);
    defer damaged.deinit(testing.allocator);
    try testing.expectError(
        error.UnsupportedShaping,
        damaged.shape(testing.allocator, "AVfi", 16, &actual),
    );
}

test "simple scripts match HarfBuzz, and contextual alternates pass over jamo" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var expected: [64]Glyph = undefined;
    var actual: [64]Glyph = undefined;
    {
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        for ([_][]const u8{
            "Բոլոր մարդիկ (12), և",
            "ყველა ადამიანი – 5!",
            "ᐃᓄᒃᑎᑐᑦ, ᓀᐦᐃᔭᐍᐏᐣ",
            "ⵜⴰⵎⴰⵣⵉⵖⵜ ⵜⴰⵎⴰⵣⵉⵖⵜ!",
            "⠓⠑⠇⠇⠕ ⣿⡇",
            "\u{3164}한",
        }) |text| {
            const want = try reference.shape(text, 13, &expected);
            try testing.expectEqualSlices(
                Glyph,
                want,
                try shaper.shape(testing.allocator, text, 13, &actual),
            );
        }
    }
    const face: FontFace = try .init(bytes);
    const a = try face.glyphIndex('a');
    const words = [_]u16{ 1, 0, 10, 30, 44 } ++ // Header: script, feature and lookup lists.
        [_]u16{ 1, 0x4446, 0x4c54, 8, 4, 0, 0, 0xffff, 1, 0 } ++ // DFLT
        [_]u16{ 1, 0x6361, 0x6c74, 8, 0, 1, 0 } ++ // calt
        // Replace "a" and missing characters with the next glyph.
        [_]u16{ 1, 4, 1, 0, 1, 8, 1, 6, 1, 1, 2, 0, a };
    const gsub = @constCast(try face.table("GSUB"));
    for (words, 0..) |word, i| std.mem.writeInt(u16, gsub[2 * i ..][0..2], word, .big);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    // A letter, a Korean syllable, then one of its parts.
    const text = "a한\u{1100}";
    const results = [_][3]u16{ .{ a + 1, 1, 1 }, .{ a + 1, 1, 0 } };
    for ([_]Script{ .Latin, .Hangul }, results) |script, ids| {
        for ([_][]const Setting{ &.{}, &.{.{ .tag = "calt".*, .value = 1 }} }) |settings| {
            const run: Run = .{
                .script = script,
                .direction = .ltr,
                .complex = false,
                .ppem = 16,
                .style = .{ .features = settings },
            };
            const want = try reference.shapeRange(
                text,
                .{ .start = 0, .end = text.len },
                run,
                &expected,
            );
            for (ids, want) |id, glyph| try testing.expectEqual(id, glyph.id);
            try testing.expectEqualSlices(
                Glyph,
                want,
                try shaper.shapeRun(testing.allocator, text, run, &actual),
            );
        }
    }
}

test "a mark without a letter hangs from a dotted circle" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [8]Glyph = undefined;
    var actual: [8]Glyph = undefined;
    for ([_][]const u8{ "\u{301}", "\u{323}\u{308}", "\u{5b8}", "\u{20d7}" }) |marks| {
        var buffer: [16]u8 = undefined;
        const spelled = try reference.shape(
            try std.mem.print(&buffer, "◌{s}", .{marks}),
            16,
            &expected,
        );
        const got = try shaper.shape(testing.allocator, marks, 16, &actual);
        try testing.expectEqual(spelled.len, got.len);
        for (spelled, got) |want, glyph| {
            try testing.expectEqual(0, glyph.cluster);
            try testing.expectEqual(want.id, glyph.id);
            try testing.expectEqual(want.x_advance, glyph.x_advance);
            try testing.expectEqual(
                [2]i32{ want.x_offset, want.y_offset },
                .{ glyph.x_offset, glyph.y_offset },
            );
        }
    }
    for ([_][]const u8{ "F = m a\u{20d7}", "x\u{20dd}\u{301}", "е\u{2de0}\u{483}" }) |text| {
        const want = try reference.shape(text, 16, &expected);
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shape(testing.allocator, text, 16, &actual),
        );
    }
}

test "Thaana vowels sit on their letters like in HarfBuzz" {
    const bytes = try readFont("noto/NotoSansThaana-Regular.ttf");
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [64]Glyph = undefined;
    var actual: [64]Glyph = undefined;
    for ([_][]const u8{ "ދިވެހިބަސް", "މާލެ (ރާއްޖެ)، ކޮބާ؟" }) |text| {
        const got = try shaper.shape(testing.allocator, text, 16, &actual);
        // Words start at the right, and each vowel shares its letter's cluster.
        try testing.expectEqual(0, got[got.len - 1].cluster);
        try testing.expectEqual(got[got.len - 1].cluster, got[got.len - 2].cluster);
        try testing.expectEqualSlices(Glyph, try reference.shape(text, 16, &expected), got);
    }
}

test "right-to-left text mirrors brackets once and leaves the rest to the font" {
    const bytes = try readFont("noto/NotoSansMono-Regular.ttf");
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    const text = "(≈[≠<≤";
    var actual: [8]Glyph = undefined;
    var expected: [8]Glyph = undefined;
    const run: Run = .{
        .script = .Common,
        .direction = .rtl,
        .complex = false,
        .ppem = 16,
        .style = .{},
    };
    const result = try shaper.shapeRun(testing.allocator, text, run, &actual);
    // The font has its own mirror image of "≈".
    try testing.expect(result[4].id != try shaper.face.glyphIndex(0x2248));
    try testing.expectEqual(try shaper.face.glyphIndex(')'), result[5].id);
    const want = try reference.shapeRange(text, .{ .start = 0, .end = text.len }, run, &expected);
    try testing.expectEqualSlices(Glyph, want, result);
}

test "symbols of every kind draw between right-to-left letters like in HarfBuzz" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [32]Glyph = undefined;
    var actual: [32]Glyph = undefined;
    const text = "⬅⏏⁉①∈√∛⟦⊂«⅓☎\u{fe0e}ʹ－";
    for ([_]Script{ .Hebrew, .Common }) |script| {
        const run: Run = .{
            .script = script,
            .direction = .rtl,
            .complex = false,
            .ppem = 16,
            .style = .{},
        };
        const got = try shaper.shapeRun(testing.allocator, text, run, &actual);
        const want = try reference.shapeRange(
            text,
            .{ .start = 0, .end = text.len },
            run,
            &expected,
        );
        try testing.expectEqualSlices(Glyph, want, got);
        // Unicode pairs "∈" with "∋", and an arrow stays as it is.
        try testing.expectEqual(try shaper.face.glyphIndex(0x2b05), got[got.len - 1].id);
        try testing.expectEqual(try shaper.face.glyphIndex(0x220b), got[got.len - 5].id);
    }
}

test "right-to-left text keeps a character whose mirror image is missing" {
    var bytes = cffFixture();
    bytes[171] = '('; // The cmap's only range.
    bytes[175] = '(';
    var shaper = try init(&bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(&bytes, 0, &.{});
    defer reference.deinit();
    for ([_]Script{ .Hebrew, .Common }) |script| {
        const run: Run = .{
            .script = script,
            .direction = .rtl,
            .complex = false,
            .ppem = 13,
            .style = .{},
        };
        for ("()") |byte| {
            var actual: [1]Glyph = undefined;
            var expected: [1]Glyph = undefined;
            const result = try shaper.shapeRun(testing.allocator, &.{byte}, run, &actual);
            try testing.expectEqual(1, result[0].id);
            const want = try reference.shapeRange(
                &.{byte},
                .{ .start = 0, .end = 1 },
                run,
                &expected,
            );
            try testing.expectEqualSlices(Glyph, want, result);
        }
    }
}

test "settings and languages choose a font's other forms, for one run at a time" {
    const bytes = try readFont("jetbrains-mono/JetBrainsMono-Regular.ttf");
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [16]Glyph = undefined;
    var actual: [16]Glyph = undefined;
    const text = "a != 0 r ->";
    const plain = [_]Setting{ .{ .tag = "calt".*, .value = 0 }, .{ .tag = "liga".*, .value = 0 } };
    var changing = [_]Setting{
        .{ .tag = "zero".* },
        .{ .tag = "zero".*, .value = 0 },
        .{ .tag = "cv01".* },
    };
    const zero = try shaper.face.glyphIndex('0');
    const bang = try shaper.face.glyphIndex('!');
    const Case = struct { []const Setting, bool, bool };
    // Whether the zero changes and whether "!=" joins.
    for ([_]Case{
        .{ &.{}, false, true },
        .{ &plain, false, false },
        .{ &.{.{ .tag = "zero".* }}, true, true },
        .{ &changing, false, true },
        .{ &.{}, false, true },
        .{ changing[0..1], true, true },
        .{ plain[0..1], false, false },
        .{ &.{.{ .tag = "frac".* }}, true, true },
    }) |case| {
        const settings, const slashed, const joined = case;
        const run: Run = .{
            .script = .Latin,
            .complex = false,
            .direction = .ltr,
            .ppem = 20,
            .style = .{ .features = settings },
        };
        const result = try shaper.shapeRun(testing.allocator, text, run, &actual);
        try testing.expectEqual(slashed, result[5].id != zero);
        try testing.expectEqual(joined, result[2].id != bang);
        const want = try reference.shapeRange(
            text,
            .{ .start = 0, .end = text.len },
            run,
            &expected,
        );
        try testing.expectEqualSlices(Glyph, want, result);
    }
    // A plan must not follow the caller's memory.
    var run: Run = .{
        .script = .Latin,
        .complex = false,
        .direction = .ltr,
        .ppem = 20,
        .style = .{},
    };
    run.style.features = changing[0..1];
    _ = try shaper.shapeRun(testing.allocator, text, run, &actual);
    changing[0].value = 0;
    try testing.expectEqual(
        zero,
        (try shaper.shapeRun(testing.allocator, text, run, &actual))[5].id,
    );
    run.style.features = &@as([Style.features_max + 1]Setting, @splat(changing[0]));
    try testing.expectError(
        error.TooManyFeatures,
        shaper.shapeRun(testing.allocator, text, run, &actual),
    );

    // Romanian draws the comma below that older text encodes as a cedilla.
    run.style = .{};
    const cedilla = try shaper.face.glyphIndex('ş');
    const comma = try shaper.face.glyphIndex('ș');
    for ([_][]const u8{ "en", "ro", "tr", "ro-MD", "xx" }, [_]u32{
        cedilla, comma, cedilla, comma, cedilla,
    }) |name, want| {
        run.style.language = .parse(name);
        reference.language = reference.api.hb_language_from_string(name.ptr, @intCast(name.len)).?;
        const result = try shaper.shapeRun(testing.allocator, "fişi", run, &actual);
        try testing.expectEqual(want, result[2].id);
        const range: Range = .{ .start = 0, .end = "fişi".len };
        try testing.expectEqualSlices(
            Glyph,
            try reference.shapeRange("fişi", range, run, &expected),
            result,
        );
    }
}

test "plans survive other scripts, eviction and changing marks" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [8]Glyph = undefined;
    var actual: [8]Glyph = undefined;
    // Fill every slot and change Latin mark handling on a hit. Arabic joining
    // must survive a different script's plan. Then evict and rebuild Latin.
    for ([_][]const u8{
        "AVfi",
        "سلام",
        "X\u{301}",
        "שלום",
        "بب",
        "Ωμέγα",
        "Привет",
        "Հայ",
        "ქართ",
        "12.5",
        "\u{2067}.,\u{2069}",
        "ffi",
    }, 0..) |input, i| {
        var it = Utf8View.initUnchecked(input).iterator();
        var run: Run = .next(&it, @intCast(13 + i));
        if (input[0] == 0xe2) run.direction = .rtl;
        const range: Range = .{ .start = 0, .end = input.len };
        const wanted = try reference.shapeRange(input, range, run, &expected);
        try testing.expectEqualSlices(
            Glyph,
            wanted,
            try shaper.shapeRun(testing.allocator, input, run, &actual),
        );
    }
    for (shaper.plans) |plan| try testing.expect(plan != null);
    try testing.expectEqual(2, shaper.next_plan);
    // DejaVu's ccmp chains tone letters. Neither letter is a combining mark.
    const text = "fi\u{2e5}\u{2e7}";
    var it = Utf8View.initUnchecked(text).iterator();
    const run: Run = .next(&it, 17);
    try testing.expect(!run.complex);
    const tones = try reference.shape(text, 17, &expected);
    try testing.expectEqualSlices(
        Glyph,
        tones,
        try shaper.shape(testing.allocator, text, 17, &actual),
    );
    // Fallback retries a refused run one grapheme at a time. A hit must
    // still refuse the script, even though the face has default rules.
    try testing.expectError(
        error.UnsupportedShaping,
        shaper.shape(testing.allocator, "हिन्दी", 17, &actual),
    );
    try testing.expectError(
        error.UnsupportedShaping,
        shaper.shape(testing.allocator, "हि", 17, &actual),
    );
    const after = try reference.shape("AVfi", 31, &expected);
    try testing.expectEqualSlices(
        Glyph,
        after,
        try shaper.shape(testing.allocator, "AVfi", 31, &actual),
    );
}

test "plain RTL runs and Arabic range joining match HarfBuzz with absolute clusters" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var actual: [64]Glyph = undefined;
    var expected: [64]Glyph = undefined;
    for ([_][]const u8{
        "سلام",
        "بببا ب",
        "שלום עולם",
        "سَلَام",
        "بِلَاَ",
        "بَّتُ",
        "لِالَا",
        "بِسْمِ ٱللَّهِ الرَّحْمَٰنِ",
        "بَِّ ب\u{200d}\u{64e}ب\u{200c}\u{64e}",
        "أُؤْ آ\u{655}ا\u{64e}\u{655}ـَى\u{670}",
        "בְּרֵאשִׁית שָּׁל\u{5b7}\u{5b4}\u{5bd}",
        "پژوهش گچ، چاپ؟ (۱۲۳) «یک» ‹دو› ≤ ٪",
        "ٹھیک ڈاکٹر",
        // A sign before the letters doesn't join them.
        "\u{200d}\u{6dd}بب",
        "«שלום» – \"צה״ל\" [50%] ₪ ד׳ א־ב ✓",
    }) |text| {
        var it = Utf8View.initUnchecked(text).iterator();
        var run: Run = .next(&it, 13);
        try testing.expectEqual(Direction.rtl, run.direction);
        for ([_]u16{ 13, 32 }) |ppem| {
            run.ppem = ppem;
            const want = try reference.shapeRange(
                text,
                .{ .start = 0, .end = text.len },
                run,
                &expected,
            );
            const got = try shaper.shapeRun(testing.allocator, text, run, actual[0..want.len]);
            try testing.expectEqualSlices(Glyph, want, got);
            try testing.expect(got[0].cluster > got[got.len - 1].cluster);
        }
    }
    const text = "aبببא";
    var it = Utf8View.initUnchecked(text[1..]).iterator();
    const run: Run = .next(&it, 17);
    for ([_]usize{ 1, 3, 5 }) |start| {
        const range: Range = .{ .start = start, .end = start + 2 };
        const want = try reference.shapeRange(text, range, run, &expected);
        const got = try shaper.shapeRange(testing.allocator, text, range, run, &actual);
        try testing.expectEqualSlices(Glyph, want, got);
        try testing.expectEqual(start, got[0].cluster);
    }
    for ([_][]const u8{
        "\u{200d}سلام\u{200c}",
        "\u{200c}سلام\u{200d}",
        "١سلام۲",
    }) |context| {
        const start = std.mem.find(u8, context, "سلام").?;
        const range: Range = .{ .start = start, .end = start + "سلام".len };
        const want = try reference.shapeRange(context, range, run, &expected);
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shapeRange(testing.allocator, context, range, run, &actual),
        );
    }
    const before = actual[0];
    try testing.expectError(
        error.OutputTooSmall,
        shaper.shape(testing.allocator, "سلام", 17, actual[0..2]),
    );
    try testing.expectEqual(before, actual[0]);
    for ([_][]const u8{ "ب\u{301}", "ש\u{323}", "ש\u{64e}" }) |marked| {
        try testing.expectError(
            error.UnsupportedShaping,
            shaper.shape(testing.allocator, marked, 17, &actual),
        );
    }
    // Without the feature, HarfBuzz picks a precomposed letter.
    var bare = run;
    bare.script = .Hebrew;
    bare.style.features = &.{.{ .tag = "mark".*, .value = 0 }};
    try testing.expectError(
        error.UnsupportedShaping,
        shaper.shapeRun(testing.allocator, "בּ", bare, &actual),
    );
}

test "Thai and Lao match HarfBuzz, with vowels that split around tone marks" {
    const thai = "ที่นี่ น้ำ นุ่ำกำ ญู ฐุ ป่า " ++
        "ก\u{e48}\u{e38}\u{e4d} ๑๒\u{200b}เก่า\u{200c}\u{e48}";
    const lao = "ນ້ຳ ທີ່ນີ້ ຄຳ ກ\u{ec8}\u{eb8} ໑໒";
    const noto = "noto/NotoSansThai-Regular.ttf";
    const texts = [_][]const u8{ thai, "ำก", lao };
    for ([_][]const u8{ noto, noto, "dejavu/DejaVuSans.ttf" }, texts) |name, text| {
        const bytes = try readFont(name);
        defer testing.allocator.free(bytes);
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        var expected: [64]Glyph = undefined;
        var actual: [64]Glyph = undefined;
        var it = Utf8View.initUnchecked(text).iterator();
        while (it.i < text.len) {
            const start = it.i;
            const run: Run = .next(&it, 21);
            const range: Range = .{ .start = start, .end = it.i };
            const want = try reference.shapeRange(text, range, run, &expected);
            const got = try shaper.shapeRange(testing.allocator, text, range, run, &actual);
            try testing.expectEqualSlices(Glyph, want, got);
            for (got) |glyph| try testing.expect(glyph.id != 0);
        }
    }
    // Without Thai rules, HarfBuzz looks for private characters instead.
    const mono = try readFont("dejavu/DejaVuSansMono.ttf");
    defer testing.allocator.free(mono);
    var shaper = try init(mono, 0);
    defer shaper.deinit(testing.allocator);
    var out: [4]Glyph = undefined;
    try testing.expectError(
        error.UnsupportedShaping,
        shaper.shape(testing.allocator, "ก่", 16, &out),
    );
}

test "scripts that reorder syllables match HarfBuzz in words, random text and both script tags" {
    const Case = struct { []const u8, ?*const [4]u8, []const u8, []const u8 };
    // Real words, then characters for random ones: ra and other letters, signs
    // on every side, marks. Each random word can also take a joiner.
    for ([_]Case{
        .{
            "Devanagari",
            "dev2",
            "हिन्दी क्षत्रिय र्कि कर्मों " ++
                "श्रृंखला स्त्री अॅ अाे १२। " ++
                "\u{930}\u{94d}\u{907}",
            "रकषदछ\u{94d}िीेो\u{93c}\u{902}\u{903}अ",
        },
        .{
            "Bengali",
            "bng2",
            "কিংকর্তব্যবিমূঢ় র্কি কো কৌ " ++
                "ক্ষুদ্র স্ত্রী অা ১২",
            "রকষযব\u{9cd}িেোু\u{9bc}\u{982}\u{981}অ",
        },
        .{
            "Tamil",
            "tml2",
            "தமிழ் கொண்டு ஸ்ரீ லௌகிகம் க்ஷ " ++
                "அூ ௧௨",
            "ரகஷஸழ\u{bcd}ிெொௌுஅ\u{b82}",
        },
        .{
            "Telugu",
            "tel2",
            "తెలుగు క్ష్మి స్త్రీ " ++
                "కృష్ణ రాష్ట్రం ఒౌ " ++
                "౧౨",
            "రకషతయ\u{c4d}ిెైుఅ\u{c02}\u{c56}",
        },
        .{
            "Kannada",
            "knd2",
            "ಕನ್ನಡ ಕ್ಷಮಿಸಿ ರ್ಕೋ ಸ್ತ್ರೀ ಕೊಂ" ++
                "ಡು ಉಾ ೧೨",
            "ರಕಷತಯ\u{ccd}ಿೆೋೂಅ\u{c82}\u{cd5}",
        },
        .{
            "Malayalam",
            "mlm2",
            "മലയാളം ഭാഷയിൽ ക്ഷമിക്കൂ കൊണ്" ++
                "ട് " ++
                "സ്ത്രീ ക്രൈ ഇൗ ൧൨",
            "രകഷയള\u{d4d}ിെൊൈുൎഅ\u{d02}",
        },
        .{
            "Gujarati",
            "gjr2",
            "ગુજરાતી ક્ષમા ર્કિ સ્ત્રી કૃષ્" ++
                "ણ અા ૧૨",
            "રકષતદ\u{acd}િીેોુ\u{abc}\u{a82}અ",
        },
        .{
            "Gurmukhi",
            "gur2",
            "ਪੰਜਾਬੀ ਵਿੱਚ ਕ੍ਰਿਪਾ ਸ੍ਰੀ ਪ੍ਰੇਮ " ++
                "ਅਾ ੲਿ ੧੨",
            "ਰਕਹਯਵ\u{a4d}ਿੀੇੋੁ\u{a3c}\u{a70}\u{a71}ੳ",
        },
        .{
            "Oriya",
            "ory2",
            "ଓଡ଼ିଆ କ୍ଷମା ର୍କି ସ୍ତ୍ରୀ କୋ ଅା ୧୨",
            "ରକଷଯତ\u{b4d}ିେୋୈୁ\u{b3c}\u{b02}ଅ",
        },
        .{
            "Khmer",
            null,
            "ភាសាខ្មែរ ស្ត្រី កម្ពុជា គ្រួ" ++
                "សារ " ++
                "ប៉ុន្តែ សេចក្ដី ១២។ ង្រ្គ ង្" ++
                "គ្រ",
            "រកខងស\u{17d2}ាិេើោួុ\u{17c9}\u{17c6}\u{17cb}\u{17c7}" ++
                "\u{17b4}ឥ",
        },
        .{
            "Myanmar",
            null,
            "မြန်မာ အင်္ဂါ ကျွန်ုပ် ဘာသာစ" ++
                "ကား " ++
                "ဥ\u{102e} န့် \u{1000}\u{102f}\u{1036}\u{1037} " ++
                "\u{1000}\u{1031}\u{fe00}\u{1084} ၁၂။",
            "ငကခရမ\u{1039}ိေုူဲာ\u{1036}\u{1037}\u{1038}\u{103a}" ++
                "\u{103b}\u{103c}\u{103d}" ++
                "\u{103e}အ",
        },
        .{
            "Sinhala",
            null,
            "සිංහල ශ්\u{200d}රී ලංකාව ක්\u{200d}ෂ කර්" ++
                "\u{200d}ම කෝ " ++
                "එ් ]් ක්1 ක\u{200c}ි",
            "රකමයව\u{dca}ාිුෙේොෝෘ\u{d82}\u{d81}\u{d83}අ",
        },
        .{
            "NKo",
            null,
            "ߒߞߏ ߛߓߍߛߎ߲ ߖߊ߯ߓߡߊ߲߫ «ߊ߬» ߁߂߃، ߏ߬\u{200d}ߞ",
            "ߊߓߞߏߒ\u{7eb}\u{7ec}\u{7ed}\u{7f2}\u{7f3}\u{7fd}ߺ߁ߑ",
        },
        .{
            "Adlam",
            null,
            "𞤀𞤣𞤤𞤢𞤥 𞤆𞤵𞤤𞤢𞤪 𞤃𞤢𞥄𞤲𞤣𞤫 𞤔𞤮𞥅" ++
                "𞤯𞤭 𞥑𞥒؟",
            "𞤀𞤢𞤣𞤲𞤵\u{1e944}\u{1e945}\u{1e946}\u{1e947}\u{1e948}\u{1e949}" ++
                "\u{1e94a}ـ𞥑",
        },
        .{
            "Mongolian",
            null,
            "ᠮᠣᠩᠭᠣᠯ ᠪᠢᠴᠢᠭ᠌ ᠬᠦᠮᠦᠨ ᠪᠦᠷ\u{202f}ᠦᠨ " ++
                "ᠲᠡᠷ\u{180e}ᠡ ᠑᠒ «ᠠ᠋»᠃ ᠠ᠂ ᢦᠭ\u{200d}ᢑ ᡎ" ++
                "\u{200d}\u{200d}\u{180b}ᡖ",
            "ᠠᠡᠭᠬᠮ\u{180b}\u{180c}\u{180d}\u{180e}ᠣᠦᠨᢅ\u{18a9}ᡥ᠑",
        },
        .{
            "Tibetan",
            null,
            "བོད་སྐད་ རྒྱལ་པོ། སྤྱིར་བཏང་ " ++
                "ཧཱུྃ༔ ཨོཾ་མ་ཎི་" ++
                "པདྨེ་ ༡༢ བཀྲ་ཤིས་བདེ་ལེགས༎",
            "རསཀགམ\u{f71}\u{f72}\u{f74}\u{f7a}" ++
                "\u{f7e}\u{f39}\u{f84}\u{f90}\u{fb1}\u{fb2}\u{fad}ཨ་\u{f18}\u{f73}",
        },
        .{
            "Javanese",
            null,
            "ꦧꦱꦗꦮ ꦲꦏ꧀ꦱꦫ ꦏꦿꦪ ꦩꦁꦏꦸꦤꦼꦒꦫꦤ꧀ " ++
                "ꦥꦺꦴ ꦒꦽ ꧑꧒꧉ ꦠꦼꦴ ꦩꦭꦏꦽ",
            "ꦏꦱꦫꦗꦤ\u{a9c0}ꦴꦶꦸꦺꦼ\u{a9b3}\u{a981}\u{a983}\u{a9be}\u{a9bf}" ++
                "\u{a9bd}ꦄꧏ",
        },
    }) |case| {
        const name, const tag, const words, const letters = case;
        errdefer print("{s}\n", .{name});
        var path: [96]u8 = undefined;
        const bytes = try readFont(try std.mem.print(&path, "noto/Noto{s}{s}-Regular.ttf", .{
            if (std.mem.eql(u8, name, "Tibetan")) "Serif" else "Sans",
            name,
        }));
        defer testing.allocator.free(bytes);
        var scalars: [24]u21 = undefined;
        var count: usize = 0;
        var it = Utf8View.initUnchecked(letters).iterator();
        while (it.nextCodepoint()) |scalar| : (count += 1) scalars[count] = scalar;
        const virama = scalars[5];
        for ([_]bool{ false, true }) |old| {
            if (old) {
                const newer = tag orelse continue;
                // Hide the rules for the newer tag, and keep the tags in order.
                while (std.mem.find(u8, bytes, newer)) |at| bytes[at + 3] = '1';
            }
            var shaper = try init(bytes, 0);
            defer shaper.deinit(testing.allocator);
            var reference = try Reference.open(bytes, 0, &.{});
            defer reference.deinit();
            var out: [128]Glyph = undefined;
            if (old and std.mem.eql(u8, name, "Oriya")) {
                // Its other rules are for fonts that know no Odia.
                try testing.expectError(
                    error.UnsupportedShaping,
                    shaper.shape(testing.allocator, words[0..3], 16, &out),
                );
                continue;
            }
            try expectReference(&shaper, &reference, words);
            if (std.mem.eql(u8, name, "Devanagari")) {
                // One syllable, too long to order in bounded time.
                const long: [128][6]u8 = @splat("क्".*);
                try testing.expectError(
                    error.UnsupportedShaping,
                    shaper.shape(testing.allocator, std.mem.asBytes(&long), 16, &out),
                );
            }
            var prng: std.Random.DefaultPrng = .init(27);
            const random = prng.random();
            for (0..500) |_| {
                var word: [64]u8 = undefined;
                var len: usize = 0;
                for (0..random.intRangeAtMost(usize, 1, 5)) |_| {
                    // Mostly a letter and a virama, so that conjuncts form.
                    const joined = random.uintLessThan(u8, 3) != 0;
                    const scalar = scalars[random.uintLessThan(usize, if (joined) 5 else count)];
                    len += try std.unicode.utf8Encode(scalar, word[len..]);
                    if (!joined) continue;
                    len += try std.unicode.utf8Encode(virama, word[len..]);
                    if (random.uintLessThan(u8, 3) != 0) continue;
                    const joiner: u21 = if (random.boolean()) 0x200c else 0x200d;
                    len += try std.unicode.utf8Encode(joiner, word[len..]);
                }
                try expectReference(&shaper, &reference, word[0..len]);
            }
        }
    }
}

test "Bengali vowels look different where a word starts, also after the text before a run" {
    const bytes = try readFont("noto/NotoSansBengali-Regular.ttf");
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [16]Glyph = undefined;
    var actual: [16]Glyph = undefined;
    const run: Run = .{
        .ppem = 32,
        .script = .Bengali,
        .complex = true,
        .direction = .ltr,
        .style = .{},
    };
    const start = (try reference.shapeRange(
        "কে",
        .{ .start = 0, .end = 6 },
        run,
        &expected,
    ))[0].id;
    // Letters of any script, marks and selectors belong to a word.
    for ([_][]const u8{
        "",         " ",        "a",
        "ক",
        "é",
        "1",        "-",
        "。",
        "あ",
        "語",
        "😀",
        "\u{fe0f}", "\u{200d}",
    }, [_]bool{
        true, true, false, false, false, true, true, true, false, false, true, false, false,
    }) |before, starts| {
        var buffer: [16]u8 = undefined;
        const text = try std.mem.print(&buffer, "{s}কে", .{before});
        const range: Range = .{ .start = before.len, .end = text.len };
        const want = try reference.shapeRange(text, range, run, &expected);
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shapeRange(testing.allocator, text, range, run, &actual),
        );
        try testing.expectEqual(starts, want[0].id == start);
    }
    // Two letters that look like a third get a circle, even with a joiner between them.
    for ([_][]const u8{
        "অ\u{9be}",
        "অ\u{200d}\u{9be}",
        "অ\u{200c}\u{200d}\u{9be}",
        "ঋ\u{200b}\u{9c3}ক",
    }) |text| {
        try expectReference(&shaper, &reference, text);
    }
}

test "a syllable takes the form of its place in the word when a font has forms" {
    const bytes = try readFont("noto/NotoSansSinhala-Regular.ttf");
    defer testing.allocator.free(bytes);
    // Fonts of scripts that don't join offer no forms, so turn other rules into some.
    for ([_][2]*const [4]u8{
        .{ "abvs", "init" }, .{ "psts", "medi" }, .{ "blws", "fina" }, .{ "pres", "isol" },
    }) |names| {
        const at = std.mem.find(u8, bytes, names[0]) orelse return error.MissingFeature;
        bytes[at..][0..4].* = names[1].*;
    }
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    var expected: [8]Glyph = undefined;
    var actual: [8]Glyph = undefined;
    // The first of two syllables takes a form that ends its word before a space.
    const apart = (try reference.shape("කි කි", 16, &expected))[0].id;
    try testing.expect((try reference.shape("කිකි", 16, &expected))[0].id != apart);
    try testing.expectEqual(
        apart,
        (try shaper.shape(testing.allocator, "කි කි", 16, &actual))[0].id,
    );
    const letters = [_]u21{
        0xd9a, 0xdb8, 0xdbb, 0xdca,  0xdd2,  0xdd4, 0xdd9, 0xd82,
        ' ',   0xa0,  0x964, 0x200c, 0x200d, '1',   '-',   0x25cc,
    };
    var prng: std.Random.DefaultPrng = .init(28);
    const random = prng.random();
    for (0..500) |_| {
        var word: [32]u8 = undefined;
        var len: usize = 0;
        for (0..random.intRangeAtMost(usize, 2, 8)) |_| {
            // Mostly letters and vowel signs, so that words get long.
            const scalar = letters[
                random.uintLessThan(
                    usize,
                    if (random.boolean()) 6 else letters.len,
                )
            ];
            len += try std.unicode.utf8Encode(scalar, word[len..]);
        }
        try expectReference(&shaper, &reference, word[0..len]);
    }
}

test "many scripts match HarfBuzz in random words" {
    // The letters and signs of each, by code point.
    for ([_]struct { []const u8, u21, u21 }{
        .{ "Balinese", 0x1b00, 0x1b44 },
        .{ "Buginese", 0x1a00, 0x1a1b },
        .{ "Chakma", 0x11100, 0x11134 },
        .{ "Cham", 0xaa00, 0xaa36 },
        .{ "Elymaic", 0x10fe0, 0x10ff6 },
        .{ "HanifiRohingya", 0x10d00, 0x10d27 },
        .{ "KayahLi", 0xa90a, 0xa92d },
        .{ "Lepcha", 0x1c00, 0x1c37 },
        .{ "Limbu", 0x1900, 0x191e },
        .{ "Mandaic", 0x840, 0x85b },
        .{ "MeeteiMayek", 0xabc0, 0xabed },
        .{ "Newa", 0x11400, 0x1144a },
        .{ "PahawhHmong", 0x16b00, 0x16b36 },
        .{ "PhagsPa", 0xa840, 0xa873 },
        .{ "Sundanese", 0x1b80, 0x1bad },
        .{ "SylotiNagri", 0xa800, 0xa827 },
        .{ "Tagalog", 0x1700, 0x1715 },
        .{ "TaiLe", 0x1950, 0x1974 },
    }) |case| {
        const name, const first, const last = case;
        errdefer print("{s}\n", .{name});
        var path: [96]u8 = undefined;
        const bytes = try readFont(try std.mem.print(
            &path,
            "noto/NotoSans{s}-Regular.ttf",
            .{name},
        ));
        defer testing.allocator.free(bytes);
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        var prng: std.Random.DefaultPrng = .init(first);
        const random = prng.random();
        for (0..200) |_| {
            var word: [32]u8 = undefined;
            var len: usize = 0;
            for (0..random.intRangeAtMost(usize, 1, 7)) |_| {
                const scalar = switch (random.uintLessThan(u8, 16)) {
                    0 => ' ',
                    1 => 0x200c,
                    else => random.intRangeAtMost(u21, first, last),
                };
                len += try std.unicode.utf8Encode(scalar, word[len..]);
            }
            try expectReference(&shaper, &reference, word[0..len]);
        }
    }
}

test "joined scripts match HarfBuzz wherever a run is cut" {
    for ([_][]const u8{ "Syriac", "NKo", "Adlam", "Mongolian" }, [_][]const u8{
        // Alaph takes other forms after some letters. Dots above and below.
        "ܠܫܢܐ ܣܘܪܝܝܐ ܕܐ ܘܐܒ ܡܠܟ\u{308}ܐ ܒ\u{732}ܐ ܐ\u{741}\u{735}ܪ ܀ ؟",
        "ߒߞߏ ߛߓߍߛߎ߲ߡߊ߬߸",
        "𞤀𞤣𞤤𞤢𞥄𞤥 𞤆𞤵\u{1e94a}𞤤",
        "ᠮᠣᠩᠭᠣᠯ ᠭ\u{180b}ᠠ᠋ᠷ\u{180e}ᠠ",
    }) |name, text| {
        errdefer print("{s}\n", .{name});
        var path: [96]u8 = undefined;
        const bytes = try readFont(try std.mem.print(
            &path,
            "noto/NotoSans{s}-Regular.ttf",
            .{name},
        ));
        defer testing.allocator.free(bytes);
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        var expected: [128]Glyph = undefined;
        var actual: [128]Glyph = undefined;
        var it = Utf8View.initUnchecked(text).iterator();
        const run: Run = .next(&it, 21);
        try testing.expectEqual(text.len, it.i);
        var start: usize = 0;
        while (start < text.len) : (start = segment.graphemeEnd(text, start)) {
            var end = start;
            while (end < text.len) {
                end = segment.graphemeEnd(text, end);
                errdefer print("{s}\n", .{text[start..end]});
                const range: Range = .{ .start = start, .end = end };
                const want = try reference.shapeRange(text, range, run, &expected);
                try testing.expectEqualSlices(
                    Glyph,
                    want,
                    try shaper.shapeRange(testing.allocator, text, range, run, &actual),
                );
                for (want) |glyph| try testing.expect(glyph.id != 0);
            }
        }
    }
}

test "Graphite and Apple tables change nothing unless a script has its only rules there" {
    const Case = struct { []const u8, []const []const u8, []const []const u8 };
    for ([_]Case{
        .{
            "dejavu/DejaVuSans",
            &.{ "office AV", "Αθήνα", "中" },
            &.{ "سلام", "שלום", "ສະບາຍ" },
        },
        .{ "noto/NotoSansThai-Regular", &.{}, &.{"ภาษาไทย"} },
        .{ "noto/NotoSansDevanagari-Regular", &.{}, &.{"हिन्दी"} },
        .{ "noto/NotoSansKhmer-Regular", &.{}, &.{"ខ្មែរ"} },
        // Names only the newer tag.
        .{ "noto/NotoSansMyanmar-Regular", &.{}, &.{"မြန်မာ"} },
    }) |case| {
        const name, const simple, const complex = case;
        errdefer print("{s}\n", .{name});
        var path: [96]u8 = undefined;
        const bytes = try readFont(try std.mem.print(&path, "{s}.ttf", .{name}));
        defer testing.allocator.free(bytes);
        const directory = bytes[0 .. 12 + 16 * @as(usize, bytes[5])];
        var expected: [16]Glyph = undefined;
        var actual: [16]Glyph = undefined;
        for ([_]*const [4]u8{ "trak", "Silf", "morx", "mort", "kerx" }) |tag| {
            var plain = try init(bytes, 0);
            defer plain.deinit(testing.allocator);
            const slot = directory[std.mem.find(u8, directory, "gasp").?..][0..4];
            slot.* = tag.*;
            defer slot.* = "gasp".*;
            var both = try init(bytes, 0);
            defer both.deinit(testing.allocator);
            for ([_][]const []const u8{ simple, complex }) |texts| for (texts) |text| {
                const want = try plain.shape(testing.allocator, text, 21, &expected);
                try testing.expectEqualSlices(
                    Glyph,
                    want,
                    try both.shape(testing.allocator, text, 21, &actual),
                );
            };

            // Tracking says nothing about how letters join.
            const tracking = std.mem.eql(u8, tag, "trak");
            const gsub = directory[std.mem.find(u8, directory, "GSUB").?..][0..4];
            const gpos = directory[std.mem.find(u8, directory, "GPOS").?..][0..4];
            gsub.* = "none".*;
            gpos.* = "none".*;
            defer gsub.* = "GSUB".*;
            defer gpos.* = "GPOS".*;
            var elsewhere = try init(bytes, 0);
            defer elsewhere.deinit(testing.allocator);
            for (simple) |text| _ = try elsewhere.shape(testing.allocator, text, 21, &actual);
            for (complex) |text| {
                const result = elsewhere.shape(testing.allocator, text, 21, &actual);
                // Arabic always needs rules for its joined letters.
                const refused = !tracking or text[0] == 0xd8;
                if (refused) try testing.expectError(
                    error.UnsupportedShaping,
                    result,
                ) else _ = try result;
            }
        }
    }
}

fn expectReference(shaper: *Shaper, reference: *Reference, text: []const u8) !void {
    errdefer print("{s} {x}\n", .{ text, text });
    var expected: [128]Glyph = undefined;
    var actual: [128]Glyph = undefined;
    var it = Utf8View.initUnchecked(text).iterator();
    while (it.i < text.len) {
        const start = it.i;
        const run: Run = .next(&it, 21);
        const range: Range = .{ .start = start, .end = it.i };
        const want = try reference.shapeRange(text, range, run, &expected);
        try testing.expectEqualSlices(
            Glyph,
            want,
            try shaper.shapeRange(testing.allocator, text, range, run, &actual),
        );
    }
}

test "Arabic ranges resolve joining only within HarfBuzz context" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var reference = try Reference.open(bytes, 0, &.{});
    defer reference.deinit();
    const run: Run = .{
        .ppem = 32,
        .script = .Arabic,
        .complex = true,
        .direction = .rtl,
        .style = .{},
    };
    var actual: [2]Glyph = undefined;
    var expected: [2]Glyph = undefined;
    const texts = [_][]const u8{ "ب.", "ب…", "ب“", "بگ", "ببَ", "بَب" };
    for (texts, [_]usize{ 2, 2, 2, 2, 2, 4 }) |text, split| {
        for ([_]Range{
            .{ .start = 0, .end = split },
            .{ .start = split, .end = text.len },
        }) |range| {
            const want = try reference.shapeRange(text, range, run, &expected);
            try testing.expectEqualSlices(
                Glyph,
                want,
                try shaper.shapeRange(testing.allocator, text, range, run, &actual),
            );
        }
    }

    // The fifth scalar must still reach the joining letter on each side.
    const four = "\u{64e}\u{64e}\u{64e}\u{64e}";
    const five = four ++ "\u{64e}";
    const joined = "ب" ++ four ++ "ت" ++ four ++ "ب";
    const start = "ب".len + four.len;
    const middle: Range = .{ .start = start, .end = start + "ت".len };
    const want = try reference.shapeRange(joined, middle, run, &expected);
    try testing.expectEqualSlices(
        Glyph,
        want,
        try shaper.shapeRange(testing.allocator, joined, middle, run, &actual),
    );
    for ([_][]const u8{ "ب" ++ five ++ "ت", "ت" ++ five ++ "ب" }) |text| {
        const offset = std.mem.find(u8, text, "ت").?;
        const range: Range = .{ .start = offset, .end = offset + "ت".len };
        try testing.expectError(
            error.UnsupportedShaping,
            shaper.shapeRange(testing.allocator, text, range, run, &actual),
        );
    }
}

test "Arabic missing marks follow the surviving starter and keep their own width" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    // Each word yields one starter, optionally followed by a vowel and/or
    // .notdef. No word ends in lam, so contractions cannot cross a boundary.
    const Word = struct { text: []const u8, vowel: bool = false, missing: bool = false };
    const words = [_]Word{
        .{ .text = "ب" },
        .{ .text = "ب\u{656}", .missing = true },
        .{ .text = "لا" },
        .{ .text = "لا\u{656}", .missing = true },
        .{ .text = "لَا", .vowel = true },
        .{ .text = "لَا\u{656}", .vowel = true, .missing = true },
    };
    var buffer: [18]u8 = undefined;
    var out: [6]Glyph = undefined;
    for (words) |left| for (words) |right| {
        const text = try std.mem.print(&buffer, "x{s}{s}y", .{ left.text, right.text });
        const range: Range = .{ .start = 1, .end = text.len - 1 };
        var it = Utf8View.initUnchecked(text[1..range.end]).iterator();
        const got = try shaper.shapeRange(testing.allocator, text, range, .next(&it, 17), &out);
        var index: usize = 0;
        for ([_]Word{ right, left }, [_]usize{ 1 + left.text.len, 1 }) |word, owner| {
            if (word.missing) {
                try testing.expectEqual(0, got[index].id);
                try testing.expectEqual(653, got[index].x_advance);
                try testing.expectEqual(owner, got[index].cluster);
                index += 1;
            }
            if (word.vowel) {
                try testing.expectEqual(0, got[index].x_advance);
                try testing.expectEqual(owner, got[index].cluster);
                index += 1;
            }
            try testing.expect(got[index].x_advance > 0);
            try testing.expectEqual(owner, got[index].cluster);
            index += 1;
        }
        try testing.expectEqual(index, got.len);
    };
}

test "missing marks after Arabic contraction match HarfBuzz in Sans and Mono" {
    for ([_][]const u8{ "dejavu/DejaVuSans.ttf", "dejavu/DejaVuSansMono.ttf" }) |name| {
        const bytes = try readFont(name);
        defer testing.allocator.free(bytes);
        var shaper = try init(bytes, 0);
        defer shaper.deinit(testing.allocator);
        var reference = try Reference.open(bytes, 0, &.{});
        defer reference.deinit();
        var expected: [12]Glyph = undefined;
        var actual: [12]Glyph = undefined;
        for ([_][]const u8{
            "لا\u{656}",
            "لا\u{657}",
            "لَا\u{656}",
            "ل\u{656}ا",
            "بِلا\u{656}لاَ",
            // Unicode gives this one no class to sort it by.
            "ق\u{10efc}ا",
        }) |text| {
            const want = try reference.shape(text, 17, &expected);
            try testing.expectEqualSlices(
                Glyph,
                want,
                try shaper.shape(testing.allocator, text, 17, &actual),
            );
        }
    }
}

test "marked Arabic keeps absolute byte clusters across lam-alef contraction" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    const text = "xسَلَامy";
    const range: Range = .{ .start = 1, .end = text.len - 1 };
    var it = Utf8View.initUnchecked(text[range.start..range.end]).iterator();
    const run: Run = .next(&it, 17);
    // HarfBuzz 15.2, DejaVu Sans 2.37, 17 ppem, in visual order.
    const expected = [_]Glyph{
        .{
            .id = 1390,
            .cluster = 11,
            .x_advance = 674,
            .y_advance = 0,
            .x_offset = 0,
            .y_offset = 0,
        },
        .{
            .id = 1399,
            .cluster = 5,
            .x_advance = 0,
            .y_advance = 0,
            .x_offset = 189,
            .y_offset = 239,
        },
        .{
            .id = 5366,
            .cluster = 5,
            .x_advance = 649,
            .y_advance = 0,
            .x_offset = 0,
            .y_offset = 0,
        },
        .{
            .id = 1399,
            .cluster = 1,
            .x_advance = 0,
            .y_advance = 0,
            .x_offset = 73,
            .y_offset = -159,
        },
        .{
            .id = 5293,
            .cluster = 1,
            .x_advance = 912,
            .y_advance = 0,
            .x_offset = 0,
            .y_offset = 0,
        },
    };
    var out: [expected.len]Glyph = undefined;
    try testing.expectError(
        error.OutputTooSmall,
        shaper.shapeRange(testing.allocator, text, range, run, out[0..4]),
    );
    try testing.expectEqualSlices(
        Glyph,
        &expected,
        try shaper.shapeRange(testing.allocator, text, range, run, &out),
    );
}

test "visual RTL clusters, then a Latin ligature and a new scale on the same buffer" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var out: [2]Glyph = undefined;
    try testing.expectError(error.InvalidPpem, shaper.metrics(0));
    // DejaVu Sans hhea metrics at one 26.6 unit per font unit.
    try testing.expectEqual(
        Metrics{ .ascender = 1901, .descender = -483, .line_gap = 0 },
        try shaper.metrics(32),
    );
    const rtl = try shaper.shape(testing.allocator, "אב", 16, &out);
    try testing.expectEqual(2, rtl.len);
    try testing.expectEqual(3802, (try shaper.metrics(64)).ascender);
    try testing.expectEqual(2, rtl[0].cluster);
    try testing.expectEqual(0, rtl[1].cluster);
    try testing.expect(rtl[0].id != 0 and rtl[0].x_advance > 0);

    const latin = try shaper.shape(testing.allocator, "éfi", 32, &out);
    try testing.expectEqual(2, latin.len);
    try testing.expectEqual(0, latin[0].cluster);
    try testing.expectEqual(2, latin[1].cluster);
    // DejaVu Sans has 2048 units per em and an A advance of 1401 units.
    const a = try shaper.shape(testing.allocator, "A", 32, &out);
    try testing.expectEqual(36, a[0].id);
    try testing.expectEqual(1401, a[0].x_advance);
    try testing.expectEqual(0, a[0].y_advance);

    const marked = try shaper.shape(testing.allocator, "X\u{301}", 16, &out);
    try testing.expectEqual(2, marked.len);
    try testing.expectEqual(0, marked[1].cluster);
    try testing.expectEqual(0, marked[1].x_advance);
    try testing.expect(marked[1].x_offset < 0);
    try testing.expect(marked[1].y_offset > 0);

    const titlo = try shaper.shape(testing.allocator, "A\u{483}", 32, &out);
    try testing.expectEqual(0, titlo[1].cluster);
    try testing.expectEqual(1048, titlo[1].id);
    try testing.expectError(
        error.MixedScripts,
        shaper.shape(testing.allocator, "A\u{483}Б", 32, &out),
    );
}

test "reject invalid inputs and retry a short output without partial writes" {
    try testing.expectError(error.InvalidFont, init("bad", 0));
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    try testing.expectError(error.InvalidFaceIndex, init(bytes, 1));
    try testing.expectError(error.InvalidFaceIndex, init(bytes, 65536));
    var shaper = try init(bytes, 0);
    defer shaper.deinit(testing.allocator);
    var out: [2]Glyph = undefined;
    try testing.expectError(error.InvalidPpem, shaper.shape(testing.allocator, "a", 0, &out));
    try testing.expectError(
        error.InvalidUtf8,
        shaper.shape(testing.allocator, "\xc0\x80", 16, &out),
    );
    try testing.expectError(error.MixedScripts, shaper.shape(testing.allocator, "aא", 16, &out));
    try testing.expectEqual(0, (try shaper.shape(testing.allocator, "", 16, &.{})).len);
    out[0].id = 123;
    try testing.expectError(
        error.OutputTooSmall,
        shaper.shape(testing.allocator, "ab", 16, out[0..1]),
    );
    try testing.expectEqual(123, out[0].id);
    try testing.expectEqual(2, (try shaper.shape(testing.allocator, "ab", 16, &out)).len);
}

test "a failed allocation leaks nothing, and shaping again gives the same glyphs" {
    const bytes = try testFont();
    defer testing.allocator.free(bytes);
    var expected: [32]Glyph = undefined;
    var actual: [32]Glyph = undefined;
    var control = try init(bytes, 0);
    defer control.deinit(testing.allocator);
    var failures: usize = 0;
    for ([_][]const u8{ "office e\u{301}", "سلام", "שלום" }) |text| {
        errdefer print("{s}, {d} failures\n", .{ text, failures });
        const want = try control.shape(testing.allocator, text, 24, &expected);
        for (0..64) |index| {
            var failing: testing.FailingAllocator = .init(
                testing.allocator,
                .{ .fail_index = index },
            );
            var shaper = try init(bytes, 0);
            defer shaper.deinit(failing.allocator());
            const first = shaper.shape(failing.allocator(), text, 24, &actual);
            if (!failing.has_induced_failure) {
                try testing.expectEqualSlices(Glyph, want, try first);
                break;
            }
            failures += 1;
            try testing.expectError(error.OutOfMemory, first);
            failing.fail_index = maxInt(usize);
            try testing.expectEqualSlices(
                Glyph,
                want,
                try shaper.shape(failing.allocator(), text, 24, &actual),
            );
        } else return error.TooManyAllocations;
    }
    try testing.expect(failures > 6);
}
