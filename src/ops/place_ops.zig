//! **`place`: a table of entities and prefab instances into one scene in one
//! call** (run 6, 2026-11-13: the agent built its levels and its screens by
//! writing `scenes/*.json` and `ui/*.json` with `python3` scripts, because a
//! level of forty trees was forty `instantiate_prefab` calls and the guide
//! said "prefer the files for anything larger than a field or two";
//! docs/GAME_QUALITY.md, docs/PROJECT_FORMAT.md → "Placing many at once").
//!
//! - **Through the scene and prefab passes.** A loaded scene is the live
//!   world: the rows are made in it and the scene is saved as `save_scene`
//!   saves it. A file that is not loaded (another level, a `ui/` screen) is
//!   read with `prefab.loadText` and written with `prefab.writeDocument`
//!   against a library of the project's prefabs, exactly as `duplicate_scene`
//!   reads one — so a prefab row is an instance entry in the file, never its
//!   expanded entities. A missing file under `scenes/` or `ui/` is made.
//! - **A group replaces itself.** With `group`, the rows are named
//!   `<group> 1`, `<group> 2`, …, and placing the group again first removes
//!   every root of that scene named `<group> <number>`: a re-run replaces its
//!   own entities and never a hand-placed one. (Not a folder entity: a parent
//!   holds at most 16 children.) `clear` empties the scene first instead.
//! - **All or nothing.** Every row is made before anything is removed; a row
//!   that fails takes back what the call made and answers `refused`, naming
//!   the row, so a typo costs one call and leaves the scene as it was.
//! - **One checkpoint**, `edit: Placed …`, for the whole table.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const prefab_mod = @import("../scene/prefab.zig");
const scene_set = @import("../scene/scene_set.zig");
const scene_files = @import("../project/scene_files.zig");
const footprint = @import("../scene/footprint.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const aim_ops = @import("aim_ops.zig");
const prefab_ops = @import("prefab_ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const scene_ops = @import("scene_ops.zig");
const art_style_ops = @import("art_style_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const zm = @import("zmath");

const Session = ops_mod.Session;
const World = world_mod.World;
const Entity = api.Entity;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

/// Most entities one call makes (rows and their children; a prefab's own
/// members are not counted).
pub const max_rows: usize = 2048;
/// How deep `children` nest.
pub const max_depth: usize = 8;
/// Longest group name: `<group> <number>` must fit an entity name.
pub const max_group_len: usize = world_mod.Name.max_len - 6;
/// The keys a row may have; any other is refused (a typo is not ignored).
pub const row_keys = [_][]const u8{ "name", "prefab", "position", "rotation", "scale", "look_at", "flat", "standing", "components", "children" };

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// The `place` op: `Session.ops()` calls it through the vtable.
pub fn opPlace(ctx: *anyopaque, allocator: Allocator, request: api.PlaceRequest) api.Error!api.Placed {
    const self = from(ctx);
    var result = api.Placed{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();

    if (self.play_state != .stopped) {
        result.refused = "stop the game first: place writes the scene, not a moment of play";
        return result;
    }
    if (request.group.len > max_group_len or std.mem.indexOfAny(u8, request.group, "\"\\") != null) {
        result.refused = try std.fmt.allocPrint(arena, "group: at most {d} characters, no quotes", .{max_group_len});
        return result;
    }
    const target = try arena.dupe(u8, if (request.scene.len > 0) request.scene else activeScene(self));
    result.scene = target;
    if (try refusePath(self, arena, target)) |why| {
        result.refused = why;
        return result;
    }
    const parsed = std.json.parseFromSlice(Value, arena, request.entities_json, .{}) catch {
        result.refused = "entities: not JSON (an array of rows)";
        return result;
    };
    if (parsed.value != .array) {
        result.refused = "entities: an array of rows, each {name, prefab, position, rotation, scale, look_at, flat, standing, components, children}";
        return result;
    }
    const rows = parsed.value.array.items;

    if (loadedSerial(self, target)) |serial| {
        try placeLive(self, arena, &result, rows, request, serial);
    } else {
        try placeInFile(self, arena, &result, rows, request);
    }
    if (result.refused.len > 0) return result;

    log.info("placed {d} row(s), {d} entities, in {s} ({d} removed first)", .{ result.rows, result.entities, target, result.removed });
    if (request.checkpoint) {
        const caption = if (request.group.len > 0)
            try std.fmt.allocPrint(arena, "Placed {d} {s} in {s}", .{ result.rows, request.group, target })
        else
            try std.fmt.allocPrint(arena, "Placed {d} entities in {s}", .{ result.rows, target });
        if (checkpoint_ops.opCheckpoint(self, self.allocator, .{ .summary = caption, .kind = .direct_edit })) |done| {
            result.commit = try arena.dupe(u8, done.commit);
            checkpoint_ops.freeCheckpointResult(self.allocator, done);
        } else |err| {
            log.warn("place: no checkpoint ({s}); the scene is written", .{@errorName(err)});
        }
    }
    return result;
}

/// The scene new entities go into: the active one of several, else the open one.
fn activeScene(self: *Session) []const u8 {
    if (self.scene_set.count > 0) return self.scene_set.pathOf(self.scene_set.active);
    return self.scene_path orelse self.project.defaultScenePath();
}

/// The serial of `path` when it is loaded in the live world.
fn loadedSerial(self: *Session, path: []const u8) ?scene_set.Serial {
    if (self.scene_set.indexOf(path)) |index| return self.scene_set.scenes[index].serial;
    if (self.scene_set.count == 0) {
        if (self.scene_path) |open| {
            if (scene_set.samePath(open, path)) return scene_set.base_serial;
        }
    }
    return null;
}

/// Why `path` is not a scene file `place` may write, or null.
fn refusePath(self: *Session, arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    _ = self;
    const shaped = std.mem.endsWith(u8, path, ".json") and path.len <= scene_set.max_path_len and
        std.mem.indexOfScalar(u8, path, '\\') == null and std.mem.indexOf(u8, path, "..") == null and
        !std.fs.path.isAbsolute(path);
    if (!shaped) return try std.fmt.allocPrint(arena, "scene: \"{s}\" is not a project scene file (scenes/<name>.json or ui/<name>.json)", .{path});
    // Only a scene or a screen, existing or not: an existing `prefabs/x.json`
    // (or a hash-pinned `packages/…` prefab, or `project.json`) was written
    // over with any number of roots (2026-11-18).
    if (!std.mem.startsWith(u8, path, "scenes/") and !std.mem.startsWith(u8, path, "ui/")) {
        return try std.fmt.allocPrint(arena, "scene: \"{s}\" is not under scenes/ or ui/; place writes scenes and screens only", .{path});
    }
    return null;
}

// ─── The two worlds ─────────────────────────────────────────────────────────

/// A loaded scene: the rows are made in the live world, the old group taken
/// out, and the scene saved as `save_scene` saves it.
fn placeLive(self: *Session, arena: Allocator, result: *api.Placed, rows: []const Value, request: api.PlaceRequest, serial: scene_set.Serial) api.Error!void {
    result.live = true;
    const several = !scene_ops.savesWholeWorld(self);
    const old = try oldRoots(arena, &self.world, request, if (several) Owner{ .set = &self.scene_set, .serial = serial } else null);
    var builder: Builder = .{ .session = self, .world = &self.world, .library = &self.prefabs, .arena = arena, .result = result, .measure = prefab_ops.modelMeasure(self) };
    const roots = try builder.build(rows, request.group);
    if (result.refused.len > 0) return;
    for (roots) |root| {
        // Into the scene asked for, not whichever is active.
        if (several and serial != self.scene_set.active) {
            self.world.setComponent(root, scene_set.SceneMember, .{ .scene = serial }) catch return error.OutOfMemory;
        }
        art_style_ops.styleNew(self, root, builder.named(root));
        self.recordEvent(.spawn, root, "{}");
    }
    for (old) |root| {
        self.recordEvent(.destroy, root, "{}");
        result.removed += destroyTree(&self.world, root);
    }
    result.roots = roots;
    try self.ops().saveScene(result.scene);
}

/// A file that is not loaded: read through the prefab passes, changed, and
/// written back through them. Not `expectWrite`: a shown screen of this file
/// rebuilds from it, as it does for any other write (docs/UI.md).
fn placeInFile(self: *Session, arena: Allocator, result: *api.Placed, rows: []const Value, request: api.PlaceRequest) api.Error!void {
    var library = scene_files.projectLibrary(self.allocator, &self.project, &self.registry);
    defer library.deinit();
    var world = World.init(self.allocator);
    defer world.deinit();
    const bytes = if (self.project.exists(result.scene))
        self.project.readFile(self.allocator, result.scene, serialization.max_scene_bytes) catch |err| {
            result.refused = try std.fmt.allocPrint(arena, "scene: {s} cannot be read ({s})", .{ result.scene, @errorName(err) });
            return;
        }
    else
        try scene_files.emptySceneJson(self.allocator, &self.registry);
    defer self.allocator.free(bytes);
    var diag = serialization.Diag{};
    prefab_mod.loadText(&library, &world, bytes, &diag, null) catch |err| {
        result.refused = try std.fmt.allocPrint(arena, "scene: {s} does not load: {s}", .{ result.scene, if (diag.message().len > 0) diag.message() else @errorName(err) });
        return;
    };
    const old = try oldRoots(arena, &world, request, null);
    var builder: Builder = .{ .session = self, .world = &world, .library = &library, .arena = arena, .result = result, .measure = prefab_ops.modelMeasure(self) };
    const roots = try builder.build(rows, request.group);
    if (result.refused.len > 0) return;
    for (old) |root| result.removed += destroyTree(&world, root);
    result.roots = roots;
    var notes = prefab_mod.Notes.init(self.allocator);
    defer notes.deinit();
    const text = try prefab_mod.writeDocument(self.allocator, &library, &world, &notes);
    defer self.allocator.free(text);
    for (notes.items()) |item| log.warn("{s}: {s}", .{ result.scene, item.message });
    if (text.len > serialization.max_scene_bytes) {
        result.refused = try std.fmt.allocPrint(arena, "scene: {s} would be {d} bytes, over the {d} a scene may be", .{ result.scene, text.len, serialization.max_scene_bytes });
        return;
    }
    const absolute = try self.resolveInside(result.scene);
    defer self.allocator.free(absolute);
    prefab_ops.writeSceneBytes(self.io, absolute, text) catch |err| {
        log.err("place: {s}: {s}", .{ result.scene, @errorName(err) });
        return error.IoFailed;
    };
}

/// Which loaded scene a live root belongs to (several scenes).
const Owner = struct { set: *const scene_set.SceneSet, serial: scene_set.Serial };

/// The roots `place` takes out before the rows go in: everything with
/// `clear`, else the group's last run (`<group> <number>`).
fn oldRoots(arena: Allocator, world: *World, request: api.PlaceRequest, owner: ?Owner) Allocator.Error![]Entity {
    var list: std.ArrayList(Entity) = .empty;
    if (!request.clear and request.group.len == 0) return list.items;
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        if (world.getParent(entity) != null) continue;
        if (owner) |scene| {
            if (scene_set.ownerOf(scene.set, world, entity) != scene.serial) continue;
        }
        if (request.clear or isGroupName(world.getName(entity) orelse "", request.group)) try list.append(arena, entity);
    }
    return list.items;
}

/// `name` is `<group> <digits>`.
pub fn isGroupName(name: []const u8, group: []const u8) bool {
    if (name.len < group.len + 2 or !std.mem.startsWith(u8, name, group) or name[group.len] != ' ') return false;
    for (name[group.len + 1 ..]) |char| {
        if (!std.ascii.isDigit(char)) return false;
    }
    return true;
}

/// Destroy `root` and everything under it; how many entities that was.
fn destroyTree(world: *World, root: Entity) usize {
    var children: [world_mod.Children.max_children]Entity = undefined;
    const list = world.getChildren(root) orelse &.{};
    const count = list.len;
    @memcpy(children[0..count], list);
    var total: usize = 1;
    for (children[0..count]) |child| total += destroyTree(world, child);
    world.destroyEntity(root);
    return total;
}

// ─── The rows ───────────────────────────────────────────────────────────────

const Builder = struct {
    session: *Session,
    world: *World,
    library: *prefab_mod.Library,
    arena: Allocator,
    result: *api.Placed,
    measure: @TypeOf(prefab_ops.modelMeasure(undefined)),
    /// Every root made so far: taken back when a row fails.
    made: std.ArrayList(Entity) = .empty,
    /// Each made root's `components` object, for the art style's pass.
    objects: std.AutoHashMapUnmanaged(Entity, std.json.ObjectMap) = .empty,
    /// Entities made, children included (the rows' own count).
    count: usize = 0,

    /// Make every row as a root; on a refusal, take back everything made.
    fn build(self: *Builder, rows: []const Value, group: []const u8) api.Error![]Entity {
        for (rows, 0..) |item, index| {
            var label_buffer: [32]u8 = undefined;
            const label = std.fmt.bufPrint(&label_buffer, "row {d}", .{index + 1}) catch "row";
            var name_buffer: [world_mod.Name.max_len + 1]u8 = undefined;
            const group_name: ?[]const u8 = if (group.len > 0)
                std.fmt.bufPrint(&name_buffer, "{s} {d}", .{ group, index + 1 }) catch unreachable
            else
                null;
            const root = (try self.row(item, null, group_name, label, 0)) orelse {
                self.takeBack();
                return &.{};
            };
            try self.made.append(self.arena, root);
            self.result.rows += 1;
        }
        self.result.entities = 0;
        for (self.made.items) |root| self.result.entities += subtreeSize(self.world, root);
        return self.made.items;
    }

    fn named(self: *const Builder, root: Entity) ?std.json.ObjectMap {
        return self.objects.get(root);
    }

    fn takeBack(self: *Builder) void {
        for (self.made.items) |root| _ = destroyTree(self.world, root);
        self.made.clearRetainingCapacity();
        self.result.rows = 0;
    }

    fn refuse(self: *Builder, comptime format: []const u8, args: anytype) api.Error!?Entity {
        self.result.refused = try std.fmt.allocPrint(self.arena, format, args);
        return null;
    }

    /// One row (and its children) under `parent`; null when refused, with
    /// whatever it made already destroyed.
    fn row(self: *Builder, value: Value, parent: ?Entity, group_name: ?[]const u8, label: []const u8, depth: usize) api.Error!?Entity {
        if (value != .object) return self.refuse("{s}: a row is an object", .{label});
        const object = value.object;
        var keys = object.iterator();
        while (keys.next()) |entry| {
            if (!isRowKey(entry.key_ptr.*)) return self.refuse("{s}: \"{s}\" is not a row key (name, prefab, position, rotation, scale, look_at, flat, standing, components, children)", .{ label, entry.key_ptr.* });
        }
        self.count += 1;
        if (self.count > max_rows) return self.refuse("{s}: at most {d} entities in one call", .{ label, max_rows });

        const own_name = try stringField(object, "name");
        if (group_name != null and own_name != null) return self.refuse("{s}: with group, rows are named \"<group> 1\", \"<group> 2\", ...; drop its name", .{label});
        const prefab = try stringField(object, "prefab");
        const name = group_name orelse own_name orelse (if (prefab == null) return self.refuse("{s}: give it a name (or a prefab)", .{label}) else null);

        const entity = if (prefab) |path| blk: {
            if (!prefabShaped(path)) return self.refuse("{s}: prefab \"{s}\" is not a prefabs/<name>.json path", .{ label, path });
            var diag = serialization.Diag{};
            break :blk prefab_mod.instantiate(self.session.allocator, self.library, self.world, path, parent, name, &diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.refuse("{s}: prefab {s}: {s}", .{ label, path, if (diag.message().len > 0) diag.message() else @errorName(err) }),
            };
        } else blk: {
            const made = self.world.createNamedEntity(name.?) catch return error.OutOfMemory;
            if (parent) |above| {
                self.world.setParent(made, above) catch |err| {
                    self.world.destroyEntity(made);
                    return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => self.refuse("{s}: its parent has {d} children already, the most one may have", .{ label, world_mod.Children.max_children }),
                    };
                };
            }
            break :blk made;
        };
        const made = (try self.fill(entity, object, label, depth)) orelse {
            _ = destroyTree(self.world, entity);
            return null;
        };
        if (object.get("components")) |given| {
            if (given == .object and parent == null) try self.objects.put(self.arena, made, given.object);
        }
        return made;
    }

    /// The row's components, transform, standing, aim and children on `entity`.
    fn fill(self: *Builder, entity: Entity, object: std.json.ObjectMap, label: []const u8, depth: usize) api.Error!?Entity {
        if (object.get("components")) |given| {
            if (given != .object) return self.refuse("{s}: components is an object of Component: {{fields}}", .{label});
            var iterator = given.object.iterator();
            while (iterator.next()) |entry| {
                const meta = self.session.registry.getMetaByName(entry.key_ptr.*) orelse
                    return self.refuse("{s}: unknown component \"{s}\" (get_schema lists them)", .{ label, entry.key_ptr.* });
                // A prefab's instance may have it already.
                const fresh = !self.world.hasComponentByMeta(entity, meta);
                const ptr = self.world.ensureComponentByMeta(entity, meta) catch return error.OutOfMemory;
                if (fresh) procgen_ops.startNew(meta, ptr);
                var diag = serialization.Diag{};
                serialization.applyComponentJsonRegistryDiag(&self.session.registry, meta, ptr, entry.value_ptr.*, &diag) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return self.refuse("{s}: {s}: {s}", .{ label, entry.key_ptr.*, if (diag.message().len > 0) diag.message() else @errorName(err) }),
                };
            }
        }
        const position = (try self.triple(object, "position", label)) orelse return null;
        const rotation = (try self.triple(object, "rotation", label)) orelse return null;
        const scale = (try self.scaleOf(object, label)) orelse return null;
        const look_at = (try self.triple(object, "look_at", label)) orelse return null;
        const flat = boolField(object, "flat");
        const standing = boolField(object, "standing");
        if (position.given or rotation.given or scale.given or look_at.given or standing) {
            if (self.world.getComponent(entity, components.Transform) == null) {
                self.world.setComponent(entity, components.Transform, .{}) catch return error.OutOfMemory;
            }
            const transform = self.world.getComponentMut(entity, components.Transform).?;
            if (position.given) transform.position = math.vec3(position.value[0], position.value[1], position.value[2]);
            if (rotation.given) transform.rotation = euler.quatFromDegrees(rotation.value);
            if (scale.given) transform.scale = math.vec3(scale.value[0], scale.value[1], scale.value[2]);
        }
        if (standing) {
            if (!position.given) return self.refuse("{s}: standing needs a position (the point on the ground it stands on)", .{label});
            standOn(self.world, entity, position.value, self.measure);
        }
        if (look_at.given) {
            _ = aim_ops.aimIn(self.world, entity, look_at.value, flat) catch
                return self.refuse("{s}: look_at is where it stands: there is no way to look", .{label});
        }
        if (object.get("children")) |children| {
            if (children != .array) return self.refuse("{s}: children is an array of rows", .{label});
            if (depth + 1 >= max_depth) return self.refuse("{s}: children nest at most {d} deep", .{ label, max_depth });
            for (children.array.items, 0..) |child, index| {
                var label_buffer: [96]u8 = undefined;
                const child_label = std.fmt.bufPrint(&label_buffer, "{s}.{d}", .{ label, index + 1 }) catch label;
                _ = (try self.row(child, entity, null, child_label, depth + 1)) orelse return null;
            }
        }
        return entity;
    }

    const Triple = struct { given: bool = false, value: [3]f32 = .{ 0, 0, 0 } };

    fn triple(self: *Builder, object: std.json.ObjectMap, key: []const u8, label: []const u8) api.Error!?Triple {
        const value = object.get(key) orelse return .{};
        const numbers = numbersOf(value) orelse return self.notTriple(label, key);
        if (numbers.len != 3) return self.notTriple(label, key);
        return .{ .given = true, .value = numbers.lanes };
    }

    fn notTriple(self: *Builder, label: []const u8, key: []const u8) api.Error!?Triple {
        _ = try self.refuse("{s}: {s} is three numbers [x, y, z]", .{ label, key });
        return null;
    }

    /// `scale`: one number for all three, or three.
    fn scaleOf(self: *Builder, object: std.json.ObjectMap, label: []const u8) api.Error!?Triple {
        const value = object.get("scale") orelse return .{};
        if (numberOf(value)) |uniform| {
            if (uniform > 0) return .{ .given = true, .value = .{ uniform, uniform, uniform } };
        } else if (numbersOf(value)) |numbers| {
            if (numbers.len == 3 and numbers.lanes[0] > 0 and numbers.lanes[1] > 0 and numbers.lanes[2] > 0) return .{ .given = true, .value = numbers.lanes };
        }
        _ = try self.refuse("{s}: scale is a number above 0, or three", .{label});
        return null;
    }
};

fn isRowKey(key: []const u8) bool {
    for (row_keys) |known| {
        if (std.mem.eql(u8, known, key)) return true;
    }
    return false;
}

fn prefabShaped(path: []const u8) bool {
    // A prefab is a file under prefabs/ (or a package's prefabs/), never
    // `scenes/main.json` or `project.json` linked as one.
    const in_prefabs = std.mem.startsWith(u8, path, "prefabs/") or
        (std.mem.startsWith(u8, path, "packages/") and std.mem.indexOf(u8, path, "/prefabs/") != null);
    return in_prefabs and std.mem.endsWith(u8, path, ".json") and path.len <= components.prefab_mod.max_source_len and
        std.mem.indexOfScalar(u8, path, '\\') == null and std.mem.indexOf(u8, path, "..") == null and
        !std.fs.path.isAbsolute(path);
}

fn stringField(object: std.json.ObjectMap, key: []const u8) error{}!?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string and value.string.len > 0) value.string else null;
}

fn boolField(object: std.json.ObjectMap, key: []const u8) bool {
    const value = object.get(key) orelse return false;
    return value == .bool and value.bool;
}

fn numberOf(value: Value) ?f32 {
    const number: f32 = switch (value) {
        .float => |float| @floatCast(float),
        .integer => |integer| @floatFromInt(integer),
        else => return null,
    };
    return if (std.math.isFinite(number)) number else null;
}

const Numbers = struct { lanes: [3]f32 = .{ 0, 0, 0 }, len: usize = 0 };

fn numbersOf(value: Value) ?Numbers {
    if (value != .array) return null;
    var numbers = Numbers{ .len = value.array.items.len };
    if (numbers.len != 3) return numbers;
    for (value.array.items, &numbers.lanes) |item, *lane| lane.* = numberOf(item) orelse return null;
    return numbers;
}

fn subtreeSize(world: *const World, root: Entity) usize {
    var total: usize = 1;
    for (world.getChildren(root) orelse &.{}) |child| total += subtreeSize(world, child);
    return total;
}

/// Lift `root` so its lowest point is on `point` (in its parent's frame), as
/// `instantiate_prefab --standing` does; nothing to measure leaves it be.
fn standOn(world: *World, root: Entity, point: [3]f32, measure: anytype) void {
    const lowest = footprint.lowestPoint(world, root, measure) orelse return;
    const parent = world.getParent(root);
    const surface = if (parent) |above|
        math.mul(math.Vec{ point[0], point[1], point[2], 1 }, hierarchy.worldMatrix(world, above))[1]
    else
        point[1];
    const lift = surface - lowest;
    if (parent == null) {
        world.getComponentMut(root, components.Transform).?.position[1] += lift;
        return;
    }
    var wanted = hierarchy.worldTransform(world, root);
    wanted.position[1] += lift;
    const local = hierarchy.decompose(math.mul(wanted.toMat4(), zm.inverse(hierarchy.parentMatrix(world, parent.?))));
    world.setComponent(root, components.Transform, local) catch {};
}

test {
    _ = @import("place_ops_tests.zig");
}
