//! **A bone's turn as a person says it** (docs/RENDERING.md → "Poses kept as a
//! file"): about the model's own axes as it stands at rest (X its left, Y up, Z
//! the way it faces) and not about whatever axes its rig gave the bone. The axes
//! go with the bone above. A pose file, a bone turned by hand and a pose that is
//! saved all mean the same by the same numbers.
const zm = @import("zmath");
const gltf = @import("../assets/gltf.zig");
const euler = @import("../math/euler.zig");
const math = @import("../math/vec.zig");
const limb_ik = @import("limb_ik.zig");
const mirrored = @import("mirrored.zig");
const Pose = @import("pose.zig").Pose;

const Mat = math.Mat;
const Quat = math.Quat;
const Vec = math.Vec;

/// The frame `node` turns and moves in, the one of the bone above it, as the
/// model stands at rest, in the space its entity sees. A file may hang bones
/// from each other in a circle: the way up ends all the same.
pub fn above(model: *const gltf.Model, node: u32) Mat {
    var out = math.identity();
    var next = model.nodes[node].parent;
    var steps: u32 = 0;
    while (next) |parent| : (steps += 1) {
        if (steps > gltf.max_node_depth) break;
        out = math.mul(out, model.nodes[parent].matrix);
        next = model.nodes[parent].parent;
    }
    return math.mul(out, model.import_root);
}

/// `turn`, about the model's axes, as what follows `node`'s own rotation.
pub fn turnIn(model: *const gltf.Model, node: u32, turn: Quat) Quat {
    const over = above(model, node);
    const frame = limb_ik.rotationOf(over);
    const own = math.qmul(math.qmul(frame, turn), limb_ik.conjugate(frame));
    return if (mirrored.isMirror(over)) mirrored.turnedOver(own) else own;
}

/// The other way: about the model's axes, what follows `from` in `to`, two
/// rotations of `node`.
pub fn turnBetween(model: *const gltf.Model, node: u32, from: Quat, to: Quat) Quat {
    const over = above(model, node);
    const frame = limb_ik.rotationOf(over);
    const own = math.qmul(limb_ik.conjugate(from), to);
    const local = if (mirrored.isMirror(over)) mirrored.turnedOver(own) else own;
    return math.qmul(math.qmul(limb_ik.conjugate(frame), local), frame);
}

/// How a bone stands against its rest pose, as a person says it.
pub const Standing = struct {
    /// Degrees about the model's axes.
    turn: [3]f32,
    /// Metres along them.
    move: [3]f32,
};

/// How `node` stands in `pose`: what a pose file or a bone turned by hand has
/// to say to put it there.
pub fn standing(model: *const gltf.Model, pose: *const Pose, node: u32) Standing {
    const rest = model.nodes[node].rest();
    const move = moveOut(model, node, pose.translations[node] - rest.move);
    return .{
        .turn = euler.degreesFromQuat(turnBetween(model, node, rest.turn, pose.rotations[node])),
        .move = .{ move[0], move[1], move[2] },
    };
}

/// `move`, metres along the model's axes, in the frame `node`'s translation is
/// in.
pub fn moveIn(model: *const gltf.Model, node: u32, move: Vec) Vec {
    return along(move, zm.inverse(above(model, node)));
}

/// The other way.
pub fn moveOut(model: *const gltf.Model, node: u32, move: Vec) Vec {
    return along(move, above(model, node));
}

/// A direction through `matrix`, its place left out.
fn along(value: Vec, matrix: Mat) Vec {
    const out = math.splat3(value[0]) * matrix[0] + math.splat3(value[1]) * matrix[1] + math.splat3(value[2]) * matrix[2];
    return math.vec3(out[0], out[1], out[2]);
}

test {
    _ = @import("rest_frame_tests.zig");
}
