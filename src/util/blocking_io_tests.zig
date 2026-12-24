//! `blocking_io`: a child started through the shared blocking `Io`, or through
//! a private `std.Io.Threaded` given `inheritProcessEnviron`, is given the
//! process's environment on POSIX, as `program_path.childEnviron` promises —
//! and every private `Threaded` in `src/` that spawns is given it, and is ended.
const std = @import("std");
const builtin = @import("builtin");
const blocking_io = @import("blocking_io.zig");
const folder_walk = @import("folder_walk.zig");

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
        if (startsAProgram(code)) spawns = true;
        if (std.mem.indexOf(u8, code, "inheritProcessEnviron(") != null) inherits = true;
    }
    return makes_threaded and spawns and !inherits;
}

fn startsAProgram(code: []const u8) bool {
    for ([_][]const u8{ "std.process.spawn(", "std.process.run(", "child_run.run", "child_run.spawn", "child_run.start(" }) |start| {
        if (std.mem.indexOf(u8, code, start) != null) return true;
    }
    return false;
}

/// Whether `source` starts programs and makes more `std.Io.Threaded` of its own
/// than it ends. Such an `Io` opens the null device for the first program that
/// is given nothing to read, and closes it in its `deinit` alone.
fn neverEndsItsIo(source: []const u8) bool {
    var made: usize = 0;
    var ended: usize = 0;
    var starts = false;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, code, "//")) continue;
        if (startsAProgram(code)) starts = true;
        // `threaded`, `threaded_io`, `std.Io.Threaded`.
        if (std.mem.indexOf(u8, code, "hreaded") == null) continue;
        made += @intFromBool(std.mem.indexOf(u8, code, ".init_single_threaded") != null or std.mem.indexOf(u8, code, ".init(") != null);
        ended += @intFromBool(std.mem.indexOf(u8, code, ".deinit()") != null);
    }
    return starts and ended < made;
}

test "the rule that a private Io is ended can say no" {
    const left =
        \\self.* = .{ .threaded = .init_single_threaded };
        \\const child = try child_run.start(self.io, .{ .argv = argv, .stdin = .ignore });
        \\allocator.destroy(self);
    ;
    try std.testing.expect(neverEndsItsIo(left));
    try std.testing.expect(!neverEndsItsIo(left ++ "\nself.threaded.deinit();"));
    // One that starts nothing keeps nothing.
    try std.testing.expect(!neverEndsItsIo("var threaded_io: std.Io.Threaded = .init_single_threaded;"));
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
    const through_the_door =
        \\var threaded: std.Io.Threaded = .init_single_threaded;
        \\const result = try child_run.runUnheld(gpa, threaded.io(), .{ .argv = argv });
    ;
    try std.testing.expect(spawnsWithoutEnviron(through_the_door));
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

test "every private Io in src/ that starts a process hands its children the process environment, and is ended" {
    // A test binary runs at the build root.
    var dir = std.Io.Dir.cwd().openDir(std.testing.io, "src", .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read src/ from the working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer dir.close(std.testing.io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, std.testing.io);
    var scanned: usize = 0;
    var offenders: usize = 0;
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        const source = try entry.dir.readFileAlloc(std.testing.io, entry.basename, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(source);
        scanned += 1;
        if (spawnsWithoutEnviron(source)) {
            offenders += 1;
            std.debug.print("src/{s}: a private std.Io.Threaded starts a process without blocking_io.inheritProcessEnviron\n", .{entry.path});
        }
        if (neverEndsItsIo(source)) {
            offenders += 1;
            std.debug.print("src/{s}: a private std.Io.Threaded starts a process and is never given its deinit\n", .{entry.path});
        }
    }
    // A green run that read nothing is not a green run.
    try std.testing.expect(scanned > 100);
    try std.testing.expectEqual(@as(usize, 0), offenders);
}
