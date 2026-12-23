//! `blocking_io`: a child started through the shared blocking `Io`, or through
//! a private `std.Io.Threaded` given `inheritProcessEnviron`, is given the
//! process's environment on POSIX, as `program_path.childEnviron` promises —
//! and every private `Threaded` in `src/` that spawns is given it.
const std = @import("std");
const builtin = @import("builtin");
const blocking_io = @import("blocking_io.zig");

const allocator = std.testing.allocator;

/// The `PATH` a `/bin/sh` child started through `io` sees. An empty
/// environment is not an empty `PATH` there: the shell puts its own fallback
/// in (`/no-such-path` on NixOS, a `/usr/bin:/bin` list elsewhere), so only an
/// inherited environment prints the parent's value. Caller frees.
fn childPath(io: std.Io) ![]u8 {
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ "/bin/sh", "-c", "printf '%s' \"$PATH\"" },
    });
    allocator.free(result.stderr);
    return result.stdout;
}

/// The parent's `PATH`, or null where the test has nothing to compare.
fn parentPath() ?[]const u8 {
    // Windows hands its children `program_path.childEnviron`'s map instead.
    if (builtin.os.tag == .windows) return null;
    return std.mem.span(std.c.getenv("PATH") orelse return null);
}

test "a child started through the blocking Io sees the process's own PATH on POSIX" {
    const expected = parentPath() orelse return error.SkipZigTest;
    const seen = try childPath(blocking_io.io());
    defer allocator.free(seen);
    try std.testing.expectEqualStrings(expected, seen);
}

test "a private single-threaded Io given the process environment passes it to its children" {
    const expected = parentPath() orelse return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init_single_threaded;
    threaded.allocator = std.heap.page_allocator;
    blocking_io.inheritProcessEnviron(&threaded);
    defer threaded.deinit();
    const seen = try childPath(threaded.io());
    defer allocator.free(seen);
    try std.testing.expectEqualStrings(expected, seen);
}

/// Whether `source` makes a `std.Io.Threaded` of its own and starts a process,
/// in code rather than in a comment, without handing that instance the
/// process environment.
fn spawnsWithoutEnviron(source: []const u8) bool {
    var makes_threaded = false;
    var spawns = false;
    var inherits = false;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, code, "//")) continue;
        if (std.mem.indexOf(u8, code, ".init_single_threaded") != null or
            std.mem.indexOf(u8, code, "Threaded.init(") != null) makes_threaded = true;
        for ([_][]const u8{ "std.process.spawn(", "std.process.run(", "child_run.start(", "child_run.spawn", "child_run.run" }) |starts| {
            if (std.mem.indexOf(u8, code, starts) != null) spawns = true;
        }
        if (std.mem.indexOf(u8, code, "inheritProcessEnviron(") != null) inherits = true;
    }
    return makes_threaded and spawns and !inherits;
}

test "the environment rule can say no: a synthetic private Io that spawns is caught" {
    const bare =
        \\var threaded: std.Io.Threaded = .init_single_threaded;
        \\const result = try std.process.run(gpa, threaded.io(), .{ .argv = argv });
    ;
    try std.testing.expect(spawnsWithoutEnviron(bare));
    const given =
        \\var threaded: std.Io.Threaded = .init_single_threaded;
        \\blocking_io.inheritProcessEnviron(&threaded);
        \\const result = try std.process.run(gpa, threaded.io(), .{ .argv = argv });
    ;
    try std.testing.expect(!spawnsWithoutEnviron(given));
    // The way src/ starts a program (`child_run.start`).
    const ours =
        \\var threaded = std.Io.Threaded.init(gpa, .{});
        \\var child = try child_run.start(threaded.io(), .{ .argv = argv });
    ;
    try std.testing.expect(spawnsWithoutEnviron(ours));
    // A comment that names the pattern is not the pattern.
    const commented =
        \\// A real (not `init_single_threaded`) Io: ...
        \\const result = try std.process.run(gpa, io, .{ .argv = argv });
    ;
    try std.testing.expect(!spawnsWithoutEnviron(commented));
}

test "every private Io in src/ that starts a process hands its children the process environment" {
    // A test binary runs at the build root.
    var dir = std.Io.Dir.cwd().openDir(std.testing.io, "src", .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read src/ from the working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer dir.close(std.testing.io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    var scanned: usize = 0;
    var offenders: usize = 0;
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        const source = try entry.dir.readFileAlloc(std.testing.io, entry.basename, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(source);
        scanned += 1;
        if (!spawnsWithoutEnviron(source)) continue;
        offenders += 1;
        std.debug.print("src/{s}: a private std.Io.Threaded starts a process without blocking_io.inheritProcessEnviron\n", .{entry.path});
    }
    // A green run that read nothing is not a green run.
    try std.testing.expect(scanned > 100);
    try std.testing.expectEqual(@as(usize, 0), offenders);
}
