//! **A run nobody sees**: a second `Session` on the same project, for what
//! plays the game to learn something from it: `replay`
//! (`harness_ops.opReplay`) and the frame report (`frame_report_ops.zig`).
//!
//! The live world, the one a person is looking at and an agent has been
//! editing, is not touched at all: not the frame counter, not the play state,
//! not one component. That is the whole point of "reproduce before you fix":
//! finding out what the bug does must not cost you the state you were in.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const harness = @import("../harness/harness.zig");

const log = @import("../util/log.zig").scoped(.ops);
const Session = ops_mod.Session;
const Replay = harness.replay.Replay;

fn fail(comptime what: []const u8, detail: []const u8, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// Read a recording. A replay path resolves against the PROJECT, exactly like
/// a scene path: `bug.replay` is `<project>/bug.replay` wherever it was run
/// from. Outside it only for the command line. Free it with `deinit`.
pub fn read(comptime what: []const u8, self: *Session, named: []const u8, allow_outside_project: bool) api.Error!Replay {
    if (named.len == 0) return fail(what, "no file named", error.InvalidField);
    const path = if (allow_outside_project and std.fs.path.isAbsolute(named))
        try self.allocator.dupe(u8, named)
    else
        try self.resolveInside(named);
    defer self.allocator.free(path);

    const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(harness.replay.max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return fail(what ++ ": no such recording", named, error.NotFound),
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(what ++ ": read", @errorName(err), error.IoFailed),
    };
    defer self.allocator.free(text);

    return harness.replay.parse(self.allocator, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(what ++ ": not a replay this engine reads", @errorName(err), error.InvalidJson),
    };
}

/// The second session, with an empty world. Close it with `deinit`.
pub fn open(comptime what: []const u8, self: *Session) api.Error!*Session {
    // The host's allocator, not this session's: the runner keeps its own
    // allocation counter, and a run must not show up in the numbers of the
    // session that asked for it.
    // Native code: the library THIS session loaded, never a fresh build of
    // src/ — the agent may call `replay` without asking (D30 (7)).
    const runner = Session.openWith(self.host_allocator, self.io, self.project.root, .{
        .native = .off,
        .native_library = if (self.native) |native| native.library_path else null,
        // …and this session's trust: an untrusted editor's replay runs no
        // project code either.
        .trusted = self.trusted,
        .fonts = .add,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(what ++ ": second session", @errorName(err), error.IoFailed),
    };
    // The progress a game starts from, never the player's file as it is now —
    // the run being replayed may have changed it.
    _ = gameflow_ops.beginScratch(runner);
    return runner;
}

/// Play from where the recording began: its scene, its window, its screens
/// and its players.
pub fn begin(comptime what: []const u8, runner: *Session, recording: *const Replay) api.Error!void {
    if (recording.header.scene.len != 0) {
        try runner.ops().loadScene(recording.header.scene);
    } else {
        runner.loadDefaultScene() catch |err| return fail(what ++ ": the recording names no scene and the default one did not load", @errorName(err), error.NotFound);
    }
    try runner.ops().setPlayState(.playing);

    runner.ui_width = recording.header.viewport[0];
    runner.ui_height = recording.header.viewport[1];
    for (recording.header.screens) |name| if (name.len != 0) try runner.showScreenNamed(name, false);
    if (recording.header.local_players != 0) runner.controllers.setPlayers(recording.header.local_players);
}

/// Hand `runner` what the recording has for `frame`: call it before the
/// frame's step. Answers how many inputs could not be injected.
pub fn feed(comptime what: []const u8, runner: *Session, recording: *const Replay, frame: u64) u32 {
    var skipped: u32 = 0;
    // A single frame can contain every key and axis plus a digest.
    // Iterate all rows so input is never silently truncated at sixteen.
    for (recording.entries.items) |row| {
        if (row.frame != frame) continue;
        if (row.viewport) |size| {
            runner.ui_width = size[0];
            runner.ui_height = size[1];
        }
        if (!row.has_input) continue;
        runner.submitInjection(row.request()) catch |err| {
            skipped += 1;
            log.warn(what ++ ": frame {d}: \"{s}\" could not be injected ({s})", .{ frame, row.name(), @errorName(err) });
        };
    }
    return skipped;
}
