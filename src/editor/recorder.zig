//! **Record on the overlay bar** (the plan, docs/TESTING.md →
//! "Replays"): the input a person used while playing in the editor, written
//! to `replays/<timestamp>.replay` — the same file `zigame run --record`
//! produces and `zigame run --replay` re-runs.
//!
//! Input changes share `Replay.recordHostInput` with the standalone host. The
//! editor needs two things the standalone loop does not: a start and a stop in
//! the middle of a live session, and frame numbers **relative** to the moment
//! Record was pressed.
//!
//! Four rules:
//!
//! 1. **Rows are numbered from zero.** A replay run loads the scene, starts at
//!    frame 0 and steps; `Session.frame` in a live editor is whatever the
//!    session has counted since the last scene load, so every row is written at
//!    `session.frame - start_frame`. `PreviewPane` presses Stop-then-Play
//!    before starting, so frame 0 of the recording is the scene as it is on
//!    disk — which is what makes the file reproduce.
//! 2. **One row per change, never one per frame.** A key that goes down is one
//!    `hold` row and a key that comes up one `release` row; a changed pointer
//!    or controller axis is one row too. Nothing here
//!    allocates except the replay's own `entries` list.
//! 3. **The session's own recorder seam is set too.** `Session.setRecorder`
//!    writes every `inject_input` — the agent's, and a test's — into the same
//!    `Replay` at the session's absolute frame. That number and this file's
//!    relative one are the SAME number, because Record does a real Stop first
//!    and Stop zeroes `Session.frame` (docs/TESTING.md -> "Frame numbering"),
//!    so the two writers agree and input the agent injected mid-recording is
//!    part of the recording instead of being lost.
//! 4. **A digest every `digest_interval` frames.** They are the checkpoints
//!    `--replay` compares against, and they are what lets a divergence report a
//!    FRAME instead of just "it differs" (docs/TESTING.md → "Replays").
const std = @import("std");
const harness = @import("../harness/harness.zig");
const input_map = @import("../runtime/input_map.zig");
const local_players = @import("../runtime/local_players.zig");
const ops_mod = @import("../ops/ops.zig");
const frame_history_ops = @import("../ops/frame_history_ops.zig");
const manifest_mod = @import("../project/manifest.zig");
const cards = @import("harness_cards.zig");
const log = @import("../util/log.zig").scoped(.editor);

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;

/// What a finished recording produced. `path` is owned by the caller.
pub const Finished = struct {
    /// Project-relative `.replay` path.
    path: []u8,
    /// Frames the recording spans: frame 0 through the closing digest's, which
    /// is what a replay walks and what `list_replays` counts — so the card, the
    /// replay's verdict and `/replays` say one number.
    frames: u64,
    /// Rows written (inputs plus digest checkpoints).
    rows: usize,
};

pub const Error = error{
    /// `start` was called while a recording was already running.
    AlreadyRecording,
    /// `finish` was called with nothing recording.
    NotRecording,
    /// The `.replay` file could not be written (details in the log).
    WriteFailed,
    OutOfMemory,
};

pub const Recorder = struct {
    /// The recording in progress, or null.
    replay: ?harness.Replay = null,
    /// The session the seam was set on, so `cancel` can clear it without the
    /// caller having to hand the session back.
    session: ?*Session = null,
    /// Keys already written down, so a held key costs one row.
    recorded: local_players.Recorded = .{},
    /// `Session.frame` when Record was pressed; rows are numbered from it.
    start_frame: u64 = 0,
    /// Relative frame of the newest row (how long the recording is).
    frames: u64 = 0,
    /// Relative frame of the last digest checkpoint.
    last_digest_frame: u64 = 0,

    /// Frames between digest checkpoints. One a second: enough to name the
    /// frame a divergence starts on, cheap enough to leave on (the NaN guard
    /// walks the same world twice as often).
    pub const digest_interval: u64 = 60;

    pub fn isRecording(self: *const Recorder) bool {
        return self.replay != null;
    }

    /// Frames recorded so far.
    pub fn length(self: *const Recorder, session: *const Session) u64 {
        return @max(self.frames, session.frame -| self.start_frame);
    }

    /// Begin recording the session's play. The header is the same one
    /// `zigame run --record` writes, including `hashProject` over
    /// `project.json` plus the scene, so a replay of a changed project says so.
    pub fn start(self: *Recorder, allocator: Allocator, session: *Session) Error!void {
        if (self.replay != null) return error.AlreadyRecording;
        const scene = session.scene_path orelse session.project.defaultScenePath();
        var screens: [harness.replay.max_initial_screens][]const u8 = @splat("");
        for (session.screens.shown(), 0..) |screen, index| screens[index] = screen.name();
        self.replay = harness.Replay.init(allocator, .{
            .project = session.project.manifest().name,
            .project_hash = harness.replay.hashProject(session.io, session.project.root, scene),
            .scene = scene,
            .seed = session.seed,
            .step = Session.fixed_dt,
            .engine = manifest_mod.engine_version,
            .viewport = .{ session.ui_width, session.ui_height },
            .screens = screens,
            .actions = true,
            .local_players = if (session.controllers.players == session.input_map.local_players) 0 else session.controllers.players,
        }) catch return error.OutOfMemory;
        self.recorded = .{};
        self.session = session;
        frame_history_ops.recordingBegins(session);
        self.start_frame = session.frame;
        self.frames = 0;
        self.last_digest_frame = 0;
        // The other writer: every injection the session sees goes into the
        // same file, at the same frame numbers (see rule 3 in the header).
        session.setRecorder(&self.replay.?);
    }

    /// One frame: write down changed keys, axes and viewport, and a digest
    /// checkpoint every `digest_interval` frames. Called from the preview's
    /// settle pass **before** the session ticks, exactly where the standalone
    /// loop records (so an input lands on the same stepped frame in both).
    ///
    /// Does nothing unless the scene is playing: a paused editor advances no
    /// frames, and two rows at one frame number are not a recording of
    /// anything.
    /// `held` is player 1's input, `others` everyone else's at this machine.
    pub fn note(self: *Recorder, session: *Session, held: *const input_map.HeldKeys, others: *const local_players.OtherPlayers) void {
        if (self.replay == null) return;
        if (session.play_state != .playing) return;
        const recording = &self.replay.?;
        const frame = session.frame -| self.start_frame;
        self.frames = frame;
        recording.recordViewport(frame, .{ session.ui_width, session.ui_height }) catch return;
        self.recorded.note(recording, frame, held, others, &session.controllers) catch return;
        if (frame - self.last_digest_frame >= digest_interval) {
            self.last_digest_frame = frame;
            recording.addDigest(frame, session.stateDigest()) catch {};
        }
    }

    /// Stop, write `replays/<timestamp>.replay` and report what landed.
    ///
    /// A closing digest row goes in first — it is the checkpoint a replay is
    /// judged against — but **only while the scene is still playing**. Stop
    /// restores the world from the play snapshot, so a digest taken after it
    /// describes the edit-mode scene, not the run: it would fail every replay
    /// of a perfectly deterministic session. Stopped, the last periodic
    /// checkpoint (at most `digest_interval` frames back) is the honest one.
    pub fn finish(self: *Recorder, allocator: Allocator, session: *Session, millis: i64) Error!Finished {
        if (self.replay == null) return error.NotRecording;
        const recording = &self.replay.?;
        // The CURRENT frame, not the last one `note` saw: Stop is pressed
        // between two ticks, so `self.frames` is one behind by then and the
        // closing digest would describe the world one frame later than the row
        // claims — which a replay reports as a divergence on the last frame of
        // an otherwise perfect run (seen live).
        // Stopped from elsewhere, the session's frame is back at 0: the last
        // frame `note` saw is what there is.
        const frames = self.length(session);
        self.frames = frames;
        if (session.play_state == .playing) recording.addDigest(frames, session.stateDigest()) catch {};
        const rows = recording.entries.items.len;
        const text = recording.toOwnedText(allocator) catch return error.OutOfMemory;
        defer allocator.free(text);
        const path = cards.replayPath(allocator, millis) catch return error.OutOfMemory;
        errdefer allocator.free(path);
        session.project.writeFile(path, text) catch return error.WriteFailed;
        saveFrames(allocator, session, path) catch |err| log.warn("what the frames of {s} took was not saved: {s}", .{ path, @errorName(err) });
        self.cancel();
        // `frames` ticks put the closing digest at frame `frames`; the span
        // from frame 0 is one more (the Finished.frames doc).
        return .{ .path = path, .frames = frames + 1, .rows = rows };
    }

    /// Throw the recording away (a scene load, a project closing, Stop with
    /// nothing worth keeping).
    pub fn cancel(self: *Recorder) void {
        // The seam first: the session must stop pointing at the `Replay`
        // before it is freed.
        if (self.session) |live| live.setRecorder(null);
        self.session = null;
        if (self.replay) |*recording| recording.deinit();
        self.replay = null;
        self.recorded = .{};
        self.frames = 0;
        self.last_digest_frame = 0;
    }
};

/// What the player saw, beside what they pressed (docs/TESTING.md → "The last
/// ten minutes").
fn saveFrames(allocator: Allocator, session: *Session, path: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const beside = try frame_history_ops.besideRecording(session, arena.allocator(), path) orelse return;
    try session.project.writeFile(beside.path, beside.text);
    try frame_history_ops.leaveOut(session, arena.allocator());
}

test {
    _ = @import("recorder_tests.zig");
}
