//! **The `animation_graph` op** (docs/EDITOR.md → "The state graph"): an
//! animation state machine drawn as the editor's graph sheet draws it, into a
//! PNG an agent can look at — a character's machine lit where it is (its
//! state, a cross-fade along its arrow, its parameters and its last events),
//! or a machine file as it starts. The drawing is the host's (`Painter`: the
//! editor's and the command line's draw through dvui on a GPU), so the
//! picture is the sheet's; this file checks the request, names the file and
//! writes it.
//!
//! Also the **last events the machines told** (`EventLog`): runtime state
//! for the sheet and the picture, never in the world, a save or a digest.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const asset_path = @import("../assets/asset_path.zig");
const states_machine = @import("../animation/states_machine.zig");
const png = @import("../image/png.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Entity = api.Entity;
const AnimationStates = components.AnimationStates;

/// What a graph is of.
pub const Subject = union(enum) {
    /// A character with an `AnimationStates`: its machine, live.
    entity: Entity,
    /// A project-relative machine file, drawn as it starts.
    file: []const u8,
};

/// What a painter drew: RGBA8 rows, top to bottom, and the layout's numbers.
/// `pixels` and `where` are allocated with the allocator `paint` was given.
pub const Painted = struct {
    pixels: []u8,
    width: u32,
    height: u32,
    states: u32 = 0,
    transitions: u32 = 0,
    overlaps: u32 = 0,
    unshown: u32 = 0,
    where: []u8 = &.{},
};

/// **The graph's drawing backend.** The editor installs one over a GPU device
/// (`editor/state_graph_png.zig`), as `zigame animation graph` does; a test
/// may install a stand-in; with none the op answers `NotSupported`.
pub const Painter = struct {
    ctx: *anyopaque,
    paint: *const fn (ctx: *anyopaque, allocator: Allocator, session: *Session, subject: Subject, scale: f32) anyerror!Painted,
};

/// Biggest side of a picture: the GPU's texture limit.
pub const max_side: u32 = api.max_render_side;

/// `animation_graph`: draw, encode, write. The caller frees the result with
/// `freeAnimationGraph`.
pub fn draw(session: *Session, allocator: Allocator, request: api.AnimationGraphRequest) api.Error!api.AnimationGraphResult {
    if ((request.entity == null) == (request.file == null)) {
        return fail("animation_graph", "name either an entity or a machine file", error.InvalidField);
    }
    if (!(request.scale >= 0.5 and request.scale <= 4)) return fail("animation_graph", "scale is from 0.5 to 4", error.InvalidField);
    var name_buffer: [96]u8 = undefined;
    var machine_path: []const u8 = undefined;
    var stem: []const u8 = undefined;
    const subject: Subject = if (request.entity) |entity| blk: {
        if (!session.world.isAlive(entity)) {
            log.err("animation_graph: no entity {d}", .{entity});
            return error.NotFound;
        }
        const states = session.world.getComponent(entity, AnimationStates) orelse {
            log.err("animation_graph: entity {d} has no AnimationStates", .{entity});
            return error.InvalidComponent;
        };
        machine_path = states.getMachine();
        stem = fileStem(&name_buffer, session.world.getName(entity) orelse "", entity);
        break :blk .{ .entity = entity };
    } else blk: {
        const file = request.file.?;
        if (file.len == 0 or asset_path.escapesProject(file)) return fail("animation_graph: a machine file inside the project", file, error.InvalidField);
        if (session.animation_library.machine(file) == null) return fail("animation_graph: the machine file cannot be read (zigame check says why)", file, error.NotFound);
        machine_path = file;
        stem = fileStem(&name_buffer, machineStem(file), null);
        break :blk .{ .file = file };
    };
    const painter = session.graph_painter orelse return fail("animation_graph", "no renderer in this session", error.NotSupported);

    var default_buffer: [160]u8 = undefined;
    const out = request.out orelse std.fmt.bufPrint(&default_buffer, ".zigame/graphs/{s}.png", .{stem}) catch unreachable;
    const outside = request.allow_outside_project and std.fs.path.isAbsolute(out);
    if (!outside and !std.ascii.endsWithIgnoreCase(out, ".png")) return fail("animation_graph: the path must end in .png", out, error.InvalidField);
    const absolute = if (outside) try session.allocator.dupe(u8, out) else try session.resolveInside(out);
    defer session.allocator.free(absolute);

    const painted = painter.paint(painter.ctx, allocator, session, subject, request.scale) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("animation_graph: draw", @errorName(err), error.RenderFailed),
    };
    defer allocator.free(painted.pixels);
    errdefer allocator.free(painted.where);
    if (painted.width == 0 or painted.height == 0 or painted.width > max_side or painted.height > max_side) {
        return fail("animation_graph", "the graph is larger than a picture can be (8192 pixels a side)", error.RenderFailed);
    }
    const encoded = png.encodeRgba(allocator, painted.width, painted.height, painted.pixels) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("animation_graph: encode", @errorName(err), error.RenderFailed),
    };
    defer allocator.free(encoded);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(absolute)) |dir| {
        cwd.createDirPath(session.io, dir) catch |err| return fail("animation_graph: create directory", @errorName(err), error.IoFailed);
    }
    cwd.writeFile(session.io, .{ .sub_path = absolute, .data = encoded }) catch |err| return fail("animation_graph: write", @errorName(err), error.IoFailed);
    log.info("animation graph written: {s} ({d}x{d}, {d} states, {d} transitions)", .{ out, painted.width, painted.height, painted.states, painted.transitions });

    const path = try allocator.dupe(u8, out);
    errdefer allocator.free(path);
    const machine = try allocator.dupe(u8, machine_path);
    return .{
        .path = path,
        .machine = machine,
        .width = painted.width,
        .height = painted.height,
        .states = painted.states,
        .transitions = painted.transitions,
        .overlaps = painted.overlaps,
        .unshown = painted.unshown,
        .where = painted.where,
    };
}

/// Free what `draw` allocated.
pub fn freeAnimationGraph(allocator: Allocator, result: api.AnimationGraphResult) void {
    allocator.free(result.path);
    allocator.free(result.machine);
    allocator.free(result.where);
}

/// Vtable adapter for `Ops.animationGraph`.
pub fn opAnimationGraph(ctx: *anyopaque, allocator: Allocator, request: api.AnimationGraphRequest) api.Error!api.AnimationGraphResult {
    const self: *Session = @ptrCast(@alignCast(ctx));
    return draw(self, allocator, request);
}

/// `hero` for `assets/animations/hero.states.json`.
pub fn machineStem(path: []const u8) []const u8 {
    var base = std.fs.path.basename(path);
    for ([_][]const u8{ ".states.json", ".json" }) |suffix| {
        if (std.ascii.endsWithIgnoreCase(base, suffix)) {
            base = base[0 .. base.len - suffix.len];
            break;
        }
    }
    return base;
}

/// A name safe for a file: letters, digits, `-` and `_` kept, anything else
/// `-`; an entity with no name is `entity-<id>`.
fn fileStem(buffer: []u8, name: []const u8, entity: ?Entity) []const u8 {
    var length: usize = 0;
    for (name) |byte| {
        if (length == buffer.len) break;
        buffer[length] = if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_') byte else '-';
        length += 1;
    }
    if (length > 0) return buffer[0..length];
    if (entity) |id| return std.fmt.bufPrint(buffer, "entity-{d}", .{id}) catch "entity";
    return "machine";
}

fn fail(comptime what: []const u8, detail: []const u8, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// **The last events animation state machines told**, every character's, the
/// newest overwriting the oldest. What the graph lists under "Events"; the
/// world, a save and a digest never see it.
pub const EventLog = struct {
    pub const capacity: usize = 32;
    const name_capacity = components.animation_states_mod.name_capacity;
    const event_capacity = states_machine.event_capacity;

    pub const Note = struct {
        entity: Entity = 0,
        /// `Session.runs` when it was told: a Stop and a Play start afresh.
        run: u32 = 0,
        /// The character's `AnimationStates.steps` when it was told.
        step: u32 = 0,
        name: [event_capacity]u8 = @splat(0),
        name_len: u8 = 0,
        state: [name_capacity]u8 = @splat(0),
        state_len: u8 = 0,
        layer: [name_capacity]u8 = @splat(0),
        layer_len: u8 = 0,

        pub fn getName(self: *const Note) []const u8 {
            return self.name[0..self.name_len];
        }

        pub fn getState(self: *const Note) []const u8 {
            return self.state[0..self.state_len];
        }

        /// "" for the `Animator`.
        pub fn getLayer(self: *const Note) []const u8 {
            return self.layer[0..self.layer_len];
        }
    };

    notes: [capacity]Note = @splat(.{}),
    count: usize = 0,
    next: usize = 0,

    pub fn note(self: *EventLog, entity: Entity, run: u32, step: u32, name: []const u8, state: []const u8, layer: []const u8) void {
        var row: Note = .{ .entity = entity, .run = run, .step = step };
        row.name_len = copy(&row.name, name);
        row.state_len = copy(&row.state, state);
        row.layer_len = copy(&row.layer, layer);
        self.notes[self.next] = row;
        self.next = (self.next + 1) % capacity;
        self.count = @min(self.count + 1, capacity);
    }

    /// `entity`'s notes of run `run` told at or before `step`, newest first,
    /// at most `out.len` of them.
    pub fn recent(self: *const EventLog, entity: Entity, run: u32, step: u32, out: []Note) []Note {
        var found: usize = 0;
        var back: usize = 0;
        while (back < self.count and found < out.len) : (back += 1) {
            const index = (self.next + capacity - 1 - back) % capacity;
            const row = self.notes[index];
            if (row.entity != entity or row.run != run or row.step > step) continue;
            out[found] = row;
            found += 1;
        }
        return out[0..found];
    }

    pub fn clear(self: *EventLog) void {
        self.count = 0;
        self.next = 0;
    }

    fn copy(buffer: []u8, text: []const u8) u8 {
        const length = @min(text.len, buffer.len - 1);
        @memcpy(buffer[0..length], text[0..length]);
        return @intCast(length);
    }
};

test {
    _ = @import("animation_graph_ops_tests.zig");
}
