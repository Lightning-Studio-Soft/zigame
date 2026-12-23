//! **Direct manipulation**: the `transform` op (move,
//! rotate, scale a set of entities), the session's selection (`select`,
//! `get_selection`) and which debug-draw layers the preview draws.
//! `Session` wires them into its vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const entity_filter = @import("../scene/entity_filter.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const zm = @import("zmath");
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

// ─── Transform and selection ─────────────────────────────────────────
//
// A gizmo drag, a nudge key, "move the crate two metres left" and "make
// THIS one red" are the same two capabilities seen from three doors, so
// both are ops. Neither checkpoints: a drag is dozens of calls and one
// piece of work, and the caller says when it is finished.

/// Degrees about X, Y and Z as the quaternion the `Transform` stores.
fn quatFromDegrees(angles: [3]f32) math.Quat {
    return zm.quatFromRollPitchYaw(
        math.toRadians(angles[0]),
        math.toRadians(angles[1]),
        math.toRadians(angles[2]),
    );
}

fn vecOf(values: [3]f32) math.Vec {
    return .{ values[0], values[1], values[2], 0 };
}

/// Whether `path` is `root` or inside it (no allocation). A `..` part is
/// refused here: `<root>/../x.json` starts with the root's bytes and is
/// not in it — the one caller never refused it, and the bench tool wrote
/// a trace beside the project (`chrome_trace_ops_tests.zig`).
pub fn underRoot(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len != root.len and path[root.len] != '/' and path[root.len] != '\\') return false;
    var parts = std.mem.tokenizeAny(u8, path[root.len..], "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Whether nothing is at `path`, or a Chrome trace is (its first bytes are
/// the `{"traceEvents":[` `chrome_trace.zig` writes).
pub fn isTraceOrMissing(io: std.Io, path: []const u8) bool {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return err == error.FileNotFound;
    defer file.close(io);
    var head: [32]u8 = undefined;
    var reader_buffer: [64]u8 = undefined;
    var reader = file.reader(io, &reader_buffer);
    const length = reader.interface.readSliceShort(&head) catch return false;
    return std.mem.startsWith(u8, std.mem.trimStart(u8, head[0..length], " \t\r\n"), "{\"traceEvents\"");
}

/// Whether every lane of position, rotation and scale is a finite number.
fn transformIsFinite(transform: components.Transform) bool {
    inline for (0..4) |lane| {
        if (!std.math.isFinite(transform.position[lane])) return false;
        if (!std.math.isFinite(transform.rotation[lane])) return false;
        if (!std.math.isFinite(transform.scale[lane])) return false;
    }
    return true;
}

/// Apply one request to one transform, in whatever frame the caller has
/// already put it in. Pure, so the world/local split above stays readable.
fn applyTransform(current: components.Transform, request: api.TransformRequest) components.Transform {
    var next = current;
    if (request.position) |position| {
        const value = vecOf(position);
        next.position = switch (request.mode) {
            .delta => next.position + value,
            .absolute => value,
        };
    }
    if (request.rotation) |rotation| {
        const value = quatFromDegrees(rotation);
        next.rotation = switch (request.mode) {
            // zmath's `qmul(a, b)` is "a then b": the delta happens after
            // the entity's own rotation, which is what turning a world-space
            // gizmo handle means.
            .delta => math.qmul(next.rotation, value),
            .absolute => value,
        };
    }
    if (request.scale) |scale| {
        const value = vecOf(scale);
        next.scale = switch (request.mode) {
            // A scale delta MULTIPLIES: "twice as big" is [2,2,2], and the
            // identity delta is [1,1,1] rather than [0,0,0].
            .delta => next.scale * value,
            .absolute => value,
        };
    }
    return next;
}

/// The `transform` op: `Session.ops()` calls it through the vtable.
pub fn opTransform(ctx: *anyopaque, request: api.TransformRequest) api.Error!void {
    const self = from(ctx);
    if (request.position == null and request.rotation == null and request.scale == null) {
        return fail("transform", "nothing to change: give a position, a rotation or a scale", error.InvalidField);
    }
    if (request.entities.len == 0) return fail("transform", "no entities", error.InvalidField);
    // Not a number is refused, not stored: the scene writer would save an
    // infinity as 0.
    for ([_]?[3]f32{ request.position, request.rotation, request.scale }) |maybe| {
        const lanes = maybe orelse continue;
        for (lanes) |lane| {
            if (!std.math.isFinite(lane)) return fail("transform", "every number must be finite", error.InvalidField);
        }
    }
    for (request.entities) |entity| {
        if (!self.world.isAlive(entity)) return error.NotFound;
    }
    for (request.entities) |entity| {
        const local = switch (request.space) {
            .local => applyTransform(hierarchy.localTransform(&self.world, entity), request),
            .world => world: {
                // Do it where the person sees it, then put the entity back
                // under its parent so it lands there — the same round trip
                // `hierarchy.reparentPlan` makes, and the reason a world
                // nudge is correct inside a rotated parent.
                const wanted = applyTransform(hierarchy.worldTransform(&self.world, entity), request);
                const parent = hierarchy.parentMatrix(&self.world, self.world.getParent(entity));
                break :world hierarchy.decompose(math.mul(wanted.toMat4(), zm.inverse(parent)));
            },
        };
        // A degenerate result (a zero scale's rotation) is never stored.
        if (!transformIsFinite(local)) return fail("transform", "the result would not be a finite number", error.InvalidField);
        self.world.setComponent(entity, components.Transform, local) catch return error.OutOfMemory;
    }
    log.info("transformed {d} entities ({s}, {s} space)", .{
        request.entities.len,
        @tagName(request.mode),
        @tagName(request.space),
    });
}

/// What the person has selected. The editor mirrors this into its own
/// `context.Selection` and the agent reads it through `get_selection`, so
/// "make THIS one red" resolves to an entity without a second question.
pub const max_selection: usize = 512;

/// The `select` op: `Session.ops()` calls it through the vtable.
pub fn opSelect(ctx: *anyopaque, request: api.SelectRequest) api.Error!void {
    const self = from(ctx);
    // `filter`: every entity the scene tree's filter matches, in id order
    // — "select every enemy" as one call (`scene/entity_filter.zig`).
    if (request.filter) |text| {
        if (request.entities.len > 0) return fail("select", "give entities or a filter, not both", error.InvalidField);
        const filter = entity_filter.Filter.parse(text);
        if (filter.isAll()) return fail("select", "a filter needs something to match: @tag, %layer, :Component, #id or a name", error.InvalidField);
        var found: std.ArrayList(Entity) = .empty;
        defer found.deinit(self.allocator);
        try entity_filter.collect(self.allocator, &self.world, self.registry.allMetas(), filter, &found);
        return opSelect(ctx, .{ .entities = found.items, .primary = request.primary });
    }
    if (request.entities.len > max_selection) {
        return fail("select", "too many entities in one selection", error.InvalidField);
    }
    for (request.entities) |entity| {
        if (!self.world.isAlive(entity)) return error.NotFound;
    }
    if (request.primary) |primary| {
        var found = false;
        for (request.entities) |entity| {
            if (entity == primary) found = true;
        }
        if (!found) return fail("select", "the primary entity is not in the selection", error.InvalidField);
    }
    self.selection.clearRetainingCapacity();
    self.selection.appendSlice(self.allocator, request.entities) catch return error.OutOfMemory;
    self.selection_primary = request.primary orelse
        (if (request.entities.len > 0) request.entities[0] else null);
    self.selection_revision +%= 1;
}

/// The `getSelection` op: `Session.ops()` calls it through the vtable.
pub fn opGetSelection(ctx: *anyopaque, allocator: Allocator) api.Error!api.SelectionResult {
    const self = from(ctx);
    pruneSelection(self);
    var entities: std.ArrayList(Entity) = .empty;
    errdefer entities.deinit(allocator);
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    for (self.selection.items) |entity| {
        try entities.append(allocator, entity);
        try names.append(allocator, try allocator.dupe(u8, self.world.getName(entity) orelse ""));
    }
    return .{
        .primary = self.selection_primary,
        .entities = try entities.toOwnedSlice(allocator),
        .names = try names.toOwnedSlice(allocator),
    };
}

/// The `getDebugDraw` op: `Session.ops()` calls it through the vtable.
pub fn opGetDebugDraw(ctx: *anyopaque) api.Error!api.DebugDraw {
    return from(ctx).debug_draw;
}

/// `only` replaces the set, then `show` turns layers on and `hide` off —
/// so the agent turning colliders on leaves the person's contacts alone.
pub fn opSetDebugDraw(ctx: *anyopaque, request: api.DebugDrawRequest) api.Error!api.DebugDraw {
    const self = from(ctx);
    const start = request.only orelse self.debug_draw;
    self.debug_draw = start.with(request.show).without(request.hide);
    var buffer: [@import("../debug_draw/toggles.zig").max_list_len]u8 = undefined;
    log.info("debug draw: {s}", .{self.debug_draw.format(&buffer)});
    return self.debug_draw;
}

/// The `debugView` op: `Session.ops()` calls it through the vtable.
pub fn opDebugView(ctx: *anyopaque, change: ?api.DebugView) api.Error!api.DebugView {
    const self = from(ctx);
    if (change) |view| {
        self.debug_view = view;
        log.info("debug view: {s}", .{@tagName(view)});
    }
    return self.debug_view;
}

/// Drop entities that have been destroyed since they were selected. A
/// selection is a person's pointer, not a reference: it goes stale, and a
/// stale id must not turn a read into an error.
fn pruneSelection(self: *Session) void {
    var kept: usize = 0;
    for (self.selection.items) |entity| {
        if (!self.world.isAlive(entity)) continue;
        self.selection.items[kept] = entity;
        kept += 1;
    }
    self.selection.shrinkRetainingCapacity(kept);
    if (self.selection_primary) |primary| {
        if (!self.world.isAlive(primary)) {
            self.selection_primary = if (kept > 0) self.selection.items[0] else null;
        }
    }
}

/// Free a `get_selection` result.
pub fn freeSelection(allocator: Allocator, result: api.SelectionResult) void {
    for (result.names) |name| allocator.free(name);
    allocator.free(result.names);
    allocator.free(result.entities);
}
