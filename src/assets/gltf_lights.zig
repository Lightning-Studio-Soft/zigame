//! **The lights a glTF holds** (`KHR_lights_punctual`, docs/ASSETS.md →
//! "Lights in a model"), read when an import stands the model in the scene. The
//! runtime's reader leaves them out: a light is an entity, not part of a mesh.
const std = @import("std");
const gltf = @import("gltf.zig");
const math = @import("../math/vec.zig");
const tree_mod = @import("compressed/gltf_tree.zig");
const Budget = @import("compressed/budget.zig").Budget;

const Allocator = std.mem.Allocator;
const Tree = tree_mod.Tree;
const ObjectMap = tree_mod.ObjectMap;

pub const extension = "KHR_lights_punctual";

/// Nodes deeper than this are not looked at.
const max_depth = 256;

/// glTF measures light as the eye does, the engine (like Blender) in watts:
/// this many of one to the other, as Blender's exporter has it.
const lumens_per_watt = 683;
/// A file whose strongest sun or lamp is under these gave plain numbers, not
/// lux and candela, whatever the format says.
const least_lux = 20;
const least_candela = 100;
/// Past any lamp: a file that lies doesn't wash the scene out to nothing.
const most_intensity = 10_000;

pub const Kind = enum { directional, point, spot };

pub const Light = struct {
    name: []const u8,
    kind: Kind,
    /// Linear, 0..1.
    color: [3]f32,
    /// On the engine's scale.
    intensity: f32,
    /// Metres; the distance at which it has faded out where the file says none.
    range: f32,
    /// Degrees from the middle of a spot's cone.
    inner_cone: f32 = 0,
    outer_cone: f32 = 45,
    /// The node it hangs on, in the model's own space.
    node: math.Mat,

    pub fn position(self: *const Light, root: math.Mat) math.Vec {
        const at = math.mul(self.node, root)[3];
        return math.vec3(at[0], at[1], at[2]);
    }

    /// The turn that points an entity's -Z where the light shines.
    pub fn rotation(self: *const Light, root: math.Mat) math.Quat {
        if (self.kind == .point) return math.qidentity;
        const whole = math.mul(self.node, root);
        const toward = math.normalize3(math.vec3(-whole[2][0], -whole[2][1], -whole[2][2]));
        if (!std.math.isFinite(toward[0] + toward[1] + toward[2])) return math.qidentity;
        // The shortest way there from -Z; half a turn has no shortest, any will do.
        if (toward[2] > 0.99999) return .{ 0, 1, 0, 0 };
        const turn: math.Quat = .{ toward[1], -toward[0], 0, 1 - toward[2] };
        return turn / @as(math.Quat, @splat(@sqrt(@reduce(.Add, turn * turn))));
    }
};

/// Every light the model's scene shows, in the file's order of nodes. A file
/// that can't be read has none: its reader says why.
pub fn read(arena: Allocator, bytes: []const u8) error{OutOfMemory}![]const Light {
    if (std.mem.indexOf(u8, bytes, extension) == null) return &.{};
    var budget = Budget.init(arena);
    var diag = gltf.Diag{};
    var tree = Tree.open(arena, &budget, &diag, bytes, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else &.{};
    const held = tree_mod.extensionIn(&tree.root, extension) orelse return &.{};
    const kinds = tree_mod.arrayIn(held, "lights");
    if (kinds.len == 0) return &.{};
    var reader = Reader{ .tree = &tree, .arena = arena, .kinds = kinds };
    reader.seen = try arena.alloc(bool, tree.list("nodes").len);
    @memset(reader.seen, false);
    try reader.scene();
    reader.weigh();
    return reader.lights.items;
}

const Reader = struct {
    tree: *Tree,
    arena: Allocator,
    kinds: []tree_mod.Value,
    /// A node hangs on one other: one met twice is a ring, or a lie.
    seen: []bool = &.{},
    lights: std.ArrayList(Light) = .empty,

    fn scene(self: *Reader) error{OutOfMemory}!void {
        const scenes = self.tree.list("scenes");
        const wanted = tree_mod.intIn(&self.tree.root, "scene") orelse 0;
        if (wanted < 0 or wanted >= scenes.len or scenes[@intCast(wanted)] != .object) return;
        for (tree_mod.arrayIn(&scenes[@intCast(wanted)].object, "nodes")) |root| try self.node(root, math.identity(), 0);
    }

    fn node(self: *Reader, which: tree_mod.Value, above: math.Mat, depth: usize) error{OutOfMemory}!void {
        const nodes = self.tree.list("nodes");
        if (depth > max_depth or which != .integer or which.integer < 0 or which.integer >= nodes.len) return;
        const index: usize = @intCast(which.integer);
        if (self.seen[index] or nodes[index] != .object) return;
        self.seen[index] = true;
        const object = &nodes[index].object;
        const world = math.mul(localOf(object), above);
        if (tree_mod.extensionIn(object, extension)) |named| {
            if (tree_mod.intIn(named, "light")) |light| if (light >= 0 and light < self.kinds.len and self.kinds[@intCast(light)] == .object) {
                try self.lights.append(self.arena, lightOf(object, &self.kinds[@intCast(light)].object, world));
            };
        }
        for (tree_mod.arrayIn(object, "children")) |child| try self.node(child, world, depth + 1);
    }

    /// Bring the file's numbers to the engine's scale.
    fn weigh(self: *Reader) void {
        const measured = for (self.lights.items) |light| {
            if (light.intensity >= @as(f32, if (light.kind == .directional) least_lux else least_candela)) break true;
        } else false;
        for (self.lights.items) |*light| {
            if (measured) light.intensity /= lumens_per_watt;
            light.intensity = @min(light.intensity, most_intensity);
            // Where it has faded to a hundredth of a watt on a square metre.
            if (light.range <= 0) light.range = std.math.clamp(@sqrt(light.intensity * 100), 1, 200);
        }
    }
};

fn lightOf(node: *const ObjectMap, kind: *const ObjectMap, world: math.Mat) Light {
    const type_name = tree_mod.stringIn(kind, "type") orelse "";
    const spot = tree_mod.objectIn(kind, "spot");
    const inner = if (spot) |cone| number(cone.get("innerConeAngle"), 0) else 0;
    const outer = if (spot) |cone| number(cone.get("outerConeAngle"), std.math.pi / 4.0) else std.math.pi / 4.0;
    const outer_degrees = std.math.clamp(std.math.radiansToDegrees(outer), 0.1, 89.9);
    var light = Light{
        .name = tree_mod.stringIn(node, "name") orelse tree_mod.stringIn(kind, "name") orelse "Light",
        .kind = if (std.mem.eql(u8, type_name, "directional")) .directional else if (std.mem.eql(u8, type_name, "spot")) .spot else .point,
        .color = .{ 1, 1, 1 },
        .intensity = @max(0, number(kind.get("intensity"), 1)),
        .range = number(kind.get("range"), 0),
        .inner_cone = std.math.clamp(std.math.radiansToDegrees(inner), 0, outer_degrees),
        .outer_cone = outer_degrees,
        .node = world,
    };
    const color = tree_mod.arrayIn(kind, "color");
    if (color.len == 3) for (color, &light.color) |value, *out| {
        out.* = std.math.clamp(number(value, 1), 0, 1);
    };
    return light;
}

/// The node's own placement: a matrix, or a size, a turn and a move.
fn localOf(node: *const ObjectMap) math.Mat {
    const given = tree_mod.arrayIn(node, "matrix");
    if (given.len == 16) {
        var matrix: math.Mat = undefined;
        for (0..4) |row| matrix[row] = numbers(4, given[row * 4 ..][0..4], @splat(0));
        return matrix;
    }
    const size = numbers(3, tree_mod.arrayIn(node, "scale"), .{ 1, 1, 1, 0 });
    const turn = numbers(4, tree_mod.arrayIn(node, "rotation"), .{ 0, 0, 0, 1 });
    const move = numbers(3, tree_mod.arrayIn(node, "translation"), @splat(0));
    return math.mul(math.scalingV(size), math.mul(math.quatToMat(turn), math.translationV(move)));
}

fn numbers(comptime count: usize, values: []const tree_mod.Value, absent: [4]f32) math.Vec {
    if (values.len != count) return absent;
    var out = absent;
    for (values, out[0..count]) |value, *part| part.* = number(value, part.*);
    return out;
}

fn number(value: ?tree_mod.Value, absent: f32) f32 {
    const read_as: f64 = switch (value orelse return absent) {
        .integer => |whole| @floatFromInt(whole),
        .float => |real| real,
        else => return absent,
    };
    const narrow: f32 = @floatCast(read_as);
    return if (std.math.isFinite(narrow)) narrow else absent;
}

test {
    _ = @import("gltf_lights_tests.zig");
}
