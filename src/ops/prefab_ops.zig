//! **Prefabs** (docs/PROJECT_FORMAT.md -> "Prefabs"): the five ops
//! over `scene/prefab.zig` — list, make, instantiate, apply, revert — and
//! `onPrefabChanged`, which rebuilds every instance when a prefab file
//! changes. `Session` wires them into its vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const art_style_ops = @import("art_style_ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const harness_ops = @import("harness_ops.zig");
const packages_mod = @import("../packages/packages.zig");
const watcher_mod = @import("../project/watcher.zig");
const formats = @import("../project/formats.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const footprint = @import("../scene/footprint.zig");
const gltf = @import("../assets/gltf.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const prefab_mod = @import("../scene/prefab.zig");
const import_settings = @import("../assets/import_settings.zig");
const asset_path_mod = @import("../assets/asset_path.zig");
const staged_file = @import("../util/staged_file.zig");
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

// ─── Prefabs (docs/PROJECT_FORMAT.md → "Prefabs") ───
//
// `scene/prefab.zig` does the work. These ops find the files, write them
// the way the engine writes its own (never reported back as a change on
// disk) and record one checkpoint for a person's action.

fn readPrefabFile(ctx: *anyopaque, allocator: Allocator, path: []const u8) anyerror![]u8 {
    const self = from(ctx);
    return self.project.readFile(allocator, path, serialization.max_scene_bytes);
}

/// A library that reads this project's prefab files.
pub fn newPrefabLibrary(self: *Session) prefab_mod.Library {
    return prefab_mod.Library.init(self.allocator, &self.registry, .{ .ctx = self, .read = readPrefabFile });
}

/// Every note a prefab pass forgave, as one warning each naming the file.
pub fn logPrefabNotes(path: []const u8, notes: *const prefab_mod.Notes) void {
    for (notes.items()) |item| log.warn("{s}: {s}", .{ path, item.message });
}

/// Write a scene file's bytes, creating its folder. They are written beside the
/// file and take its place whole: a disk that fills up on the way leaves the
/// scene that was there.
pub fn writeSceneBytes(io: std.Io, absolute: []const u8, bytes: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(absolute)) |dir| try cwd.createDirPath(io, dir);
    const plain = plain: {
        const there = cwd.statFile(io, absolute, .{ .follow_symlinks = false }) catch break :plain true;
        // A link is written through, as it always was.
        if (there.kind != .file) break :plain true;
        replaceFile(io, absolute, bytes, there.permissions) catch |err| switch (err) {
            // A folder that takes no new file may hold one that can be
            // written, and so may Windows while another program reads it.
            error.AccessDenied, error.PermissionDenied, error.FileBusy => break :plain true,
            else => return err,
        };
        break :plain false;
    };
    if (plain) try cwd.writeFile(io, .{ .sub_path = absolute, .data = bytes });
}

fn replaceFile(io: std.Io, absolute: []const u8, bytes: []const u8, permissions: std.Io.File.Permissions) !void {
    var staged = try staged_file.create(.cwd(), io, absolute, .{ .replace = true, .permissions = permissions });
    defer staged.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = staged.file.writer(io, &buffer);
    writer.interface.writeAll(bytes) catch |err| return writer.err orelse err;
    writer.interface.flush() catch |err| return writer.err orelse err;
    try staged.replace(io);
}

/// The api error for a prefab failure, with the detail in the log.
fn failPrefab(comptime what: []const u8, err: prefab_mod.EditError, diag: *const serialization.Diag) api.Error {
    const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound, error.PrefabNotFound => fail(what, detail, error.NotFound),
        error.UnknownComponent => fail(what, detail, error.InvalidComponent),
        error.PrefabCycle, error.InvalidPrefab, error.InvalidJson, error.UnsupportedVersion => fail(what, detail, error.InvalidJson),
        else => fail(what, detail, error.InvalidField),
    };
}

/// Write a prefab file as the engine's own write: the watcher does not
/// hand it back as a change.
fn writePrefabFile(self: *Session, path: []const u8, text: []const u8) api.Error!void {
    if (self.watcher) |watcher| watcher.expectWrite(path) catch |err| log.warn("prefab: self-write not suppressed ({s})", .{@errorName(err)});
    self.project.writeFile(path, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NewerFile => return error.NewerFile,
        error.ReadOnlyProject => return fail("prefab", "this project is open read-only", error.NotSupported),
        else => return fail("prefab: cannot write", path, error.IoFailed),
    };
    if (self.watcher) |watcher| watcher.confirmWrite(path) catch {};
}

/// Which prefab files an op may name: every op may name the project's
/// `prefabs/<name>.json`; only a READ (placing an instance) may name a
/// package's `packages/<package>/prefabs/<name>.json` — a package's
/// files are pinned by hash, never written.
const PrefabPathUse = enum { write, read };

/// A prefab path a person or an agent may name for `use`, inside the project.
fn checkPrefabPath(self: *Session, comptime what: []const u8, path: []const u8, comptime use: PrefabPathUse) api.Error!void {
    const plain = std.mem.endsWith(u8, path, ".json") and
        path.len <= components.prefab_mod.max_source_len and std.mem.indexOfScalar(u8, path, '\\') == null;
    const shaped = plain and (std.mem.startsWith(u8, path, prefab_mod.folder ++ "/") or
        (use == .read and isPackagePrefabPath(path)));
    if (!shaped) return fail(what ++ switch (use) {
        .write => ": a prefab is prefabs/<name>.json",
        .read => ": a prefab is prefabs/<name>.json or packages/<package>/prefabs/<name>.json",
    }, path, error.InvalidField);
    const absolute = try self.resolveInside(path);
    self.allocator.free(absolute);
}

/// `packages/<package>/prefabs/<name>.json`, with a package name the
/// package rules accept.
fn isPackagePrefabPath(path: []const u8) bool {
    const prefix = packages_mod.install.folder ++ "/";
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    const rest = path[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
    if (!packages_mod.package_json.validName(rest[0..slash])) return false;
    return std.mem.startsWith(u8, rest[slash + 1 ..], prefab_mod.folder ++ "/");
}

/// One `edit:` checkpoint for a person's prefab action. A project without
/// git logs and carries on: the files are written either way.
fn prefabCheckpoint(self: *Session, comptime fmt: []const u8, args: anytype) void {
    const caption = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
    defer self.allocator.free(caption);
    const done = checkpoint_ops.opCheckpoint(self, self.allocator, .{ .summary = caption, .kind = .direct_edit }) catch |err| {
        log.warn("prefab: no checkpoint ({s}); the change is made", .{@errorName(err)});
        return;
    };
    Session.freeCheckpointResult(self.allocator, done);
}

/// **A file under `prefabs/` changed on disk**: every instance that uses
/// it, directly or through a nested prefab, is rebuilt over the new text,
/// keeping its ids and its overrides (docs/PROJECT_FORMAT.md → "Hot
/// reload"). A prefab this world never used is nothing to do; a deleted
/// one leaves its instances as they are; one that does not load logs one
/// line and changes nothing. Play is stopped first, as for a scene.
pub fn onPrefabChanged(self: *Session, path: []const u8, kind: watcher_mod.Kind) void {
    if (!self.prefabs.hasText(path)) {
        log.info("prefab {s}: {s} (nothing in this scene uses it)", .{ @tagName(kind), path });
        return;
    }
    if (kind == .deleted) {
        log.warn("{s}: prefab deleted on disk; its instances keep what they had", .{path});
        return;
    }
    const bytes = self.project.readFile(self.allocator, path, serialization.max_scene_bytes) catch |err| {
        log.warn("{s}: prefab not read ({s}); its instances keep what they had", .{ path, @errorName(err) });
        return;
    };
    defer self.allocator.free(bytes);
    if (self.play_state != .stopped) {
        log.info("stopping play: {s} changed on disk", .{path});
        self.ops().setPlayState(.stopped) catch {};
    }
    var diag = serialization.Diag{};
    var notes = prefab_mod.Notes.init(self.allocator);
    defer notes.deinit();
    const done = prefab_mod.reload(self.allocator, &self.prefabs, &self.world, path, bytes, &diag, &notes) catch |err| {
        self.reload_failures += 1;
        log.err("{s}: error: {s} (instances not rebuilt; they keep what they had)", .{ path, if (diag.message().len > 0) diag.message() else @errorName(err) });
        return;
    };
    logPrefabNotes(path, &notes);
    self.prefab_reloads += 1;
    log.info("prefab reloaded: {s} ({d} instance(s) rebuilt)", .{ path, done.instances });
}

/// The `listPrefabs` op: `Session.ops()` calls it through the vtable.
pub fn opListPrefabs(ctx: *anyopaque, allocator: Allocator) api.Error![]api.PrefabSummary {
    const self = from(ctx);
    // The project's `prefabs/`, then every package's, by path.
    var folders = try prefabFolders(self);
    defer Session.freeNames(self.allocator, &folders);
    var names: std.ArrayList([]u8) = .empty;
    defer Session.freeNames(self.allocator, &names);
    for (folders.items) |folder| {
        var files = try self.listFiles(self.allocator, folder, ".json");
        defer Session.freeNames(self.allocator, &files);
        for (files.items) |file| {
            const rel = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ folder, file });
            errdefer self.allocator.free(rel);
            try names.append(self.allocator, rel);
        }
    }
    // Where-used: every instance entry in the scene and prefab files ON
    // DISK, the same rule an asset's count follows.
    var counts = std.StringHashMap(u32).init(self.allocator);
    defer {
        var keys = counts.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        counts.deinit();
    }
    try countPrefabUses(self, "scenes", &counts);
    for (folders.items) |folder| try countPrefabUses(self, folder, &counts);
    // A library of its own: what each file says now, not what the live
    // world was built from.
    var library = newPrefabLibrary(self);
    defer library.deinit();
    const roots = try prefab_mod.instanceRoots(self.allocator, &self.world);
    defer self.allocator.free(roots);

    var list: std.ArrayList(api.PrefabSummary) = .empty;
    errdefer {
        freePrefabSummaries(allocator, list.items);
        list.deinit(allocator);
    }
    for (names.items) |name| {
        const path = try allocator.dupe(u8, name);
        errdefer allocator.free(path);
        var diag = serialization.Diag{};
        var root_name: []const u8 = "";
        var entities: u32 = 0;
        var problem: []const u8 = "";
        if (library.base(path, &diag)) |found| {
            root_name = found.world.getName(found.root) orelse "";
            entities = @intCast(found.order.len);
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            problem = diag.message();
        }
        var in_scene: u32 = 0;
        for (roots) |root| {
            if (std.mem.eql(u8, self.world.getComponent(root, prefab_mod.Link).?.getSource(), path)) in_scene += 1;
        }
        const name_copy = try allocator.dupe(u8, root_name);
        errdefer allocator.free(name_copy);
        const problem_copy = try allocator.dupe(u8, problem);
        errdefer allocator.free(problem_copy);
        try list.append(allocator, .{
            .path = path,
            .name = name_copy,
            .entities = entities,
            .used_by = counts.get(path) orelse 0,
            .in_scene = in_scene,
            .problem = problem_copy,
        });
    }
    return list.toOwnedSlice(allocator);
}

/// The folders prefabs live in: `prefabs`, then `packages/<name>/prefabs`
/// for every package folder, sorted. Free with `freeNames`.
fn prefabFolders(self: *Session) api.Error!std.ArrayList([]u8) {
    var folders: std.ArrayList([]u8) = .empty;
    errdefer Session.freeNames(self.allocator, &folders);
    try folders.append(self.allocator, try self.allocator.dupe(u8, prefab_mod.folder));
    const absolute = try self.resolveInside(packages_mod.install.folder);
    defer self.allocator.free(absolute);
    var dir = std.Io.Dir.cwd().openDir(self.io, absolute, .{ .iterate = true }) catch return folders;
    defer dir.close(self.io);
    var package_names: std.ArrayList([]u8) = .empty;
    defer Session.freeNames(self.allocator, &package_names);
    var iterator = dir.iterate();
    while (iterator.next(self.io) catch null) |entry| {
        if (entry.kind != .directory or !packages_mod.package_json.validName(entry.name)) continue;
        const copy = try self.allocator.dupe(u8, entry.name);
        errdefer self.allocator.free(copy);
        try package_names.append(self.allocator, copy);
    }
    std.mem.sort([]u8, package_names.items, {}, harness_ops.beforeByBytes);
    for (package_names.items) |name| {
        const folder = try std.fmt.allocPrint(self.allocator, "{s}/{s}/{s}", .{ packages_mod.install.folder, name, prefab_mod.folder });
        errdefer self.allocator.free(folder);
        try folders.append(self.allocator, folder);
    }
    return folders;
}

/// Add every instance entry in `folder/*.json` to `counts`.
fn countPrefabUses(self: *Session, folder: []const u8, counts: *std.StringHashMap(u32)) api.Error!void {
    var names = try self.listFiles(self.allocator, folder, ".json");
    defer Session.freeNames(self.allocator, &names);
    for (names.items) |name| {
        const rel = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ folder, name });
        defer self.allocator.free(rel);
        const bytes = self.project.readFile(self.allocator, rel, serialization.max_scene_bytes) catch continue;
        defer self.allocator.free(bytes);
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, bytes, .{}) catch continue;
        defer parsed.deinit();
        const document = formats.today(parsed.arena.allocator(), .scene, parsed.value) catch continue;
        try prefab_mod.countInstances(document, counts);
    }
}

/// Free a `listPrefabs` result.
pub fn freePrefabSummaries(allocator: Allocator, list: []const api.PrefabSummary) void {
    for (list) |summary| {
        allocator.free(summary.path);
        allocator.free(summary.name);
        allocator.free(summary.problem);
    }
    allocator.free(list);
}

/// Free a `makePrefab` result.
pub fn freeMadePrefab(allocator: Allocator, made: api.MadePrefab) void {
    allocator.free(made.path);
}

/// Free an `applyPrefab` result.
pub fn freeAppliedPrefab(allocator: Allocator, applied: api.AppliedPrefab) void {
    allocator.free(applied.path);
}

/// The `makePrefab` op: `Session.ops()` calls it through the vtable.
pub fn opMakePrefab(ctx: *anyopaque, allocator: Allocator, request: api.MakePrefabRequest) api.Error!api.MadePrefab {
    const self = from(ctx);
    if (!self.world.isAlive(request.entity)) return error.NotFound;
    if (self.play_state != .stopped) return fail("make_prefab", "stop the game first: a prefab is made from the scene, not from a moment of play", error.PlayInProgress);
    var buffer: [96]u8 = undefined;
    const path = request.path orelse prefab_mod.defaultPath(&buffer, self.world.getName(request.entity) orelse "prefab");
    try checkPrefabPath(self, "make_prefab", path, .write);
    if (self.project.exists(path)) return fail("make_prefab: already exists; a prefab is never overwritten (pick another name)", path, error.InvalidField);
    var diag = serialization.Diag{};
    var made = prefab_mod.makePrefab(self.allocator, &self.prefabs, &self.world, request.entity, path, &diag) catch |err| return failPrefab("make_prefab", err, &diag);
    defer made.deinit(self.allocator);
    try writePrefabFile(self, made.path, made.text);
    try prefab_mod.finishMake(&self.prefabs, &self.world, &made);
    const name = self.world.getName(request.entity) orelse "the entity";
    if (made.cleared > 0) log.warn("make_prefab: {d} reference(s) out of {s} point outside it; the prefab clears them and this instance keeps them", .{ made.cleared, name });
    log.info("made prefab {s} from {d} \"{s}\"", .{ made.path, request.entity, name });
    const path_copy = try allocator.dupe(u8, made.path);
    errdefer allocator.free(path_copy);
    if (request.checkpoint) prefabCheckpoint(self, "Made prefab {s} from {s}", .{ made.path, name });
    return .{ .path = path_copy, .entity = request.entity, .cleared = @intCast(made.cleared) };
}

/// The `instantiate` op: `Session.ops()` calls it through the vtable.
pub fn opInstantiate(ctx: *anyopaque, request: api.InstantiateRequest) api.Error!Entity {
    const self = from(ctx);
    try checkPrefabPath(self, "instantiate", request.path, .read);
    if (request.position) |position| {
        for (position) |lane| {
            if (!std.math.isFinite(lane)) return fail("instantiate", "the position must be finite numbers", error.InvalidField);
        }
    }
    if (request.parent) |parent| {
        if (!self.world.isAlive(parent)) return fail("instantiate", "the parent is not in the scene", error.NotFound);
    }
    var diag = serialization.Diag{};
    const root = prefab_mod.instantiate(self.allocator, &self.prefabs, &self.world, request.path, request.parent, request.name, &diag) catch |err| return failPrefab("instantiate", err, &diag);
    if (request.position) |position| {
        if (self.world.getComponent(root, components.Transform) == null) {
            self.world.setComponent(root, components.Transform, .{}) catch return error.OutOfMemory;
        }
        self.world.getComponentMut(root, components.Transform).?.position = math.vec3(position[0], position[1], position[2]);
        if (request.standing) standOnPoint(self, root, position);
    }
    // A package's prefab is never restyled on disk: its instance wears
    // the project's style as overrides (docs/RENDERING.md -> "Art styles").
    art_style_ops.styleNew(self, root, null);
    self.recordEvent(.spawn, root, "{}");
    const name = self.world.getName(root) orelse "";
    log.info("instanced {s} as {d} \"{s}\"", .{ request.path, root, name });
    if (request.checkpoint) prefabCheckpoint(self, "Added {s} from {s}", .{ name, request.path });
    return root;
}

/// **Stand `root` on `point`** (its parent's frame): lift it so the lowest
/// point of everything under it — meshes, colliders, a character's capsule
/// (`scene/footprint.zig`) — rests on the point, the way `importModel`
/// stands a dropped model on its measured bottom. Nothing with a size:
/// the root stays on the point.
fn standOnPoint(self: *Session, root: Entity, point: [3]f32) void {
    const lowest = footprint.lowestPoint(&self.world, root, modelMeasure(self)) orelse return;
    const parent = self.world.getParent(root);
    // The point is in the parent's frame; the feet are measured in the world's.
    const surface = if (parent) |above|
        math.mul(math.Vec{ point[0], point[1], point[2], 1 }, hierarchy.worldMatrix(&self.world, above))[1]
    else
        point[1];
    const lift = surface - lowest;
    if (parent == null) {
        self.world.getComponentMut(root, components.Transform).?.position[1] += lift;
        return;
    }
    var wanted = hierarchy.worldTransform(&self.world, root);
    wanted.position[1] += lift;
    const local = hierarchy.decompose(math.mul(wanted.toMat4(), zm.inverse(hierarchy.parentMatrix(&self.world, parent))));
    self.world.setComponent(root, components.Transform, local) catch {};
}

/// How a glTF mesh is measured when nothing in the world has measured it
/// yet — the file itself, with its import sidecar applied, the way the
/// renderer's cache loads it (`assets/cache.zig` → `modelBounds`).
pub fn modelMeasure(self: *Session) model_bounds.Lookup {
    return .{ .ctx = self, .boundsFn = measureModel };
}

fn measureModel(ctx: *anyopaque, reference: []const u8) ?gltf.Bounds {
    const self = from(ctx);
    const ref = asset_path_mod.parseRef(reference);
    const absolute = self.project.resolve(self.allocator, ref.path) catch return null;
    defer self.allocator.free(absolute);
    var model = gltf.loadFile(self.allocator, absolute, null) catch return null;
    defer model.deinit();
    model.applyImport(import_settings.read(self.allocator, &self.project, ref.path).modelImport()) catch return null;
    return model.boundsNamed(ref.fragment);
}

/// The `applyPrefab` op: `Session.ops()` calls it through the vtable.
pub fn opApplyPrefab(ctx: *anyopaque, allocator: Allocator, request: api.ApplyPrefabRequest) api.Error!api.AppliedPrefab {
    const self = from(ctx);
    if (!self.world.isAlive(request.entity)) return error.NotFound;
    if (self.play_state != .stopped) return fail("apply_prefab", "stop the game first: a prefab is written from the scene, not from a moment of play", error.PlayInProgress);
    var diag = serialization.Diag{};
    var applied = prefab_mod.applyPrefab(self.allocator, &self.prefabs, &self.world, request.entity, &diag) catch |err| return failPrefab("apply_prefab", err, &diag);
    defer applied.deinit(self.allocator);
    // A package's prefab is pinned by hash: writing the instance
    // into it would make the package a `check` error.
    if (isPackagePrefabPath(applied.path)) return fail(
        "apply_prefab: a package's prefab is not edited — keep the change as this instance's override, or make_prefab it into prefabs/ to make it the project's",
        applied.path,
        error.NotSupported,
    );
    // The instance came from the text in memory. A file broken by hand since
    // holds work that is nowhere else (`scene_guard.zig`'s rule).
    if (self.project.exists(applied.path)) {
        var on_disk = newPrefabLibrary(self);
        defer on_disk.deinit();
        var found = serialization.Diag{};
        if (on_disk.base(applied.path, &found)) |_| {} else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return fail("apply_prefab: not written: the prefab's file does not load, and writing it would replace it. Fix it first", if (found.message().len > 0) found.message() else applied.path, error.InvalidField);
        }
    }
    try writePrefabFile(self, applied.path, applied.text);
    var notes = prefab_mod.Notes.init(self.allocator);
    defer notes.deinit();
    prefab_mod.finishApply(&self.prefabs, &self.world, &applied, &diag, &notes) catch |err| return failPrefab("apply_prefab", err, &diag);
    logPrefabNotes(applied.path, &notes);
    const name = self.world.getName(applied.root) orelse "the instance";
    log.info("applied {s} to {s}; {d} other instance(s) follow", .{ name, applied.path, applied.reach() });
    const path_copy = try allocator.dupe(u8, applied.path);
    errdefer allocator.free(path_copy);
    if (request.checkpoint) prefabCheckpoint(self, "Applied {s} to {s}", .{ name, applied.path });
    return .{ .path = path_copy, .instances = @intCast(applied.reach()) };
}

/// The `revertOverrides` op: `Session.ops()` calls it through the vtable.
pub fn opRevertOverrides(ctx: *anyopaque, request: api.RevertOverridesRequest) api.Error!void {
    const self = from(ctx);
    if (!self.world.isAlive(request.entity)) return error.NotFound;
    var diag = serialization.Diag{};
    prefab_mod.revert(self.allocator, &self.prefabs, &self.world, .{
        .entity = request.entity,
        .component = request.component,
        .field = request.field,
    }, &diag) catch |err| return failPrefab("revert_overrides", err, &diag);
    const name = self.world.getName(request.entity) orelse "the entity";
    if (request.component == null and request.field != null) {
        log.info("reverted {s}'s name to its prefab's", .{name});
        if (request.checkpoint) prefabCheckpoint(self, "Reverted {s}'s name", .{name});
    } else if (request.field) |field| {
        log.info("reverted {s}'s {s}.{s} to its prefab", .{ name, request.component orelse "", field });
        if (request.checkpoint) prefabCheckpoint(self, "Reverted {s}'s {s}.{s}", .{ name, request.component orelse "", field });
    } else if (request.component) |component| {
        log.info("reverted {s}'s {s} to its prefab", .{ name, component });
        if (request.checkpoint) prefabCheckpoint(self, "Reverted {s}'s {s}", .{ name, component });
    } else {
        log.info("reverted {s} to its prefab", .{name});
        if (request.checkpoint) prefabCheckpoint(self, "Reverted {s} to its prefab", .{name});
    }
}
