//! **The mask pictures of a terrain's materials and growth** (docs/RENDERING.md
//! → "Ground materials", "What grows on the ground"): the Session's side table
//! of the pictures `TerrainMaterials` and `TerrainScatter` rows name, one copy
//! of a file however many rows name it, and the hidden `ground_rules.Masks` on
//! each terrain the renderer and the scatter read them through.
//!
//! - **Read when first named.** A mask is a small picture; it is read on the
//!   frame a row first names it, before that frame is drawn or ticked, so what
//!   grows never depends on how fast a disk was.
//! - **A missing mask is no mask yet.** The row it names lies nowhere and grows
//!   nothing until the file is there; `zigame check` names it
//!   (`render_check`), and the log says so once.
//! - **Read again when it changes.** A file under `assets/` that changed is
//!   read again on the next frame.
const std = @import("std");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const ground_rules = @import("../terrain/ground_rules.zig");
const picture = @import("../image/picture.zig");
const log = @import("../util/log.zig").scoped(.terrain);

const Session = ops_mod.Session;
const Entity = @import("api.zig").Entity;
const Allocator = std.mem.Allocator;
const Masks = ground_rules.Masks;
const Mask = ground_rules.Mask;

/// The largest mask file read, in bytes.
const max_file_bytes: usize = 64 * 1024 * 1024;
/// The largest side of a mask, in pixels.
pub const max_mask_side: u32 = 8192;

/// The Session's mask pictures.
pub const State = struct {
    files: std.ArrayList(*File) = .empty,
    /// Counts every read and every file let go: a terrain's `Masks` carry it,
    /// so the renderer sees a mask that was read again.
    generation: u64 = 0,
    /// The host's own, kept from the first frame that read a mask.
    allocator: ?Allocator = null,

    /// `fallback` frees it only if nothing was ever read.
    pub fn deinit(self: *State, fallback: Allocator) void {
        const allocator = self.allocator orelse fallback;
        for (self.files.items) |file| file.destroy(allocator);
        self.files.deinit(allocator);
        self.* = .{};
    }

    fn find(self: *const State, path: []const u8) ?*File {
        for (self.files.items) |file| if (std.mem.eql(u8, file.path, path)) return file;
        return null;
    }
};

/// One mask file, read once.
const File = struct {
    path: []u8,
    /// Null while the file is missing or is no picture.
    value: ?Mask = null,
    pixels: []u8 = &.{},
    dirty: bool = false,
    wanted: bool = true,
    /// Said once what is wrong with it.
    told: bool = false,

    fn destroy(self: *File, allocator: Allocator) void {
        allocator.free(self.pixels);
        allocator.free(self.path);
        allocator.destroy(self);
    }

    fn read(self: *File, session: *Session, state: *State, allocator: Allocator) void {
        state.generation += 1;
        allocator.free(self.pixels);
        self.pixels = &.{};
        self.value = null;
        self.dirty = false;
        const bytes = session.project.readFile(allocator, self.path, max_file_bytes) catch |err| {
            self.tell("could not be read ({s})", .{@errorName(err)});
            return;
        };
        defer allocator.free(bytes);
        var image = picture.decode(allocator, bytes) catch |err| {
            self.tell("is not a picture the engine reads: {s}", .{picture.explain(bytes, err)});
            return;
        };
        if (image.width == 0 or image.height == 0 or image.width > max_mask_side or image.height > max_mask_side) {
            self.tell("is {d} x {d}; a mask is at most {d} pixels a side", .{ image.width, image.height, max_mask_side });
            image.deinit(allocator);
            return;
        }
        self.pixels = image.rgba;
        self.value = .{ .width = image.width, .height = image.height, .rgba = image.rgba };
        self.told = false;
    }

    fn tell(self: *File, comptime format: []const u8, args: anytype) void {
        if (self.told) return;
        self.told = true;
        log.warn("mask {s} " ++ format ++ "; the rows that name it lie nowhere until it is there", .{self.path} ++ args);
    }
};

// ─── The doors ─────────────────────────────────────────────────────────────

/// Once a frame and from the tick: every mask a terrain's rows name is read
/// (or refused) and handed to the terrain, and what nothing names is freed.
pub fn update(session: *Session) void {
    const world = &session.world;
    const state = stateOf(session);
    const materials = world.entitiesWith(components.TerrainMaterials);
    const scatters = world.entitiesWith(components.TerrainScatter);
    if (state.files.items.len == 0 and materials.len == 0 and scatters.len == 0 and world.entitiesWith(Masks).len == 0) return;
    const allocator = state.allocator orelse session.host_allocator;
    state.allocator = allocator;
    for (state.files.items) |file| file.wanted = false;
    // Every file read first, so each terrain is handed the same generation.
    for (world.entitiesWith(components.Terrain)) |entity| {
        if (world.getComponent(entity, components.TerrainMaterials)) |set| for (set.rows()) |*row| readOf(session, state, allocator, row.getMask());
        if (world.getComponent(entity, components.TerrainScatter)) |set| for (set.used()) |*rule| readOf(session, state, allocator, rule.getMask());
    }
    for (world.entitiesWith(components.Terrain)) |entity| {
        var wanted = Masks{};
        if (world.getComponent(entity, components.TerrainMaterials)) |set| for (set.rows(), 0..) |*row, index| {
            wanted.materials[index] = maskOf(state, row.getMask());
        };
        if (world.getComponent(entity, components.TerrainScatter)) |set| for (set.used(), 0..) |*rule, index| {
            wanted.rules[index] = maskOf(state, rule.getMask());
        };
        const held = world.getComponent(entity, Masks);
        if (wanted.empty()) {
            if (held != null) world.removeComponent(entity, Masks);
            continue;
        }
        wanted.id = state.generation;
        if (held) |there| if (std.meta.eql(there.*, wanted)) continue;
        world.setComponent(entity, Masks, wanted) catch return;
    }
    // A component taken away takes its masks with it.
    for (world.entitiesWith(Masks)) |entity| {
        if (world.getComponent(entity, components.Terrain) == null) world.removeComponent(entity, Masks);
    }
    // The handles first: nothing keeps a pointer to a file about to go.
    var index: usize = 0;
    while (index < state.files.items.len) {
        const file = state.files.items[index];
        if (file.wanted) {
            index += 1;
            continue;
        }
        state.files.swapRemove(index).destroy(allocator);
        state.generation += 1;
    }
}

/// A file under `assets/` changed: a mask read from it is read again.
pub fn onAssetChanged(session: *Session, path: []const u8) void {
    for (stateOf(session).files.items) |file| {
        if (std.mem.eql(u8, file.path, path)) file.dirty = true;
    }
}

/// Whether the mask `path` names is there and is a picture: for `zigame check`.
pub fn maskReady(session: *Session, path: []const u8) bool {
    update(session);
    const file = stateOf(session).find(path) orelse return false;
    return file.value != null;
}

// ─── The table ─────────────────────────────────────────────────────────────

fn stateOf(session: *Session) *State {
    return &session.procgen.ground_masks;
}

/// Read the mask `path` names if it is new or changed, and keep it.
fn readOf(session: *Session, state: *State, allocator: Allocator, path: []const u8) void {
    if (path.len == 0) return;
    const file = state.find(path) orelse made: {
        state.files.ensureUnusedCapacity(allocator, 1) catch return;
        const file = allocator.create(File) catch return;
        file.* = .{ .path = allocator.dupe(u8, path) catch {
            allocator.destroy(file);
            return;
        } };
        state.files.appendAssumeCapacity(file);
        file.read(session, state, allocator);
        break :made file;
    };
    if (file.dirty) file.read(session, state, allocator);
    file.wanted = true;
}

/// The mask `path` names, or null: none named, or not there.
fn maskOf(state: *const State, path: []const u8) ?*const Mask {
    if (path.len == 0) return null;
    const file = state.find(path) orelse return null;
    return if (file.value) |*mask| mask else null;
}
