//! **The body of a skinned character, as data** (docs/PHYSICS.md → "A body
//! from a skeleton"): the capsules, boxes and balls its bones move, how each
//! one's joint bends, what each weighs. It is a plain file beside the model,
//! `assets/hero.glb.body.json`, written by `zigame body` and read by whatever
//! makes the character fall:
//!
//! ```json
//! {
//!   "parts": [
//!     {"bone": "Hips", "shape": "box", "from": [0, 0.93, 0], "to": [0, 1.07, 0], "width": 0.28, "depth": 0.18, "mass": 9.5},
//!     {"bone": "LeftThigh", "from": [0.1, 0.9, 0], "to": [0.1, 0.55, 0], "radius": 0.06, "mass": 7.1,
//!      "axis": [-1, 0, 0], "bend": [-25, 100], "side": [-35, 35], "twist": [-25, 25]}
//!   ]
//! }
//! ```
//!
//! **A part** moves its `bone` and every bone under it that no other part
//! names. Its joint sits where that bone starts and holds it to the part above
//! (the nearest bone above that has one). So taking a row out gives its bones
//! to the part above it, and the body stays whole.
//!
//! **Where a shape is** is said in the model's own frame as it stands at rest,
//! in metres once the import settings are applied: what a picture of the model
//! shows is what the numbers say. A character drawn bigger has a bigger body.
//!
//! **How a joint bends** is in degrees from the rest pose: `bend` about `axis`,
//! `side` about the axis square to it and to the part, `twist` along the part.
//!
//! The file is this struct through the field walker a scene's components are
//! read with, so its keys and its error messages are theirs.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const serialization = @import("../scene/serialization.zig");
const math = @import("../math/vec.zig");

const Allocator = std.mem.Allocator;
const FieldDescriptor = component_meta.FieldDescriptor;
const RowsDescriptor = component_meta.RowsDescriptor;

/// What the file's name ends in, after the model's.
pub const suffix = ".body.json";
/// Most parts one body has: a dragon with wings, four legs and a tail.
pub const max_parts: usize = 32;
/// Most pairs of parts told never to touch.
pub const max_ignored: usize = 32;
/// Bytes of a bone's name, the NUL included.
pub const bone_capacity: usize = 64;
/// Largest file read.
pub const max_bytes: usize = 64 * 1024;
/// The lightest and the heaviest a part may be, kilograms.
pub const min_mass: f32 = 0.001;
pub const max_mass: f32 = 1.0e6;

/// The file of `model` (`assets/hero.glb`), in `buffer`; null when the name
/// does not fit.
pub fn pathFor(buffer: []u8, model: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buffer, "{s}" ++ suffix, .{model}) catch null;
}

/// The model `path` is the body of, or null when it is no body file.
pub fn modelOf(path: []const u8) ?[]const u8 {
    if (path.len <= suffix.len or !std.mem.endsWith(u8, path, suffix)) return null;
    return path[0 .. path.len - suffix.len];
}

/// What a part is made of.
pub const Shape = enum(u8) {
    /// A pill from `from` to `to` (the middles of its round ends), `radius` thick.
    capsule = 0,
    /// A box from the middle of the face at `from` to the middle of the face
    /// at `to`, `width` along the joint's `axis` and `depth` across both.
    box = 1,
    /// A ball at `from`, of `radius`.
    sphere = 2,
};

/// One rigid part.
pub const Part = struct {
    bone: [bone_capacity]u8 = @splat(0),
    bone_len: u8 = 0,
    shape: Shape = .capsule,
    from: math.Vec = .{ 0, 0, 0, 0 },
    to: math.Vec = .{ 0, 0, 0, 0 },
    radius: f32 = 0,
    width: f32 = 0,
    depth: f32 = 0,
    /// Kilograms, whatever size the character is drawn at.
    mass: f32 = 1,
    /// What the joint bends about, in the model's frame at rest.
    axis: math.Vec = .{ 1, 0, 0, 0 },
    /// Least and most degrees about `axis` (the right-hand rule: about +X, a
    /// part pointing down swings back).
    bend: math.Vec = .{ 0, 0, 0, 0 },
    /// Least and most degrees about the axis square to `axis` and the part:
    /// more turns the part toward `axis`.
    side: math.Vec = .{ 0, 0, 0, 0 },
    /// Least and most degrees about the part's own length.
    twist: math.Vec = .{ 0, 0, 0, 0 },

    pub fn getBone(self: *const Part) []const u8 {
        return self.bone[0..self.bone_len];
    }

    /// Name the bone; false when the name is too long to keep.
    pub fn setBone(self: *Part, name: []const u8) bool {
        if (name.len == 0 or name.len >= bone_capacity) return false;
        self.bone = @splat(0);
        @memcpy(self.bone[0..name.len], name);
        self.bone_len = @intCast(name.len);
        return true;
    }
};

/// Two parts that pass through each other.
pub const Ignored = struct {
    part: [bone_capacity]u8 = @splat(0),
    part_len: u8 = 0,
    other: [bone_capacity]u8 = @splat(0),
    other_len: u8 = 0,

    pub fn getPart(self: *const Ignored) []const u8 {
        return self.part[0..self.part_len];
    }

    pub fn getOther(self: *const Ignored) []const u8 {
        return self.other[0..self.other_len];
    }
};

pub const Body = struct {
    parts: [max_parts]Part = @splat(.{}),
    part_count: u8 = 0,
    ignore: [max_ignored]Ignored = @splat(.{}),
    ignore_count: u8 = 0,

    pub fn list(self: *const Body) []const Part {
        return self.parts[0..@min(self.part_count, max_parts)];
    }

    pub fn ignored(self: *const Body) []const Ignored {
        return self.ignore[0..@min(self.ignore_count, max_ignored)];
    }

    /// The part of `bone`, or null.
    pub fn find(self: *const Body, bone: []const u8) ?usize {
        for (self.list(), 0..) |*part, index| {
            if (std.mem.eql(u8, part.getBone(), bone)) return index;
        }
        return null;
    }

    /// The parts' masses together.
    pub fn mass(self: *const Body) f32 {
        var total: f32 = 0;
        for (self.list()) |*part| total += part.mass;
        return total;
    }
};

const part_fields = [_]FieldDescriptor{
    .{ .name = "bone", .display_name = "Bone", .field_type = .string, .len_field = "bone_len", .tooltip = "The bone this part moves, with every bone under it that no other part names. Its joint is where the bone starts." },
    .{ .name = "shape", .display_name = "Shape", .field_type = .enum_field, .omit_default = true, .tooltip = "capsule (from, to, radius), box (from, to, width along axis, depth) or sphere (from, radius)." },
    .{ .name = "from", .display_name = "From", .field_type = .vec3, .min = -1.0e5, .max = 1.0e5, .speed = 0.01, .tooltip = "Where the shape starts, in the model's frame at rest: the middle of a capsule's round end, of a box's face, of a ball." },
    .{ .name = "to", .display_name = "To", .field_type = .vec3, .min = -1.0e5, .max = 1.0e5, .speed = 0.01, .omit_default = true, .tooltip = "Where it ends." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.0, .max = 1.0e5, .speed = 0.005, .omit_default = true, .tooltip = "Capsule and sphere: how thick." },
    .{ .name = "width", .display_name = "Width", .field_type = .float, .min = 0.0, .max = 1.0e5, .speed = 0.01, .omit_default = true, .tooltip = "Box: how wide along the joint's axis." },
    .{ .name = "depth", .display_name = "Depth", .field_type = .float, .min = 0.0, .max = 1.0e5, .speed = 0.01, .omit_default = true, .tooltip = "Box: how deep across its length and its axis." },
    .{ .name = "mass", .display_name = "Mass", .field_type = .float, .min = min_mass, .max = max_mass, .speed = 0.1, .tooltip = "Kilograms, whatever size the character is drawn at. A part more than ten times lighter than the one it holds shakes." },
    .{ .name = "axis", .display_name = "Axis", .field_type = .vec3, .min = -1.0, .max = 1.0, .speed = 0.01, .omit_default = true, .tooltip = "What the joint bends about, in the model's frame at rest: across the knee for a shin." },
    .{ .name = "bend", .display_name = "Bend", .field_type = .vec2, .min = -180.0, .max = 180.0, .speed = 1, .omit_default = true, .tooltip = "Least and most degrees about the axis, from the rest pose: a shin [0, 140]." },
    .{ .name = "side", .display_name = "Side", .field_type = .vec2, .min = -180.0, .max = 180.0, .speed = 1, .omit_default = true, .tooltip = "Least and most degrees sideways, square to the axis: about nothing for a knee, wide for a hip." },
    .{ .name = "twist", .display_name = "Twist", .field_type = .vec2, .min = -180.0, .max = 180.0, .speed = 1, .omit_default = true, .tooltip = "Least and most degrees about the part's own length." },
};

const ignored_fields = [_]FieldDescriptor{
    .{ .name = "part", .display_name = "Part", .field_type = .string, .len_field = "part_len", .tooltip = "A part's bone." },
    .{ .name = "other", .display_name = "Other", .field_type = .string, .len_field = "other_len", .tooltip = "The part it passes through." },
};

const rows = [_]RowsDescriptor{
    .{ .name = "parts", .display_name = "Parts", .row_name = "Part", .count_field = "part_count", .fields = &part_fields, .tooltip = "The rigid parts, the hips first." },
    .{ .name = "ignore", .display_name = "Ignore", .row_name = "Pair", .count_field = "ignore_count", .fields = &ignored_fields, .omit_default = true, .tooltip = "Pairs of parts that pass through each other. Neighbours and parts that overlap at rest already do." },
};

/// The file's description: what the field walker reads it with. Not a
/// registered component.
pub const meta = component_meta.describeWithRows(Body, .{
    .name = "SkeletonBody",
    .category = "Physics",
    .description = "The physics body of a skinned character: its parts, their joints and their masses.",
}, &.{}, &rows);

/// One row alone: how the writer puts a part on a line of its own.
const part_meta = component_meta.describe(Part, .{ .name = "SkeletonPart" }, &part_fields);
const ignored_meta = component_meta.describe(Ignored, .{ .name = "SkeletonIgnored" }, &ignored_fields);

pub const ParseError = error{
    /// Not JSON, or not a JSON object.
    InvalidJson,
    /// A key or a value is not one a body has; `Diag` says which.
    InvalidField,
    OutOfMemory,
};

/// What went wrong, in the scene loader's words.
pub const Diag = struct {
    inner: serialization.Diag = .{},
    buffer: [160]u8 = undefined,
    length: usize = 0,

    pub fn message(self: *const Diag) []const u8 {
        if (self.length > 0) return self.buffer[0..self.length];
        return self.inner.message();
    }

    fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.buffer, fmt, args) catch return;
        self.length = written.len;
    }
};

/// Read a body file into `out`.
pub fn parse(allocator: Allocator, json: []const u8, out: *Body, diag: *Diag) ParseError!void {
    diag.length = 0;
    // A place past its range has no length left in a float, and so no direction.
    diag.inner = .{ .vectors_in_range = true };
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diag.set("not valid JSON ({s})", .{@errorName(err)});
            return error.InvalidJson;
        },
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        diag.set("expected a JSON object with parts", .{});
        return error.InvalidJson;
    }
    out.* = .{};
    serialization.applyComponentJsonDiag(&meta, @ptrCast(out), parsed.value, &diag.inner) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidField,
    };
}

/// The line, from 1, that row `index` of `table` (`parts` or `ignore`) starts
/// on in a file's text; null when it isn't there.
pub fn lineOf(text: []const u8, table: []const u8, index: usize) ?u32 {
    var line: u32 = 1;
    var depth: usize = 0;
    var key: []const u8 = "";
    var inside = false;
    var row: usize = 0;
    var at: usize = 0;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '\n' => line += 1,
        '"' => {
            const start = at + 1;
            at = start;
            while (at < text.len and text[at] != '"') at += if (text[at] == '\\') 2 else 1;
            if (depth == 1) key = text[start..@min(at, text.len)];
        },
        '[', '{' => {
            if (depth == 2 and inside) {
                if (row == index) return line;
                row += 1;
            }
            depth += 1;
            if (depth == 2) inside = std.mem.eql(u8, key, table);
        },
        ']', '}' => depth -|= 1,
        else => {},
    };
    return null;
}

/// A body as its file: a part on each line, what is at its default left out.
/// Caller frees.
pub fn encode(allocator: Allocator, body: *const Body) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    write(&out.writer, body) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(writer: *std.Io.Writer, body: *const Body) !void {
    try writer.writeAll("{\n  \"parts\": [");
    for (body.list(), 0..) |*part, index| try writeRow(writer, &part_meta, @ptrCast(part), index);
    try writer.writeAll("\n  ]");
    if (body.ignored().len > 0) {
        try writer.writeAll(",\n  \"ignore\": [");
        for (body.ignored(), 0..) |*pair, index| try writeRow(writer, &ignored_meta, @ptrCast(pair), index);
        try writer.writeAll("\n  ]");
    }
    try writer.writeAll("\n}\n");
}

fn writeRow(writer: *std.Io.Writer, row_meta: *const component_meta.ComponentMeta, row: [*]const u8, index: usize) !void {
    try writer.writeAll(if (index == 0) "\n    " else ",\n    ");
    var stringify = std.json.Stringify{ .writer = writer, .options = .{} };
    try serialization.writeComponentAs(&stringify, row_meta, row, &.{}, .file);
}

test {
    _ = @import("skeleton_body_tests.zig");
}
