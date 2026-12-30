//! The bench suite: registers each area's bench file. `addMod` discovers the
//! top-level `pub fn benchmark*` declarations, and the printed rows carry the
//! area through their names (`BenchmarkShaperLatin`, `BenchmarkNormalizeCanonical`).

const testingx = @import("testingx");

const normalize = @import("normalize_bench.zig");
const opentype = @import("opentype_bench.zig");
const outlines = @import("outlines_bench.zig");
const shaper = @import("shaper_bench.zig");

pub fn benchmarkMain(b: *testingx.B) !void {
    try b.addMod(shaper);
    try b.addMod(normalize);
    try b.addMod(opentype);
    try b.addMod(outlines);
}
