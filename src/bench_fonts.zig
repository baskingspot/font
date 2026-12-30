//! Font files for the benchmark rows, read from TEST_FONTS in the dev shell.
//! A missing file fails the row instead of skipping it.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testingx = @import("testingx");

const limit = 32 << 20;

pub fn load(b: *testingx.B, gpa: Allocator, name: []const u8) ![]u8 {
    const root = b.environ.getPosix("TEST_FONTS") orelse "/usr/share/fonts/truetype";
    const dir = try Io.Dir.cwd().openDir(b.io, root, .{});
    defer dir.close(b.io);
    return dir.readFileAlloc(b.io, name, gpa, .limited(limit)) catch |err| {
        print("bench: cannot read {s}/{s}: {s}\n", .{ root, name, @errorName(err) });
        return err;
    };
}
