//! Shaping rows: Latin, Arabic, Devanagari, Thai, and the simple shaper's
//! straight mapping path. Font files come from TEST_FONTS.

const font = @import("font");
const testingx = @import("testingx");

const fonts = @import("bench_fonts.zig");

const latin_text: []const u8 =
    "The quick brown fox jumps over the lazy dog. " ++
    "AVATAR fi fl office 0123456789.";
const arabic_text: []const u8 =
    "مرحبا بالعالم، " ++
    "العربية. السلام عليكم";
const devanagari_text: []const u8 =
    "हिन्दी क्षत्रिय " ++
    "कर्म शिक्षा";
const thai_text: []const u8 = "ภาษาไทย ที่นี่ สวัสดี";

pub fn benchmarkLatin(b: *testingx.B) !void {
    return shape(b, "dejavu/DejaVuSans.ttf", latin_text);
}

pub fn benchmarkArabic(b: *testingx.B) !void {
    return shape(b, "dejavu/DejaVuSans.ttf", arabic_text);
}

pub fn benchmarkDevanagari(b: *testingx.B) !void {
    return shape(b, "noto/NotoSansDevanagari-Regular.ttf", devanagari_text);
}

pub fn benchmarkThai(b: *testingx.B) !void {
    return shape(b, "noto/NotoSansThai-Regular.ttf", thai_text);
}

fn shape(b: *testingx.B, name: []const u8, text: []const u8) !void {
    const gpa = b.allocator;
    const bytes = try fonts.load(b, gpa, name);
    defer gpa.free(bytes);
    var shaper: font.Shaper = try .init(bytes, 0);
    defer shaper.deinit(gpa);
    var out: [128]font.Shaper.Glyph = undefined;
    // Allocate the plan and the scratch buffers before the timed loop, so the
    // row measures steady shaping instead of the first-use setup.
    _ = try shaper.shape(gpa, text, 16, &out);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const result = try shaper.shape(gpa, b.blackBox(text), 16, &out);
        sink +%= result.len;
    }
}

pub fn benchmarkShapeSimple(b: *testingx.B) !void {
    const gpa = b.allocator;
    const bytes = try fonts.load(b, gpa, "dejavu/DejaVuSans.ttf");
    defer gpa.free(bytes);
    const face: font.Face = try .init(bytes);
    const text: []const u8 = "The quick brown fox jumps over the lazy dog. 0123456789";
    var scratch: [64]font.Glyph = undefined;
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const run = try font.shapeSimple(&face, b.blackBox(text), &scratch);
        sink +%= run.x_advance;
    }
}
