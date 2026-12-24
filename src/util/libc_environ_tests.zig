//! `libc_environ`: once `environ` is detached, a libc `unsetenv` leaves the
//! array std counted at start-up exactly as it was — no NULL inside its length.
//! Each test points `environ` at an array of its own (a stand-in for the
//! kernel's `envp`) and puts the real one back, so the suite's own
//! environment is never edited.
const std = @import("std");
const builtin = @import("builtin");
const libc_environ = @import("libc_environ.zig");
const folder_walk = @import("folder_walk.zig");

const applies = builtin.os.tag == .linux and builtin.link_libc;

extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Three variables nothing else reads; the first is the one removed.
const entries = [_][*:0]const u8{ "ZIGAME_DETACH_A=1", "ZIGAME_DETACH_B=2", "ZIGAME_DETACH_C=3" };

/// A literal, so the terminating NULL is really there: an `= undefined`
/// sentinel array leaves the sentinel slot undefined too, and libc walks on.
fn standIn() [entries.len:null]?[*:0]u8 {
    return .{ @constCast(entries[0]), @constCast(entries[1]), @constCast(entries[2]) };
}

test "without a detach, glibc's unsetenv leaves a NULL inside the length std counted" {
    if (comptime applies) {
        var envp = standIn();
        const saved = std.c.environ;
        defer std.c.environ = saved;
        std.c.environ = &envp;
        _ = unsetenv("ZIGAME_DETACH_A");
        // What std's slice (length 3) now sees: B, C, and a NULL it unwraps.
        try std.testing.expectEqualStrings("ZIGAME_DETACH_B=2", std.mem.span(envp[0].?));
        try std.testing.expect(envp[entries.len - 1] == null);
    } else return error.SkipZigTest;
}

test "after a detach, an unsetenv edits libc's copy and the counted array keeps every entry" {
    if (comptime applies) {
        var envp = standIn();
        const saved = std.c.environ;
        defer std.c.environ = saved;
        std.c.environ = &envp;
        const copy = try libc_environ.detachWith(std.testing.allocator);
        defer std.testing.allocator.free(copy);
        _ = unsetenv("ZIGAME_DETACH_A");
        // std's view: unchanged, nothing NULL inside its length.
        for (entries, 0..) |entry, index| try std.testing.expectEqualStrings(std.mem.span(entry), std.mem.span(envp[index].?));
        // libc's: the variable is gone, the others are there.
        try std.testing.expect(std.c.getenv("ZIGAME_DETACH_A") == null);
        try std.testing.expectEqualStrings("2", std.mem.span(std.c.getenv("ZIGAME_DETACH_B").?));
    } else return error.SkipZigTest;
}

/// Whether a source file starts SDL itself instead of through
/// `window_sdl3.startSdl`, the one door that detaches libc's environment first.
fn startsSdlDirectly(source: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, code, "//")) continue;
        if (std.mem.indexOf(u8, code, "sdl3.init(") != null) return true;
    }
    return false;
}

test "a comment naming sdl3.init is not a call; a call is" {
    try std.testing.expect(!startsSdlDirectly("    // `sdl3.init(.{ .video = true })` is the door's job\n"));
    try std.testing.expect(startsSdlDirectly("    sdl3.init(.{ .video = true, .events = true }) catch return error.WindowCreate;\n"));
}

test "every SDL start in src/ goes through startSdl, which detaches libc's environment first" {
    // SDL's Wayland backend clears XDG_ACTIVATION_TOKEN when it shows a window;
    // a host that starts SDL itself shows a window with std's counted array
    // still under libc (the game window did until 2026-11-12).
    var dir = std.Io.Dir.cwd().openDir(std.testing.io, "src", .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read src/ from the working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer dir.close(std.testing.io);
    var walker = try dir.walk(std.testing.allocator);
    defer folder_walk.end(&walker, std.testing.io);
    var scanned: usize = 0;
    var offenders: usize = 0;
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        // The door itself.
        if (std.mem.eql(u8, entry.basename, "window_sdl3.zig")) continue;
        const source = try entry.dir.readFileAlloc(std.testing.io, entry.basename, std.testing.allocator, .limited(4 * 1024 * 1024));
        defer std.testing.allocator.free(source);
        scanned += 1;
        if (!startsSdlDirectly(source)) continue;
        offenders += 1;
        std.debug.print("src/{s}: starts SDL with sdl3.init instead of window_sdl3.startSdl\n", .{entry.path});
    }
    // A green run that read nothing is not a green run.
    try std.testing.expect(scanned > 100);
    try std.testing.expectEqual(@as(usize, 0), offenders);
}
