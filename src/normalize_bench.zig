//! Mark ordering and composition rows for normalize.mapCluster.

const std = @import("std");

const font = @import("font");
const testingx = @import("testingx");

const TestFont = struct {
    pub fn glyphIndex(_: TestFont, scalar: u21) !u16 {
        return @truncate(scalar);
    }
};

const latin_text: []const u8 =
    "A\u{301}\u{323} e\u{308}\u{301} o\u{302}\u{323} u\u{308}";
const arabic_text: []const u8 =
    "\u{645}\u{64e}\u{651}\u{62d}\u{64e}\u{651}\u{628}\u{64e}\u{651}";
const hebrew_text: []const u8 =
    "\u{5d0}\u{5b7}\u{5bc}\u{5b8} \u{5e9}\u{5bc}\u{5b8}\u{5dc}\u{5d5}\u{5b9}\u{5dd}";
const thai_text: []const u8 =
    "\u{e01}\u{e33}\u{e48} \u{e20}\u{e32}\u{e29}\u{e32}\u{e44}\u{e17}\u{e22}";

pub fn benchmarkCanonical(b: *testingx.B) !void {
    return run(b, .canonical, latin_text);
}

pub fn benchmarkArabic(b: *testingx.B) !void {
    return run(b, .arabic, arabic_text);
}

pub fn benchmarkHebrew(b: *testingx.B) !void {
    return run(b, .hebrew, hebrew_text);
}

pub fn benchmarkThai(b: *testingx.B) !void {
    return run(b, .thai, thai_text);
}

fn run(b: *testingx.B, order: font.normalize.Order, text: []const u8) !void {
    const view: std.unicode.Utf8View = .initUnchecked(b.blackBox(text));
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var it = view.iterator();
        var cluster: font.normalize.Cluster = undefined;
        const parts = try font.normalize.mapCluster(
            TestFont{},
            order,
            it.nextCodepoint().?,
            &it,
            &cluster,
        );
        sink +%= parts.len;
    }
}
