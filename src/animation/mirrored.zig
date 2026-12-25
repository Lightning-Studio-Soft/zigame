//! **Bones that a file mirrors** (docs/RENDERING.md → "Animation"). Some tools
//! leave a negative scale on the bones they made from the other side's. Such a
//! bone and all that hang from it look right and play their clips, but their own
//! numbers read as in a mirror: what turns a bone by how it stands in the world
//! (a fall, a limb that reaches, a look, a borrowed clip) would turn it the
//! other way. It reads and writes a bone's own rotation through its `Side`, and
//! a bone of no negative scale keeps every bit.
const zm = @import("zmath");
const math = @import("../math/vec.zig");

const Mat = math.Mat;
const Quat = math.Quat;
const Vec = math.Vec;

/// Whether `matrix` mirrors what it places.
pub fn isMirror(matrix: Mat) bool {
    return math.dot3(math.cross3(matrix[0], matrix[1]), matrix[2])[0] < 0;
}

/// Whether a bone of this `scale` is mirrored beside the one above it.
pub fn mirrors(scale: Vec) bool {
    return (scale[0] < 0) != ((scale[1] < 0) != (scale[2] < 0));
}

/// A turn, or the axis of one, as it reads from behind the mirror (across x).
pub fn turnedOver(turn: Quat) Quat {
    return .{ turn[0], -turn[1], -turn[2], turn[3] };
}

/// How the own rotation of one bone reads beside one of no mirror.
pub const Side = struct {
    /// The bone above it is mirrored.
    above: bool = false,
    /// Its own scale turns it half round: about x, y or z.
    half: ?u2 = null,

    /// A bone of `scale` under one that is mirrored, or not.
    pub fn of(above: bool, scale: Vec) Side {
        const over = scale[1] < 0;
        const about = scale[2] < 0;
        return .{ .above = above, .half = if (over and about) 0 else if (about) 1 else if (over) 2 else null };
    }

    /// `own`, its rotation in a pose, as what comes before the turn of the bone
    /// above it to make its turn in the world (`limb_ik.rotationOf`).
    pub fn read(self: Side, own: Quat) Quat {
        const turn = if (self.above) turnedOver(own) else own;
        return if (self.half) |axis| zm.qmul(halfTurn(axis), turn) else turn;
    }

    /// The other way: such a turn as its rotation in a pose.
    pub fn write(self: Side, turn: Quat) Quat {
        const own = if (self.half) |axis| zm.qmul(-halfTurn(axis), turn) else turn;
        return if (self.above) turnedOver(own) else own;
    }
};

fn halfTurn(axis: u2) Quat {
    return switch (axis) {
        0 => .{ 1, 0, 0, 0 },
        1 => .{ 0, 1, 0, 0 },
        else => .{ 0, 0, 1, 0 },
    };
}

test {
    _ = @import("mirrored_tests.zig");
}
