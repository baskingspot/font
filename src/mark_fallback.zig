//! Latin marks in static TrueType faces without positioning or substitution.

const std = @import("std");
const testing = std.testing;

const Glyph = @import("buffer.zig").Glyph;
const gpos = @import("gpos.zig");
const layout = @import("layout.zig");
const normalize = @import("normalize.zig");
const ot = @import("opentype.zig");

/// Inputs are mapped Latin clusters, kerned but not otherwise moved.
/// Discard the run on error. Revisit only marked clusters to recover their
/// combining classes without growing every glyph or inverting a many-to-one cmap.
pub fn apply(
    face: *const ot.Font,
    gdef: ?[]const u8,
    bytes: []const u8,
    glyphs: []const Glyph,
    positions: []gpos.Position,
    ppem: u16,
    scale: f32,
) !void {
    if (face.loca == null) return error.UnsupportedLayout;
    // Color strikes and paint graphs can take precedence over glyf bounds.
    for ([_]*const [4]u8{ "fvar", "gvar", "sbix", "CBDT", "COLR" }) |tag| {
        _ = face.table(tag) catch |err| switch (err) {
            error.MissingTable => continue,
            else => return err,
        };
        return error.UnsupportedLayout;
    }
    const defs = if (gdef) |table| try layout.glyphClasses(table) else null;
    var start: usize = 0;
    while (start < glyphs.len) {
        const base = glyphs[start];
        if (defs) |table| if (try layout.glyphClass(
            table,
            base.id,
        ) == 3) return error.UnsupportedLayout;
        var end = start + 1;
        while (end < glyphs.len and glyphs[end].cluster == base.cluster) : (end += 1) {
            if (glyphs[end].kind.hidden()) continue;
            if (end - start > 2) return error.UnsupportedLayout;
        }
        const next = end;
        while (end > start + 1 and glyphs[end - 1].kind.hidden()) end -= 1;
        if (end > start + 1) {
            var it = std.unicode.Utf8View.initUnchecked(bytes[base.cluster..]).iterator();
            var parts: normalize.Cluster = undefined;
            const mapped = try normalize.mapCluster(
                face,
                .canonical,
                it.nextCodepoint().?,
                &it,
                &parts,
            );
            if (mapped.len != end - start) return error.UnsupportedLayout;
            // These marks belong to an earlier letter, whose cluster is done. A
            // grapheme joiner is a mark itself, so it holds none even at the start.
            const joiner = std.mem.startsWith(u8, bytes[base.cluster..], "\u{34f}");
            if (base.kind.hidden() and (start != 0 or joiner)) return error.UnsupportedLayout;
            // Kerning can move this letter, but its middle depends on its own width.
            const width = gpos.scaled(try face.advance(base.id), scale);
            const pen = positions[start].x_offset - positions[start].x_advance;
            var bounds = try extents(face, base.id, scale);
            for (glyphs[start + 1 .. end], positions[start + 1 .. end], 0..) |mark, *pos, i| {
                const ink = try extents(face, mark.id, scale);
                pos.x_advance = 0;
                pos.x_offset = @divTrunc(width - ink.width, 2) - ink.left + pen;
                pos.y_offset = try bounds.stack(ink, mapped[i + 1].class, @as(i32, ppem) * 4);
            }
        }
        start = next;
    }
}

const Bounds = struct {
    left: i32,
    width: i32,
    top: i32,
    bottom: i32,

    // Round every edge away from the ink. Like HarfBuzz, scale the start and
    // the width apart, which can round to another pixel fraction than the end.
    fn scaled(x: i32, width: i32, top: i32, bottom: i32, scale: f32) Bounds {
        const x1 = @as(f32, @floatFromInt(x)) * scale;
        const x2 = x1 + @as(f32, @floatFromInt(width)) * scale;
        const y1 = @as(f32, @floatFromInt(top)) * scale;
        const y2 = y1 + @as(f32, @floatFromInt(bottom - top)) * scale;
        const left: i32 = @intFromFloat(@floor(x1));
        return .{
            .left = left,
            .width = @as(i32, @intFromFloat(@ceil(x2))) - left,
            .top = @intFromFloat(@ceil(y1)),
            .bottom = @intFromFloat(@floor(y2)),
        };
    }

    // Leave a sixteenth of an em. Below marks never move up; above marks
    // close only half the excess space. Stack from the adjusted ink edge.
    fn stack(self: *Bounds, ink: Bounds, class: u8, gap: i32) !i32 {
        switch (class) {
            220 => {
                const shift = @min(0, self.bottom - gap - ink.top);
                self.bottom = ink.bottom + shift;
                return shift;
            },
            230 => {
                const delta = self.top + gap - ink.bottom;
                const shift = if (delta < 0) @divFloor(delta, 2) else delta;
                self.top = ink.top + shift;
                return shift;
            },
            else => return error.UnsupportedLayout,
        }
    }
};

fn extents(face: *const ot.Font, id: u16, scale: f32) !Bounds {
    const data = try face.glyphData(id);
    if (data.len < 10 or try ot.read(i16, data, 0) == 0) return error.UnsupportedLayout;
    const xmin: i32 = try ot.read(i16, data, 2);
    const ymin: i32 = try ot.read(i16, data, 4);
    const xmax: i32 = try ot.read(i16, data, 6);
    const ymax: i32 = try ot.read(i16, data, 8);
    if (xmin >= xmax or ymin >= ymax) return error.UnsupportedLayout;
    // The origin uses this glyph's own hmtx bearing even for composites.
    return .scaled(try face.rawBearing(id), xmax - xmin, ymax, ymin, scale);
}

test "above and below stack independently from corrected edges" {
    var base: Bounds = .{ .left = 0, .width = 600, .top = 500, .bottom = 0 };
    const above: Bounds = .{ .left = -300, .width = 120, .top = 700, .bottom = 601 };
    const below: Bounds = .{ .left = -300, .width = 120, .top = -70, .bottom = -180 };
    try testing.expectEqual(-21, try base.stack(above, 230, 60));
    try testing.expectEqual(0, try base.stack(below, 220, 60));
    try testing.expectEqual(138, try base.stack(above, 230, 60));
    try testing.expectEqual(-170, try base.stack(below, 220, 60));
    try testing.expectError(error.UnsupportedLayout, base.stack(above, 232, 60));
}

test "bounds round outward after scaling" {
    try testing.expectEqual(
        Bounds{ .left = -6, .width = 6, .top = 6, .bottom = -6 },
        Bounds.scaled(-11, 11, 11, -11, 0.5),
    );
    // JetBrains Mono NL Regular diaeresis at 9 ppem. Scaling its right edge at
    // once would give a width of 202.
    try testing.expectEqual(203, Bounds.scaled(-475, 350, 0, 0, 0.576).width);
}
