//! **PosedBones** — bones turned by hand, over what a character's clips do or
//! added to it (docs/RENDERING.md → "Animation" → "Bones turned by hand").
//!
//! Each row is a **bone** and how it is turned: in degrees about the model's own
//! axes as it stands at rest, whatever axes its rig gave the bone (X its left, Y
//! up, Z the way it faces), in the order the inspector turns an entity. The axes
//! go with the bone above, so an elbow folds by the same numbers wherever the
//! arm is. `over` takes the place of the clip's turn, `add` comes on top of it,
//! and `weight` says how much of either. A person sets the rows in the
//! inspector, a script with `zigame.animation.turn_bone`, an agent with the
//! `pose_bones` tool.
//!
//! **What is written is what is drawn**, playing or not. A row whose numbers a
//! script or an agent changes with an `ease` gets there in that time, and what
//! is left of the way (`left`, `off_turn`, …) is state: a save, a rollback and a
//! network snapshot go on in the middle of it.
//!
//! The turns come after the clips and layers and before the limbs
//! (`LimbIk`): a hand that reaches bends the arm these rows pose.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const euler = @import("../math/euler.zig");
const math = @import("../math/vec.zig");

/// One field of the component, as the registry describes it.
pub const FieldDescriptor = component_meta.FieldDescriptor;
/// The bones table, as the registry describes it.
pub const RowsDescriptor = component_meta.RowsDescriptor;
const Quat = math.Quat;
const Vec = math.Vec;

/// Most bones one character has turned by hand.
pub const max_bones: usize = 32;
/// Most bytes of a bone's name.
pub const max_name: usize = 63;

/// Why a bone can't be turned by hand.
pub const SetError = error{
    /// As many are turned as there is room for.
    TooManyBones,
    /// The model calls it by a longer name than a row holds.
    NameTooLong,
};

/// `err` in words, for whoever asked.
pub fn whyNot(err: SetError) []const u8 {
    return switch (err) {
        error.TooManyBones => std.fmt.comptimePrint("a character has at most {d} bones turned by hand", .{max_bones}),
        error.NameTooLong => std.fmt.comptimePrint("a bone whose name is longer than {d} letters can't be turned by hand: give it a shorter one in the model", .{max_name}),
    };
}

/// What a turn does to the clip's.
pub const BoneMode = enum(u8) {
    /// Takes its place: counted from how the bone stands at rest.
    over = 0,
    /// Comes on top of it.
    add = 1,
};

/// How a bone is to stand: what `PosedBones.set` takes.
pub const Wanted = struct {
    mode: BoneMode = .over,
    /// Degrees, as `Bone.turn`.
    turn: [3]f32 = .{ 0, 0, 0 },
    /// Metres, as `Bone.move`.
    move: [3]f32 = .{ 0, 0, 0 },
    weight: f32 = 1,
};

/// One bone.
pub const Bone = struct {
    /// The bone's name in the model.
    bone: [max_name + 1]u8 = @splat(0),
    bone_len: u8 = 0,
    mode: BoneMode = .over,
    /// Degrees about the model's axes: X its left, Y up, Z the way it faces.
    turn: Vec = .{ 0, 0, 0, 0 },
    /// Metres along them, from where the clip has the bone.
    move: Vec = .{ 0, 0, 0, 0 },
    /// How much of both shows, 0 (the clip) to 1.
    weight: f32 = 1,

    /// **State.** The way there: its seconds, how many are left, and how far
    /// off the bone was when it set out, which dies out over them.
    ease: f32 = 0,
    left: f32 = 0,
    off_turn: Vec = .{ 0, 0, 0, 1 },
    off_move: Vec = .{ 0, 0, 0, 0 },
    off_weight: f32 = 0,
    /// Let go: the row is taken out once it has arrived.
    leaves: bool = false,

    /// The bone's name.
    pub fn getBone(self: *const Bone) []const u8 {
        return self.bone[0..self.bone_len];
    }

    /// Set the bone's name (cut to fit 63 bytes).
    pub fn setBone(self: *Bone, text: []const u8) void {
        const length = @min(text.len, self.bone.len - 1);
        @memcpy(self.bone[0..length], text[0..length]);
        @memset(self.bone[length..], 0);
        self.bone_len = @intCast(length);
    }

    /// How much of the way is still to go: less and less of it in each step,
    /// so it slows down as it arrives.
    fn off(self: *const Bone) f32 {
        if (!(self.left > 0) or !(self.ease > 0)) return 0;
        const share = @min(self.left / self.ease, 1);
        return share * share;
    }

    /// It as it stood `seconds` ago, on the way it is on now.
    pub fn ago(self: *const Bone, seconds: f32) Bone {
        var row = self.*;
        if (row.left > 0 and seconds > 0) row.left = @min(row.left + seconds, row.ease);
        return row;
    }

    /// The turn it shows now, about the model's axes.
    pub fn turnNow(self: *const Bone) Quat {
        const wanted = euler.quatFromDegrees(.{ self.turn[0], self.turn[1], self.turn[2] });
        const share = self.off();
        if (share == 0) return wanted;
        return unit(math.qmul(wanted, math.slerp(math.qidentity, unit(self.off_turn), share)));
    }

    /// How far it is moved now, metres.
    pub fn moveNow(self: *const Bone) Vec {
        return self.move + self.off_move * math.splat3(self.off());
    }

    /// How much of it shows now.
    pub fn weightNow(self: *const Bone) f32 {
        return std.math.clamp(self.weight + self.off_weight * self.off(), 0, 1);
    }

    /// Go for `wanted` from how it stands now, in `ease` seconds.
    fn aim(self: *Bone, wanted: Wanted, ease: f32) void {
        const turn_now = self.turnNow();
        const move_now = self.moveNow();
        const weight_now = self.weightNow();
        self.turn = .{ wanted.turn[0], wanted.turn[1], wanted.turn[2], 0 };
        self.move = .{ wanted.move[0], wanted.move[1], wanted.move[2], 0 };
        self.weight = std.math.clamp(wanted.weight, 0, 1);
        self.arrive();
        if (!(ease > 0)) return;
        self.ease = ease;
        self.left = ease;
        const there = euler.quatFromDegrees(wanted.turn);
        self.off_turn = unit(math.qmul(conjugate(there), turn_now));
        if (self.off_turn[3] < 0) self.off_turn = -self.off_turn;
        self.off_move = move_now - self.move;
        self.off_weight = weight_now - self.weight;
    }

    /// Give it back to the clips in `ease` seconds.
    fn letGo(self: *Bone, ease: f32) void {
        self.leaves = true;
        self.aim(.{ .mode = self.mode, .turn = lanes(self.turn), .move = lanes(self.move), .weight = 0 }, ease);
    }

    /// Whether it goes to the limb that has its bone now
    /// (`PosedBones.handOver`) and not to the clips.
    pub fn isLed(self: *const Bone) bool {
        return self.leaves and self.weight > 0;
    }

    /// This far on its way to the limb, `turn` is how the bone stands.
    pub fn lead(self: *Bone, turn: [3]f32) void {
        self.turn = .{ turn[0], turn[1], turn[2], 0 };
    }

    /// The limb holds nothing any more: to the clips after all, in the time it
    /// was given.
    pub fn loseLead(self: *Bone) void {
        self.letGo(self.ease);
    }

    fn arrive(self: *Bone) void {
        self.ease = 0;
        self.left = 0;
        self.off_turn = .{ 0, 0, 0, 1 };
        self.off_move = .{ 0, 0, 0, 0 };
        self.off_weight = 0;
    }

    fn wants(self: *const Bone, wanted: Wanted) bool {
        return self.mode == wanted.mode and self.weight == std.math.clamp(wanted.weight, 0, 1) and
            std.mem.eql(f32, &lanes(self.turn), &wanted.turn) and std.mem.eql(f32, &lanes(self.move), &wanted.move);
    }
};

fn lanes(value: Vec) [3]f32 {
    return .{ value[0], value[1], value[2] };
}

fn conjugate(turn: Quat) Quat {
    return .{ -turn[0], -turn[1], -turn[2], turn[3] };
}

fn unit(turn: Quat) Quat {
    const square = @reduce(.Add, turn * turn);
    return if (square > 1e-12) turn * math.splat(1 / @sqrt(square)) else math.qidentity;
}

const bone_fields = [_]FieldDescriptor{
    .{ .name = "bone", .display_name = "Bone", .field_type = .string, .len_field = "bone_len", .tooltip = "The bone's name in the model." },
    .{ .name = "mode", .display_name = "Mode", .field_type = .enum_field, .tooltip = "over takes the place of the clip's turn, counted from how the bone stands at rest; add comes on top of the clip's." },
    .{ .name = "turn", .display_name = "Turn", .field_type = .vec3, .speed = 1, .tooltip = "Degrees about the model's own axes at rest: X its left, Y up, Z the way it faces. The axes go with the bone above." },
    .{ .name = "move", .display_name = "Move", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "Metres along the same axes, from where the clip has the bone." },
    .{ .name = "weight", .display_name = "Weight", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .tooltip = "How much of it shows: 0 is the clip, 1 all of it." },
    .{ .name = "ease", .display_name = "Ease", .field_type = .float, .min = 0.0, .max = 60.0, .speed = 0.01, .omit_default = true, .tooltip = "Seconds the running change takes in all. Kept by the engine." },
    .{ .name = "left", .display_name = "Left", .field_type = .float, .min = 0.0, .max = 60.0, .speed = 0.01, .omit_default = true, .tooltip = "Seconds of it that are left (0: it stands as written). Kept by the engine." },
    .{ .name = "off_turn", .display_name = "Off Turn", .field_type = .vec4, .quaternion = true, .omit_default = true, .tooltip = "How far it was turned from there when it set out. Kept by the engine." },
    .{ .name = "off_move", .display_name = "Off Move", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "How far it was moved from there when it set out. Kept by the engine." },
    .{ .name = "off_weight", .display_name = "Off Weight", .field_type = .float, .min = -1.0, .max = 1.0, .speed = 0.01, .omit_default = true, .tooltip = "How much more of it showed when it set out. Kept by the engine." },
    .{ .name = "leaves", .display_name = "Leaves", .field_type = .bool, .omit_default = true, .tooltip = "Let go: the row is taken out when it gets there. Kept by the engine." },
};

/// The component: up to 32 bones.
pub const PosedBones = struct {
    bones: [max_bones]Bone = @splat(.{}),
    bone_count: u8 = 0,
    /// Off: the clips play untouched.
    enabled: bool = true,

    /// The rows in use.
    pub fn list(self: *const PosedBones) []const Bone {
        return self.bones[0..@min(self.bone_count, max_bones)];
    }

    /// The same, to change.
    pub fn listMut(self: *PosedBones) []Bone {
        return self.bones[0..@min(self.bone_count, max_bones)];
    }

    /// The row that turns `bone` and stays, or null.
    pub fn find(self: *const PosedBones, bone: []const u8) ?*const Bone {
        for (self.list()) |*row| if (!row.leaves and std.mem.eql(u8, row.getBone(), bone)) return row;
        return null;
    }

    /// Have `bone` stand as `wanted` in `ease` seconds, from how it stands now.
    /// The same again changes nothing, so a script may say it every frame.
    pub fn set(self: *PosedBones, bone: []const u8, wanted: Wanted, ease: f32) SetError!void {
        // Cut short it would be another bone's, or none's.
        if (bone.len > max_name) return error.NameTooLong;
        for (self.listMut()) |*row| {
            if (row.leaves or !std.mem.eql(u8, row.getBone(), bone)) continue;
            if (row.wants(wanted)) return;
            if (row.mode == wanted.mode) return row.aim(wanted, ease);
            // From one mode to the other, one fades out and one in.
            row.letGo(ease);
            break;
        }
        if (!(ease > 0)) self.dropGone();
        if (self.bone_count >= max_bones) return error.TooManyBones;
        const row = &self.bones[self.bone_count];
        self.bone_count += 1;
        row.* = .{ .mode = wanted.mode, .turn = .{ wanted.turn[0], wanted.turn[1], wanted.turn[2], 0 }, .weight = 0 };
        row.move = .{ wanted.move[0], wanted.move[1], wanted.move[2], 0 };
        row.setBone(bone);
        row.aim(wanted, ease);
    }

    /// Give `bone` back to the clips over `ease` seconds. False when no row
    /// turns it.
    pub fn release(self: *PosedBones, bone: []const u8, ease: f32) bool {
        for (self.listMut()) |*row| {
            if (row.leaves or !std.mem.eql(u8, row.getBone(), bone)) continue;
            row.letGo(ease);
            if (!(ease > 0)) self.dropGone();
            return true;
        }
        return false;
    }

    /// Give every bone back.
    pub fn releaseAll(self: *PosedBones, ease: f32) void {
        for (self.listMut()) |*row| row.letGo(ease);
        if (!(ease > 0)) self.dropGone();
    }

    /// Give `bone` to a limb that bends it now: for `ease` seconds the limb
    /// says how far the row is on its way (`Bone.lead`), then it is taken out.
    /// False when no row turns it.
    pub fn handOver(self: *PosedBones, bone: []const u8, ease: f32) bool {
        for (self.listMut()) |*row| {
            if (row.leaves or !std.mem.eql(u8, row.getBone(), bone)) continue;
            row.arrive();
            row.leaves = true;
            row.ease = ease;
            row.left = ease;
            if (!(ease > 0)) self.dropGone();
            return true;
        }
        return false;
    }

    /// Take out every row of `bone`, one on its way out too.
    pub fn drop(self: *PosedBones, bone: []const u8) void {
        for (self.listMut()) |*row| {
            if (!std.mem.eql(u8, row.getBone(), bone)) continue;
            row.leaves = true;
            row.left = 0;
        }
        self.dropGone();
    }

    /// `dt` seconds later.
    pub fn advance(self: *PosedBones, dt: f32) void {
        var gone = false;
        for (self.listMut()) |*row| {
            if (row.left > 0) {
                row.left -= dt;
                if (!(row.left > 0)) row.arrive();
            }
            gone = gone or (row.leaves and row.left == 0);
        }
        if (gone) self.dropGone();
    }

    /// Whether `advance` would change anything.
    pub fn changes(self: *const PosedBones) bool {
        for (self.list()) |*row| if (row.left > 0 or row.leaves) return true;
        return false;
    }

    /// Take out the rows that were let go and have faded.
    fn dropGone(self: *PosedBones) void {
        var kept: u8 = 0;
        for (0..self.list().len) |index| {
            const row = self.bones[index];
            if (row.leaves and !(row.left > 0)) continue;
            self.bones[kept] = row;
            kept += 1;
        }
        for (self.bones[kept..self.bone_count]) |*row| row.* = .{};
        self.bone_count = kept;
    }
};

/// The `bones` table's descriptor.
pub const rows = [_]RowsDescriptor{
    .{
        .name = "bones",
        .display_name = "Bones",
        .row_name = "Bone",
        .count_field = "bone_count",
        .fields = &bone_fields,
        .tooltip = "The bones that are turned: up to 32. A later row turns what the rows above it made.",
    },
};

/// The component's own fields, the bones table aside.
pub const fields = [_]FieldDescriptor{
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .omit_default = true, .tooltip = "Off plays the clips untouched." },
};

/// What the registry knows of `PosedBones`.
pub const meta = component_meta.describeWithRows(PosedBones, .{
    .name = "PosedBones",
    .category = "Animation",
    .description = "Turns bones of a skinned character, over what its clips do or added to it: a head that looks aside, a stoop, a raised arm.",
    .also = "pose bend twist finger head joint",
}, &fields, &rows);

test {
    _ = @import("posed_bones_tests.zig");
}
