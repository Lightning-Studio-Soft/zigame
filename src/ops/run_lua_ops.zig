//! **The `run_lua` op** (docs/SCRIPTING.md → "The agent's Lua", the rule
//! as a person amended it on 2026-09-27): a chunk of Lua in the live
//! session's sandboxed state, with the scripts' own API
//! (`scripting/run_lua.zig`), answering what it returned and what it changed.
//! The agent's `run_lua` tool, `zigame lua <dir> "<chunk>"` and the chat's
//! `/lua` are this function.
//!
//! **What changed** is read the console's way (`world_changes`): the World
//! serialized before the chunk and compared after, component by component,
//! so the answer lists every entity touched and every change is the partial
//! update `set_component` would have made. Where that change goes depends on
//! the play state and on who asked:
//!
//! - **Stopped**, the world IS the scene: the change is simply made, and the
//!   next checkpoint — the agent's turn-end one, a `/lua` row's `edit:` one,
//!   or the command line's own — carries it, its message body naming the chunk
//!   (`Notes`), so "which commit did the Lua change" has an answer in `git log`.
//! - **Playing, the agent's door** (`agentOps`, the mailbox) follows D31: a
//!   component changed on an entity that was there at Play is changed in the
//!   scene Stop restores as well — what the agent was asked for is a change to
//!   the scene. An entity the chunk spawns or destroys, or one the game made
//!   after Play, stays the running game's, and the answer counts it.
//!   `running_only` keeps everything to the running game (a test's set-up).
//! - **Playing, the person's door** (`/lua` typed in the chat, `ops()`) is
//!   the console's rule: play-mode edits the Keep card offers back at Stop.
//!
//! A chunk that fails part-way keeps what it changed before the error (there
//! is no transaction, as there is none for a script); the answer lists it.
const std = @import("std");
const api = @import("api.zig");
const scripting = @import("../scripting/scripting.zig");
const world_changes = @import("world_changes.zig");
const eval_ops = @import("eval_ops.zig");
const serialization = @import("../scene/serialization.zig");
const World = @import("../ecs/world.zig").World;
const Session = @import("ops.zig").Session;

const Allocator = std.mem.Allocator;
const Entity = api.Entity;
const log = @import("../util/log.zig").scoped(.ops);

/// Who is asking — which decides where a change to a PLAYING world goes.
pub const Door = enum {
    /// A person's own command (`/lua`, `zigame lua`): the console's rule.
    person,
    /// The agent (every call through the mailbox): D31's rule.
    agent,
};

/// `run_lua` through `Session.ops()` (the person's door).
pub fn opRun(ctx: *anyopaque, allocator: Allocator, request: api.RunLuaRequest) api.Error!api.RunLuaResult {
    return run(sessionOf(ctx), allocator, request, .person);
}

/// `run_lua` through `Session.agentOps()` (the agent's door).
pub fn opAgentRun(ctx: *anyopaque, allocator: Allocator, request: api.RunLuaRequest) api.Error!api.RunLuaResult {
    return run(sessionOf(ctx), allocator, request, .agent);
}

fn sessionOf(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Run one chunk and keep what it changed. Owns nothing it returns: the
/// result's arena is allocated with `allocator` (`RunLuaResult.deinit`).
pub fn run(session: *Session, allocator: Allocator, request: api.RunLuaRequest, door: Door) api.Error!api.RunLuaResult {
    const scripts = session.scripts orelse {
        log.err("run_lua: the Lua runtime did not start", .{});
        return error.NotSupported;
    };
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }
    const scratch = arena.allocator();
    var result: api.RunLuaResult = .{ .arena = arena };

    var before = try world_changes.Snapshot.take(session.allocator, &session.world, &session.registry);
    defer before.deinit();
    switch (try scripting.run_lua.run(scripts, request.source, scratch)) {
        .ok => |json| result.value_json = json,
        .failed => |text| result.err = text,
    }
    var changes = try before.diff(session.allocator, &session.world, &session.registry);
    defer changes.deinit();
    result.changes = try describe(scratch, session, &before, changes.items);
    log.info("run_lua: {s}, {d} change(s)", .{ if (result.err.len > 0) "failed" else "answered", changes.items.len });
    if (changes.items.len == 0) return result;

    if (session.play_state != .stopped) {
        try keepPlaying(session, &result, request, changes.items, door);
        return result;
    }
    session.lua_notes.add(request.source, changes.items.len);
    const kind = request.checkpoint orelse return result;
    // A chunk that failed is not committed by its own door: what it did
    // before the error stays in the world, and the answer says what.
    if (result.err.len > 0) return result;
    var caption_buffer: [caption_max_len + 16]u8 = undefined;
    const quote = firstLine(request.source, caption_max_len);
    const caption = std.fmt.bufPrint(&caption_buffer, "Lua: {s}{s}", .{ quote.text, quote.ellipsis() }) catch "Lua";
    const done = session.ops().checkpoint(scratch, .{ .summary = caption, .kind = kind }) catch |err| {
        result.checkpoint_error = err;
        return result;
    };
    result.commit = done.commit;
    result.files_changed = done.files_changed;
    return result;
}

/// Longest part of a chunk a caption or a note line quotes.
pub const caption_max_len: usize = 72;

/// The playing world's changes, kept the way the door's rule says.
fn keepPlaying(session: *Session, result: *api.RunLuaResult, request: api.RunLuaRequest, changes: []const world_changes.Change, door: Door) api.Error!void {
    const total: u32 = @intCast(@min(changes.len, std.math.maxInt(u32)));
    if (request.running_only) {
        result.kept_as = .running_only;
        result.running_only = total;
        return;
    }
    switch (door) {
        .person => {
            result.kept_as = .keep_card;
            result.kept = eval_ops.keep(session, changes);
        },
        .agent => {
            result.kept_as = .scene;
            result.kept = try applyToScene(session, changes);
            if (result.kept > 0) session.lua_notes.add(request.source, result.kept);
        },
    }
    result.running_only = total - result.kept;
}

/// **D31 for a chunk**: every component change on an entity that was there
/// at Play made again in the play snapshot — the world Stop restores and a
/// save while playing writes (`Session.sceneWorld`). One parse and one write
/// of the snapshot for the whole chunk. Answers how many changes it holds.
fn applyToScene(session: *Session, changes: []const world_changes.Change) api.Error!u32 {
    const json = session.snapshot orelse return 0;
    var scene_world = World.init(session.allocator);
    defer scene_world.deinit();
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(session.allocator, &scene_world, &session.registry, json, &diag) catch |err| {
        log.err("run_lua: the scene Stop restores could not be read ({s}: {s})", .{ @errorName(err), diag.message() });
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
    };
    var kept: u32 = 0;
    for (changes) |change| {
        if (!sameEntity(&scene_world, &session.world, change.entity)) continue;
        switch (change.kind) {
            .set => {
                const meta = session.registry.getMetaByName(change.component) orelse continue;
                var parsed = std.json.parseFromSlice(std.json.Value, session.allocator, change.fields_json, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                defer parsed.deinit();
                const had = scene_world.hasComponentByMeta(change.entity, meta);
                const bytes = scene_world.ensureComponentByMeta(change.entity, meta) catch return error.OutOfMemory;
                var field_diag = serialization.Diag{};
                serialization.applyComponentJsonRegistryDiag(&session.registry, meta, bytes, parsed.value, &field_diag) catch |err| {
                    // The running game has it; the scene keeps what it had.
                    if (!had) scene_world.removeComponentByMeta(change.entity, meta);
                    log.warn("run_lua: {s} on {d} stays in the running game ({s}: {s})", .{ change.component, change.entity, @errorName(err), field_diag.message() });
                    continue;
                };
                kept += 1;
            },
            .remove => {
                const meta = session.registry.getMetaByName(change.component) orelse continue;
                if (scene_world.hasComponentByMeta(change.entity, meta)) scene_world.removeComponentByMeta(change.entity, meta);
                kept += 1;
            },
            // An entity made or unmade while playing is the running
            // game's (the snapshot's ids are the scene's).
            .spawned, .destroyed => {},
        }
    }
    if (kept == 0) return 0;
    const fresh = try serialization.worldToJson(session.allocator, &scene_world, &session.registry);
    session.allocator.free(json);
    session.snapshot = fresh;
    return kept;
}

/// Whether `entity` in the running world is the entity of that id in the
/// scene: alive in both and of the same name. ⚠ Ids are recycled — the game
/// may have destroyed a coin and spawned a bullet into its id since Play — and
/// an edit to the bullet must not land on the scene's coin.
fn sameEntity(scene: *const World, running: *const World, entity: Entity) bool {
    if (!scene.isAlive(entity) or !running.isAlive(entity)) return false;
    return std.mem.eql(u8, scene.getName(entity) orelse "", running.getName(entity) orelse "");
}

/// The changes with the names a person reads, in the result's arena.
fn describe(scratch: Allocator, session: *const Session, before: *const world_changes.Snapshot, changes: []const world_changes.Change) error{OutOfMemory}![]const api.LuaChange {
    const list = try scratch.alloc(api.LuaChange, changes.len);
    for (changes, list) |change, *out| {
        const name = switch (change.kind) {
            .destroyed => if (before.entries.get(change.entity)) |entry| entry.name else "",
            else => session.world.getName(change.entity) orelse "",
        };
        out.* = .{
            .entity = change.entity,
            .name = try scratch.dupe(u8, name),
            .kind = switch (change.kind) {
                .set => .set,
                .remove => .remove,
                .spawned => .spawned,
                .destroyed => .destroyed,
            },
            .component = try scratch.dupe(u8, change.component),
        };
    }
    return list;
}

/// The part of a chunk a caption or a note quotes.
pub const Quote = struct {
    text: []const u8,
    /// The line went on past `text`.
    cut: bool,

    /// "…" when the quote is not the whole chunk's first line, else "".
    pub fn ellipsis(self: Quote) []const u8 {
        return if (self.cut) "…" else "";
    }
};

/// The first line of a chunk that says anything, clipped to `limit` bytes on
/// a UTF-8 boundary.
pub fn firstLine(source: []const u8, limit: usize) Quote {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const text = std.mem.trimEnd(u8, clip(line, limit), " \t");
        return .{ .text = text, .cut = text.len < line.len };
    }
    return .{ .text = "", .cut = false };
}

fn clip(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// **What Lua changed in the scene since the last checkpoint**, for that
/// checkpoint's message body: one line per chunk (its first line and how
/// many changes), so the commit that holds a chunk's change names it. The
/// subject stays the turn's, or the row's — the history reads subjects only
/// (docs/HISTORY.md → "Subject prefixes"), and no note line can pass for a
/// trailer (each starts `run_lua:`). Fixed-size: a turn that runs forty
/// chunks gets eight lines and "… and 32 more".
pub const Notes = struct {
    /// Lines kept; the rest are counted.
    pub const max_lines = 8;
    /// Bytes one line holds.
    pub const line_len = 112;
    /// The largest body `body` writes.
    pub const body_capacity = max_lines * (line_len + 1) + 64;

    lines: [max_lines][line_len]u8 = undefined,
    lens: [max_lines]u8 = @splat(0),
    count: u8 = 0,
    /// Chunks past `max_lines`.
    more: u32 = 0,

    /// Note one chunk that changed the scene.
    pub fn add(self: *Notes, source: []const u8, changes: usize) void {
        if (self.count == max_lines) {
            self.more +|= 1;
            return;
        }
        const line = &self.lines[self.count];
        const quote = firstLine(source, caption_max_len);
        const text = std.fmt.bufPrint(line, "run_lua: {s}{s} ({d} change{s})", .{ quote.text, quote.ellipsis(), changes, if (changes == 1) "" else "s" }) catch line[0..];
        // A body line never carries a control character: the history's log
        // format splits commits on 0x1e and fields on 0x1f.
        for (text) |*byte| {
            if (byte.* < 0x20 or byte.* == 0x7f) byte.* = ' ';
        }
        self.lens[self.count] = @intCast(text.len);
        self.count += 1;
    }

    /// Nothing noted.
    pub fn isEmpty(self: *const Notes) bool {
        return self.count == 0;
    }

    /// The commit body, written into `buffer` ("" when nothing was noted).
    pub fn body(self: *const Notes, buffer: []u8) []const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        for (0..self.count) |index| {
            if (index > 0) writer.writeByte('\n') catch break;
            writer.writeAll(self.lines[index][0..self.lens[index]]) catch break;
        }
        if (self.more > 0) writer.print("\nrun_lua: … and {d} more", .{self.more}) catch {};
        return writer.buffered();
    }

    /// Forget every note (a checkpoint took them).
    pub fn clear(self: *Notes) void {
        self.count = 0;
        self.more = 0;
    }
};

test {
    _ = @import("run_lua_ops_tests.zig");
}
