//! **"What holds the memory?", asked of a game** (docs/TESTING.md → "What
//! holds the memory?"): everything a session and its renderer keep, each thing
//! by its file or its name, as the facts `harness/memory_report.zig` judges.
//!
//! Two answers:
//!
//! - **As it plays** (`frames` 0, no replay): what is kept now, beside what
//!   was kept the first time somebody asked and the last times (`Looks`).
//! - **A run** (`frames`, or a replay): the game played in a session nobody
//!   sees (`report_run.zig`) and looked at near its start, half way and at its
//!   end, with its garbage collected before each look. What took more at every
//!   look goes on growing.
//!
//! Nothing is counted on the way: a look is a walk over what is there, made
//! when somebody asks.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const replay_run = @import("replay_run.zig");
const report_run = @import("report_run.zig");
const perf_ops = @import("perf_ops.zig");
const height_terrain_ops = @import("height_terrain_ops.zig");
const held_shapes = @import("../physics/held_shapes.zig");
const held_clips = @import("../audio/held_clips.zig");
const heap_walk = @import("../scripting/heap_walk.zig");
const stemOf = @import("../harness/frame_report.zig").stemOf;
const harness = @import("../harness/harness.zig");

const log = @import("../util/log.zig").scoped(.ops);
const report = harness.memory_report;
const Allocator = std.mem.Allocator;
const Entity = api.Entity;
const Session = ops_mod.Session;
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;
const Replay = harness.replay.Replay;
const Run = report_run.Run;
const Held = report.Held;
const Moment = report.Moment;
const OutOfMemory = error{OutOfMemory};

/// A run's first look, once what the game starts with is there.
const settled_frames = 60;
/// A shorter run is looked at twice: it cannot tell what goes on growing from
/// what was loaded.
const shortest_watch = 240;
/// A run that finds out whether what grew stops is this many times as long.
const longer_times = 4;
/// How often a run looks how large its textures are in the picture, at most.
const most_sizes = 60;
/// One picture in so many frames, so that what is only seen on the way is on
/// the graphics card too; fewer in a long recording.
const frames_a_picture = 10;
const most_pictures = 1200;

fn fail(comptime what: []const u8, detail: []const u8, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// The `memoryReport` op: `Session.ops()` calls it through the vtable.
pub fn opMemoryReport(ctx: *anyopaque, allocator: Allocator, request: api.MemoryReportRequest) api.Error!api.MemoryReport {
    const self: *Session = @ptrCast(@alignCast(ctx));
    if (request.frames > api.max_bench_frames) return fail("perf", "at most 36000 frames", error.InvalidField);
    if (request.width > api.max_render_side or request.height > api.max_render_side) {
        return fail("perf", "the picture is at most 8192 pixels on a side (the GPU's texture limit)", error.InvalidField);
    }
    const holder = try api.newArena(allocator);
    errdefer api.freeArena(holder);
    const arena = holder.allocator();
    const found = if (request.frames != 0 or request.replay.len != 0)
        try run(self, arena, &request)
    else
        try live(self, arena, request.from_here);
    return .{ .arena = holder, .report = found };
}

// ─── As it plays ───────────────────────────────────────────────────────────

/// What was kept when somebody asked before, so that the next answer can say
/// what grew: the first time, and then ever further apart, so that they span
/// the time since.
pub const Looks = struct {
    kept: std.ArrayList(Look) = .empty,

    const most = 3;
    /// Closer than this, two looks tell nothing.
    const apart_seconds = 5;

    const Look = struct { arena: *std.heap.ArenaAllocator, moment: Moment };

    pub fn deinit(self: *Looks, gpa: Allocator) void {
        self.forget();
        self.kept.deinit(gpa);
    }

    pub fn forget(self: *Looks) void {
        for (self.kept.items) |*one| api.freeArena(one.arena);
        self.kept.clearRetainingCapacity();
    }

    /// `now` after the looks it can be compared with: those since the level
    /// was loaded, or Stop pressed.
    fn upTo(self: *Looks, arena: Allocator, now: Moment) OutOfMemory![]const Moment {
        if (self.kept.items.len != 0 and self.kept.items[0].moment.epoch != now.epoch) self.forget();
        const moments = try arena.alloc(Moment, self.kept.items.len + 1);
        var count: usize = 0;
        for (self.kept.items, 0..) |*one, index| {
            if (index != 0 and now.seconds - one.moment.seconds < apart_seconds) continue;
            moments[count] = one.moment;
            count += 1;
        }
        moments[count] = now;
        return moments[0 .. count + 1];
    }

    /// Keep `now` for the next answer, when it is far enough from the last.
    fn add(self: *Looks, gpa: Allocator, now: *const Moment) OutOfMemory!void {
        const kept = self.kept.items;
        if (kept.len != 0) {
            const since_first = now.seconds - kept[0].moment.seconds;
            const since_last = now.seconds - kept[kept.len - 1].moment.seconds;
            if (since_last < @max(apart_seconds, since_first / 3)) return;
        }
        const holder = try api.newArena(gpa);
        errdefer api.freeArena(holder);
        const arena = holder.allocator();
        const held = try arena.alloc(Held, now.held.len);
        // Its bytes by name are all that is compared.
        for (held, now.held) |*copy, *one| copy.* = .{ .kind = one.kind, .name = try arena.dupe(u8, one.name), .is_file = one.is_file, .room = one.room };
        try self.kept.ensureUnusedCapacity(gpa, 1);
        if (kept.len == most) api.freeArena(self.kept.orderedRemove(1).arena);
        self.kept.appendAssumeCapacity(.{ .arena = holder, .moment = .{ .seconds = now.seconds, .epoch = now.epoch, .held = held } });
    }
};

fn live(self: *Session, arena: Allocator, from_here: bool) api.Error!report.Report {
    const width = std.math.clamp(self.ui_width, 1, api.max_render_side);
    const height = std.math.clamp(self.ui_height, 1, api.max_render_side);
    const looks = &self.memory_looks;
    if (from_here) looks.forget();
    const now: Moment = .{
        .seconds = @as(f64, @floatFromInt(self.perfClock().now())) / std.time.ns_per_s,
        .epoch = self.epoch,
        .held = try look(arena, self, self.renderer, width, height, 0),
    };
    const found = try report.judge(arena, &.{
        .moments = try looks.upTo(arena, now),
        .budget_bytes = budgetOf(self),
        .counted_bytes = perf_ops.memoryUsage(self).total(),
        .no_card = !canDescribe(self.renderer),
        .longer = .look_again,
    });
    try looks.add(self.host_allocator, &now);
    return found;
}

/// **Who holds the memory of a game that is over its budget**, for the frame
/// report (`frame_report_ops.zig`): what this report would tell first, from
/// one look. `others_physics`: `look`'s.
pub fn whoHolds(arena: Allocator, session: *Session, renderer: ?ops_mod.Renderer, width: u32, height: u32, others_physics: u64) OutOfMemory![]const report.Finding {
    const moments = try arena.alloc(Moment, 1);
    moments[0] = .{ .seconds = 0, .epoch = session.epoch, .held = try look(arena, session, renderer, width, height, others_physics) };
    const found = try report.judge(arena, &.{
        .moments = moments,
        .budget_bytes = budgetOf(session),
        .counted_bytes = perf_ops.memoryUsage(session).total(),
        .no_card = !canDescribe(renderer),
    });
    return found.findings;
}

fn budgetOf(self: *const Session) ?u64 {
    const bytes = perf_ops.memoryBudgetOf(&self.project);
    return if (bytes == 0) null else bytes;
}

fn canDescribe(renderer: ?ops_mod.Renderer) bool {
    return if (renderer) |there| there.vtable.describeMemory != null else false;
}

// ─── A run ─────────────────────────────────────────────────────────────────

fn run(self: *Session, arena: Allocator, request: *const api.MemoryReportRequest) api.Error!report.Report {
    var recording: ?Replay = if (request.replay.len == 0) null else try replay_run.read("perf", self, request.replay, request.allow_outside_project);
    defer if (recording) |*recorded| recorded.deinit();
    const recorded: ?*const Replay = if (recording) |*found| found else null;
    const length = report_run.lengthOf(request.frames, recorded);

    // The physics engines count every world of this process as one.
    const others = held_shapes.heapBytes() orelse 0;
    var game = try Run.open(self, .of(request, recorded));
    defer game.deinit();
    const session = game.session;
    try game.begin();
    try game.warmUp();
    const settled = @min(settled_frames, length / 3);
    const stops = [_]u64{ settled, settled + (length - settled) / 2, length };
    const stride = @max(frames_a_picture, length / most_pictures);
    const sizes_every = stride * @max(1, length / stride / most_sizes);
    var tallest: Tallest = .{};
    var moments: std.ArrayList(Moment) = .empty;
    for (stops, 0..) |stop, index| {
        while (game.frame < stop) {
            _ = try game.step();
            if (game.frame % stride != 0) continue;
            _ = try game.draw();
            if (game.frame % sizes_every == 0) try tallest.look(arena, &game);
        }
        if (index == 1 and length < shortest_watch) continue;
        _ = try game.draw();
        if (session.scripts) |scripts| scripts.lua.gcCollect();
        const held = try look(arena, session, game.renderer, game.width, game.height, others);
        try tallest.note(arena, held);
        tallest.give(held);
        try moments.append(arena, .{
            .seconds = @as(f64, @floatFromInt(game.frame)) * Session.fixed_dt,
            .epoch = session.epoch,
            .held = held,
        });
    }
    return report.judge(arena, &.{
        .moments = moments.items,
        .of_run = true,
        .budget_bytes = budgetOf(self),
        .counted_bytes = perf_ops.memoryUsage(session).total(),
        .no_card = !canDescribe(game.renderer),
        .longer = if (recorded != null) .recording else if (length * longer_times > api.max_bench_frames) .none else .{ .run = @intCast(length * longer_times) },
    });
}

/// How tall each texture was at most in the pictures of a run, by its file: one
/// that a player walks up to is needed as large as that.
const Tallest = struct {
    px: std.StringHashMapUnmanaged(u32) = .empty,

    /// In the picture that was just drawn.
    fn look(self: *Tallest, arena: Allocator, game: *const Run) OutOfMemory!void {
        const drawing = game.renderer orelse return;
        var scratch: std.heap.ArenaAllocator = .init(game.session.host_allocator);
        defer scratch.deinit();
        const held = drawing.describeMemory(scratch.allocator(), game.session, game.width, game.height) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The look at the end says so.
            else => return,
        };
        try self.note(arena, held);
    }

    fn note(self: *Tallest, arena: Allocator, held: []const Held) OutOfMemory!void {
        for (held) |*one| {
            if (one.about != .texture) continue;
            const slot = try self.px.getOrPut(arena, one.name);
            if (!slot.found_existing) {
                slot.key_ptr.* = try arena.dupe(u8, one.name);
                slot.value_ptr.* = 0;
            }
            slot.value_ptr.* = @max(slot.value_ptr.*, one.about.texture.drawn_px);
        }
    }

    fn give(self: *const Tallest, held: []Held) void {
        for (held) |*one| if (one.about == .texture) {
            one.about.texture.drawn_px = self.px.get(one.name).?;
        };
    }
};

// ─── A look ────────────────────────────────────────────────────────────────

/// Everything `session` keeps now, and `renderer` for it. Everything in the
/// answer is `arena`'s. `others_physics`: what the physics engines held before
/// this session was opened.
fn look(arena: Allocator, session: *Session, renderer: ?ops_mod.Renderer, width: u32, height: u32, others_physics: u64) OutOfMemory![]Held {
    var list: std.ArrayList(Held) = .empty;
    if (renderer) |drawing| {
        const held = drawing.describeMemory(arena, session, width, height) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => none: {
                log.warn("perf: the graphics card's memory was not told: {s}", .{@errorName(err)});
                break :none &.{};
            },
        };
        try list.appendSlice(arena, held);
    }
    try addSounds(&list, arena, session);
    // Of what the session counts as its own, what a row of the list is behind.
    var told: u64 = try addScripts(&list, arena, session);
    told += try addPhysics(&list, arena, session, others_physics);
    told += try addEntities(&list, arena, session);
    try addOwn(&list, arena, .engine, "the engine's own lists and records", session.counting.live_bytes -| told);
    return list.items;
}

/// Something no file is behind and nothing can be done about.
fn addOwn(list: *std.ArrayList(Held), arena: Allocator, kind: report.Kind, name: []const u8, bytes: u64) OutOfMemory!void {
    if (bytes != 0) try list.append(arena, .{ .kind = kind, .name = name, .is_file = false, .room = .{ .beside = bytes } });
}

fn addSounds(list: *std.ArrayList(Held), arena: Allocator, session: *Session) OutOfMemory!void {
    const engine = session.audio orelse return;
    for (try held_clips.collect(arena, engine)) |*clip| try list.append(arena, .{
        .kind = .sounds,
        .name = clip.file,
        .room = .{ .beside = clip.bytes },
        .about = .{ .sound = .{ .seconds = clip.seconds, .who = try nameOf(arena, &session.world, clip.entity) } },
    });
}

/// By file, and what Lua holds beyond that.
fn addScripts(list: *std.ArrayList(Held), arena: Allocator, session: *Session) OutOfMemory!u64 {
    const scripts = session.scripts orelse return 0;
    const used: u64 = scripts.limiter.used;
    const found = try heap_walk.look(scripts, arena, session.host_allocator);
    // The walk works its bytes out, and Lua knows what they come to: where the
    // walk has more, each row is told its share of what there is.
    const over = found.bytes > used;
    const share = if (over) @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(found.bytes)) else 1;
    var told: u64 = 0;
    for (found.kept) |*kept| {
        const bytes = partOf(kept.bytes, share);
        told += bytes;
        try list.append(arena, .{
            .kind = .scripts,
            .name = kept.path,
            .room = .{ .beside = bytes },
            .count = @max(kept.copies, 1),
            .about = .{ .script = .{
                .entity = kept.entity,
                .who = if (kept.entity) |entity| try nameOf(arena, &session.world, entity) else "",
                .copies = kept.copies,
                .table = kept.table,
                .table_bytes = partOf(kept.table_bytes, share),
                .entries = kept.entries,
                .is_text = kept.is_text,
            } },
        });
    }
    const given = if (over) used -| told else found.engine_bytes;
    try addOwn(list, arena, .scripts, "what the engine gives every script", given);
    try addOwn(list, arena, .scripts, "the scripts' code, and what Lua has not collected yet", used -| told -| given);
    return used;
}

fn partOf(bytes: u64, share: f64) u64 {
    return if (share == 1) bytes else @trunc(@as(f64, @floatFromInt(bytes)) * share);
}

/// The models there are to bump into by file, the ground, and what the
/// engines underneath hold beyond them. Answers the part that is the
/// session's own: those engines count for themselves.
fn addPhysics(list: *std.ArrayList(Held), arena: Allocator, session: *Session, others: u64) OutOfMemory!u64 {
    const simulation = session.physics orelse return 0;
    var read: u64 = 0;
    var made: u64 = 0;
    for (try held_shapes.collect(arena, simulation)) |*shape| {
        read += shape.read_bytes;
        made += shape.made_bytes;
        try list.append(arena, .{
            .kind = .physics,
            .name = shape.file,
            // A built-in shape has no file.
            .is_file = std.mem.indexOfScalar(u8, shape.file, '.') != null,
            .room = .{ .beside = shape.read_bytes + shape.made_bytes },
            .about = .{ .shape = .{ .triangles = shape.triangles } },
        });
    }
    const ground = height_terrain_ops.groundBytes(session);
    try addOwn(list, arena, .physics, "the ground to stand on", ground);
    try addOwn(list, arena, .physics, "the ground agents find their way on", session.nav.sharedMemory());
    const bodies = "bodies, their simple shapes and their contacts";
    if (held_shapes.heapBytes()) |held| {
        // A match that can go back a few ticks has its bodies in memory of its own.
        try addOwn(list, arena, .physics, bodies, (held -| others -| made -| ground) + simulation.rewindBytes());
    } else try list.append(arena, .{ .kind = .physics, .name = bodies, .is_file = false, .room = .{}, .about = .not_counted });
    return read;
}

/// Entities by the part of their name that copies share, with their
/// components, and the room there is for more.
fn addEntities(list: *std.ArrayList(Held), arena: Allocator, session: *Session) OutOfMemory!u64 {
    const world = &session.world;
    const all = world.storageBytes();
    var room: std.heap.ArenaAllocator = .init(session.host_allocator);
    defer room.deinit();
    const scratch = room.allocator();
    var rows: std.StringArrayHashMapUnmanaged(Held) = .empty;
    var row_of: std.AutoHashMapUnmanaged(Entity, u32) = .empty;
    try row_of.ensureTotalCapacity(scratch, @intCast(world.entityCount()));
    var entities = world.entityIterator();
    while (entities.next()) |entity| {
        const named = world.getName(entity);
        const stem = if (named) |name| stemOf(name) else "entities without a name";
        const slot = try rows.getOrPut(scratch, stem);
        if (!slot.found_existing) {
            const name = try arena.dupe(u8, stem);
            slot.key_ptr.* = name;
            slot.value_ptr.* = .{ .kind = .entities, .name = name, .is_file = false, .room = .{}, .count = 0, .about = .{ .entities = .{ .entity = entity } } };
        }
        slot.value_ptr.count += 1;
        slot.value_ptr.room.beside += @sizeOf(world_mod.Name);
        row_of.putAssumeCapacity(entity, @intCast(slot.index));
    }
    const held = rows.values();
    for (world.allStores()) |store| {
        const each = store.elem_size + 2 * @sizeOf(Entity);
        for (store.entities()) |entity| if (row_of.get(entity)) |row| {
            held[row].room.beside += each;
        };
    }
    var told: u64 = 0;
    for (held) |*row| told += row.room.beside;
    try list.appendSlice(arena, held);
    try addOwn(list, arena, .entities, "room for more entities", all -| told);
    return @max(all, told);
}

fn nameOf(arena: Allocator, world: *const World, entity: Entity) OutOfMemory![]const u8 {
    if (world.getName(entity)) |name| return arena.dupe(u8, name);
    return std.fmt.allocPrint(arena, "entity {d}", .{entity});
}

test {
    _ = @import("memory_report_ops_tests.zig");
}
