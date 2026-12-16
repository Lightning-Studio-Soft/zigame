//! **BlendTree** — several glTF clips blended by one or two numbers
//! (docs/RENDERING.md → "Animation" → "Blend trees").
//!
//! Each row is a **motion**: a clip and where it sits on the parameter line
//! (`one_d`: `x`) or plane (`two_d`: `x`, `y`). Set `x` (and `y`) from Lua or
//! the drawer — a character's speed, its stick — and the clips nearest that
//! point are blended by how near they are: Idle at 0, Walk at 2, Run at 5, and
//! a speed of 3.5 is half Walk and half Run.
//!
//! The tree plays when the entity's `Animator.clip` names it (`name`, "Blend"
//! by default), so an `Animator` switches between the tree and a plain clip —
//! a jump — with its usual `fade`. The `Animator` keeps the rest: `speed`,
//! `playing`, and whether the clip loops.
//!
//! With `sync` on, every motion runs on one shared cycle (`phase`, 0..1): a
//! walk and a run of different lengths stay foot for foot, and the cycle takes
//! as long as the blend of their lengths. `phase` advances while playing and
//! is serialised like `Animator.time`, so a saved game resumes mid-stride.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// How many motions one tree blends.
pub const max_motions: usize = 8;

/// Where the motions sit.
pub const BlendMode = enum(u8) {
    /// On a line: each motion's `x`, blended by the parameter `x`.
    one_d = 0,
    /// On a plane: each motion's `x` and `y`, blended by the parameters `x`
    /// and `y` (gradient-band interpolation: a motion's weight is 1 on its
    /// own point and falls to 0 at every other motion's).
    two_d = 1,
};

/// One clip on the tree.
pub const Motion = struct {
    /// Clip name in the glTF file (`Walk`).
    clip: [64]u8 = @splat(0),
    clip_len: u8 = 0,
    /// Where it sits on the line or plane.
    x: f32 = 0,
    y: f32 = 0,
    /// Plays this clip faster or slower than its file says.
    speed: f32 = 1,

    /// The clip name, without the NUL.
    pub fn getClip(self: *const Motion) []const u8 {
        return self.clip[0..self.clip_len];
    }

    /// Set the clip name (truncated at 63 bytes).
    pub fn setClip(self: *Motion, name: []const u8) void {
        const copy_len = @min(name.len, self.clip.len - 1);
        @memcpy(self.clip[0..copy_len], name[0..copy_len]);
        self.clip[copy_len] = 0;
        self.clip_len = @intCast(copy_len);
    }
};

const motion_fields = [_]FieldDescriptor{
    .{ .name = "clip", .display_name = "Clip", .field_type = .string, .len_field = "clip_len", .tooltip = "Clip name in the glTF file (Walk)." },
    .{ .name = "x", .display_name = "X", .field_type = .float, .min = -1000.0, .max = 1000.0, .speed = 0.05, .tooltip = "Where this motion sits on the line (or across the plane)." },
    .{ .name = "y", .display_name = "Y", .field_type = .float, .min = -1000.0, .max = 1000.0, .speed = 0.05, .tooltip = "Where this motion sits up the plane (two_d only)." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0.01, .max = 10.0, .speed = 0.01, .tooltip = "Plays this clip faster or slower than its file says." },
};

const default_name = "Blend";

fn defaultName() [32]u8 {
    var name: [32]u8 = @splat(0);
    @memcpy(name[0..default_name.len], default_name);
    return name;
}

pub const BlendTree = struct {
    /// What `Animator.clip` is set to to play this tree.
    name: [32]u8 = defaultName(),
    name_len: u8 = default_name.len,
    /// A line (`one_d`, by `x`) or a plane (`two_d`, by `x` and `y`).
    mode: BlendMode = .one_d,
    /// The parameter: where on the line (or across the plane) to blend.
    x: f32 = 0,
    /// The second parameter (`two_d` only).
    y: f32 = 0,
    /// Run every motion on one shared cycle so clips of different lengths
    /// stay in step; off, each clip plays on its own time.
    sync: bool = true,
    /// Where in the shared cycle the tree is, 0..1 (with `sync`). Advances
    /// while playing; scrub it while stopped.
    phase: f32 = 0,
    /// The motions.
    motions: [max_motions]Motion = @splat(.{}),
    motion_count: u8 = 0,

    /// The name `Animator.clip` plays it by.
    pub fn getName(self: *const BlendTree) []const u8 {
        return self.name[0..self.name_len];
    }

    /// The motions, as authored.
    pub fn list(self: *const BlendTree) []const Motion {
        return self.motions[0..@min(self.motion_count, max_motions)];
    }

    /// Append a motion (dropped past `max_motions`) — for code and tests.
    pub fn addMotion(self: *BlendTree, clip: []const u8, x: f32, y: f32) void {
        if (self.motion_count >= max_motions) return;
        var motion = Motion{ .x = x, .y = y };
        motion.setClip(clip);
        self.motions[self.motion_count] = motion;
        self.motion_count += 1;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What Animator.clip is set to to play this tree (Blend)." },
    .{ .name = "mode", .display_name = "Mode", .field_type = .enum_field, .tooltip = "one_d blends motions on a line by X; two_d on a plane by X and Y." },
    .{ .name = "x", .display_name = "X", .field_type = .float, .min = -1000.0, .max = 1000.0, .speed = 0.05, .tooltip = "The parameter: where on the line (or across the plane) to blend — a speed, a stick." },
    .{ .name = "y", .display_name = "Y", .field_type = .float, .min = -1000.0, .max = 1000.0, .speed = 0.05, .tooltip = "The second parameter (two_d only)." },
    .{ .name = "sync", .display_name = "Sync", .field_type = .bool, .tooltip = "Run every motion on one shared cycle, so clips of different lengths stay in step." },
    .{ .name = "phase", .display_name = "Phase", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Where in the shared cycle the tree is (0..1). Advances while playing." },
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "motions",
        .display_name = "Motions",
        .row_name = "Motion",
        .count_field = "motion_count",
        .fields = &motion_fields,
        .tooltip = "The clips and where each sits on the line or plane: up to 8.",
    },
};

pub const meta = component_meta.describeWithRows(BlendTree, .{
    .name = "BlendTree",
    .category = "Animation",
    .description = "Blends several glTF clips by one or two parameters (a speed, a stick); Animator.clip names it to play it.",
}, &fields, &rows);
