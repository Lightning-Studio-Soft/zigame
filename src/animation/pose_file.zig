//! **Poses kept as a file** (docs/RENDERING.md → "Poses"): the poses a person,
//! a script or an agent made for one model, by name, in a plain file beside it,
//! `assets/hero.glb.poses.json`:
//!
//! ```json
//! {
//!   "poses": {
//!     "Aim": { "RightUpperArm": [0, 80, 0], "Head": [0, 12, 0] },
//!     "Sit": { "Hips": { "turn": [-8, 0, 0], "move": [0, -0.42, 0] }, "LeftThigh": [-85, 0, 0] }
//!   }
//! }
//! ```
//!
//! **A turn** is three degrees about the model's own axes (X its left, Y up, Z
//! the way it faces) from how the bone stands at rest, in the order the
//! inspector turns an entity: about Y, then X, then Z. The axes go with the bone
//! above, so an elbow folds by the same numbers wherever the arm is. **A move**
//! is metres along them.
//!
//! **A pose plays like a clip**: the model has one more by that name, a second
//! long, that stands still and moves only the bones it lists. So an `Animator`,
//! a layer, a state machine and a blend tree each play it, fade to it and mix
//! it with others, and nothing in them knows that it is no clip.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const limb_ik = @import("limb_ik.zig");
const pose_mod = @import("pose.zig");
const rest_frame = @import("rest_frame.zig");

const Allocator = std.mem.Allocator;

/// What the file's name ends in, after the model's.
pub const suffix = ".poses.json";
/// Most poses one model has, and most bones one pose lists.
pub const max_poses: usize = 128;
pub const max_bones: usize = 256;
/// Bytes of a pose's or a bone's name: as many as an `Animator` and a
/// `PosedBones` hold.
pub const max_name: usize = 63;
/// Largest file read.
pub const max_bytes: usize = 512 * 1024;
/// How long the clip a pose becomes is, seconds.
pub const clip_seconds: f32 = 1;

/// The file of `model` (`assets/hero.glb`), in `buffer`; null when the name
/// does not fit.
pub fn pathFor(buffer: []u8, model: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buffer, "{s}" ++ suffix, .{model}) catch null;
}

/// The model `path` holds the poses of, or null when it is no such file.
pub fn modelOf(path: []const u8) ?[]const u8 {
    if (path.len <= suffix.len or !std.mem.endsWith(u8, path, suffix)) return null;
    return path[0 .. path.len - suffix.len];
}

/// How one bone stands in a pose.
pub const Bone = struct {
    name: []const u8,
    /// Degrees, or null: it is only moved.
    turn: ?[3]f32 = null,
    /// Metres, or null: it is only turned.
    move: ?[3]f32 = null,
};

pub const Pose = struct { name: []const u8, bones: []const Bone };

/// A key that this zigame doesn't know: a newer one's, or a misspelt one.
/// Nothing is made of it, and the rest of the file counts.
pub const Unknown = struct {
    /// Where it is, as `Problem.where` has it.
    where: []const u8,
    /// The line, from 1, or null.
    line: ?u32,
};

/// What was read of a file. `deinit` frees it.
pub const File = struct {
    arena: std.heap.ArenaAllocator,
    poses: []const Pose = &.{},
    /// The first of the keys this zigame doesn't know. Writing the file again
    /// would lose them.
    unknown: ?Unknown = null,

    pub fn deinit(self: *File) void {
        self.arena.deinit();
    }

    /// Nothing is made of the key at `format`.
    fn leaveOut(self: *File, line: ?u32, comptime format: []const u8, args: anytype) error{OutOfMemory}!void {
        if (self.unknown != null) return;
        self.unknown = .{ .where = try std.fmt.allocPrint(self.arena.allocator(), format, args), .line = line };
    }

    /// The pose called `name`, or null.
    pub fn find(self: *const File, name: []const u8) ?*const Pose {
        for (self.poses) |*pose| if (std.mem.eql(u8, pose.name, name)) return pose;
        return null;
    }
};

/// What is wrong with a file, and where in it.
pub const Problem = struct {
    where_buffer: [2 * max_name + 32]u8 = @splat(0),
    where_len: u8 = 0,
    what: []const u8 = "",
    /// The line, from 1, or null.
    line: ?u32 = null,

    pub fn where(self: *const Problem) []const u8 {
        return self.where_buffer[0..self.where_len];
    }

    fn set(self: *Problem, what: []const u8, comptime format: []const u8, args: anytype) error{Invalid} {
        const text = std.fmt.bufPrint(&self.where_buffer, format, args) catch "";
        self.where_len = @intCast(text.len);
        self.what = what;
        return error.Invalid;
    }
};

pub const ParseError = error{ Invalid, OutOfMemory };

/// Read the bytes of a file. On `error.Invalid`, `problem` says what is wrong.
pub fn parse(allocator: Allocator, bytes: []const u8, problem: *Problem) ParseError!File {
    if (bytes.len > max_bytes) return problem.set("the file is too big", "", .{});
    var file = File{ .arena = .init(allocator) };
    errdefer file.deinit();
    const scratch = file.arena.allocator();
    var scanner = std.json.Scanner.initCompleteInput(scratch, bytes);
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);
    const root = std.json.parseFromTokenSourceLeaky(std.json.Value, scratch, &scanner, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        problem.line = @intCast(@min(diagnostics.getLine(), std.math.maxInt(u32)));
        return problem.set(if (err == error.DuplicateField) "a name is there twice" else "not JSON", "", .{});
    };
    if (root != .object) return problem.set("a file of poses is an object: {\"poses\": {\"Name\": {\"Bone\": [x, y, z]}}}", "", .{});
    var keys = root.object.iterator();
    while (keys.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, "poses")) try file.leaveOut(null, "{s}", .{short(entry.key_ptr.*)});
    }
    const listed = root.object.get("poses") orelse return file;
    if (listed != .object) return problem.set("the poses by name: {\"Aim\": {\"Head\": [0, 20, 0]}}", "poses", .{});
    if (listed.object.count() > max_poses) return problem.set("more than 128 poses", "poses", .{});
    const poses = try scratch.alloc(Pose, listed.object.count());
    var names = listed.object.iterator();
    var count: usize = 0;
    while (names.next()) |entry| : (count += 1) {
        const name = entry.key_ptr.*;
        if (name.len == 0 or name.len > max_name) return problem.set(std.fmt.comptimePrint("a pose's name has 1 to {d} letters", .{max_name}), "poses.{s}", .{short(name)});
        const reading = Reading{ .bytes = bytes, .file = &file, .pose = name, .problem = problem };
        poses[count] = .{ .name = name, .bones = try reading.bones(scratch, entry.value_ptr.*) };
    }
    file.poses = poses;
    return file;
}

/// One pose of a file, being read.
const Reading = struct {
    bytes: []const u8,
    file: *File,
    pose: []const u8,
    problem: *Problem,

    fn bones(self: *const Reading, scratch: Allocator, value: std.json.Value) ParseError![]const Bone {
        if (value != .object) return self.refuse("", "the bones of a pose by name: {\"Head\": [0, 20, 0]}");
        if (value.object.count() > max_bones) return self.refuse("", "more than 256 bones");
        const out = try scratch.alloc(Bone, value.object.count());
        var entries = value.object.iterator();
        var count: usize = 0;
        while (entries.next()) |entry| : (count += 1) out[count] = try self.bone(entry.key_ptr.*, entry.value_ptr.*);
        return out;
    }

    fn bone(self: *const Reading, name: []const u8, value: std.json.Value) ParseError!Bone {
        if (name.len == 0 or name.len > max_name) return self.refuse(name, std.fmt.comptimePrint("a bone's name has 1 to {d} letters", .{max_name}));
        var out = Bone{ .name = name };
        switch (value) {
            .array => out.turn = lanes(value) orelse return self.refuse(name, "a turn is three numbers, degrees"),
            .object => |fields| {
                var each = fields.iterator();
                while (each.next()) |field| {
                    const key = field.key_ptr.*;
                    if (std.mem.eql(u8, key, "turn")) {
                        out.turn = lanes(field.value_ptr.*) orelse return self.refuse(name, "\"turn\" is three numbers, degrees");
                    } else if (std.mem.eql(u8, key, "move")) {
                        out.move = lanes(field.value_ptr.*) orelse return self.refuse(name, "\"move\" is three numbers, metres");
                    } else try self.file.leaveOut(lineOf(self.bytes, self.pose, name), "poses.{s}.{s}.{s}", .{ short(self.pose), short(name), short(key) });
                }
            },
            else => return self.refuse(name, "a bone is [x, y, z] degrees, or {\"turn\": [x, y, z], \"move\": [x, y, z]}"),
        }
        return out;
    }

    /// Say `what` is wrong with bone `name` of the pose, or with the pose
    /// itself (no name), and on which line.
    fn refuse(self: *const Reading, name: []const u8, what: []const u8) error{Invalid} {
        self.problem.line = lineOf(self.bytes, self.pose, name);
        if (name.len == 0) return self.problem.set(what, "poses.{s}", .{short(self.pose)});
        return self.problem.set(what, "poses.{s}.{s}", .{ short(self.pose), short(name) });
    }
};

/// The line, from 1, on which `pose` starts in a file's text, or `bone` in it
/// (empty: the pose itself); null when it isn't there as it is spelled here.
pub fn lineOf(text: []const u8, pose: []const u8, bone: []const u8) ?u32 {
    var line: u32 = 1;
    var depth: usize = 0;
    var inside = false;
    var at: usize = 0;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '\n' => line += 1,
        '"' => {
            const start = at + 1;
            at = start;
            while (at < text.len and text[at] != '"') at += if (text[at] == '\\') 2 else 1;
            const key = text[start..@min(at, text.len)];
            if (depth == 2) inside = std.mem.eql(u8, key, pose);
            if (depth == 2 and inside and bone.len == 0) return line;
            if (depth == 3 and inside and std.mem.eql(u8, key, bone)) return line;
        },
        '[', '{' => depth += 1,
        ']', '}' => depth -|= 1,
        else => {},
    };
    return null;
}

/// No name is longer in a message than it may be in a file.
fn short(name: []const u8) []const u8 {
    return name[0..@min(name.len, max_name)];
}

fn lanes(value: std.json.Value) ?[3]f32 {
    if (value != .array or value.array.items.len != 3) return null;
    var out: [3]f32 = undefined;
    for (value.array.items, &out) |item, *lane| {
        lane.* = switch (item) {
            .integer => |number| @floatFromInt(number),
            .float => |number| @floatCast(number),
            else => return null,
        };
        if (!std.math.isFinite(lane.*) or @abs(lane.*) > 1e6) return null;
    }
    return out;
}

/// The file's text for `poses`. Caller frees.
pub fn encode(allocator: Allocator, poses: []const Pose) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    write(&out.writer, poses) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(writer: *std.Io.Writer, poses: []const Pose) std.Io.Writer.Error!void {
    try writer.writeAll("{\n  \"poses\": {");
    for (poses, 0..) |*pose, index| {
        try writer.writeAll(if (index == 0) "\n    " else ",\n    ");
        try std.json.Stringify.encodeJsonString(pose.name, .{}, writer);
        try writer.writeAll(": {");
        for (pose.bones, 0..) |*bone, row| {
            try writer.writeAll(if (row == 0) "\n      " else ",\n      ");
            try std.json.Stringify.encodeJsonString(bone.name, .{}, writer);
            try writer.writeAll(": ");
            if (bone.move) |move| {
                try writer.writeAll("{ ");
                if (bone.turn) |turn| {
                    try writer.writeAll("\"turn\": ");
                    try writeLanes(writer, turn, 100);
                    try writer.writeAll(", ");
                }
                try writer.writeAll("\"move\": ");
                try writeLanes(writer, move, 10000);
                try writer.writeAll(" }");
            } else try writeLanes(writer, bone.turn orelse .{ 0, 0, 0 }, 100);
        }
        try writer.writeAll(if (pose.bones.len == 0) "}" else "\n    }");
    }
    try writer.writeAll(if (poses.len == 0) "}\n}\n" else "\n  }\n}\n");
}

/// Numbers a person can read: to a hundredth of a degree, a tenth of a
/// millimetre.
fn writeLanes(writer: *std.Io.Writer, values: [3]f32, parts: f64) std.Io.Writer.Error!void {
    try writer.writeAll("[");
    for (values, 0..) |value, lane| {
        if (lane > 0) try writer.writeAll(", ");
        // In 64 bits, so a number read back is written the same again.
        const rounded: f32 = @floatCast(@round(@as(f64, value) * parts) / parts);
        try writer.print("{d}", .{if (rounded == 0) 0 else rounded});
    }
    try writer.writeAll("]");
}

/// What a file has to say for `model` to stand as in `pose`: every bone that
/// doesn't stand as at rest, in the model's own order, and of two with one name
/// the first, for that is the one the name means. The names are the model's
/// memory.
pub fn bonesOf(allocator: Allocator, model: *const gltf.Model, pose: *const pose_mod.Pose) error{OutOfMemory}![]const Bone {
    var out: std.ArrayList(Bone) = .empty;
    for (model.nodes, 0..) |*node, index| {
        if (node.name.len == 0 or node.name.len > max_name) continue;
        if (out.items.len == max_bones) break;
        const stands = rest_frame.standing(model, pose, @intCast(index));
        const turns = for (stands.turn) |lane| {
            if (@abs(lane) > 0.02) break true;
        } else false;
        const moves = for (stands.move) |lane| {
            if (@abs(lane) > 1e-4) break true;
        } else false;
        if (!turns and !moves) continue;
        if (limb_ik.nodeNamed(model, node.name) != @as(u32, @intCast(index))) continue;
        try out.append(allocator, .{ .name = node.name, .turn = if (turns) stands.turn else null, .move = if (moves) stands.move else null });
    }
    return out.toOwnedSlice(allocator);
}

/// Give `model`, its import settings applied, a clip for each pose of `file`,
/// after its own. A bone the model has not is left out; a pose with none it has
/// is there all the same, and moves nothing.
pub fn addTo(model: *gltf.Model, file: *const File) error{OutOfMemory}!void {
    if (file.poses.len == 0) return;
    const arena = model.arena.allocator();
    const clips = try arena.alloc(gltf.Animation, model.animations.len + file.poses.len);
    @memcpy(clips[0..model.animations.len], model.animations);
    for (file.poses, clips[model.animations.len..]) |*pose, *clip| clip.* = try clipOf(arena, model, pose);
    model.animations = clips;
}

fn clipOf(arena: Allocator, model: *const gltf.Model, pose: *const Pose) error{OutOfMemory}!gltf.Animation {
    var channels: std.ArrayList(gltf.Channel) = .empty;
    var samplers: std.ArrayList(gltf.Sampler) = .empty;
    const times = try arena.dupe(f32, &.{ 0, clip_seconds });
    for (pose.bones) |*bone| {
        const node = limb_ik.nodeNamed(model, bone.name) orelse continue;
        const rest = model.nodes[node].rest();
        if (bone.turn) |turn| {
            const local: [4]f32 = math.qmul(rest.turn, rest_frame.turnIn(model, node, euler.quatFromDegrees(turn)));
            try channels.append(arena, .{ .node = node, .path = .rotation, .sampler = @intCast(samplers.items.len) });
            try samplers.append(arena, .{ .times = times, .values = try std.mem.concat(arena, f32, &.{ &local, &local }), .components = 4 });
        }
        if (bone.move) |move| {
            const at: [4]f32 = rest.move + rest_frame.moveIn(model, node, math.vec3(move[0], move[1], move[2]));
            try channels.append(arena, .{ .node = node, .path = .translation, .sampler = @intCast(samplers.items.len) });
            try samplers.append(arena, .{ .times = times, .values = try std.mem.concat(arena, f32, &.{ at[0..3], at[0..3] }), .components = 3 });
        }
    }
    return .{
        .name = try arena.dupe(u8, pose.name),
        .channels = channels.items,
        .samplers = samplers.items,
        .duration = clip_seconds,
        .source = .pose,
    };
}

test {
    _ = @import("pose_file_tests.zig");
}
