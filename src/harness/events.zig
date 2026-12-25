//! The event trace: a fixed-size ring of what the game did, with frame numbers
//! (docs/TESTING.md → "Event trace"). It is the answer to "why did that
//! happen?" for both users of the harness — a person running `zigame events`
//! and an agent calling the `events` tool after a `step`.
//!
//! Design rules, each earned:
//!
//! - **No allocation while recording.** Every record is a fixed struct with
//!   inline buffers, so recording an event from inside a physics callback or a
//!   script error path can never fail, allocate or reorder anything. A record
//!   that does not fit is truncated, never dropped silently mid-field.
//! - **Every event carries the entity id AND its name.** The name is copied at
//!   record time because the entity may be gone by the time anyone reads the
//!   trace (that is the whole point of a `destroy` event).
//! - **The oldest events are dropped, never the newest.** A bug is diagnosed
//!   from what happened last.
//! - **`seq` is monotonic across drops**, so a reader can tell "the ring wrapped
//!   and I lost 300 events" from "nothing happened".
//! - **What goes on changing is one row that grows** (`recordWritten`): a script may
//!   write a clock on every frame, and a row a frame would drop everything else.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");

const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;

/// What kind of thing happened. The names are the strings the CLI, the MCP tool
/// and `t.events()` filter on, so they are part of the contract.
pub const Kind = enum {
    /// An input action or raw key changed state (injected or from a device).
    input,
    /// Two colliders started touching.
    collision_begin,
    /// Two colliders stopped touching.
    collision_end,
    /// A sensor/trigger was entered.
    trigger_enter,
    /// A sensor/trigger was left.
    trigger_exit,
    /// A Lua script failed (load, `on_start`, `on_update`, a timer, a listener).
    script_error,
    /// A script called `zigame.emit`, or a reaction fired.
    script_event,
    /// A game variable changed: the detail carries its name and new value
    /// (`Variables`, docs/PROJECT_FORMAT.md). "Did the score go up?" is the
    /// question a person asks most, so it has its own kind.
    variable_changed,
    /// A sound was started.
    audio_play,
    /// A scene file was loaded (or hot-reloaded) into the world.
    scene_load,
    /// A git checkpoint was written.
    checkpoint,
    /// A checkpoint was reverted.
    undo,
    /// Play state changed (the detail says to what).
    play_state,
    /// An entity was created.
    spawn,
    /// An entity was destroyed.
    destroy,
    /// A transform or physics value went non-finite (the NaN guard).
    nan_guard,
    /// A frame took longer than the asserted budget.
    budget,
    /// A scripted play test asserted something (pass or fail in the detail).
    test_assert,
    /// A controller rumble was asked for — by a reaction row, a script or the
    /// `rumble` op. The detail carries the values (`runtime/haptics.zig`), so
    /// a test proves a hit shakes the pad without a pad on the desk.
    rumble,
    /// A fight's hit, block, throw, tech or KO (docs/FIGHTING.md): the row is
    /// about the attacker; the detail names the move, the target, the damage
    /// and the hit-stop.
    fight,
    /// A crowd unit died (docs/SCALE.md): the entity is the `Crowd`'s, the
    /// detail carries the unit's id and where it fell, and — on the last of a
    /// step's capped rows — how many more died that step.
    crowd_death,
    /// A level started, was completed or was left (docs/PROJECT_FORMAT.md ->
    /// "Levels and progression"): the row is about the `Levels` entity; the
    /// detail says which level and, for a completion, its time, its score and
    /// whether either is the player's best.
    level,
    /// The game's own code asked to host or join a match (a `host_game` /
    /// `join_game` row, `zigame.net.host` / `join`): the detail names the
    /// request and what came of it — opened, failed, asks the person (the
    /// agent's run, `allow_game_network`) or refused, and why
    /// (docs/NETWORKING.md → "When the agent's run asks").
    net_request,
    /// What a player's controller was told besides a rumble
    /// (docs/PROJECT_FORMAT.md → "Triggers", "The light"): how its triggers
    /// feel, each time that changes, or a colour that was asked for. Written
    /// whether or not a controller is there.
    pad,
    /// A line somebody said (docs/AUDIO.md → "Subtitles"): the detail has the
    /// words as a player reads them and who says them. Written whether or not
    /// the player has subtitles on.
    subtitle,
    /// What was said to a player who has the menus read aloud
    /// (docs/CONTROLS.md → "Read aloud"): the row is about the screen, and the
    /// detail has the words. Written whether or not there is a voice.
    read_aloud,
    /// An effect started (docs/EFFECTS.md): the row is about the entity it
    /// plays on, if any; the detail names it and where it is. A fire a level
    /// placed, which goes on for ever, has no row.
    effect,

    /// The name used in filters, JSON and the CLI.
    pub fn name(self: Kind) []const u8 {
        return @tagName(self);
    }

    /// The kind a filter string names, or null when nothing matches.
    pub fn parse(text: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, text);
    }
};

/// Longest entity name kept on a record (the ECS caps names at 63 bytes).
pub const max_name_len: usize = 48;
/// Longest detail JSON kept on a record; longer details are cut and marked.
pub const max_detail_len: usize = 176;
/// Events kept before the oldest are dropped.
pub const default_capacity: usize = 1024;
/// How many variables `recordWritten` follows at once: as many as a scene holds.
const max_runs: usize = 16;
/// A variable that rested longer than this starts a new run. More than a second, so a
/// countdown that shows whole seconds is one.
const run_rest_frames: u64 = 90;
/// A run's first changes have a row each, with its frame; from the last of these on, the
/// newest row grows.
const run_rows: u32 = 8;

/// One recorded event. Fixed size on purpose (see the header).
pub const Record = struct {
    /// Simulation frame the event was recorded on.
    frame: u64 = 0,
    /// Monotonic counter across the whole session, including dropped records.
    seq: u64 = 0,
    kind: Kind = .input,
    /// The entity the event is about, or `null_entity` when it is about none.
    entity: Entity = null_entity,
    name_buffer: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    detail_buffer: [max_detail_len]u8 = @splat(0),
    detail_len: u8 = 0,
    /// The last frame of a row that grew (`recordWritten`); 0 for every other.
    until: u64 = 0,

    /// Keep `json` as the detail. A cut one would be invalid JSON, so one that does not
    /// fit is left out instead.
    fn setDetail(self: *Record, json: []const u8) void {
        const fits = json.len <= max_detail_len;
        if (fits) @memcpy(self.detail_buffer[0..json.len], json);
        self.detail_len = if (fits) @intCast(json.len) else 0;
    }

    /// The entity's name as it was when the event happened ("" when none).
    pub fn entityName(self: *const Record) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    /// The event's extra values as a JSON object (`{}` when there are none).
    pub fn detail(self: *const Record) []const u8 {
        if (self.detail_len == 0) return "{}";
        return self.detail_buffer[0..self.detail_len];
    }

    /// The entity id, or null when the event is not about one.
    pub fn entityId(self: *const Record) ?Entity {
        if (self.entity == null_entity) return null;
        return self.entity;
    }
};

/// What a caller wants back from the log.
pub const Filter = struct {
    /// Only events on this frame or later.
    since_frame: ?u64 = null,
    /// Only this kind; null accepts every kind.
    kind: ?Kind = null,
    /// Only events about this entity.
    entity: ?Entity = null,
    /// At most this many, the most recent ones.
    max: usize = 100,
};

/// A sink every recorded event is also written to, as one JSON line
/// (`zigame run --trace path.jsonl`). Never fails the recording: a write error
/// is counted, not propagated, because losing the trace must not change the run.
pub const Sink = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, line: []const u8) void,
    /// Called as each frame ends: a run that is stopped (Ctrl+C) or crashes keeps
    /// what every frame before that said.
    flush: ?*const fn (ctx: *anyopaque) void = null,
};

/// A variable that a script or an op goes on writing.
const Run = struct {
    name_buffer: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    /// The last frame it changed on.
    until: u64 = 0,
    /// Rows it has (0: no run), the newest one's number, and how many changes that stands for.
    rows: u32 = 0,
    seq: u64 = 0,
    changes: u32 = 0,
};

/// The ring. Heap-allocated by its owner (`ops.Session`), one per session.
pub const EventLog = struct {
    records: []Record,
    /// Index of the next write.
    head: usize = 0,
    /// Live records (≤ `records.len`).
    len: usize = 0,
    /// Events recorded since `init`, including those dropped by wrapping.
    total: u64 = 0,
    /// The frame stamped onto new records; the Session advances it.
    frame: u64 = 0,
    /// Optional JSONL sink (`--trace`).
    sink: ?Sink = null,
    /// The variables being written, for `recordWritten`.
    runs: [max_runs]Run = @splat(.{}),

    pub fn init(allocator: std.mem.Allocator, capacity: usize) error{OutOfMemory}!EventLog {
        const records = try allocator.alloc(Record, @max(capacity, 1));
        return .{ .records = records };
    }

    pub fn deinit(self: *EventLog, allocator: std.mem.Allocator) void {
        self.finishRuns();
        allocator.free(self.records);
        self.* = undefined;
    }

    /// Forget every event and restart the frame counter (Stop, scene load).
    pub fn reset(self: *EventLog) void {
        self.finishRuns();
        self.head = 0;
        self.len = 0;
        self.frame = 0;
        self.runs = @splat(.{});
    }

    /// Advance the frame the next events are stamped with.
    pub fn nextFrame(self: *EventLog) void {
        self.frame += 1;
        if (self.sink) |sink| if (sink.flush) |flush| flush(sink.ctx);
    }

    /// Record an event. `entity_name` and `detail_json` are copied (and cut to
    /// fit); `detail_json` must be a JSON object or empty.
    pub fn record(
        self: *EventLog,
        kind: Kind,
        entity: ?Entity,
        entity_name: []const u8,
        detail_json: []const u8,
    ) void {
        const slot = &self.records[self.head];
        if (self.len == self.records.len) for (&self.runs) |*run| {
            if (run.rows > 0 and run.seq == slot.seq) self.endRun(run);
        };
        slot.* = .{
            .frame = self.frame,
            .seq = self.total,
            .kind = kind,
            .entity = entity orelse null_entity,
        };
        const name_len = @min(entity_name.len, max_name_len);
        @memcpy(slot.name_buffer[0..name_len], entity_name[0..name_len]);
        slot.name_len = @intCast(name_len);
        slot.setDetail(detail_json);

        self.head = (self.head + 1) % self.records.len;
        if (self.len < self.records.len) self.len += 1;
        self.total += 1;
        self.emitToSink(slot);
    }

    /// `record` with a formatted detail object, e.g.
    /// `log.recordFmt(.collision_begin, entity, name, "{{\"other\":{d}}}", .{other})`.
    pub fn recordFmt(
        self: *EventLog,
        kind: Kind,
        entity: ?Entity,
        entity_name: []const u8,
        comptime format: []const u8,
        args: anytype,
    ) void {
        var buffer: [max_detail_len]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format, args) catch "";
        self.record(kind, entity, entity_name, text);
    }

    /// **A script or an op wrote the variable `name`**; `value` is its JSON. Its first few
    /// changes have a row each. One that goes on changing, a clock or a speed, then keeps its
    /// newest row, which grows: the newest value, how many `changes` it stands for, and the last
    /// frame it changed on, `until`. The sink gets such a row as it starts and as it ends.
    pub fn recordWritten(self: *EventLog, entity: ?Entity, entity_name: []const u8, name: []const u8, value: []const u8) void {
        const run = self.runNamed(name);
        if (run.rows > 0 and self.frame > run.until + run_rest_frames) self.endRun(run);
        // A rollback plays a frame again: the last one stays the last one.
        run.until = if (run.rows == 0) self.frame else @max(run.until, self.frame);
        if (run.rows == run_rows) if (self.indexOf(run.seq)) |index| {
            const slot = &self.records[index];
            run.changes += 1;
            slot.until = run.until;
            var buffer: [max_detail_len]u8 = undefined;
            slot.setDetail(std.fmt.bufPrint(&buffer, "{{\"name\":{f},\"value\":{s},\"changes\":{d},\"until\":{d}}}", .{
                std.json.fmt(name, .{}), value, run.changes, run.until,
            }) catch "");
            return;
        };
        self.recordFmt(.variable_changed, entity, entity_name, "{{\"name\":{f},\"value\":{s}}}", .{ std.json.fmt(name, .{}), value });
        run.rows = @min(run.rows + 1, run_rows);
        run.seq = self.total - 1;
        run.changes = 1;
    }

    /// Say in the sink how every row that is still growing ended. Whoever owns the sink calls it
    /// before closing it; Stop, a scene load and `deinit` do it themselves.
    pub fn finishRuns(self: *EventLog) void {
        for (&self.runs) |*run| self.endRun(run);
    }

    fn endRun(self: *EventLog, run: *Run) void {
        if (run.rows > 0 and run.changes > 1) if (self.indexOf(run.seq)) |index| self.emitToSink(&self.records[index]);
        run.rows = 0;
    }

    /// The run of the variable `name`, or the one that rested longest, ended for it.
    fn runNamed(self: *EventLog, name: []const u8) *Run {
        const short = name[0..@min(name.len, max_name_len)];
        var oldest = &self.runs[0];
        for (&self.runs) |*run| {
            if (run.rows > 0 and std.mem.eql(u8, run.name_buffer[0..run.name_len], short)) return run;
            if (oldest.rows > 0 and (run.rows == 0 or run.until < oldest.until)) oldest = run;
        }
        self.endRun(oldest);
        oldest.* = .{ .name_len = @intCast(short.len) };
        @memcpy(oldest.name_buffer[0..short.len], short);
        return oldest;
    }

    /// The record numbered `seq`, or null when it is not recorded yet or the ring
    /// dropped it. Valid until the next `record`.
    pub fn bySeq(self: *const EventLog, seq: u64) ?*const Record {
        return &self.records[self.indexOf(seq) orelse return null];
    }

    fn indexOf(self: *const EventLog, seq: u64) ?usize {
        if (seq >= self.total) return null;
        const back = self.total - seq;
        if (back > self.len) return null;
        return (self.head + self.records.len - @as(usize, @intCast(back))) % self.records.len;
    }

    /// Events matching `filter`, oldest first, at most `filter.max`. The records
    /// are copied into `out` (borrowed by the caller for as long as it likes).
    pub fn collect(self: *const EventLog, filter: Filter, out: []Record) []Record {
        const wanted = @min(filter.max, out.len);
        if (wanted == 0) return out[0..0];
        // Walk newest → oldest, keep the first `wanted` matches, then reverse.
        var kept: usize = 0;
        var index: usize = 0;
        while (index < self.len and kept < wanted) : (index += 1) {
            const slot = self.records[(self.head + self.records.len - 1 - index) % self.records.len];
            if (!matches(slot, filter)) continue;
            out[kept] = slot;
            kept += 1;
        }
        std.mem.reverse(Record, out[0..kept]);
        return out[0..kept];
    }

    /// How many events match a filter (no copying; the CLI's count line).
    pub fn count(self: *const EventLog, filter: Filter) usize {
        var found: usize = 0;
        var index: usize = 0;
        while (index < self.len) : (index += 1) {
            const slot = self.records[(self.head + self.records.len - 1 - index) % self.records.len];
            if (matches(slot, filter)) found += 1;
        }
        return found;
    }

    fn matches(slot: Record, filter: Filter) bool {
        if (filter.since_frame) |since| {
            if (@max(slot.frame, slot.until) < since) return false;
        }
        if (filter.kind) |kind| {
            if (slot.kind != kind) return false;
        }
        if (filter.entity) |entity| {
            if (slot.entity != entity) return false;
        }
        return true;
    }

    fn emitToSink(self: *EventLog, slot: *const Record) void {
        const sink = self.sink orelse return;
        var buffer: [max_name_len + max_detail_len + 160]u8 = undefined;
        const line = std.fmt.bufPrint(
            &buffer,
            "{{\"frame\":{d},\"seq\":{d},\"kind\":\"{s}\",\"entity\":{?d},\"name\":{f},\"detail\":{s}}}\n",
            .{
                slot.frame,
                slot.seq,
                slot.kind.name(),
                slot.entityId(),
                std.json.fmt(slot.entityName(), .{}),
                slot.detail(),
            },
        ) catch return;
        sink.write(sink.ctx, line);
    }
};

/// Write one record as the JSON object the `events` tool, `zigame events --json`
/// and the trace file all use.
pub fn writeJson(out: *std.json.Stringify, slot: *const Record) std.json.Stringify.Error!void {
    try out.beginObject();
    try out.objectField("frame");
    try out.write(slot.frame);
    try out.objectField("seq");
    try out.write(slot.seq);
    try out.objectField("kind");
    try out.write(slot.kind.name());
    try out.objectField("entity");
    try out.write(slot.entityId());
    try out.objectField("name");
    try out.write(slot.entityName());
    try out.objectField("detail");
    try out.print("{s}", .{slot.detail()});
    try out.endObject();
}

test {
    _ = @import("events_tests.zig");
}
