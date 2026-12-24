//! **Watching a recording in a live session** (docs/TESTING.md → "Replays"):
//! the editor's **Watch** plays a `.replay` in the preview, stepped with the
//! recording's own input at the person's speed, with the pause and time
//! controls of any play. `zigame run --replay … --watch` does the same in a
//! game's window (`runtime/standalone.zig`), and both hand a frame its rows
//! with `inject`.
//!
//! It is a play like another: Stop restores the scene. Three things differ
//! while it runs. The player's progress is put aside, since a run that was
//! already played earns nothing (as `replay` does); so are what the players
//! here changed for themselves and the controllers plugged in here, for those
//! of the recording (`player_ops.playAsRecorded`), all but what is only seen,
//! heard and felt (`player_ops.onlooker`); and the game may ask the network for
//! nothing. The host keeps the person's keys out of it
//! (`preview_input.zig`). On the recording's last frame the world stands still
//! (`Watch.over`) until the host stops it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const replay_engine = @import("replay_engine.zig");
const window_ops = @import("window_ops.zig");
const harness = @import("../harness/harness.zig");
const local_players = @import("../runtime/local_players.zig");
const player_ops = @import("player_ops.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

/// `Session.watching`, while a recording plays.
pub const Watch = struct {
    recording: harness.Replay,
    /// The last frame it holds; the world stops there.
    last_frame: u64,
    /// The project is not as it was when this was recorded, so what happens
    /// may differ from what was played.
    project_changed: bool,
    /// The zigame that recorded it, when that is another one than this, which
    /// may differ too; else "". The words are `recording`'s.
    recorded_on: []const u8,
    /// Every frame has been played.
    over: bool = false,
    progress: gameflow_ops.Kept,
    /// The controllers plugged in here, and whose each was.
    controllers: local_players.Controllers,
    interactive_play: bool,
    local_people: bool,
};

/// Play the recording at `path` (project-relative) from its first frame. The
/// open scene is saved first when the recording is of another one.
pub fn start(self: *Session, path: []const u8) api.Error!void {
    const absolute = try self.resolveInside(path);
    defer self.allocator.free(absolute);
    const text = std.Io.Dir.cwd().readFileAlloc(self.io, absolute, self.allocator, .limited(harness.replay.max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return failed("no such recording", path, error.NotFound),
        else => return failed("read", @errorName(err), error.IoFailed),
    };
    defer self.allocator.free(text);
    var recording = harness.replay.parse(self.allocator, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failed("not a replay this engine reads", @errorName(err), error.InvalidJson),
    };
    errdefer recording.deinit();

    const ops = self.ops();
    if (self.play_state != .stopped) try ops.setPlayState(.stopped);
    const scene = if (recording.header.scene.len > 0) recording.header.scene else self.project.defaultScenePath();
    if (self.scene_path == null or !std.mem.eql(u8, self.scene_path.?, scene)) {
        _ = try checkpoint_ops.saveOpenScene(self);
        try ops.loadScene(scene);
    }
    const hash = harness.replay.hashProject(self.io, self.project.root, scene);

    var watch: Watch = .{
        .last_frame = recording.lastFrame(),
        .project_changed = recording.header.project_hash != 0 and recording.header.project_hash != hash,
        .recorded_on = replay_engine.another(recording.header.engine, self.engine_versions_host.ours),
        .recording = recording,
        .progress = gameflow_ops.beginScratch(self),
        .controllers = self.controllers,
        .interactive_play = self.interactive_play,
        .local_people = self.local_people,
    };
    self.interactive_play = false;
    self.local_people = false;
    self.players.watched = true;
    // The recording names its own, from its first frame.
    self.controllers = .{ .bindings = watch.controllers.bindings, .players = self.input_map.local_players };
    ops.setPlayState(.playing) catch |err| {
        putBack(self, &watch);
        return err;
    };
    self.watching = watch;
    window_ops.playAgain(self, &recording);
    for (recording.header.screens) |name| if (name.len != 0) self.showScreenNamed(name, false) catch |err| {
        log.warn("watch: screen \"{s}\" is not in this project any more ({s})", .{ name, @errorName(err) });
    };
    player_ops.playAsRecorded(self, &recording.header);
}

/// The play that showed a recording has stopped: the person's progress, their
/// settings and their controllers are theirs again. A no-op when none was.
pub fn end(self: *Session) void {
    if (self.watching) |*watch| {
        putBack(self, watch);
        watch.recording.deinit();
        self.watching = null;
    }
}

fn putBack(self: *Session, watch: *const Watch) void {
    gameflow_ops.endScratch(self, watch.progress);
    window_ops.endAgain(self);
    self.controllers = watch.controllers;
    self.players.watched = false;
    self.replayed_actions = false;
    self.interactive_play = watch.interactive_play;
    self.local_people = watch.local_people;
}

/// What the recording holds for the step about to run (`tick_ops.tick`). False
/// past its last frame: that step is not run.
pub fn feed(self: *Session) bool {
    const watch = &(self.watching orelse return true);
    if (self.frame > watch.last_frame) {
        watch.over = true;
        return false;
    }
    inject(self, &watch.recording, self.frame);
    return true;
}

/// Inject a recording's rows for `frame` into `session`, in file order —
/// what the `replay` op does before it steps that frame. A row that cannot be
/// injected is logged and skipped, as there.
pub fn inject(session: *Session, recording: *const harness.Replay, frame: u64) void {
    for (recording.entries.items) |row| {
        if (row.frame != frame or !row.has_input) continue;
        session.submitInjection(row.request()) catch |err| {
            log.warn("watch: frame {d}: \"{s}\" could not be injected ({s})", .{ frame, row.name(), @errorName(err) });
        };
    }
}

fn failed(comptime what: []const u8, detail: []const u8, mapped: api.Error) api.Error {
    log.err("watch: " ++ what ++ ": {s}", .{detail});
    return mapped;
}

test {
    _ = @import("replay_watch_tests.zig");
}
