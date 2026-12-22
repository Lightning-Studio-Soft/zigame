//! `zigame play-look <dir> "<moment>"...` (docs/TESTING.md → "Play and look in one call"): the
//! `play_look` op with a headless renderer. Each word is one moment (`api.parseMoment`); the
//! report's lines and the pictures' files are printed. A process has no game going, so it
//! always plays from the start. Exit 1 when a moment failed or nothing ran.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const report = @import("../ops/play_look_report.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const headless = @import("../gpu/headless.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;

/// `zigame play-look`.
pub fn run(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const arena = init.arena.allocator();
    const words = invocation.rest();
    const moments = try arena.alloc(api.PlayMoment, words.len);
    var pictures = false;
    for (words, moments, 1..) |word, *moment, number| {
        var bad: []const u8 = "";
        moment.* = api.parseMoment(arena, word, &bad) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadMoment => {
                try out.print("zigame: moment {d}: \"{s}\" is not a number of frames, an input (jump, jump:20, up:hold, up:release, key:F9), until=<event>, look=<camera,...|none>, read=<Entity.Component.field>, name=<word> or perf\n", .{ number, bad });
                return commands.exit_usage;
            },
        };
        pictures = pictures or moment.look.len > 0;
    }

    const session = (try command_session.openScene(init, invocation.dir.?, out)) orelse return commands.exit_failure;
    defer session.deinit();
    var renderer: ?headless.SessionRenderer = null;
    defer if (renderer) |*made| made.deinit();
    if (pictures) {
        renderer = headless.SessionRenderer.init(init.gpa, session.project.root) catch |err| {
            try out.print("zigame: no GPU for the pictures ({s}); look=none plays without them\n", .{@errorName(err)});
            return commands.exit_failure;
        };
        session.setRenderer(renderer.?.renderer());
    }

    // `--out` names the pictures: `shots/jump` is `shots/jump-1.png`, with or without `.png`.
    const asked = invocation.out orelse try session.defaultScreenshotPath(arena);
    const defaults: api.PlayLookRequest = .{ .moments = &.{}, .out = "" };
    const result = session.ops().playLook(arena, .{
        .moments = moments,
        .width = invocation.width orelse defaults.width,
        .height = invocation.height orelse defaults.height,
        .sheet = invocation.sheet,
        .out = if (std.ascii.endsWithIgnoreCase(asked, ".png")) asked[0 .. asked.len - ".png".len] else asked,
        .allow_outside_project = true,
    }) catch |err| return command_session.describeOpsError(err, out);
    defer result.deinit();

    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out };
        try report.writeJson(&json, &result);
        try out.writeByte('\n');
    } else {
        try report.writeText(out, &result, 0);
        for (result.rows) |row| for (row.pictures) |picture| {
            if (picture.path.len > 0) try out.print("{s}\n", .{picture.path});
        };
        if (result.sheet.len > 0) try out.print("{s}\n", .{result.sheet});
    }
    return if (result.problem.len == 0) commands.exit_ok else commands.exit_failure;
}
