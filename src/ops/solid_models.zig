//! **The models and the places that stop a body** (docs/PHYSICS.md → "What grows, solid"): each file read once, on
//! threads beside the game, for the groves of `solid_growth_ops.zig`.
//!
//! - **A few triangles of the model** (`physics/scatter_shape.zig`), there once for all its copies.
//! - **No step goes without.** While playing, whoever asks for a file that isn't there yet waits for it: what a body
//!   meets must not follow from how fast a disk is. A window doesn't begin to play before it is there
//!   (`isComing`), and while stopped the picture never waits.
//! - A file that changed on disk is another one, with a number of its own.
const std = @import("std");
const components = @import("../components/mod.zig");
const physics = @import("../physics/physics.zig");
const scatter_shape = @import("../physics/scatter_shape.zig");
const mesh_index = @import("../nav/mesh_index.zig");
const places = @import("../assets/places.zig");
const asset_path = @import("../assets/asset_path.zig");
const decode = @import("../assets/decode.zig");
const loader_mod = @import("../assets/loader.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.physics);
const Session = @import("ops.zig").Session;

const growth = physics.growth;
const Allocator = std.mem.Allocator;

/// A model as a body meets it, and as somebody walks on it.
pub const Model = struct {
    shape: growth.Model,
    index: mesh_index.MeshIndex,
};

comptime {
    // Every square has a number.
    std.debug.assert(2 * places.furthest / @as(comptime_float, places.side) + 2 < std.math.maxInt(u16));
}

/// The places of a file, and the squares of `places.side` metres they lie on.
pub const Copies = struct {
    grid: places.Grid,
    /// No other file has it.
    number: u32,
    /// The lowest square, and how many there are each way.
    low: [2]i32 = .{ 0, 0 },
    across: u32 = 0,
};

const Item = struct {
    job: loader_mod.Job = .{ .run = run },
    allocator: Allocator,
    root: []const u8,
    /// `assets/rock.glb#Big`, or a `.places` file.
    name: []u8,
    number: u32,
    is_wanted: bool = true,
    is_done: bool = false,
    found: union(enum) { nothing, model: Model, copies: Copies } = .nothing,

    fn run(job: *loader_mod.Job, io: std.Io) void {
        const self: *Item = @alignCast(@fieldParentPtr("job", job));
        const source = decode.Source{ .io = io, .allocator = self.allocator };
        self.read(source) catch |err| log.warn("{s}: nothing of it is solid ({s})", .{ self.name, @errorName(err) });
    }

    fn read(self: *Item, source: decode.Source) !void {
        if (asset_path.kindOf(asset_path.parseRef(self.name).path) == .gltf) {
            var shape = try scatter_shape.load(source, self.root, self.name);
            errdefer shape.deinit(self.allocator);
            self.found = .{ .model = .{
                .index = try .init(self.allocator, shape.vertices, shape.indices),
                .shape = .{ .form = @fromBackingInt(@intCast(self.number)), .unit = shape.unit, .corners = shape.vertices, .triangles = shape.indices, .bounds = .{ .min = shape.bounds.min, .max = shape.bounds.max }, .radius = shape.radius },
            } };
            return;
        }
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const key = asset_path.normalize(&buffer, self.name) orelse return error.InvalidPath;
        const file = try asset_path.joinUnder(self.allocator, self.root, key) orelse return error.InvalidPath;
        defer self.allocator.free(file);
        // It has said what is wrong.
        var grid = decode.decodePlaces(source, key, file) orelse return;
        errdefer grid.deinit(self.allocator);
        var copies = Copies{ .grid = grid, .number = self.number };
        var high: ?[2]i32 = null;
        var far: u32 = 0;
        for (grid.cells) |cell| {
            far += cell.far;
            if (cell.far == cell.count) continue;
            const most = high orelse [2]i32{ cell.x, cell.z };
            if (high == null) copies.low = most;
            copies.low = .{ @min(copies.low[0], cell.x), @min(copies.low[1], cell.z) };
            high = .{ @max(most[0], cell.x), @max(most[1], cell.z) };
        }
        if (high) |most| copies.across = @intCast(@max(most[0] - copies.low[0], most[1] - copies.low[1]) + 1);
        if (far > 0) log.warn("{s}: {d} of its copies stand more than " ++ places.furthest_text ++ " from the middle of the file, and are not solid", .{ self.name, far });
        self.found = .{ .copies = copies };
    }

    fn destroy(self: *Item) void {
        const allocator = self.allocator;
        switch (self.found) {
            .nothing => {},
            .model => |*model| {
                model.index.deinit(allocator);
                allocator.free(model.shape.corners);
                allocator.free(model.shape.triangles);
            },
            .copies => |*copies| copies.grid.deinit(allocator),
        }
        allocator.free(self.name);
        allocator.destroy(self);
    }
};

pub const State = struct {
    loader: ?*loader_mod.Loader = null,
    items: std.ArrayList(*Item) = .empty,
    /// Nobody wants them any more, and a thread is still at work on them.
    leaving: std.ArrayList(*Item) = .empty,
    /// The forms the engine has of its own come first (`growth.Form`).
    next_number: u32 = growth.form_count,
    is_told: bool = false,

    pub fn deinit(self: *State, allocator: Allocator) void {
        if (self.loader) |loader| {
            loader.stop();
            while (loader.takeQueued() != null) {}
            while (loader.takeDone() != null) {}
            loader.destroy();
        }
        for ([_]*std.ArrayList(*Item){ &self.items, &self.leaving }) |list| {
            for (list.items) |item| item.destroy();
            list.deinit(allocator);
        }
        self.* = undefined;
    }

    /// Have `name` read, unless it is already.
    fn want(self: *State, session: *Session, name: []const u8) error{OutOfMemory}!*Item {
        for (self.items.items) |item| if (std.mem.eql(u8, item.name, name)) {
            item.is_wanted = true;
            return item;
        };
        try self.items.ensureUnusedCapacity(session.allocator, 1);
        try self.leaving.ensureTotalCapacity(session.allocator, self.leaving.items.len + self.items.items.len + 1);
        // The threads' own memory: the Session's is not for them.
        const allocator = session.host_allocator;
        const item = try allocator.create(Item);
        errdefer allocator.destroy(item);
        item.* = .{ .allocator = allocator, .root = session.project.root, .name = try allocator.dupe(u8, name), .number = self.next_number };
        self.next_number += 1;
        self.items.appendAssumeCapacity(item);
        if (self.loader == null) self.loader = loader_mod.Loader.createWith(allocator, 2) catch null;
        if (self.loader) |loader| {
            loader.submit(&item.job);
        } else {
            Item.run(&item.job, blocking_io.io());
            item.is_done = true;
        }
        return item;
    }

    /// Take back what is read.
    fn takeDone(self: *State) void {
        const loader = self.loader orelse return;
        while (loader.takeDone()) |job| {
            const item: *Item = @alignCast(@fieldParentPtr("job", job));
            item.is_done = true;
            if (std.mem.indexOfScalar(*Item, self.leaving.items, item)) |at| self.leaving.swapRemove(at).destroy();
        }
    }

    fn letGo(self: *State, at: usize) void {
        const item = self.items.orderedRemove(at);
        if (item.is_done or self.loader.?.cancel(&item.job)) item.destroy() else self.leaving.appendAssumeCapacity(item);
    }

    fn wait(self: *State, item: *Item) void {
        if (item.is_done) return;
        self.loader.?.claim(&item.job, blocking_io.io());
        item.is_done = true;
    }

    fn found(self: *State, session: *Session, name: []const u8) ?*Item {
        if (name.len == 0) return null;
        const item = self.want(session, name) catch {
            if (!self.is_told) log.warn("no memory for {s}: nothing of it is solid", .{name});
            self.is_told = true;
            return null;
        };
        if (session.play_state != .stopped) self.wait(item);
        return if (item.is_done) item else null;
    }
};

fn stateOf(session: *Session) *State {
    return &session.procgen.solid_models;
}

/// The model `mesh` names, or null while it is read, and where it can't be.
pub fn modelOf(session: *Session, mesh: []const u8) ?*const Model {
    const item = stateOf(session).found(session, mesh) orelse return null;
    return if (item.found == .model) &item.found.model else null;
}

/// The places of a file, in the same way.
pub fn copiesIn(session: *Session, path: []const u8) ?*const Copies {
    const item = stateOf(session).found(session, path) orelse return null;
    return if (item.found == .copies) &item.found.copies else null;
}

/// Have all of it read that the scene names, side by side, and let go of what it no longer does. From every frame and
/// every tick, before anybody asks.
pub fn prepare(session: *Session) void {
    const state = stateOf(session);
    state.takeDone();
    const world = &session.world;
    if (state.items.items.len == 0 and world.entitiesWith(components.ModelScatter).len == 0 and world.entitiesWith(components.TerrainScatter).len == 0) return;
    for (state.items.items) |item| item.is_wanted = false;
    wantAll(session) catch return;
    // A game may go back to what it has just taken out (a rollback), and then the same bodies stand.
    if (session.play_state != .stopped) return;
    var at = state.items.items.len;
    while (at > 0) {
        at -= 1;
        if (!state.items.items[at].is_wanted) state.letGo(at);
    }
}

fn wantAll(session: *Session) error{OutOfMemory}!void {
    const simulation = session.physics orelse return;
    if (simulation.engine() != .three_d) return;
    const state = stateOf(session);
    const world = &session.world;
    for (world.entitiesWith(components.ModelScatter)) |entity| {
        const set = world.getComponent(entity, components.ModelScatter).?;
        if (!set.solid or set.getMesh().len == 0 or set.getPlaces().len == 0) continue;
        _ = try state.want(session, set.getMesh());
        _ = try state.want(session, set.getPlaces());
    }
    if (world.rules_grow_models) for (world.entitiesWith(components.TerrainScatter)) |entity| {
        const set = world.getComponent(entity, components.TerrainScatter).?;
        for (set.used()) |*rule| if (rule.solid == .whole and growth.isModel(rule.getMesh())) {
            _ = try state.want(session, rule.getMesh());
        };
    };
}

/// Whether any of it is still being read.
pub fn isComing(session: *Session) bool {
    const state = stateOf(session);
    if (state.items.items.len == 0) return false;
    state.takeDone();
    for (state.items.items) |item| if (!item.is_done) return true;
    return false;
}

/// Wait for all of it: whether there was anything to wait for.
pub fn settle(session: *Session) bool {
    if (!isComing(session)) return false;
    const state = stateOf(session);
    for (state.items.items) |item| state.wait(item);
    return true;
}

/// A file changed on disk: it is read again when somebody asks. A model's import settings lie beside it, under its name
/// with more behind.
pub fn onAssetChanged(session: *Session, path: []const u8) void {
    const state = stateOf(session);
    var at = state.items.items.len;
    while (at > 0) {
        at -= 1;
        if (std.mem.startsWith(u8, path, asset_path.parseRef(state.items.items[at].name).path)) state.letGo(at);
    }
}
