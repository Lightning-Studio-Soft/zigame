//! **`pose_bones`** (docs/RENDERING.md → "Bones turned by hand"): turn a
//! skinned character's bones by hand over its clips or added to them
//! (`PosedBones`), take a limb over from IK or give it back without a jump
//! (`animation/limb_match.zig`), and keep the pose it stands in as a file every
//! clip player plays by name (`animation/pose_file.zig`). Whatever it did, it
//! answers how the character stands: what is turned by hand, and each bone
//! against what its joint allows.
//!
//! A refusal is an answer (`refused`), never an error, and changes nothing.
const std = @import("std");
const api = @import("api.zig");
const entity_ops = @import("entity_ops.zig");
const Session = @import("ops.zig").Session;
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const math = @import("../math/vec.zig");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const animation = @import("../animation/animation.zig");
const layer_names = @import("../animation/layer_names.zig");
const pose_mod = @import("../animation/pose.zig");
const log = @import("../util/log.zig").scoped(.animation);

const Allocator = std.mem.Allocator;
const Entity = world_mod.Entity;
const World = world_mod.World;
const LimbIk = components.LimbIk;
const PosedBones = components.PosedBones;
const Report = api.PoseBonesReport;
const Stringify = std.json.Stringify;
const pose_file = animation.pose_file;
const limb_ik = animation.limb_ik;

/// How deep under the entity asked for its skinned model is looked for.
const max_depth = 8;

/// `pose_bones`, the vtable entry.
pub fn opPoseBones(ctx: *anyopaque, allocator: Allocator, request: api.PoseBonesRequest) api.Error!Report {
    return run(@ptrCast(@alignCast(ctx)), allocator, request, .person);
}

/// `pose_bones` as the agent calls it (`Session.agentOps()`): while the game
/// plays, what it turns is turned in the world Stop restores as well.
pub fn opAgentPoseBones(ctx: *anyopaque, allocator: Allocator, request: api.PoseBonesRequest) api.Error!Report {
    return run(@ptrCast(@alignCast(ctx)), allocator, request, .agent);
}

fn run(session: *Session, allocator: Allocator, request: api.PoseBonesRequest, door: enum { person, agent }) api.Error!Report {
    var report = Report{ .arena = try api.newArena(allocator), .entity = request.entity };
    errdefer api.freeArena(report.arena);
    const arena = report.arena.allocator();
    const world = &session.world;
    answer: {
        if (!world.isAlive(request.entity)) {
            try onlyMemory(refuse(&report, "there is no entity {d}", .{request.entity}));
            break :answer;
        }
        const actor = actorOf(session, request.entity, 0) orelse {
            try onlyMemory(refuse(&report, "entity {d} draws no skinned model, and nothing under it does: only a character has bones to turn", .{request.entity}));
            break :answer;
        };
        report.entity = actor.entity;
        report.name = try arena.dupe(u8, world.getName(actor.entity) orelse "");
        report.model = try arena.dupe(u8, actor.path);
        report.file = try std.mem.concat(arena, u8, &.{ actor.path, pose_file.suffix });

        const before = Before.of(world, actor.entity);
        const asked = change(session, arena, &report, &actor, &request) catch |err| {
            before.putBack(world, actor.entity);
            report.changed = false;
            try onlyMemory(err);
            break :answer;
        };
        report.ok = true;
        if (door == .agent and report.changed) {
            const done = Done{ .scratch = arena, .entity = actor.entity, .mesh = try arena.dupe(u8, actor.mesh), .session = session, .request = &request, .before = &before, .asked = asked };
            try entity_ops.editSnapshot(session, actor.entity, .{ .pose_bones = &done });
        }
        // A pose that was kept made the model read anew.
        const now = actorOf(session, actor.entity, 0) orelse break :answer;
        try describe(session, arena, &report, &now, request.detail);
    }
    return report;
}

const Refusal = error{ Refused, OutOfMemory };

fn onlyMemory(err: Refusal) error{OutOfMemory}!void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
}

/// Say why not. What it returns is the error to return.
fn refuse(report: *Report, comptime format: []const u8, args: anytype) Refusal {
    report.refused = std.fmt.allocPrint(report.arena.allocator(), format, args) catch return error.OutOfMemory;
    return error.Refused;
}

/// A character: the entity whose `MeshRenderer` draws a model with a skin.
const Actor = struct {
    entity: Entity,
    entry: *const animation.library.Entry,
    /// `assets/hero.glb`, and the whole of what the renderer names.
    path: []const u8,
    mesh: []const u8,
};

/// `entity`, or the first one under it that is skinned.
fn actorOf(session: *Session, entity: Entity, depth: usize) ?Actor {
    const world = &session.world;
    if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
        const mesh = renderer.getMesh();
        if (asset_path.kindOf(asset_path.parseRef(mesh).path) == .gltf) {
            if (session.animation_library.get(mesh)) |entry| {
                if (entry.model.skins.len > 0) return .{ .entity = entity, .entry = entry, .path = asset_path.parseRef(mesh).path, .mesh = mesh };
            }
        }
    }
    if (depth >= max_depth) return null;
    for (world.getChildren(entity) orelse return null) |child| if (actorOf(session, child, depth + 1)) |found| return found;
    return null;
}

/// What a refusal half way puts back.
const Before = struct {
    posed: ?PosedBones,
    limbs: ?LimbIk,

    fn of(world: *const World, entity: Entity) Before {
        return .{
            .posed = if (world.getComponent(entity, PosedBones)) |posed| posed.* else null,
            .limbs = if (world.getComponent(entity, LimbIk)) |limbs| limbs.* else null,
        };
    }

    fn putBack(self: *const Before, world: *World, entity: Entity) void {
        if (self.posed) |posed| {
            if (world.getComponentMut(entity, PosedBones)) |there| there.* = posed;
        } else if (world.hasComponent(entity, PosedBones)) world.removeComponent(entity, PosedBones);
        if (self.limbs) |limbs| if (world.getComponentMut(entity, LimbIk)) |there| {
            there.* = limbs;
        };
    }
};

/// What an agent's request did to a character of the running game, for the
/// scene that Stop goes back to (`entity_ops.editSnapshot`).
pub const Done = struct {
    session: *Session,
    scratch: Allocator,
    entity: Entity,
    mesh: []const u8,
    request: *const api.PoseBonesRequest,
    /// The running game's before it, and the bones it names.
    before: *const Before,
    asked: []const Asked,

    /// Do it to the same character of `scene`, at once: the bones it turned
    /// stand there as they come to stand in the running game. A limb that takes
    /// its bones back holds on where the scene has it, since the character may
    /// have walked since.
    pub fn again(self: *const Done, scene: *World) error{OutOfMemory}!void {
        if (self.request.release_all) {
            if (scene.getComponentMut(self.entity, PosedBones)) |posed| posed.releaseAll(0);
        }
        if (self.request.limb.len > 0) try self.handOver(scene);
        var posed = if (scene.getComponent(self.entity, PosedBones)) |there| there.* else PosedBones{};
        const now: PosedBones = if (self.session.world.getComponent(self.entity, PosedBones)) |there| there.* else .{};
        const was: PosedBones = self.before.posed orelse .{};
        for (now.list()) |*row| {
            if (row.leaves or !(self.names(row.getBone()) or differs(was.find(row.getBone()), row))) continue;
            // One too many for the scene stays the running game's.
            posed.set(row.getBone(), .{
                .mode = row.mode,
                .turn = .{ row.turn[0], row.turn[1], row.turn[2] },
                .move = .{ row.move[0], row.move[1], row.move[2] },
                .weight = row.weight,
            }, 0) catch continue;
        }
        for (was.list()) |*row| if (!row.leaves and now.find(row.getBone()) == null) {
            _ = posed.release(row.getBone(), 0);
        };
        for (self.asked) |*one| if (one.gone) {
            _ = posed.release(one.bone, 0);
        };
        if (self.asked.len > 0) posed.enabled = true;
        if (posed.list().len == 0 and !scene.hasComponent(self.entity, PosedBones)) return;
        scene.setComponent(self.entity, PosedBones, posed) catch return error.OutOfMemory;
    }

    fn names(self: *const Done, bone: []const u8) bool {
        for (self.asked) |*one| if (std.mem.eql(u8, one.bone, bone)) return true;
        return false;
    }

    /// The limb lets go of its bones, or takes them, as it did in the game.
    fn handOver(self: *const Done, scene: *World) error{OutOfMemory}!void {
        const ik = scene.getComponentMut(self.entity, LimbIk) orelse return;
        const index = limbIn(ik, self.request.limb) orelse return;
        if (self.request.to == .fk) {
            ik.limbs[index].release();
            ik.limbs[index].shown = 0;
            return;
        }
        const entry = self.session.animation_library.get(self.mesh) orelse return;
        animation.limb_match.match(self.scratch, scene, self.entity, entry, index, .ik, 0) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }
};

/// Whether `row` has its bone stand otherwise than `before` had it.
fn differs(before: ?*const components.PosedBone, row: *const components.PosedBone) bool {
    const was = before orelse return true;
    return was.mode != row.mode or was.weight != row.weight or @reduce(.Or, was.turn != row.turn) or @reduce(.Or, was.move != row.move);
}

/// Do what is asked of `actor`. Answers the bones it names.
fn change(session: *Session, arena: Allocator, report: *Report, actor: *const Actor, request: *const api.PoseBonesRequest) Refusal![]const Asked {
    const world = &session.world;
    const model = &actor.entry.model;
    if (request.ease) |seconds| if (!(seconds >= 0 and seconds <= 60)) return refuse(report, "ease is seconds, 0 to 60", .{});
    if ((request.ease orelse 0) > 0 and request.save_as.len > 0) return refuse(report, "a pose is kept as it stands, and with an ease it isn't there yet: turn the bones first, keep the pose after", .{});
    // Nothing moves on while the game is stopped: there it is at once.
    const given: ?f32 = if (session.play_state == .stopped) 0 else request.ease;
    const ease = given orelse 0;
    const asked = try turnsIn(arena, report, model, actor.path, request.bones_json);

    if (request.release_all) if (world.getComponentMut(actor.entity, PosedBones)) |posed| {
        report.changed = report.changed or posed.list().len > 0;
        posed.releaseAll(ease);
    };
    if (request.limb.len > 0) {
        const ik = world.getComponent(actor.entity, LimbIk) orelse return refuse(report, "{s} has no LimbIk, so it has no limb to hand over", .{report.name});
        const index = limbIn(ik, request.limb) orelse {
            var names: std.ArrayList(u8) = .empty;
            for (ik.list(), 1..) |*limb, number| try names.print(arena, "{s}{s}", .{ if (number > 1) ", " else "", if (limb.name_len > 0) limb.getName() else limb.getBone() });
            return refuse(report, "its LimbIk has no limb \"{s}\" (it has: {s})", .{ request.limb, names.items });
        };
        animation.limb_match.match(arena, world, actor.entity, actor.entry, index, if (request.to == .fk) .fk else .ik, given) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SwitchedOff => refuse(report, "its LimbIk or its PosedBones is switched off (enabled is false), so what it holds isn't drawn: turn it on first", .{}),
            error.TooManyBones, error.NameTooLong => |why| refuse(report, "limb \"{s}\": {s}", .{ request.limb, components.posed_bones_mod.whyNot(why) }),
            error.NoLimb, error.NoBone => refuse(report, "limb \"{s}\" isn't in {s}: zigame check says why", .{ request.limb, actor.path }),
        };
        report.changed = true;
    }
    if (asked.len > 0) {
        var posed = if (world.getComponent(actor.entity, PosedBones)) |there| there.* else PosedBones{};
        for (asked) |*one| {
            if (one.gone) {
                _ = posed.release(one.bone, ease);
                continue;
            }
            // What isn't said stays as it is.
            const has: components.PosedBone = if (posed.find(one.bone)) |row| row.* else .{};
            posed.set(one.bone, .{
                .mode = one.mode orelse has.mode,
                .turn = one.turn orelse .{ has.turn[0], has.turn[1], has.turn[2] },
                .move = one.move orelse .{ has.move[0], has.move[1], has.move[2] },
                .weight = one.weight orelse has.weight,
            }, ease) catch |err| return refuse(report, "{s}: {s}", .{ one.bone, components.posed_bones_mod.whyNot(err) });
        }
        posed.enabled = true;
        world.setComponent(actor.entity, PosedBones, posed) catch return error.OutOfMemory;
        report.changed = true;
    }
    if (request.save_as.len > 0) try keep(session, arena, report, actor, request.save_as, request.checkpoint);
    return asked;
}

/// Which limb of `ik` a name, a bone or a number from 1 means.
fn limbIn(ik: *const LimbIk, name: []const u8) ?usize {
    for (ik.list(), 0..) |*limb, index| if (std.mem.eql(u8, limb.getName(), name)) return index;
    for (ik.list(), 0..) |*limb, index| if (std.mem.eql(u8, limb.getBone(), name)) return index;
    const number = std.fmt.parseInt(usize, name, 10) catch return null;
    return if (number >= 1 and number <= ik.list().len) number - 1 else null;
}

/// One bone of `bones_json`.
const Asked = struct {
    bone: []const u8,
    gone: bool = false,
    turn: ?[3]f32 = null,
    move: ?[3]f32 = null,
    mode: ?components.BoneMode = null,
    weight: ?f32 = null,
};

const bones_shape = "bones is {\"Head\": [0, 20, 0]}: a bone and its degrees about the model's axes (X its left, Y up, Z the way it faces), or {\"turn\", \"move\", \"mode\": \"over\" or \"add\", \"weight\"}, or null to let it go";

fn turnsIn(arena: Allocator, report: *Report, model: *const gltf.Model, path: []const u8, text: []const u8) Refusal![]const Asked {
    if (text.len == 0) return &.{};
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return refuse(report, "{s}", .{bones_shape});
    };
    if (root != .object) return refuse(report, "{s}", .{bones_shape});
    const out = try arena.alloc(Asked, root.object.count());
    var entries = root.object.iterator();
    var count: usize = 0;
    while (entries.next()) |entry| : (count += 1) {
        const bone = entry.key_ptr.*;
        out[count] = .{ .bone = bone };
        if (limb_ik.nodeNamed(model, bone) == null) {
            if (layer_names.nearestBone(model, bone)) |near| return refuse(report, "{s} has no bone \"{s}\" (did you mean \"{s}\"?)", .{ path, bone, near });
            return refuse(report, "{s} has no bone \"{s}\"", .{ path, bone });
        }
        switch (entry.value_ptr.*) {
            .null => out[count].gone = true,
            .array => out[count].turn = lanesIn(entry.value_ptr.*, 3600) orelse {
                return refuse(report, "\"{s}\": a turn is three numbers, degrees", .{bone});
            },
            .object => |fields| try fieldsIn(report, &out[count], fields),
            else => return refuse(report, "\"{s}\": {s}", .{ bone, bones_shape }),
        }
    }
    return out;
}

fn fieldsIn(report: *Report, out: *Asked, fields: std.json.ObjectMap) Refusal!void {
    var each = fields.iterator();
    while (each.next()) |field| {
        const key = field.key_ptr.*;
        const value = field.value_ptr.*;
        if (std.mem.eql(u8, key, "turn")) {
            out.turn = lanesIn(value, 3600) orelse return refuse(report, "\"{s}\": \"turn\" is three numbers, degrees", .{out.bone});
        } else if (std.mem.eql(u8, key, "move")) {
            out.move = lanesIn(value, 1000) orelse return refuse(report, "\"{s}\": \"move\" is three numbers, metres", .{out.bone});
        } else if (std.mem.eql(u8, key, "mode")) {
            const name = if (value == .string) value.string else "";
            out.mode = std.meta.stringToEnum(components.BoneMode, name) orelse return refuse(report, "\"{s}\": \"mode\" is \"over\" (in the clip's place) or \"add\" (on top of it)", .{out.bone});
        } else if (std.mem.eql(u8, key, "weight")) {
            const weight = numberIn(value) orelse -1;
            if (!(weight >= 0 and weight <= 1)) return refuse(report, "\"{s}\": \"weight\" is 0 (the clip) to 1", .{out.bone});
            out.weight = weight;
        } else return refuse(report, "\"{s}\" has turn, move, mode and weight, and no \"{s}\"", .{ out.bone, key });
    }
}

fn lanesIn(value: std.json.Value, most: f32) ?[3]f32 {
    if (value != .array or value.array.items.len != 3) return null;
    var out: [3]f32 = undefined;
    for (value.array.items, &out) |item, *lane| {
        lane.* = numberIn(item) orelse return null;
        if (!(@abs(lane.*) <= most)) return null;
    }
    return out;
}

fn numberIn(value: std.json.Value) ?f32 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| @floatCast(number),
        else => null,
    };
}

/// The pose `actor` is drawn in, the physics' part in it included.
fn drawnPose(session: *Session, arena: Allocator, actor: *const Actor) error{OutOfMemory}!pose_mod.Pose {
    const model = &actor.entry.model;
    const plan = animation.layers.planOf(arena, &session.world, actor.entity, model) orelse animation.Plan{ .base = .{} };
    return animation.layers.evaluate(arena, model, &plan) catch return error.OutOfMemory;
}

/// Keep the pose it stands in as `name`, over one of that name.
fn keep(session: *Session, arena: Allocator, report: *Report, actor: *const Actor, name: []const u8, checkpoint: bool) Refusal!void {
    const model = &actor.entry.model;
    if (name.len > pose_file.max_name or !std.unicode.utf8ValidateSlice(name)) return refuse(report, "a pose's name has 1 to {d} letters", .{pose_file.max_name});
    if (model.findAnimation(name)) |clip| if (clip.source == .model) {
        return refuse(report, "\"{s}\" is a clip of {s} already, and that is what would play: give the pose another name", .{ name, actor.path });
    };
    const kept = try posesIn(session, arena, report);
    const drawn = try drawnPose(session, arena, actor);
    var poses: std.ArrayList(pose_file.Pose) = .empty;
    try poses.appendSlice(arena, kept);
    const new = pose_file.Pose{ .name = name, .bones = try pose_file.bonesOf(arena, model, &drawn) };
    for (poses.items) |*there| {
        if (!std.mem.eql(u8, there.name, name)) continue;
        there.* = new;
        break;
    } else {
        if (poses.items.len >= pose_file.max_poses) return refuse(report, "{s} holds {d} poses, and that is the most", .{ report.file, pose_file.max_poses });
        try poses.append(arena, new);
    }
    session.project.writeFile(report.file, try pose_file.encode(arena, poses.items)) catch |err| return switch (err) {
        error.ReadOnlyProject => refuse(report, "this project is open read-only", .{}),
        error.OutOfMemory => error.OutOfMemory,
        else => refuse(report, "{s} could not be written ({s})", .{ report.file, @errorName(err) }),
    };
    report.saved = true;
    // It plays by its name from the next frame on.
    session.onAssetChanged(report.file, .modified);
    log.info("pose_bones: kept \"{s}\" in {s} ({d} bones)", .{ name, report.file, new.bones.len });
    if (!checkpoint) return;
    const caption = try std.fmt.allocPrint(arena, "Kept the pose \"{s}\" of {s}", .{ name, report.model });
    const done = session.ops().checkpoint(session.allocator, .{ .summary = caption, .kind = .direct_edit }) catch |err| {
        log.warn("pose_bones: no checkpoint ({s}); the file is still there", .{@errorName(err)});
        return;
    };
    Session.freeCheckpointResult(session.allocator, done);
}

/// The poses in the model's file; none when it has none.
fn posesIn(session: *Session, arena: Allocator, report: *Report) Refusal![]const pose_file.Pose {
    if (!session.project.exists(report.file)) return &.{};
    const text = session.project.readFile(arena, report.file, pose_file.max_bytes) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return refuse(report, "{s} cannot be read ({s})", .{ report.file, @errorName(err) });
    };
    var problem: pose_file.Problem = .{};
    // The report's arena holds it: nothing of it is freed on its own.
    const file = pose_file.parse(arena, text, &problem) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return refuse(report, "{s} is not as it should be ({s}{s}{s}): correct it first, so no pose in it is lost", .{ report.file, problem.where(), if (problem.where().len > 0) ": " else "", problem.what });
    };
    if (file.unknown) |unknown| return refuse(report, "{s} has {s}, which this zigame doesn't know and writing the file would lose: correct it, or use the zigame that wrote it", .{ report.file, unknown.where });
    return file.poses;
}

/// Fill the report from how the character stands.
fn describe(session: *Session, arena: Allocator, report: *Report, actor: *const Actor, detail: bool) error{OutOfMemory}!void {
    const world = &session.world;
    const model = &actor.entry.model;
    var names: std.ArrayList([]const u8) = .empty;
    for (model.animations) |*clip| if (clip.source == .pose) try names.append(arena, try arena.dupe(u8, clip.name));
    report.poses = names.items;

    const posed: []const components.PosedBone = if (world.getComponent(actor.entity, PosedBones)) |there| (if (there.enabled) there.list() else &.{}) else &.{};
    const turned = try arena.alloc(api.TurnedBone, posed.len);
    for (turned, posed) |*out, *row| out.* = .{
        .bone = try arena.dupe(u8, row.getBone()),
        .adds = row.mode == .add,
        .turn = .{ row.turn[0], row.turn[1], row.turn[2] },
        .move = .{ row.move[0], row.move[1], row.move[2] },
        .weight = row.weight,
        .left = row.left,
        .leaves = row.leaves,
    };
    report.turned = turned;

    const pose = try drawnPose(session, arena, actor);
    const joints = try arena.alloc(bool, model.nodes.len);
    @memset(joints, false);
    for (model.skins) |*skin| for (skin.joints) |joint| {
        if (joint < joints.len) joints[joint] = true;
    };
    const past = try arena.alloc(f32, model.nodes.len);
    @memset(past, 0);
    const parts = try arena.alloc(bool, model.nodes.len);
    @memset(parts, false);
    try pastJoints(session, arena, actor, &pose, parts, past);

    var bones: std.ArrayList(api.StandingBone) = .empty;
    for (model.nodes, 0..) |*node, index| {
        if (!joints[index] or node.name.len == 0) continue;
        report.bone_count += 1;
        const by_hand = for (posed) |*row| {
            if (std.mem.eql(u8, row.getBone(), node.name)) break true;
        } else false;
        if (!detail and !parts[index] and !by_hand) continue;
        const stands = animation.rest_frame.standing(model, &pose, @intCast(index));
        try bones.append(arena, .{ .bone = try arena.dupe(u8, node.name), .turn = stands.turn, .move = stands.move, .past = past[index] });
    }
    report.bones = bones.items;
}

/// Which bones a part of the model's body hangs on, and how far each is past
/// what its joint allows, degrees.
fn pastJoints(session: *Session, arena: Allocator, actor: *const Actor, pose: *const pose_mod.Pose, parts: []bool, past: []f32) error{OutOfMemory}!void {
    const file = if (session.world.getComponent(actor.entity, components.Ragdoll)) |ragdoll| ragdoll.getBody() else "";
    const body = session.animation_library.body(actor.mesh, file) orelse return;
    const drawn = limb_ik.worldOf(arena, &actor.entry.model, pose) catch return error.OutOfMemory;
    for (drawn) |*matrix| matrix.* = math.mul(matrix.*, body.import_root);
    const places = body.plan.inPose(body.rest, drawn);
    for (body.plan.list(), 0..) |*part, index| {
        parts[part.bone] = true;
        const bent = body.plan.bentIn(&places, index);
        for ([_]f32{ bent.bend, bent.side, bent.twist }, [_][2]f32{ part.joint.bend, part.joint.side, part.joint.twist }) |angle, range| {
            past[part.bone] = @max(past[part.bone], std.math.radiansToDegrees(@max(angle - range[1], range[0] - angle)));
        }
    }
}

/// How many characters of rows an answer has without `detail` (a tool's answer
/// stays under `mcp/answer_budget.zig`'s ceiling), and of the poses' names: a
/// file may hold 128 of them.
const rows_chars = 2_600;
const names_chars = 600;

/// The lines `zigame scene <dir> bones` prints and the tool answers.
pub fn writeText(writer: *std.Io.Writer, report: *const Report, detail: bool) std.Io.Writer.Error!void {
    try writer.print("{s} (entity {d}), {s}: {d} bone{s} turned by hand\n", .{ report.name, report.entity, report.model, report.turned.len, if (report.turned.len == 1) "" else "s" });
    var room: usize = if (detail) std.math.maxInt(usize) else rows_chars;
    var buffer: [512]u8 = undefined;
    for (report.turned, 0..) |*row, index| {
        const line = lineOf(&buffer, turnedLine, row);
        if (line.len > room) {
            try writer.print("  and {d} more (detail lists them)\n", .{report.turned.len - index});
            break;
        }
        room -= line.len;
        try writer.writeAll(line);
    }
    if (report.poses.len > 0) {
        try writer.print("poses in {s}, played by name like a clip:", .{report.file});
        var written: usize = 0;
        for (report.poses, 0..) |name, index| {
            if (!detail and written > names_chars) {
                try writer.print(" and {d} more (detail names them)", .{report.poses.len - index});
                break;
            }
            try writer.print("{s} \"{s}\"", .{ if (index > 0) "," else "", name });
            written += name.len + 4;
        }
        try writer.writeByte('\n');
    }
    try writer.writeAll("how each bone stands, in degrees from rest about the model's axes (X its left, Y up, Z the way it faces):\n");
    const shown = for (report.bones, 0..) |*bone, index| {
        const line = lineOf(&buffer, boneLine, bone);
        if (line.len > room) break index;
        room -= line.len;
        try writer.writeAll(line);
    } else report.bones.len;
    if (report.bone_count > shown) try writer.print("{d} of its {d} bones: detail shows the rest\n", .{ shown, report.bone_count });
}

/// What `write` says of `row`, in `buffer` (cut there, which no name is long
/// enough for).
fn lineOf(buffer: []u8, comptime write: anytype, row: anytype) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    write(&writer, row) catch {};
    return writer.buffered();
}

fn turnedLine(writer: *std.Io.Writer, row: *const api.TurnedBone) std.Io.Writer.Error!void {
    try writer.print("  {s}: {s} ", .{ row.bone, if (row.adds) "add" else "over" });
    try writeLanes(writer, row.turn);
    if (row.move[0] != 0 or row.move[1] != 0 or row.move[2] != 0) {
        try writer.writeAll(", moved ");
        try writeLanes(writer, row.move);
        try writer.writeAll(" m");
    }
    if (row.leaves) {
        try writer.print(", let go, gone in {d:.2} s", .{row.left});
    } else {
        if (row.weight != 1) try writer.print(", weight {d}", .{rounded(row.weight)});
        if (row.left > 0) try writer.print(", there in {d:.2} s", .{row.left});
    }
    try writer.writeByte('\n');
}

fn boneLine(writer: *std.Io.Writer, bone: *const api.StandingBone) std.Io.Writer.Error!void {
    try writer.print("  {s} ", .{bone.bone});
    try writeLanes(writer, bone.turn);
    if (@max(@abs(bone.move[0]), @abs(bone.move[1]), @abs(bone.move[2])) > 5e-4) {
        try writer.writeAll(", moved ");
        try writeLanes(writer, bone.move);
        try writer.writeAll(" m");
    }
    if (bone.past > 1) try writer.print(", {d:.0} past what its joint allows", .{bone.past});
    try writer.writeByte('\n');
}

fn writeLanes(writer: *std.Io.Writer, lanes: [3]f32) std.Io.Writer.Error!void {
    try writer.print("[{d}, {d}, {d}]", .{ rounded(lanes[0]), rounded(lanes[1]), rounded(lanes[2]) });
}

/// The report as JSON (`--json`).
pub fn writeJson(json: *Stringify, report: *const Report) Stringify.Error!void {
    try json.beginObject();
    inline for (.{ "ok", "refused", "entity", "name", "model", "file", "saved", "poses", "bone_count" }) |field| {
        try json.objectField(field);
        try json.write(@field(report, field));
    }
    try json.objectField("turned");
    try json.beginArray();
    for (report.turned) |*row| {
        try json.beginObject();
        try json.objectField("bone");
        try json.write(row.bone);
        try json.objectField("mode");
        try json.write(if (row.adds) "add" else "over");
        try writeVector(json, "turn", row.turn);
        try writeVector(json, "move", row.move);
        try json.objectField("weight");
        try json.write(rounded(row.weight));
        try json.objectField("left");
        try json.write(rounded(row.left));
        try json.objectField("leaves");
        try json.write(row.leaves);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("bones");
    try json.beginArray();
    for (report.bones) |*bone| {
        try json.beginObject();
        try json.objectField("bone");
        try json.write(bone.bone);
        try writeVector(json, "turn", bone.turn);
        try writeVector(json, "move", bone.move);
        try json.objectField("past");
        try json.write(rounded(bone.past));
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

fn writeVector(json: *Stringify, name: []const u8, lanes: [3]f32) Stringify.Error!void {
    try json.objectField(name);
    try json.beginArray();
    for (lanes) |lane| try json.write(rounded(lane));
    try json.endArray();
}

/// To a thousandth, and never `-0`.
fn rounded(value: f32) f64 {
    const out = @round(@as(f64, value) * 1000.0) / 1000.0;
    return if (out == 0) 0 else out;
}

test {
    _ = @import("pose_ops_tests.zig");
}
