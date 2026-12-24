//! **The bodies a session's characters fall with, by model** (docs/PHYSICS.md
//! → "A character that falls"): the body file beside a model read and put on
//! it once, and what the simulation asks of it every step worked out ahead:
//! which way the body faces, what each part is called to a script, which
//! parts swing when one is pushed, which joints another machine needs to see
//! the same fall.
//!
//! A model with no file beside it gets the body `body_fit.zig` fits to it, so
//! a `Ragdoll` works with nothing written. A file that will not read is
//! warned about once and the fitted one is used. Held by the animation's
//! `Library`, which holds the models.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const asset_path = @import("../assets/asset_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const rig_mod = @import("../animation/rig.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const skeleton_body = @import("skeleton_body.zig");
const body_plan = @import("body_plan.zig");
const body_fit = @import("body_fit.zig");
const log = @import("../util/log.zig").scoped(.physics);

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Rig = rig_mod.Rig;
const LooseNames = @import("../components/ragdoll.zig").LooseNames;
pub const max_parts = skeleton_body.max_parts;
pub const PartSet = body_plan.PartSet;

/// Most joints sent while a body falls.
pub const most_carrying = 6;
/// How near the ground a limb it stands on comes, as a share of the model's
/// size.
const ground_share: f32 = 0.08;

/// What a script calls the place a shot hit.
pub const Region = enum {
    hips,
    chest,
    head,
    left_arm,
    right_arm,
    left_leg,
    right_leg,
    tail,
    left_wing,
    right_wing,
    /// A limb of neither side, a tentacle.
    other,

    /// As a script and the agent read it.
    pub fn label(self: Region) []const u8 {
        return switch (self) {
            .hips => "hips",
            .chest => "chest",
            .head => "head",
            .left_arm => "left arm",
            .right_arm => "right arm",
            .left_leg => "left leg",
            .right_leg => "right leg",
            .tail => "tail",
            .left_wing => "left wing",
            .right_wing => "right wing",
            .other => "body",
        };
    }
};

/// One model's body, ready to simulate. Everything is in the model's frame at
/// rest, its import settings applied.
pub const Entry = struct {
    plan: body_plan.Plan,
    /// Every node's matrix at rest.
    rest: []math.Mat,
    /// What the file says it all weighs, kg, at the size it is meant to be
    /// drawn at: `unit` metres for each of its own.
    mass: f32,
    unit: f32 = 1,
    /// The way the model faces, its own left, and the way its belly does: a
    /// person's is its front, an animal's the ground.
    front: Vec,
    left: Vec,
    belly: Vec,
    /// The model's import settings: from the file's space to this frame.
    import_root: math.Mat,
    /// How high the pelvis's bone is over the lowest of the body.
    height: f32,
    /// The farthest any of it can be from the pelvis's bone, every joint
    /// stretched.
    reach: f32 = 0,
    /// The part its head is, or the last of its trunk with no head.
    crown: u8 = 0,
    regions: [max_parts]Region = @splat(.other),
    /// The parts that swing when this one is pushed: its limb from where it
    /// meets the trunk on, or the trunk above it.
    swings: [max_parts]PartSet = @splat(.empty),
    /// The parts whose joints carry the body, the heaviest first.
    carrying: [most_carrying]u8 = @splat(0),
    carrying_count: u8 = 0,
    /// The limbs that reach the ground as it stands at rest, each whole: a
    /// person's legs, all four of an animal's and the tail it drags.
    walks: PartSet = .empty,
    /// No file: the body was fitted.
    fitted: bool,
    /// Its limbs that got no part, a body having only so many
    /// (`body_fit.stiffLimbs`); 0 for one from a file.
    stiff: u32 = 0,
    /// The first of its bones, or of those between two of them, whose matrix no
    /// move, turn and size make (`gltf.Node.isSheared`): the model can't be
    /// drawn as this body lies.
    sheared: ?u32 = null,

    /// What its parts weigh beside what the file says, on a model drawn
    /// `scale` times its size: twice as big as it is meant to be is eight
    /// times as heavy, unless `told` says what the whole of it weighs, kg.
    pub fn heavier(self: *const Entry, told: f32, scale: f32) f32 {
        if (told > 0) return told / @max(self.mass, 1e-3);
        const bigger = scale / self.unit;
        return bigger * bigger * bigger;
    }

    /// Why this body can't stand in an entity's world matrix (`Frame.unfit`),
    /// isn't one at the size it has there, or has a bone that nothing turns;
    /// null when it can.
    pub fn unfit(self: *const Entry, matrix: math.Mat) ?[]const u8 {
        if (self.sheared != null) return "the model gives one of its bones a matrix that shears or is flat, which no body turns (zigame check names the bone)";
        if (body_plan.Frame.unfit(matrix)) |why| return why;
        const reach = self.reach * body_plan.Frame.of(matrix).scale;
        return if (reach <= body_plan.world_edge) null else "it is bigger than a world a body can be in";
    }

    /// Whether a ray (or a sphere of `radius`) along `direction` comes near
    /// enough to this body, drawn in `frame`, to meet it in any pose.
    pub fn isNear(self: *const Entry, frame: body_plan.Frame, origin: Vec, direction: Vec, max_distance: f32, radius: f32) bool {
        const length = math.length3(direction)[0];
        if (!(length > 1e-6)) return false;
        const way = direction / math.splat3(length);
        const middle = frame.point(self.plan.parts[0].origin);
        const along = std.math.clamp(math.dot3(middle - origin, way)[0], 0, max_distance);
        return math.length3(origin + way * math.splat3(along) - middle)[0] <= 1.5 * self.reach * frame.scale + radius;
    }

    /// The part `name` means on `model`: the one with that bone, the one that
    /// holds that bone (a finger is the hand's), or the first of what a hit
    /// calls a place of the body (`head`, `left arm`). Null for none.
    pub fn partNamed(self: *const Entry, model: *const gltf.Model, name: []const u8) ?u8 {
        const plan = &self.plan;
        if (plan.partNamed(model, name)) |part| return part;
        if (limb_ik.nodeNamed(model, name)) |node| {
            if (node < plan.part_of.len and plan.part_of[node] != body_plan.no_part) return plan.part_of[node];
        }
        for (self.regions[0..plan.count], 0..) |region, part| {
            if (std.ascii.eqlIgnoreCase(region.label(), name)) return @intCast(part);
        }
        return null;
    }

    /// The part one name of `Ragdoll.loose` means, and how loose it says.
    pub fn looseNamed(self: *const Entry, model: *const gltf.Model, named: LooseNames.Named) ?struct { part: u8, share: f32 } {
        if (self.partNamed(model, named.text)) |part| return .{ .part = part, .share = 1 };
        return .{ .part = self.partNamed(model, named.bone) orelse return null, .share = named.share };
    }

    pub fn deinit(self: *Entry, allocator: Allocator) void {
        self.plan.deinit(allocator);
        allocator.free(self.rest);
        self.* = undefined;
    }
};

/// Work out everything a session needs of `body` on `model`. Null when no
/// part of it is on the model. Caller `deinit`s.
pub fn entryOf(allocator: Allocator, model: *const gltf.Model, import_root: math.Mat, rig: *const Rig, body: *const skeleton_body.Body, fitted: bool) error{OutOfMemory}!?Entry {
    const rest = try body_plan.restOf(allocator, model, import_root);
    errdefer allocator.free(rest);
    var plan = try body_plan.put(allocator, model, rest, body, null);
    if (plan.count == 0) {
        plan.deinit(allocator);
        allocator.free(rest);
        return null;
    }
    var entry = Entry{
        .plan = plan,
        .rest = rest,
        .mass = 0,
        .front = rig.front,
        .left = rig.left,
        .belly = rig.front,
        .import_root = import_root,
        .height = 0,
        .fitted = fitted,
        .unit = body_fit.metresPerUnit(rig.size),
        .sheared = firstSheared(model, &plan),
    };
    for (plan.list()) |*part| entry.mass += part.mass;

    const trunk = rig.trunk;
    const along = rig.origin(if (rig.neck.len > 0) rig.neck[0] else trunk[trunk.len - 1]) - rig.origin(trunk[0]);
    if (math.length3(along)[0] > 0.02 * rig.size) {
        // Upright or level, whichever is nearer: a spine leans.
        const straight = if (@abs(along[1]) > @abs(math.dot3(along, rig.front)[0])) math.vec3_up else rig.front;
        entry.belly = math.cross3(rig.left, straight);
    }

    var lowest: f32 = std.math.inf(f32);
    const places = plan.atRest();
    for (plan.list(), 0..) |*part, index| lowest = @min(lowest, lowestOf(part, places[index], 1));
    entry.height = plan.parts[0].origin[1] - lowest;

    for (plan.list(), 0..) |*part, index| entry.regions[index] = regionOf(rig, part.bone);
    var stretched: [max_parts]f32 = @splat(0);
    for (plan.list(), 0..) |*part, index| {
        if (part.above != body_plan.no_part) {
            stretched[index] = stretched[part.above] + math.length3(part.origin - plan.parts[part.above].origin)[0];
        }
        entry.reach = @max(entry.reach, stretched[index] + part.farthest());
        const headed = entry.regions[entry.crown] == .head;
        switch (entry.regions[index]) {
            .head => entry.crown = @intCast(index),
            .chest => if (!headed) {
                entry.crown = @intCast(index);
            },
            else => {},
        }
    }
    for (0..plan.count) |index| {
        // Up to where the limb meets the trunk; a push on the trunk swings
        // everything above the hips.
        var top: u8 = @intCast(index);
        while (true) {
            const above = plan.parts[top].above;
            if (above == body_plan.no_part or above == 0) break;
            if (isTrunk(entry.regions[above]) and !isTrunk(entry.regions[index])) break;
            top = above;
        }
        if (top == 0) {
            for (plan.list(), 0..) |*other, other_index| {
                if (other.above == 0 and isTrunk(entry.regions[other_index])) entry.swings[index].setUnion(under(&plan, @intCast(other_index)));
            }
        } else entry.swings[index] = under(&plan, top);
    }
    for (plan.list(), 0..) |*part, index| {
        if (lowestOf(part, places[index], 1) - lowest > ground_share * rig.size) continue;
        if (isTrunk(entry.regions[index])) entry.walks.set(index) else entry.walks.setUnion(entry.swings[index]);
    }

    // The joints with the most hanging from them.
    var weights: [max_parts]f32 = @splat(0);
    var index: usize = plan.count;
    while (index > 1) {
        index -= 1;
        weights[index] += plan.parts[index].mass;
        weights[plan.parts[index].above] += weights[index];
    }
    while (entry.carrying_count < @min(most_carrying, plan.count - 1)) {
        var most: u8 = 0;
        for (1..plan.count) |part| {
            const taken = std.mem.indexOfScalar(u8, entry.carrying[0..entry.carrying_count], @intCast(part)) != null;
            if (!taken and (most == 0 or weights[part] > weights[most])) most = @intCast(part);
        }
        entry.carrying[entry.carrying_count] = most;
        entry.carrying_count += 1;
    }
    return entry;
}

/// The first bone of `plan`, or between two of its parts, that nothing turns.
fn firstSheared(model: *const gltf.Model, plan: *const body_plan.Plan) ?u32 {
    for (plan.list()) |*part| {
        const top: ?u32 = if (part.above == body_plan.no_part) model.nodes[part.bone].parent else plan.parts[part.above].bone;
        var walk: ?u32 = part.bone;
        var steps: u32 = 0;
        while (walk) |node| : (steps += 1) {
            if (node == top or steps > gltf.max_node_depth) break;
            if (model.nodes[node].isSheared()) return node;
            walk = model.nodes[node].parent;
        }
    }
    return null;
}

fn isTrunk(region: Region) bool {
    return region == .hips or region == .chest;
}

/// `top` and every part below it.
fn under(plan: *const body_plan.Plan, top: u8) PartSet {
    var out: PartSet = .empty;
    out.set(top);
    for (plan.list(), 0..) |*part, index| {
        if (part.above != body_plan.no_part and out.isSet(part.above)) out.set(index);
    }
    return out;
}

fn regionOf(rig: *const Rig, bone: u32) Region {
    const left = rig.sides[bone] == .left;
    return switch (rig.roles[bone]) {
        .pelvis => .hips,
        .spine, .chest => .chest,
        .neck, .head => .head,
        .collar, .upper_arm, .forearm, .hand => if (left) .left_arm else .right_arm,
        .thigh, .shin, .foot => if (left) .left_leg else .right_leg,
        .tail => .tail,
        .wing => if (left) .left_wing else .right_wing,
        else => .other,
    };
}

/// How low a part reaches where it is, its size times `scale`.
pub fn lowestOf(part: *const body_plan.Placed, place: body_plan.Place, scale: f32) f32 {
    const middle = place.point(part.middle * math.splat3(scale));
    const turn = math.qmul(part.turn, place.turn);
    const reach = switch (part.shape) {
        .sphere => part.radius,
        .capsule => part.radius + @abs(math.rotate(turn, math.vec3(0, part.half[1], 0))[1]),
        .box => @abs(math.rotate(turn, math.vec3(part.half[0], 0, 0))[1]) + @abs(math.rotate(turn, math.vec3(0, part.half[1], 0))[1]) +
            @abs(math.rotate(turn, math.vec3(0, 0, part.half[2]))[1]),
    };
    return middle[1] - reach * scale;
}

/// The bodies, by the file each is read from (the model's own path with
/// `skeleton_body.suffix` when it names none).
pub const Cache = struct {
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    /// Bodies that could not be had, so each warns once.
    failed: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *Cache, allocator: Allocator) void {
        self.clear(allocator);
        self.entries.deinit(allocator);
        self.failed.deinit(allocator);
    }

    /// Forget every body and every failure.
    pub fn clear(self: *Cache, allocator: Allocator) void {
        var entries = self.entries.iterator();
        while (entries.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
            allocator.destroy(entry.value_ptr.*);
        }
        self.entries.clearRetainingCapacity();
        var failures = self.failed.keyIterator();
        while (failures.next()) |key| allocator.free(key.*);
        self.failed.clearRetainingCapacity();
    }

    /// The file at `path` changed, a body's or its model's: forget what was
    /// made from it. Answers whether that was anything.
    pub fn invalidate(self: *Cache, allocator: Allocator, path: []const u8) bool {
        var found = false;
        var restart = true;
        while (restart) {
            restart = false;
            var entries = self.entries.iterator();
            while (entries.next()) |entry| {
                if (!isAbout(entry.key_ptr.*, path)) continue;
                const key = entry.key_ptr.*;
                const value = entry.value_ptr.*;
                self.entries.removeByPtr(entry.key_ptr);
                allocator.free(key);
                value.deinit(allocator);
                allocator.destroy(value);
                found = true;
                restart = true;
                break;
            }
        }
        restart = true;
        while (restart) {
            restart = false;
            var failures = self.failed.keyIterator();
            while (failures.next()) |key| {
                if (!isAbout(key.*, path)) continue;
                const text = key.*;
                self.failed.removeByPtr(key);
                allocator.free(text);
                restart = true;
                break;
            }
        }
        return found;
    }

    /// A key is `<file>\n<model>`.
    fn isAbout(key: []const u8, path: []const u8) bool {
        const cut = std.mem.indexOfScalar(u8, key, '\n') orelse return false;
        return std.mem.eql(u8, key[0..cut], path) or std.mem.eql(u8, key[cut + 1 ..], path);
    }

    /// The body `file` (empty: the one beside the model) on the model of
    /// `mesh`, read from under `root` or fitted the first time; null when the
    /// model has no skeleton to have one.
    pub fn get(self: *Cache, allocator: Allocator, root: []const u8, mesh: []const u8, file: []const u8, model: *const gltf.Model, import_root: math.Mat) ?*const Entry {
        const model_path = asset_path.parseRef(mesh).path;
        var beside_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = if (file.len > 0) file else skeleton_body.pathFor(&beside_buffer, model_path) orelse return null;
        var key_buffer: [2 * std.Io.Dir.max_path_bytes]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buffer, "{s}\n{s}", .{ path, model_path }) catch return null;
        if (self.entries.get(key)) |entry| return entry;
        if (self.failed.contains(key)) return null;
        const entry = load(allocator, root, path, model_path, file.len > 0, model, import_root) catch |err| {
            log.warn("{s}: no body to fall with ({s})", .{ model_path, @errorName(err) });
            self.noteFailure(allocator, key);
            return null;
        };
        const kept = allocator.dupe(u8, key) catch return discard(allocator, entry);
        self.entries.put(allocator, kept, entry) catch {
            allocator.free(kept);
            return discard(allocator, entry);
        };
        return entry;
    }

    fn discard(allocator: Allocator, entry: *Entry) ?*const Entry {
        entry.deinit(allocator);
        allocator.destroy(entry);
        return null;
    }

    fn noteFailure(self: *Cache, allocator: Allocator, key: []const u8) void {
        const kept = allocator.dupe(u8, key) catch return;
        self.failed.put(allocator, kept, {}) catch allocator.free(kept);
    }
};

const LoadError = error{ NoSkeleton, NothingOnTheModel, OutOfMemory };

fn load(allocator: Allocator, root: []const u8, path: []const u8, model_path: []const u8, asked: bool, model: *const gltf.Model, import_root: math.Mat) LoadError!*Entry {
    var rig = try rig_mod.of(allocator, model, import_root);
    defer rig.deinit();
    const body = try allocator.create(skeleton_body.Body);
    defer allocator.destroy(body);
    var made: ?Entry = null;
    if (try read(allocator, root, path, asked, body)) {
        made = try entryOf(allocator, model, import_root, &rig, body, false);
        if (made == null) log.warn("{s}: none of its bones is in {s}; one is fitted instead", .{ path, model_path });
    }
    if (made == null) {
        const fitted = try body_fit.fitRig(allocator, model, import_root, &rig, .{});
        body.* = fitted.body;
        made = try entryOf(allocator, model, import_root, &rig, body, true);
        if (made) |*entry| entry.stiff = fitted.stiff;
    }
    var entry = made orelse return error.NothingOnTheModel;
    errdefer entry.deinit(allocator);
    const kept = try allocator.create(Entry);
    kept.* = entry;
    return kept;
}

/// The file at `path` into `body`; false when there is none to use, said once
/// when that is a mistake.
fn read(allocator: Allocator, root: []const u8, path: []const u8, asked: bool, body: *skeleton_body.Body) error{OutOfMemory}!bool {
    if (root.len == 0) return false;
    const absolute = (try asset_path.joinUnder(allocator, root, path)) orelse {
        log.warn("{s}: outside the project; a body is fitted instead", .{path});
        return false;
    };
    defer allocator.free(absolute);
    const text = std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), absolute, allocator, .limited(skeleton_body.max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            // Nothing beside the model is the common case, not a mistake.
            if (asked or err != error.FileNotFound) log.warn("{s}: not read ({s}); a body is fitted instead", .{ path, @errorName(err) });
            return false;
        },
    };
    defer allocator.free(text);
    var diag: skeleton_body.Diag = .{};
    skeleton_body.parse(allocator, text, body, &diag) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        log.warn("{s}: {s}; a body is fitted instead", .{ path, diag.message() });
        return false;
    };
    return true;
}

test {
    _ = @import("body_cache_tests.zig");
}
