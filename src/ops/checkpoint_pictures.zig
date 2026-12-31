//! **A picture on every checkpoint** (docs/HISTORY.md -> "Pictures"): the
//! History list shows what the game looked like, so a person finds the moment
//! they want by eye. One seam for all of them. Whoever made the checkpoint —
//! the agent's tools, the editor, another process — it moves HEAD, and `step`
//! (`Session.pump`, once a frame) gives HEAD a picture when it has none.
//!
//! - **At most one render a frame**, and every checkpoint waiting for an
//!   automatic picture shares it: an agent that makes twenty edits in a second
//!   costs a few small renders. When nothing visible changed the last file's
//!   bytes are written again, with no encoding.
//! - **What it shows** (`choose`): while the game plays, the moment on screen.
//!   Stopped, the game's own camera; but when a small edit is out of that
//!   camera's sight, a view framed on what changed; and in a scene with no
//!   camera, a view of the whole scene. An agent picks its own with
//!   `CheckpointRequest.picture`.
//! - **Never load-bearing.** With no GPU, a full disk, a renderer that fails,
//!   the checkpoint is made all the same and the list shows its plate.
//!
//! Files are `history/picture_files.zig`'s; the newest `max_kept` stay, and a
//! named version's always does.
const std = @import("std");
const api = @import("api.zig");
const picture_errors = @import("picture_errors.zig");
const ops_mod = @import("ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const prefab_ops = @import("prefab_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const files = @import("../history/picture_files.zig");
const footprint = @import("../scene/footprint.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const digest = @import("../harness/digest.zig");
const camera_mod = @import("../components/camera.zig");
const editor_settings = @import("../project/editor_settings.zig");
const picture_mod = @import("../image/picture.zig");
const png = @import("../image/png.zig");
const resample = @import("../image/resample.zig");
const math = @import("../math/vec.zig");
const log = @import("../util/log.zig").scoped(.history);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;
const Entity = api.Entity;
const Vec = math.Vec;
const Sphere = footprint.Sphere;

/// Rendered at twice the file's size and averaged down: a small picture with
/// clean edges, and a game's screens laid out at a size they were made for.
const render_scale = 2;
/// Largest picture an agent can hand over, bytes of its file.
const max_source_bytes = 32 * 1024 * 1024;
/// More changed entities than this is not "a small edit": the game's camera.
const max_changed = 12;
/// Past this many entities nobody looks for what changed.
const max_entities = 10_000;
/// Smaller than this share of half the picture's height, it can't be made out.
const smallest_share: f32 = 0.04;
/// Pictures written between two looks at how many files there are.
const prune_every = 16;

/// How a waiting checkpoint's picture is taken.
const View = union(enum) {
    /// The engine decides (`choose`).
    auto,
    camera: api.CameraChoice,
    /// A saved camera view, by its pose when the checkpoint was made.
    pose: api.CameraPose,
};

pub const Short = [files.short_length]u8;
/// How many writes back `State.changedSince` can name.
pub const remembered = 32;

const Waiting = struct { short: Short, view: View };

/// The session's half (`Session.pictures`).
pub const State = struct {
    /// Off where nobody looks at the list: a lane's worker.
    enabled: bool = true,
    waiting: std.ArrayList(Waiting) = .empty,
    /// `Session.history_changed` as `step` last saw it.
    seen: u64 = 0,
    /// Bumped with every file written; a cache of them follows it.
    revision: u64 = 0,
    /// Whose file each of the last revisions wrote (`changedSince`).
    written: [remembered]Short = undefined,
    /// The last automatic picture: a hash of its pixels, and its file.
    last_pixels: u64 = 0,
    last_file: []u8 = &.{},
    /// Every entity's look (`digest.entityLook`) when the last picture was taken.
    looks: Looks = .empty,
    looks_known: bool = false,
    since_prune: u32 = prune_every,

    const Looks = std.AutoHashMapUnmanaged(u64, void);

    pub fn deinit(self: *State, allocator: Allocator) void {
        self.waiting.deinit(allocator);
        self.looks.deinit(allocator);
        allocator.free(self.last_file);
        self.* = .{ .enabled = false };
    }

    /// The checkpoints whose files were written after `revision`, or null when
    /// that is further back than this remembers: ask for every one again.
    pub fn changedSince(self: *const State, revision: u64, buffer: *[remembered]Short) ?[]const Short {
        const count = self.revision -% revision;
        if (count > self.written.len) return null;
        for (0..@intCast(count)) |index| buffer[index] = self.written[@intCast((revision +% index) % self.written.len)];
        return buffer[0..@intCast(count)];
    }
};

/// **The step** (`Session.pump` and `pumpBlocking`): notice a HEAD somebody
/// else moved, then take one picture for the checkpoints that wait.
pub fn step(self: *Session) void {
    const state = &self.pictures;
    if (!active(self)) {
        state.seen = self.history_changed;
        state.waiting.clearRetainingCapacity();
        return;
    }
    // The first look at the scene: what a later one is compared with.
    if (!state.looks_known and self.play_state == .stopped) remember(self);
    if (self.history_changed != state.seen) {
        state.seen = self.history_changed;
        noticeHead(self);
    }
    if (state.waiting.items.len > 0 and !isMaking(self)) takeNext(self);
}

/// The renderer is at a shader still: the picture is taken in a later frame, and this one waits for nothing.
fn isMaking(self: *Session) bool {
    const renderer = self.renderer orelse return false;
    const ask = renderer.vtable.isMaking orelse return false;
    return ask(renderer.ctx, &self.world);
}

/// Whether this session takes pictures at all.
fn active(self: *const Session) bool {
    return self.pictures.enabled and self.renderer != null and self.mirror == null;
}

/// HEAD moved in a way `forCheckpoint` was not told of: a rollback, an undo, a
/// merge, another process's commit. It gets a picture when it has none.
fn noticeHead(self: *Session) void {
    const sha = checkpoint_ops.headSha(self, self.allocator) orelse return;
    defer self.allocator.free(sha);
    if (hasFile(self, sha)) return;
    wait(self, sha, .auto);
}

/// **A checkpoint was made here** (`opCheckpoint`): queue its picture, or write
/// the one the caller named (`CheckpointRequest.picture`). `sha` is the
/// commit's; `made` is false when there was nothing to commit and `sha` is
/// the last checkpoint, whose picture a named one then replaces.
pub fn forCheckpoint(self: *Session, sha: []const u8, wanted: []const u8, made: bool) api.CheckpointPicture {
    // `step` need not ask git which commit this was.
    if (made) self.pictures.seen = self.history_changed;
    const name = std.mem.trim(u8, wanted, " \t\r\n");
    if (name.len == 0) {
        if (made) wait(self, sha, .auto);
        return .automatic;
    }
    const answer = named(self, sha, name);
    if (answer != .used and made) wait(self, sha, .auto);
    return answer;
}

/// The picture `name` asks for: a file in the project, `game`, `editor`, or a
/// saved camera view.
fn named(self: *Session, sha: []const u8, name: []const u8) api.CheckpointPicture {
    if (picture_mod.isPicturePath(name)) {
        const outcome = useFile(self, sha, name);
        // What changed from here on is measured from this picture.
        if (outcome == .used and active(self) and self.play_state == .stopped) remember(self);
        return outcome;
    }
    const view: View = if (std.ascii.eqlIgnoreCase(name, "game"))
        .{ .camera = .game }
    else if (std.ascii.eqlIgnoreCase(name, "editor"))
        .{ .camera = .editor }
    else if (editor_settings.bookmarksOf(self.project.manifest().editor).find(name)) |bookmark|
        .{ .pose = ops_mod.poseOf(bookmark) }
    else
        return .unknown_view;
    if (!active(self)) return .no_renderer;
    wait(self, sha, view);
    return .used;
}

fn wait(self: *Session, sha: []const u8, view: View) void {
    const short = shortOf(sha) orelse return;
    const state = &self.pictures;
    if (!active(self)) return;
    for (state.waiting.items) |*item| {
        if (!std.mem.eql(u8, &item.short, &short)) continue;
        item.view = view;
        return;
    }
    state.waiting.append(self.allocator, .{ .short = short, .view = view }) catch {};
}

fn shortOf(sha: []const u8) ?Short {
    if (sha.len < files.short_length) return null;
    return sha[0..files.short_length].*;
}

fn hasFile(self: *Session, sha: []const u8) bool {
    var buffer: [files.path_capacity]u8 = undefined;
    const absolute = self.project.resolve(self.allocator, files.path(&buffer, sha)) catch return false;
    defer self.allocator.free(absolute);
    std.Io.Dir.cwd().access(self.io, absolute, .{}) catch return false;
    return true;
}

// ─── Taking one ─────────────────────────────────────────────────────────────

/// One render, for the first in the queue and everyone waiting for the same.
fn takeNext(self: *Session) void {
    const state = &self.pictures;
    const view = state.waiting.items[0].view;
    const file: ?[]const u8 = take(self, view) catch |err| blk: {
        // One line for the group; a device that fails says the rest itself.
        log.warn("checkpoint picture not taken: {s}", .{picture_errors.words(err)});
        break :blk null;
    };
    var index: usize = 0;
    while (index < state.waiting.items.len) {
        const item = state.waiting.items[index];
        if (!std.meta.eql(item.view, view)) {
            index += 1;
            continue;
        }
        _ = state.waiting.orderedRemove(index);
        if (file) |bytes| write(self, item.short, bytes) catch |err| {
            log.warn("checkpoint picture for {s} not written: {s}", .{ &item.short, @errorName(err) });
        };
    }
    if (self.play_state == .stopped) remember(self);
    state.since_prune += 1;
    if (state.since_prune >= prune_every) {
        state.since_prune = 0;
        prune(self);
    }
}

/// The file of one render, the state's own (`last_file`) until the next.
fn take(self: *Session, view: View) ![]const u8 {
    const state = &self.pictures;
    const allocator = self.allocator;
    const pixels = try render(self, view);
    defer allocator.free(pixels);
    const hash = std.hash.Wyhash.hash(0, pixels);
    if (state.last_file.len > 0 and hash == state.last_pixels) return state.last_file;
    const file = try encode(allocator, pixels, files.width * render_scale, files.height * render_scale);
    allocator.free(state.last_file);
    state.last_file = file;
    state.last_pixels = hash;
    return file;
}

fn render(self: *Session, view: View) ![]u8 {
    const renderer = self.renderer orelse return error.NotSupported;
    const width = files.width * render_scale;
    const height = files.height * render_scale;
    // As `screenshot` does it: `{name}` bindings are the tick's work, and the
    // person's debug lines are not the game.
    self.resolveBindings();
    self.render_debug_draw = .{};
    procgen_ops.sync(self);
    // Of this moment, and at once: with the light that the window shows.
    self.window_light = .{ .takes = true };
    defer self.window_light = .{};
    const frame: Frame = switch (view) {
        .auto => choose(self),
        .camera => |camera| .{ .camera = camera },
        .pose => |pose| .{ .pose = pose },
    };
    switch (frame) {
        .camera => |camera| return renderer.renderSession(self.allocator, self, camera, width, height),
        .pose => |pose| return renderer.renderPose(self.allocator, self, pose, width, height) catch |err| switch (err) {
            error.NotSupported => renderer.renderSession(self.allocator, self, .game, width, height),
            else => err,
        },
    }
}

/// `pixels` at the size the files are kept in, as a PNG.
fn encode(allocator: Allocator, pixels: []const u8, width: u32, height: u32) ![]u8 {
    const fitted = try resample.fit(allocator, pixels, width, height, files.width, files.height, .straight);
    defer allocator.free(fitted);
    return png.encodeRgbaOptions(allocator, files.width, files.height, fitted, .{ .compression = .fastest });
}

/// The session as it looks now (`choose`), the size of a checkpoint's picture:
/// the still that stands for a recording. Caller frees the PNG.
pub fn snapshot(self: *Session, allocator: Allocator) ![]u8 {
    const pixels = try render(self, .auto);
    defer self.allocator.free(pixels);
    return encode(allocator, pixels, files.width * render_scale, files.height * render_scale);
}

/// A picture the agent already took becomes the checkpoint's.
fn useFile(self: *Session, sha: []const u8, path: []const u8) api.CheckpointPicture {
    const allocator = self.allocator;
    const short = shortOf(sha) orelse return .unreadable;
    const absolute = self.project.resolve(allocator, path) catch return .missing;
    defer allocator.free(absolute);
    const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, absolute, allocator, .limited(max_source_bytes)) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .missing,
        else => .unreadable,
    };
    defer allocator.free(bytes);
    var image = picture_mod.decode(allocator, bytes) catch return .unreadable;
    defer image.deinit(allocator);
    const file = encode(allocator, image.rgba, image.width, image.height) catch return .unreadable;
    defer allocator.free(file);
    write(self, short, file) catch |err| {
        log.warn("checkpoint picture for {s} not written: {s}", .{ &short, @errorName(err) });
        return .unreadable;
    };
    return .used;
}

fn write(self: *Session, short: Short, file: []const u8) !void {
    var buffer: [files.path_capacity]u8 = undefined;
    const absolute = try self.project.resolveForWrite(self.allocator, files.path(&buffer, &short));
    defer self.allocator.free(absolute);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(absolute)) |folder| try cwd.createDirPath(self.io, folder);
    try cwd.writeFile(self.io, .{ .sub_path = absolute, .data = file });
    const state = &self.pictures;
    state.written[@intCast(state.revision % state.written.len)] = short;
    state.revision +%= 1;
}

// ─── What it shows ──────────────────────────────────────────────────────────

/// Where a picture is taken from.
pub const Frame = union(enum) { camera: api.CameraChoice, pose: api.CameraPose };

/// The automatic view of the session as it is now.
pub fn choose(self: *Session) Frame {
    // The moment on screen: the host's own camera when the person watches the
    // running game from it, else the game's.
    if (self.play_state != .stopped) return .{ .camera = self.host_camera orelse .game };
    const world = &self.world;
    const camera = Eye.ofGame(world);
    if (changedSphere(self, camera)) |found| switch (found) {
        .in_view => return .{ .camera = .game },
        .out_of_view => |sphere| return .{ .pose = framed(camera, sphere) },
    };
    if (camera != null) return .{ .camera = .game };
    if (sceneSphere(self)) |sphere| return .{ .pose = framed(null, sphere) };
    return .{ .camera = .game };
}

const Changed = union(enum) { in_view, out_of_view: Sphere };

/// What was added or changed since the last picture, when that is a few
/// drawn things: whether the game's camera shows any of them, or the ball
/// around those it does not. Null when nothing drawn changed, or a lot did.
fn changedSphere(self: *Session, camera: ?Eye) ?Changed {
    const state = &self.pictures;
    const world = &self.world;
    if (!state.looks_known or world.entityCount() > max_entities) return null;
    var changed: usize = 0;
    var all: ?Sphere = null;
    var largest: ?Sphere = null;
    var entities = world.entityIterator();
    while (entities.next()) |entity| {
        if (state.looks.contains(digest.entityLook(world, &self.registry, entity))) continue;
        changed += 1;
        if (changed > max_changed) return null;
        const sphere = footprint.drawnSphere(world, entity, prefab_ops.modelMeasure(self)) orelse continue;
        if (camera) |eye| if (eye.shows(sphere)) return .in_view;
        all = if (all) |known| footprint.around(known, sphere) else sphere;
        if (largest == null or sphere.radius > largest.?.radius) largest = sphere;
    }
    const around = all orelse return null;
    // Two small things a street apart would both be specks: the larger one.
    return .{ .out_of_view = if (around.radius > largest.?.radius * 10) largest.? else around };
}

/// The ball around everything the scene draws.
fn sceneSphere(self: *Session) ?Sphere {
    const world = &self.world;
    if (world.entityCount() > max_entities) return null;
    var all: ?Sphere = null;
    var entities = world.entityIterator();
    while (entities.next()) |entity| {
        // A parent's ball holds its children.
        if (world.getParent(entity) != null) continue;
        const sphere = footprint.drawnSphere(world, entity, prefab_ops.modelMeasure(self)) orelse continue;
        all = if (all) |known| footprint.around(known, sphere) else sphere;
    }
    return all;
}

/// Take down how every entity looks now: what the next picture is compared with.
fn remember(self: *Session) void {
    const state = &self.pictures;
    const world = &self.world;
    state.looks_known = false;
    state.looks.clearRetainingCapacity();
    if (world.entityCount() > max_entities) {
        state.looks_known = true;
        return;
    }
    var entities = world.entityIterator();
    while (entities.next()) |entity| {
        state.looks.put(self.allocator, digest.entityLook(world, &self.registry, entity), {}) catch return;
    }
    state.looks_known = true;
}

/// The game's camera, as far as "is it in the picture" needs it.
const Eye = struct {
    position: Vec,
    forward: Vec,
    up: Vec,
    orthographic: bool,
    ortho_size: f32,
    /// Half the picture's height at one metre.
    half_height: f32,
    far: f32,

    fn ofGame(world: *const World) ?Eye {
        const entity = camera_mod.activeEntity(world) orelse return null;
        const component = world.getComponent(entity, camera_mod.CameraComponent) orelse return null;
        const transform = hierarchy.worldTransform(world, entity);
        return .{
            .position = transform.position,
            .forward = transform.forward(),
            .up = transform.up(),
            .orthographic = component.mode == .orthographic,
            .ortho_size = component.ortho_size,
            .half_height = @tan(math.toRadians(std.math.clamp(component.fov, 1, 179)) / 2),
            .far = component.far,
        };
    }

    /// Whether enough of `sphere` is in the picture to make it out. What
    /// stands in front of it is not looked at.
    fn shows(self: Eye, sphere: Sphere) bool {
        const offset = sphere.center - self.position;
        const depth = math.dot3(offset, self.forward)[0];
        if (depth <= 0 or depth - sphere.radius > self.far) return false;
        const half_height = if (self.orthographic) self.ortho_size else self.half_height * depth;
        if (sphere.radius < half_height * smallest_share) return false;
        const half_width = half_height * files.aspect;
        const aside = @abs(math.dot3(offset, math.cross3(self.forward, self.up))[0]);
        const above = @abs(math.dot3(offset, self.up)[0]);
        const inside = sphere.radius * 0.5;
        return aside - inside < half_width and above - inside < half_height;
    }
};

/// A view with `sphere` in the middle and room around it: from the side the
/// game's camera looks from, a little above.
fn framed(camera: ?Eye, sphere: Sphere) api.CameraPose {
    if (camera) |eye| if (eye.orthographic) {
        const back = @max(sphere.radius * 2, @abs(math.dot3(sphere.center - eye.position, eye.forward)[0]));
        return .{
            .position = lanes(sphere.center - eye.forward * math.splat3(back)),
            .forward = lanes(eye.forward),
            .up = lanes(eye.up),
            .orthographic = true,
            .ortho_size = @max(sphere.radius * 3, eye.ortho_size / 3),
        };
    };
    var level = if (camera) |eye| math.vec3(eye.forward[0], 0, eye.forward[2]) else math.vec3(-0.6, 0, -0.8);
    // A camera that looks straight down has no side to speak of.
    if (math.length3(level)[0] < 0.05) level = math.vec3(-0.6, 0, -0.8);
    const drop: f32 = 0.45;
    const forward = math.normalize3(math.normalize3(level) - math.vec3(0, drop, 0));
    const right = math.normalize3(math.cross3(forward, math.vec3(0, 1, 0)));
    const up = math.cross3(right, forward);
    return .{
        .position = lanes(sphere.center - forward * math.splat3(@max(sphere.radius, 0.4) * 4.5)),
        .forward = lanes(forward),
        .up = lanes(up),
    };
}

fn lanes(vector: Vec) [3]f32 {
    return .{ vector[0], vector[1], vector[2] };
}

// ─── Keeping them bounded ───────────────────────────────────────────────────

const Kept = struct {
    name: []const u8,
    modified: i96,

    fn older(_: void, left: Kept, right: Kept) bool {
        return left.modified < right.modified;
    }
};

/// Remove the oldest pictures past `picture_files.max_kept`; a named version's
/// stays whatever its age. Quiet on every failure: when git cannot say which
/// checkpoints are named, nothing is removed.
pub fn prune(self: *Session) void {
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const folder = self.project.resolveForWrite(arena, files.folder) catch return;
    var dir = std.Io.Dir.cwd().openDir(self.io, folder, .{ .iterate = true }) catch return;
    defer dir.close(self.io);

    var kept: std.ArrayList(Kept) = .empty;
    var walker = dir.iterate();
    while (walker.next(self.io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, files.extension)) continue;
        const stat = dir.statFile(self.io, entry.name, .{}) catch continue;
        const name = arena.dupe(u8, entry.name) catch return;
        kept.append(arena, .{ .name = name, .modified = stat.mtime.nanoseconds }) catch return;
    }
    var extra = files.extra(kept.items.len);
    if (extra == 0) return;
    const versions = self.ops().listVersions(arena) catch return;
    defer versions.deinit();
    std.mem.sort(Kept, kept.items, {}, Kept.older);
    for (kept.items) |entry| {
        if (extra == 0) return;
        const short = entry.name[0 .. entry.name.len - files.extension.len];
        const is_named = for (versions.items) |version| {
            if (std.mem.startsWith(u8, version.commit, short)) break true;
        } else false;
        if (is_named) continue;
        dir.deleteFile(self.io, entry.name) catch |err| {
            log.warn("checkpoint picture {s} not removed: {s}", .{ entry.name, @errorName(err) });
        };
        extra -= 1;
    }
}

test {
    _ = @import("checkpoint_pictures_tests.zig");
}
