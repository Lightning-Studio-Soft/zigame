//! **No agent is started any other way than through `launch.zig`**: every line under src/ that
//! starts a program is in a file this knows. It reads all of src/, so it is in a file of its
//! own, which the checks of every change take (docs/TESTING.md, "The tests nearest a change").
const std = @import("std");
const folder_walk = @import("../util/folder_walk.zig");

const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

/// Who else in src/ starts a program, and what it is: never an agent. A new one goes here
/// with its reason, or through `launch.zig` when it is an agent's.
const others = [_]struct { file: []const u8, what: []const u8 }{
    .{ .file = "agent/launch.zig", .what = "the one place an agent is started" },
    .{ .file = "agent/maker_install.zig", .what = "the makers' installers and updates, and Git's download; no account has a part in them" },
    .{ .file = "agent/setup_git.zig", .what = "Git's version, and Apple's window for its tools" },
    .{ .file = "blender/bridge.zig", .what = "Blender" },
    .{ .file = "blender/discover.zig", .what = "Blender's version" },
    .{ .file = "cli/launched_game.zig", .what = "a game" },
    .{ .file = "editor/agent_sign_in.zig", .what = "an agent's sign-in, in the environment launch.zig made" },
    .{ .file = "editor/assets_sheet.zig", .what = "the file manager" },
    .{ .file = "editor/chat_setup.zig", .what = "a command in the chat" },
    .{ .file = "agent/console_process.zig", .what = "what its callers hand it, and each of them is in this table" },
    .{ .file = "editor/lane_views_play.zig", .what = "a lane's game" },
    .{ .file = "editor/reveal.zig", .what = "the file manager" },
    .{ .file = "editor/video_maker.zig", .what = "zigame capture" },
    .{ .file = "lanes/workers.zig", .what = "zigame, a lane's engine" },
    .{ .file = "native/compiler.zig", .what = "the Zig compiler" },
    .{ .file = "native/web_link.zig", .what = "the linker of a browser build" },
    .{ .file = "ops/capture_ops.zig", .what = "ffmpeg" },
    .{ .file = "ops/gate14/fixture.zig", .what = "a test's git" },
    .{ .file = "ops/publish_ops.zig", .what = "a game on this computer" },
    .{ .file = "ops/test_children.zig", .what = "a play test's own zigame" },
    .{ .file = "ops/this_computer.zig", .what = "a program's version" },
    .{ .file = "ops/video_capture.zig", .what = "ffmpeg" },
    .{ .file = "package/engine_store_start.zig", .what = "zigame, from the Store's starter" },
    .{ .file = "package/platform_tools.zig", .what = "the systems' packaging tools" },
    .{ .file = "package/publish_butler.zig", .what = "itch.io's butler" },
    .{ .file = "package/signing.zig", .what = "the signing tools" },
    .{ .file = "package/signing_check.zig", .what = "the signing tools" },
    .{ .file = "package/update_engine.zig", .what = "zigame's own update" },
    .{ .file = "package/update_engine_msi.zig", .what = "Windows' installer" },
    .{ .file = "package/update_engine_run.zig", .what = "zigame's own update" },
    .{ .file = "packages/test_repo.zig", .what = "a test's git" },
    .{ .file = "platform/system_voice.zig", .what = "the system's voice" },
    .{ .file = "util/child_run.zig", .what = "every start of a program" },
    .{ .file = "util/git_process.zig", .what = "Git" },
    .{ .file = "util/system_proxy.zig", .what = "the system's proxy settings" },
    .{ .file = "util/tied_child.zig", .what = "a program that ends with this one" },
};

/// Whether the line `code` starts a program: `child_run` has a way of its own for each kind,
/// and whatever is added there is called `run…`, `start…` or `spawn…` too.
fn startsProgram(code: []const u8) bool {
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, code, " \t"), "//")) return false;
    for ([_][]const u8{ "child_run.start", "child_run.spawn", "child_run.run", "ConsoleProcess.start" }) |call| {
        if (std.mem.indexOf(u8, code, call) != null) return true;
    }
    return false;
}

test "no agent is started past launch.zig: whoever else starts a program is known, with the reason" {
    try expect(startsProgram("    const result = child_run.run(allocator, io, .{"));
    try expect(startsProgram("        const process = console_card.ConsoleProcess.startWith(allocator, argv, cwd, display, .{});"));
    try expect(startsProgram("    const result = child_run.runScript(arena, io, options, handle) catch |err| switch (err) {"));
    try expect(!startsProgram("    const result = launch.run(allocator, io, &environ, .{"));
    try expect(!startsProgram("/// `child_run.run(…)` with what it holds"));
    var seen: [others.len]bool = @splat(false);
    var strangers: usize = 0;
    // A test binary runs at the build root.
    var dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer folder_walk.end(&walker, testing.io);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = path_buffer[0..entry.path.len];
        _ = std.mem.replace(u8, entry.path, "\\", "/", path);
        const source = try entry.dir.readFileAlloc(io, entry.basename, testing.allocator, .limited(4 * 1024 * 1024));
        defer testing.allocator.free(source);
        const known = for (others, 0..) |other, index| {
            if (std.mem.eql(u8, other.file, path)) break index;
        } else null;
        var number: usize = 0;
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            number += 1;
            if (!startsProgram(line)) continue;
            if (known) |index| {
                seen[index] = true;
                continue;
            }
            strangers += 1;
            std.debug.print("src/{s}:{d}: a program is started. An agent goes through agent/launch.zig, or a person's account is not the one that runs; another program goes into this test's table with its reason\n", .{ path, number });
        }
    }
    try expectEqual(@as(usize, 0), strangers);
    // The table names nobody who starts none any more. `child_run` and its own wrappers
    // start by other names.
    for (others, seen) |other, was_seen| {
        if (was_seen or std.mem.startsWith(u8, other.file, "util/")) continue;
        std.debug.print("{s} starts no program any more: take it out of the table\n", .{other.file});
        return error.TableIsOld;
    }
}
