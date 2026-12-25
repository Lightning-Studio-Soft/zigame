//! Fuzz target: a character's body file (`<model>.glb.body.json`,
//! `physics/skeleton_body.zig`) — what makes a skinned character fall, and
//! what `zigame check` reads. What parses is put on a small skeleton the way
//! the simulation puts it, and must come out as one body: every part after the
//! one it hangs from, every number finite, every bone with the part it goes
//! with. Each mistake found has its sentence and its line. Encoded and read
//! again, the file gives the same bytes.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const gltf = @import("../../assets/gltf.zig");
const math = @import("../../math/vec.zig");
const skeleton_body = @import("../../physics/skeleton_body.zig");
const body_plan = @import("../../physics/body_plan.zig");
const body_words = @import("../../physics/body_words.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const Body = skeleton_body.Body;

/// A character's `*.body.json` (`physics/skeleton_body.zig`).
pub const target = Target{
    .name = "skeleton_body",
    .format = .json,
    .run = runBody,
    .dictionary = &.{
        "parts",   "ignore",  "bone",      "shape",
        "capsule", "box",     "sphere",    "from",
        "to",      "radius",  "width",     "depth",
        "mass",    "axis",    "bend",      "side",
        "twist",   "part",    "other",     "Hips",
        "Spine",   "Head",    "LeftThigh", "LeftShin",
        "Tail1",   "Tail2",   "Stray",     "0.001",
        "100000",  "-100000", "180",       "-180",
    },
};

/// A person cut short, with a tail and a bone that hangs from nothing.
const bones = [_]gltf.Node{
    .{ .name = "Hips", .translation = math.vec3(0, 1, 0) },
    .{ .name = "Spine", .parent = 0, .translation = math.vec3(0, 0.3, 0) },
    .{ .name = "Head", .parent = 1, .translation = math.vec3(0, 0.3, 0) },
    .{ .name = "LeftThigh", .parent = 0, .translation = math.vec3(0.1, -0.1, 0) },
    .{ .name = "LeftShin", .parent = 3, .translation = math.vec3(0, -0.4, 0) },
    .{ .name = "Tail1", .parent = 0, .translation = math.vec3(0, 0, -0.2) },
    .{ .name = "Tail2", .parent = 5, .translation = math.vec3(0, 0, -0.2) },
    .{ .name = "Stray", .translation = math.vec3(2, 0, 0) },
};

fn runBody(allocator: Allocator, input: []const u8) anyerror!void {
    const body = try allocator.create(Body);
    defer allocator.destroy(body);
    var diag: skeleton_body.Diag = .{};
    try skeleton_body.parse(allocator, input, body, &diag);
    try putOn(allocator, input, body);

    const first = try skeleton_body.encode(allocator, body);
    defer allocator.free(first);
    const again = try allocator.create(Body);
    defer allocator.destroy(again);
    skeleton_body.parse(allocator, first, again, &diag) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("skeleton_body: the engine does not read the body it wrote", first, err);
    };
    const second = try skeleton_body.encode(allocator, again);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("skeleton_body: re-encoding wrote different bytes", first, second);
}

/// The body on a skeleton, as whatever simulates it reads it.
fn putOn(allocator: Allocator, input: []const u8, body: *const Body) !void {
    var nodes = bones;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const model = gltf.Model{ .arena = &arena, .nodes = &nodes };
    const rest = try body_plan.restOf(allocator, &model, math.identity());
    defer allocator.free(rest);
    var problems: std.ArrayList(body_plan.Problem) = .empty;
    defer problems.deinit(allocator);
    var plan = try body_plan.put(allocator, &model, rest, body, &problems);
    defer plan.deinit(allocator);

    for (plan.list(), 0..) |*part, index| {
        if ((index == 0) != (part.above == body_plan.no_part) or (index > 0 and part.above >= index))
            return common.oracle("skeleton_body: a part does not come after the one it hangs from", bones[part.bone].name, "");
        if (plan.part_of[part.bone] != index)
            return common.oracle("skeleton_body: a part's own bone goes with another part", bones[part.bone].name, "");
        if (!finite(part)) return common.oracle("skeleton_body: a part with a number that is none", bones[part.bone].name, "");
        if (!plan.through[index].isSet(index)) return common.oracle("skeleton_body: a part that hits itself", bones[part.bone].name, "");
    }
    // A bone goes with a part whenever one is above it.
    for (plan.part_of, 0..) |part, bone| {
        const parent = bones[bone].parent orelse continue;
        if (part == body_plan.no_part and plan.part_of[parent] != body_plan.no_part)
            return common.oracle("skeleton_body: a bone left behind by the part above it", bones[bone].name, "");
    }
    for (problems.items) |problem| {
        var buffer: [body_words.capacity]u8 = undefined;
        const text = body_words.write(&buffer, &model, body, problem);
        if (text.len == 0) return common.oracle("skeleton_body: a mistake with nothing to say", @tagName(problem.kind), "");
        _ = skeleton_body.lineOf(input, body_words.tableOf(problem.kind), problem.row);
    }
}

fn finite(part: *const body_plan.Placed) bool {
    for ([_]math.Vec{ part.origin, part.middle, part.turn, part.joint.along, part.joint.across, part.joint.square }) |vector| {
        const lanes: [4]f32 = vector;
        for (lanes[0..3]) |lane| if (!std.math.isFinite(lane)) return false;
    }
    for (part.half) |half| if (!std.math.isFinite(half)) return false;
    const turn: [4]f32 = part.turn;
    return std.math.isFinite(part.volume() + part.farthest() + part.mass + part.radius + turn[3]);
}
