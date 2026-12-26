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

    // Only the tests link HarfBuzz, which they compare with.
    const checked = b.createModule(options);
    checked.link_libc = true;
    checked.linkSystemLibrary("harfbuzz", .{});
    const tests = b.addTest(.{ .root_module = checked });
    b.step("test", "Run the unit tests and compare shaping with HarfBuzz")
        .dependOn(&b.addRunArtifact(tests).step);
}
