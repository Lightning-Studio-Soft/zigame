//! **The harness's doors** (docs/TESTING.md): injected input, the state
//! digest and the event trace, pixel probes, snapshots, replays in a second
//! `Session`, and the listings of `snapshots/` and `replays/`. `Session`
//! wires them into its vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;
const serialization = @import("../scene/serialization.zig");
const native_ops = @import("native_ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const crowd_ops = @import("crowd_ops.zig");
const cloth_ops = @import("cloth_ops.zig");
const audio_ops = @import("audio_ops.zig");
const input_ops = @import("input_ops.zig");
const player_ops = @import("player_ops.zig");
const physics_ops = @import("physics_ops.zig");
const scene_file_ops = @import("scene_file_ops.zig");
const script_ops = @import("script_ops.zig");
const harness = @import("../harness/harness.zig");
const formats = @import("../project/formats.zig");
const newer_file = @import("../project/newer_file.zig");
const replay_engine = @import("replay_engine.zig");
const save_ops = @import("save_ops.zig");
const files_mod = @import("../project/upgrade_files.zig");
const engine_release = @import("../package/engine_release.zig");
const digest_mod = harness.digest;
const events_mod = harness.events;
const inject_mod = harness.input;
const bench_mod = harness.bench;
const golden_mod = harness.golden;
const Entity = api.Entity;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure and return its `api.Error`.
fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// Back to frame 0 with an empty trace and nothing held down. Every scene
/// load and every Stop go through here, so a test or a replay always starts
/// from the same place — which is what makes frame numbers comparable
/// between two runs at all.
pub fn resetHarness(self: *Session) void {
    input_ops.silenceRumble(self);
    // A new epoch is drawn as it is: nothing slides from the old world.
    self.motion.reset();
    self.frame = 0;
    self.event_log.reset();
    self.injected.clear(self.scriptInput());
    for (&self.player_injected, 2..) |*injector, slot| injector.clear(self.playerInput(@intCast(slot)));
    input_ops.forgetActions(self);
    self.timings.reset();
    self.gpu_timings.reset();
    self.perf.reset();
    self.nan_reported = false;
    self.error_pause = null;
    self.frame_error = null;
    native_ops.clearFault(self);
    gameflow_ops.reset(self);
}

// ─── The harness: input, state, events, pixels, tests, bench ─────────
//
// docs/TESTING.md is the reference. The shape every one of these follows:
// the op does the work, the CLI prints it, the MCP tool serialises it, and
// nothing above this file knows how any of it is measured.

/// Free an `events` result.
pub fn freeEventRecords(allocator: Allocator, records: []api.EventRecord) void {
    for (records) |record| {
        allocator.free(record.kind);
        allocator.free(record.entity_name);
        allocator.free(record.detail_json);
    }
    allocator.free(records);
}

/// Free a `getState` result.
pub fn freeStateResult(allocator: Allocator, result: api.StateResult) void {
    allocator.free(result.entities_json);
}

/// Free a `replay` result.
pub fn freeReplayResult(allocator: Allocator, result: api.ReplayResult) void {
    allocator.free(result.digests);
    allocator.free(result.recorded_on);
    allocator.free(result.played_on);
    allocator.free(result.note);
}

/// Free a `listSnapshots` result.
pub fn freeSnapshotSummaries(allocator: Allocator, list: []const api.SnapshotSummary) void {
    for (list) |summary| {
        allocator.free(summary.name);
        allocator.free(summary.scene);
        if (summary.reason.len != 0) allocator.free(summary.reason);
    }
    if (list.len != 0) allocator.free(list);
}

/// Free a `listReplays` result.
pub fn freeReplaySummaries(allocator: Allocator, list: []const api.ReplaySummary) void {
    for (list) |summary| {
        freeSummaryStrings(allocator, summary);
    }
    if (list.len != 0) allocator.free(list);
}

/// The world's state digest right now (docs/TESTING.md → "Determinism"),
/// with every crowd's rows folded in — a scene with no crowd digests
/// exactly as it always did.
pub fn stateDigest(self: *const Session) u64 {
    const world_digest = digest_mod.worldDigest(&self.world, &self.registry);
    const has_crowds = self.crowds.count() > 0;
    const has_cloths = self.cloths.instances.count() > 0;
    if (!has_crowds and !has_cloths) return world_digest;
    var hasher: std.hash.Wyhash = .init(digest_mod.seed);
    hasher.update(std.mem.asBytes(&world_digest));
    if (has_crowds) {
        const rows = self.crowds.digest();
        hasher.update(std.mem.asBytes(&rows));
    }
    if (has_cloths) {
        const cloth_hash = self.cloths.digest();
        hasher.update(std.mem.asBytes(&cloth_hash));
    }
    return hasher.final();
}

/// The first entity with this name, or null. Names are not unique in the
/// ECS, so this is "the one a person means": the first in id order.
pub fn findEntityByName(self: *const Session, name: []const u8) ?Entity {
    var entities = self.world.entityIterator();
    while (entities.next()) |entity| {
        const found = self.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}

/// Record an event in the session's trace (the `events` op reads it).
pub fn recordEvent(self: *Session, kind: events_mod.Kind, entity: ?Entity, detail_json: []const u8) void {
    const name = if (entity) |value| self.world.getName(value) orelse "" else "";
    self.event_log.record(kind, entity, name, detail_json);
}

/// The `injectInput` op: `Session.ops()` calls it through the vtable.
pub fn opInjectInput(ctx: *anyopaque, request: api.InjectInputRequest) api.Error!void {
    const self = from(ctx);
    const mapped = mapInjection(request);
    if (request.kind == .action_state or request.kind == .action_axis) {
        if (self.input_map.find(request.name) == null) return fail("inject_input: not an action of the input map", request.name, error.InvalidField);
    }
    self.submitInjection(mapped) catch |err| switch (err) {
        error.UnknownInput => return fail("inject_input: not a known action, key or button", request.name, error.InvalidField),
        error.TooManyInputs => return fail("inject_input", "too many inputs held at once", error.InvalidField),
        error.NoSuchPlayer => return fail("inject_input", std.fmt.comptimePrint("player is a slot from 1 to {d}", .{inject_mod.max_players}), error.InvalidField),
    };
    if (self.recorder) |recording| recording.addInput(self.frame, mapped) catch {
        log.warn("inject_input: the recording ran out of memory; the replay is incomplete", .{});
    };
    recordInjection(self, mapped);
}

/// The trace row every injection leaves (`kind: input`), with the player
/// slot it went to.
pub fn recordInjection(self: *Session, request: inject_mod.Request) void {
    self.event_log.recordFmt(.input, null, "", "{{\"kind\":\"{s}\",\"name\":{f},\"phase\":\"{s}\",\"frames\":{d},\"player\":{d}}}", .{
        @tagName(request.kind),
        std.json.fmt(request.name, .{}),
        @tagName(request.phase),
        request.frames,
        request.player,
    });
}

/// The ops vocabulary's injection as the harness's own (the two enums are
/// deliberately separate: `api` is the contract, `harness` is the機 engine).
fn mapInjection(request: api.InjectInputRequest) inject_mod.Request {
    return .{
        .kind = switch (request.kind) {
            .key => .key,
            .action => .action,
            .mouse_move => .mouse_move,
            .mouse_button => .mouse_button,
            .gamepad_axis => .gamepad_axis,
            .gamepad_button => .gamepad_button,
            .action_state => .action_state,
            .action_axis => .action_axis,
        },
        .name = request.name,
        .phase = switch (request.phase) {
            .press => .press,
            .hold => .hold,
            .release => .release,
        },
        .frames = request.frames,
        .x = request.x,
        .y = request.y,
        .value = request.value,
        .player = request.player,
    };
}

/// The `getState` op: `Session.ops()` calls it through the vtable.
pub fn opGetState(ctx: *anyopaque, allocator: Allocator, request: api.StateRequest) api.Error!api.StateResult {
    const self = from(ctx);
    const entities_json = if (request.entity != null or request.entities)
        try entitiesJson(self, allocator, request.entity)
    else
        try allocator.dupe(u8, "[]");
    return .{
        .digest = stateDigest(self),
        .frame = self.frame,
        .play_state = self.play_state,
        .entity_count = @intCast(@min(self.world.entityCount(), std.math.maxInt(u32))),
        .entities_json = entities_json,
        .time_scale = self.time_scale,
        .pause_on_error = self.pause_on_error,
        .error_pause = self.error_pause,
    };
}

/// `[{"id":…,"name":…,"parent":…,"components":{…}}]` for one entity or all.
fn entitiesJson(self: *Session, allocator: Allocator, only: ?Entity) api.Error![]u8 {
    if (only) |entity| {
        if (!self.world.isAlive(entity)) return error.NotFound;
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    json.beginArray() catch return error.OutOfMemory;
    var entities = self.world.entityIterator();
    while (entities.next()) |entity| {
        if (only) |wanted| {
            if (entity != wanted) continue;
        }
        const components_json = try serialization.entityComponentsToJson(allocator, &self.world, &self.registry, entity);
        defer allocator.free(components_json);
        json.beginObject() catch return error.OutOfMemory;
        json.objectField("id") catch return error.OutOfMemory;
        json.write(entity) catch return error.OutOfMemory;
        json.objectField("name") catch return error.OutOfMemory;
        json.write(self.world.getName(entity) orelse "") catch return error.OutOfMemory;
        json.objectField("parent") catch return error.OutOfMemory;
        json.write(self.world.getParent(entity)) catch return error.OutOfMemory;
        json.objectField("components") catch return error.OutOfMemory;
        json.print("{s}", .{components_json}) catch return error.OutOfMemory;
        json.endObject() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// The `events` op: `Session.ops()` calls it through the vtable.
pub fn opEvents(ctx: *anyopaque, allocator: Allocator, filter: api.EventFilter) api.Error![]api.EventRecord {
    const self = from(ctx);
    var kind: ?events_mod.Kind = null;
    if (filter.kind.len != 0) {
        kind = events_mod.Kind.parse(filter.kind) orelse
            return fail("events: not an event kind", filter.kind, error.InvalidField);
    }
    const wanted = @min(@as(usize, filter.max), Session.event_capacity);
    const scratch = try allocator.alloc(events_mod.Record, @max(wanted, 1));
    defer allocator.free(scratch);
    const found = self.event_log.collect(.{
        .since_frame = filter.since_frame,
        .kind = kind,
        .entity = filter.entity,
        .max = wanted,
    }, scratch);

    var list: std.ArrayList(api.EventRecord) = .empty;
    errdefer {
        for (list.items) |record| {
            allocator.free(record.kind);
            allocator.free(record.entity_name);
            allocator.free(record.detail_json);
        }
        list.deinit(allocator);
    }
    for (found) |*record| {
        const kind_name = try allocator.dupe(u8, record.kind.name());
        errdefer allocator.free(kind_name);
        const entity_name = try allocator.dupe(u8, record.entityName());
        errdefer allocator.free(entity_name);
        const detail = try allocator.dupe(u8, record.detail());
        try list.append(allocator, .{
            .frame = record.frame,
            .seq = record.seq,
            .kind = kind_name,
            .entity = record.entityId(),
            .entity_name = entity_name,
            .detail_json = detail,
        });
    }
    return list.toOwnedSlice(allocator);
}

/// The `probePixels` op: `Session.ops()` calls it through the vtable.
pub fn opProbePixels(ctx: *anyopaque, request: api.ProbeRequest) api.Error!api.ProbeResult {
    const self = from(ctx);
    const renderer = self.renderer orelse return fail("probe_pixels", "no renderer in this session", error.NotSupported);
    const width = if (request.render_width == 0) 640 else request.render_width;
    const height = if (request.render_height == 0) 360 else request.render_height;
    if (width > api.max_render_side or height > api.max_render_side) {
        return fail("probe_pixels", "the render is at most 8192 pixels on a side (the GPU's texture limit)", error.InvalidField);
    }
    const pixels = renderer.renderSession(self.allocator, self, request.camera, width, height) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("probe_pixels: render", @errorName(err), error.RenderFailed),
    };
    defer self.allocator.free(pixels);
    const measured = golden_mod.stats(pixels, width, height, .{
        .x = request.x,
        .y = request.y,
        .width = request.width,
        .height = request.height,
    }) catch |err| return fail("probe_pixels", @errorName(err), error.InvalidField);
    return .{
        .x = measured.rect.x,
        .y = measured.rect.y,
        .width = measured.rect.width,
        .height = measured.rect.height,
        .pixels = measured.pixels,
        .luma_mean = measured.luma_mean,
        .luma_min = measured.luma_min,
        .luma_max = measured.luma_max,
        .red_mean = measured.red_mean,
        .green_mean = measured.green_mean,
        .blue_mean = measured.blue_mean,
        .alpha_mean = measured.alpha_mean,
    };
}

// ─── Snapshots of a running game ─────────────────────────────────────

/// Where snapshots live inside a project.
pub const snapshot_dir = "snapshots";

/// `snapshots/<name>.json`, project-relative. Caller frees.
fn snapshotPath(allocator: Allocator, name: []const u8) api.Error![]u8 {
    if (name.len == 0) return fail("snapshot", "the name is empty", error.InvalidField);
    for (name) |byte| {
        if (byte == '/' or byte == '\\' or byte == ':') {
            return fail("snapshot: a name is not a path", name, error.InvalidField);
        }
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ snapshot_dir, name }) catch error.OutOfMemory;
}

/// The `snapshot` op: `Session.ops()` calls it through the vtable.
pub fn opSnapshot(ctx: *anyopaque, request: api.SnapshotRequest) api.Error!void {
    const self = from(ctx);
    const relative = try snapshotPath(self.allocator, request.name);
    defer self.allocator.free(relative);
    const absolute = try self.resolveInside(relative);
    defer self.allocator.free(absolute);
    if (newer_file.leaves(self.allocator, self.io, "snapshot", .snapshot, absolute, relative)) return error.NewerFile;

    const world_json = try serialization.worldToJson(self.allocator, &self.world, &self.registry);
    defer self.allocator.free(world_json);

    var out: std.Io.Writer.Allocating = .init(self.allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    json.beginObject() catch return error.OutOfMemory;
    formats.write(&json, .snapshot) catch return error.OutOfMemory;
    json.objectField("scene") catch return error.OutOfMemory;
    json.write(self.scene_path orelse "") catch return error.OutOfMemory;
    json.objectField("frame") catch return error.OutOfMemory;
    json.write(self.frame) catch return error.OutOfMemory;
    json.objectField("digest") catch return error.OutOfMemory;
    json.print("\"{x:0>16}\"", .{stateDigest(self)}) catch return error.OutOfMemory;
    json.objectField("seed") catch return error.OutOfMemory;
    json.write(self.seed) catch return error.OutOfMemory;
    json.objectField("world") catch return error.OutOfMemory;
    json.print("{s}", .{world_json}) catch return error.OutOfMemory;
    json.endObject() catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;

    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(absolute)) |dir| {
        cwd.createDirPath(self.io, dir) catch |err| return fail("snapshot: create directory", @errorName(err), error.IoFailed);
    }
    cwd.writeFile(self.io, .{ .sub_path = absolute, .data = out.written() }) catch |err|
        return fail("snapshot: write", @errorName(err), error.IoFailed);
    self.event_log.recordFmt(.checkpoint, null, "", "{{\"snapshot\":{f}}}", .{std.json.fmt(relative, .{})});
    log.info("snapshot written: {s} (frame {d}, {d} entities)", .{ relative, self.frame, self.world.entityCount() });
}

/// The `loadSnapshot` op: `Session.ops()` calls it through the vtable.
pub fn opLoadSnapshot(ctx: *anyopaque, name: []const u8) api.Error!void {
    const self = from(ctx);
    const relative = try snapshotPath(self.allocator, name);
    defer self.allocator.free(relative);
    const absolute = try self.resolveInside(relative);
    defer self.allocator.free(absolute);
    const text = std.Io.Dir.cwd().readFileAlloc(self.io, absolute, self.allocator, .limited(serialization.max_scene_bytes)) catch |err| switch (err) {
        error.FileNotFound => return fail("load_snapshot: no such snapshot", relative, error.NotFound),
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("load_snapshot: read", @errorName(err), error.IoFailed),
    };
    defer self.allocator.free(text);

    var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("load_snapshot: not JSON", relative, error.InvalidJson),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return fail("load_snapshot", "the file is not an object", error.InvalidJson);
    const document = formats.today(parsed.arena.allocator(), .snapshot, parsed.value) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoNumber => fail("load_snapshot: not a snapshot (no \"zigame_snapshot\" key)", relative, error.InvalidJson),
        error.NewerFile => newer_file.refused(self.allocator, "load_snapshot", .snapshot, relative, text),
    };
    const object = document.object;
    const world_value = object.get("world") orelse
        return fail("load_snapshot: the snapshot has no \"world\"", relative, error.InvalidJson);

    // The world it describes has to load before anything is replaced: a
    // snapshot naming an entity or component this build does not have must
    // fail with that name in the message, not leave half a world behind.
    var fresh = World.init(self.allocator);
    errdefer fresh.deinit();
    var diag = serialization.Diag{};
    serialization.worldFromValueDiag(&fresh, &self.registry, world_value, &diag) catch |err| {
        const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
        log.err("{s}: error: {s} (snapshot not loaded; the world is unchanged)", .{ relative, detail });
        return Session.mapLoadError(err, &diag);
    };

    // Keep the JSON so the NEXT Play starts here rather than at the scene.
    const world_json = try serialization.worldToJson(self.allocator, &fresh, &self.registry);
    errdefer self.allocator.free(world_json);
    const was_playing = self.play_state;
    if (was_playing == .stopped) {
        // Stopped: the snapshot becomes the world you are editing, and so
        // the state the next Play starts from and Stop comes back to.
        scene_file_ops.adoptWorld(self, fresh);
    } else {
        // Playing: swap the live world only. `self.snapshot` — the world as
        // it was when Play was pressed — is deliberately left alone, so
        // Stop still restores the edit-mode scene rather than the snapshot.
        script_ops.stopScripts(self);
        physics_ops.resetPhysics(self);
        audio_ops.stopAudio(self);
        self.world.deinit();
        self.world = fresh;
        self.elapsed = 0;
        resetHarness(self);
        crowd_ops.sync(self);
        cloth_ops.syncStopped(self);
    }
    if (self.play_start_override) |old| self.allocator.free(old);
    self.play_start_override = world_json;
    if (self.snapshot_source) |old| self.allocator.free(old);
    self.snapshot_source = self.allocator.dupe(u8, relative) catch null;
    self.play_state = was_playing;
    self.event_log.recordFmt(.scene_load, null, "", "{{\"snapshot\":{f}}}", .{std.json.fmt(relative, .{})});
    log.info("snapshot loaded: {s} ({d} entities); the next Play starts here", .{ relative, self.world.entityCount() });
}

// ─── Replays, and the two lists of what is on disk ───────────────────

/// Where recordings live inside a project (the editor's Record button and
/// `zigame run --record` both write here by convention).
pub const replay_dir = "replays";

/// `replay`: re-run a recording and report whether it still reproduces.
///
/// **It runs in a second `Session`.** The live world — the one a person is
/// looking at and an agent has been editing — is not touched at all: not
/// the frame counter, not the play state, not one component. That is the
/// whole point of "reproduce before you fix": finding out what the bug
/// does must not cost you the state you were in.
///
/// The second session inherits this one's event sink, so `zigame run
/// --replay` still fills `.zigame/events.jsonl` with what the REPLAY did.
///
/// A recording another zigame made is that version's to play, when it is on
/// this machine (`replay_engine.zig`). The editor hands such a one to a thread
/// of its own (`replay_background.zig`).
pub fn opReplay(ctx: *anyopaque, allocator: Allocator, request: api.ReplayRequest) api.Error!api.ReplayResult {
    const self = from(ctx);
    if (request.path.len == 0) return fail("replay", "no file named", error.InvalidField);
    // A replay path resolves against the PROJECT, exactly like a scene
    // path: `bug.replay` is `<project>/bug.replay` wherever it was run from.
    // Outside it only for the command line.
    const path = if (request.allow_outside_project and std.fs.path.isAbsolute(request.path))
        try self.allocator.dupe(u8, request.path)
    else
        try self.resolveInside(request.path);
    defer self.allocator.free(path);

    const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(harness.replay.max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return fail("replay: no such recording", request.path, error.NotFound),
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("replay: read", @errorName(err), error.IoFailed),
    };
    defer self.allocator.free(text);

    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const place: replay_engine.Place = try .of(self, arena);
    var choice = try replay_engine.choose(&place, arena, try harness.replay.madeBy(arena, text), request.this_engine);
    if (choice.engine) |engine| switch (try replay_engine.playThere(&place, arena, engine, path, request)) {
        .there => |there| return replay_engine.answer(self, allocator, request.path, there),
        .not => |why| choice.away = why,
    };
    return replayHere(self, allocator, request, text, choice);
}

/// **This version plays the recording in `text`**, in line, and the answer
/// says so when `choice` is another one's. `request` names it.
pub fn replayHere(self: *Session, allocator: Allocator, request: api.ReplayRequest, text: []const u8, choice: replay_engine.Choice) api.Error!api.ReplayResult {
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recording = harness.replay.parse(self.allocator, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A newer zigame wrote it, in a way this one does not read.
        error.UnsupportedVersion => {
            if (choice.away.len > 0) log.warn("replay: recorded on zigame {s}, which does not play it: {s}", .{ choice.made_by, choice.away });
            return newer_file.refused(self.allocator, "replay", .replay, request.path, text);
        },
        else => return fail("replay: not a replay this engine reads", @errorName(err), error.InvalidJson),
    };
    defer recording.deinit();

    // The host's allocator, not this session's: the runner keeps its own
    // allocation counter, and a replay must not show up in the numbers of
    // the session that asked for it.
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
        else => return fail("replay: second session", @errorName(err), error.IoFailed),
    };
    defer runner.deinit();
    // What the replay does belongs in whatever trace this host is writing.
    runner.event_log.sink = self.event_log.sink;
    // The progress the recording started from, never the player's file
    // as it is now — the run being replayed may have changed it.
    _ = gameflow_ops.beginScratch(runner);
    // It finds the project's saved games, and what it saves is nobody's save.
    const saves = try save_ops.scratchCopy(self, arena);
    defer if (saves) |folder| files_mod.removeTree(self.io, folder);
    runner.save_folder = saves;

    if (recording.header.scene.len != 0) {
        try runner.ops().loadScene(recording.header.scene);
    } else {
        runner.loadDefaultScene() catch |err| return fail("replay: the recording names no scene and the default one did not load", @errorName(err), error.NotFound);
    }
    try runner.ops().setPlayState(.playing);

    runner.ui_width = recording.header.viewport[0];
    runner.ui_height = recording.header.viewport[1];
    for (recording.header.screens) |name| if (name.len != 0) try runner.showScreenNamed(name, false);
    player_ops.playAsRecorded(runner, &recording.header);

    var digests: std.ArrayList(u64) = .empty;
    errdefer digests.deinit(allocator);
    var result = api.ReplayResult{
        .frames = 0,
        .diverged_frame = null,
        .diverged_digest = null,
        .expected_digest = null,
        .final_digest = 0,
        .digests = &.{},
        .project_changed = false,
        .skipped_inputs = 0,
    };
    const expected_hash = harness.replay.hashProject(self.io, self.project.root, recording.header.scene);
    result.project_changed = recording.header.project_hash != 0 and recording.header.project_hash != expected_hash;
    if (result.project_changed) {
        log.warn("replay: {s} was recorded against different project bytes; it may not reproduce", .{request.path});
    }

    const last_frame = request.until orelse recording.lastFrame();
    var frame: u64 = 0;
    var had_digests = false;
    while (frame <= last_frame) : (frame += 1) {
        // One digest per frame: an injection changes nothing until the
        // frame is stepped, so the checkpoint and the reported number are
        // the same value by construction.
        const digest = runner.stateDigest();
        // A single frame can contain every key and axis plus a digest.
        // Iterate all rows so input is never silently truncated at sixteen.
        for (recording.entries.items) |row| {
            if (row.frame != frame) continue;
            if (row.viewport) |size| {
                runner.ui_width = size[0];
                runner.ui_height = size[1];
            }
            if (row.has_input) {
                runner.submitInjection(row.request()) catch |err| {
                    result.skipped_inputs += 1;
                    log.warn("replay: frame {d}: \"{s}\" could not be injected ({s})", .{ frame, row.name(), @errorName(err) });
                };
            }
            if (row.digest) |expected| {
                had_digests = true;
                if (digest != expected and result.diverged_frame == null) {
                    result.diverged_frame = frame;
                    result.diverged_digest = digest;
                    result.expected_digest = expected;
                    log.warn("replay: frame {d}: digest {x:0>16}, the recording says {x:0>16}", .{ frame, digest, expected });
                }
            }
        }
        if (request.digests) try digests.append(allocator, digest);
        try runner.ops().step(1);
    }
    result.frames = frame;
    result.final_digest = runner.stateDigest();
    try replay_engine.tell(allocator, choice, self.engine_versions_host.ours, had_digests, &result);
    errdefer freeReplayResult(allocator, result);
    result.digests = try digests.toOwnedSlice(allocator);
    log.info("replayed {d} frames of {s}; final digest {x:0>16}{s}", .{
        result.frames,
        request.path,
        result.final_digest,
        if (result.reproduced()) "" else " (DIVERGED)",
    });
    return result;
}

/// The `listSnapshots` op: `Session.ops()` calls it through the vtable.
pub fn opListSnapshots(ctx: *anyopaque, allocator: Allocator) api.Error![]api.SnapshotSummary {
    const self = from(ctx);
    var list: std.ArrayList(api.SnapshotSummary) = .empty;
    errdefer {
        for (list.items) |summary| freeSummaryStrings(allocator, summary);
        list.deinit(allocator);
    }
    var names = try self.listFiles(allocator, snapshot_dir, ".json");
    defer Session.freeNames(allocator, &names);

    for (names.items) |file_name| {
        const relative = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ snapshot_dir, file_name });
        defer self.allocator.free(relative);
        const absolute = try self.resolveInside(relative);
        defer self.allocator.free(absolute);

        var summary = api.SnapshotSummary{
            .name = try allocator.dupe(u8, std.fs.path.stem(file_name)),
            .scene = "",
            .frame = 0,
            .digest = 0,
            .written_at = self.fileSeconds(absolute),
            .reason = "",
        };
        errdefer freeSummaryStrings(allocator, summary);

        if (std.Io.Dir.cwd().readFileAlloc(self.io, absolute, self.allocator, .limited(serialization.max_scene_bytes))) |text| {
            defer self.allocator.free(text);
            if (readSnapshotHeader(allocator, text)) |header| {
                summary.scene = header.scene;
                summary.frame = header.frame;
                summary.digest = header.digest;
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                summary.reason = try newer_file.reason(allocator, .snapshot, text, describeHeaderError(err));
            }
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            summary.reason = try allocator.dupe(u8, @errorName(err));
        }
        try list.append(allocator, summary);
    }
    const items = try list.toOwnedSlice(allocator);
    std.mem.sort(api.SnapshotSummary, items, {}, snapshotBeforeByName);
    return items;
}

/// `list_replays`: what is in `replays/`, from the headers alone. The rows
/// are never parsed as JSON — the length comes from a scan — so one damaged
/// row cannot hide a recording from the list.
pub fn opListReplays(ctx: *anyopaque, allocator: Allocator) api.Error![]api.ReplaySummary {
    const self = from(ctx);
    var list: std.ArrayList(api.ReplaySummary) = .empty;
    errdefer {
        for (list.items) |summary| freeSummaryStrings(allocator, summary);
        list.deinit(allocator);
    }
    var names = try self.listFiles(allocator, replay_dir, ".replay");
    defer Session.freeNames(allocator, &names);

    for (names.items) |file_name| {
        const relative = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ replay_dir, file_name });
        defer self.allocator.free(relative);
        const absolute = try self.resolveInside(relative);
        defer self.allocator.free(absolute);

        var summary = api.ReplaySummary{
            .name = try allocator.dupe(u8, std.fs.path.stem(file_name)),
            .frames = 0,
            .scene = "",
            .seed = 0,
            .written_at = self.fileSeconds(absolute),
            .reason = "",
        };
        errdefer freeSummaryStrings(allocator, summary);

        if (std.Io.Dir.cwd().readFileAlloc(self.io, absolute, self.allocator, .limited(harness.replay.max_bytes))) |text| {
            defer self.allocator.free(text);
            if (harness.replay.parseHeader(self.allocator, text)) |parsed| {
                var header = parsed;
                defer header.deinit();
                summary.scene = try allocator.dupe(u8, header.header.scene);
                summary.seed = header.header.seed;
                summary.frames = harness.replay.scanLastFrame(text) + 1;
                const made_by = header.header.engine;
                if (engine_release.validVersion(made_by) and !std.mem.eql(u8, made_by, self.engine_versions_host.ours)) summary.recorded_on = try allocator.dupe(u8, made_by);
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                summary.reason = try newer_file.reason(allocator, .replay, text, @errorName(err));
            }
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            summary.reason = try allocator.dupe(u8, @errorName(err));
        }
        try list.append(allocator, summary);
    }
    const items = try list.toOwnedSlice(allocator);
    std.mem.sort(api.ReplaySummary, items, {}, replayBeforeByName);
    return items;
}

/// `get_timings`: the accumulator as it stands, measuring nothing. The
/// editor's perf line and this op read the same `Session.timings`, which is
/// why the strip and the agent can never disagree about a frame time.
pub fn opGetTimings(ctx: *anyopaque, allocator: Allocator) api.Error!api.BenchResult {
    const self = from(ctx);
    const systems = try allocator.alloc(api.BenchSystem, bench_mod.SystemTimings.systemCount());
    errdefer allocator.free(systems);
    inline for (@typeInfo(bench_mod.System).@"enum".field_names, 0..) |field_name, index| {
        systems[index] = .{
            .name = field_name,
            .ms_per_frame = self.timings.msPerFrame(@field(bench_mod.System, field_name)),
        };
    }
    return .{
        .frames = @intCast(@min(self.timings.frames, std.math.maxInt(u32))),
        .ms_per_frame = self.timings.frameMs(),
        .worst_frame_ms = self.timings.worstFrameMs(),
        .systems = systems,
        .entities = self.timings.entities,
        .draw_calls = self.timings.draw_calls,
        .allocations_per_frame = self.timings.allocationsPerFrame(),
        .script_blocks_per_frame = self.timings.scriptBlocksPerFrame(),
        .baseline_ms_per_frame = null,
        .regressed = false,
        .regression_ratio = 0,
        .regressed_system = "",
    };
}

/// The three owned strings of either summary, in one place so the error
/// paths and the free helpers cannot drift apart.
fn freeSummaryStrings(allocator: Allocator, summary: anytype) void {
    allocator.free(summary.name);
    allocator.free(summary.scene);
    allocator.free(summary.reason);
    if (@TypeOf(summary) == api.ReplaySummary) allocator.free(summary.recorded_on);
}

/// Byte order, for sorting names (`std.mem.sort`'s less-than).
pub fn beforeByBytes(_: void, left: []u8, right: []u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn snapshotBeforeByName(_: void, left: api.SnapshotSummary, right: api.SnapshotSummary) bool {
    return std.mem.lessThan(u8, left.name, right.name);
}

fn replayBeforeByName(_: void, left: api.ReplaySummary, right: api.ReplaySummary) bool {
    return std.mem.lessThan(u8, left.name, right.name);
}

const HeaderError = error{ NotASnapshot, UnsupportedVersion, Malformed, OutOfMemory };

/// A snapshot's header, with `scene` owned by the caller's allocator.
const SnapshotHeader = struct { scene: []const u8, frame: u64, digest: u64 };

fn describeHeaderError(err: HeaderError) []const u8 {
    return switch (err) {
        error.NotASnapshot => "not a snapshot (no \"zigame_snapshot\" key)",
        error.UnsupportedVersion => "written by a newer engine",
        error.Malformed => "the file is not valid JSON",
        error.OutOfMemory => "out of memory",
    };
}

/// Read a snapshot's header **without parsing its world**. The world is
/// the whole file — a list of twenty snapshots would otherwise build twenty
/// entity trees to show four numbers — so the scanner skips over it.
fn readSnapshotHeader(allocator: Allocator, text: []const u8) HeaderError!SnapshotHeader {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scanner = std.json.Scanner.initCompleteInput(arena, text);
    defer scanner.deinit();
    switch (scanner.next() catch return error.Malformed) {
        .object_begin => {},
        else => return error.NotASnapshot,
    }
    // Every member but the world, as one file of today's (`formats.today`).
    var members: std.json.ObjectMap = .empty;
    const options: std.json.ParseOptions = .{ .allocate = .alloc_if_needed, .max_value_len = text.len };
    while (true) {
        const key = switch (scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return orMalformed(err)) {
            .object_end => break,
            .string, .allocated_string => |value| value,
            else => return error.Malformed,
        };
        if (std.mem.eql(u8, key, "world")) {
            scanner.skipValue() catch return error.Malformed;
            continue;
        }
        try members.put(arena, key, std.json.Value.jsonParse(arena, &scanner, options) catch |err| return orMalformed(err));
    }
    const document = formats.today(arena, .snapshot, .{ .object = members }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoNumber => error.NotASnapshot,
        error.NewerFile => error.UnsupportedVersion,
    };
    var header = SnapshotHeader{ .scene = "", .frame = 0, .digest = 0 };
    if (document.object.get("frame")) |value| {
        if (value != .integer) return error.Malformed;
        header.frame = @intCast(@max(0, value.integer));
    }
    if (document.object.get("digest")) |value| {
        if (value != .string) return error.Malformed;
        header.digest = std.fmt.parseInt(u64, value.string, 16) catch 0;
    }
    const scene = document.object.get("scene") orelse std.json.Value{ .string = "" };
    if (scene != .string) return error.Malformed;
    header.scene = try allocator.dupe(u8, scene.string);
    return header;
}

fn orMalformed(err: anyerror) HeaderError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.Malformed;
}
