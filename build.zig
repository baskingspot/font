const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const text = b.dependency("text", .{ .target = target, .optimize = optimize });
    const options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "text", .module = text.module("text") }},
    };
    _ = b.addModule("font", options);
    if (b.pkg_hash.len != 0) return;

    // testingx provides the test runner and the bench engine. It is lazy
    // because only the root build uses it; a consumer never fetches it. On the
    // first configure pass it is not fetched yet, `dependencyLazy` returns
    // null, and the build runner fetches it and reruns this script.
    const testingx_dep = b.dependencyLazy("testingx", .{ .target = target }) catch null;
    const test_runner: ?std.Build.Step.Compile.TestRunner = if (testingx_dep) |dep|
        .{ .path = dep.path("src/runner.zig"), .mode = .simple }
    else
        null;

    // Only the tests link HarfBuzz, which they compare with.
    const checked = b.createModule(options);
    checked.link_libc = true;
    checked.linkSystemLibrary("harfbuzz", .{});
    const tests = b.addTest(.{ .root_module = checked, .test_runner = test_runner });
    const run_tests = b.addRunArtifact(tests);
    run_tests.addPassthruArgs();
    b.step("test", "Run the unit tests and compare shaping with HarfBuzz")
        .dependOn(&run_tests.step);

    // The benchmarks run through testingx's Go-style benchmark engine. The
    // bench module is always `.fast`, whatever -Doptimize says: testingx keeps
    // each imported module's optimize mode, and the suite itself is built
    // fast, so sharing `mod` would measure safety-checked code against fast
    // baselines.
    if (b.lazyImport(@This(), "testingx")) |testingx| {
        const dep = testingx_dep orelse unreachable;
        const bench_text = b.dependency("text", .{ .target = target, .optimize = .fast });
        const bench_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .fast,
            .imports = &.{.{ .name = "text", .module = bench_text.module("text") }},
        });
        const run_bench = testingx.addBench(b, .{
            .module = dep.module("testingx"),
            .root_source_file = b.path("src/bench.zig"),
            .imports = &.{.{ .name = "font", .module = bench_mod }},
            .target = target,
        });
        run_bench.addPassthruArgs();
        const bench_step = b.step("bench", "Run font benchmarks (fast)");
        bench_step.dependOn(&run_bench.step);
    }
}
