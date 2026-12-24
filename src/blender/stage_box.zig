//! **How big a stage's model will about be** (docs/ASSETS.md → "Side by
//! side"), from what the stage was asked for and before Blender has started:
//! the plain box that stands in the scene until the model is in it
//! (`AssetCache.expect`). In the engine's axes (y up, metres, the feet at the
//! origin), and only about: a box of the right size reads as the thing's place,
//! and no test of the game's looks at it.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");

/// What a model nobody can tell the size of gets: a metre, on the ground.
const unknown: gltf.Bounds = standing(1, 1, 1);

/// The box of what `stage_name` makes with `params_json`.
pub fn of(arena: std.mem.Allocator, stage_name: []const u8, params_json: []const u8) gltf.Bounds {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, params_json, .{}) catch return unknown;
    if (parsed != .object) return unknown;
    const given: Given = .{ .object = parsed.object };
    const stage = std.meta.stringToEnum(Stage, stage_name) orelse return unknown;
    return switch (stage) {
        .creature => blk: {
            const scale = given.number("scale", 1);
            if (given.is("preset", "kit") or given.is("kind", "biped")) break :blk standing(0.34 * scale, 0.75 * scale, 0.54 * scale);
            break :blk standing(0.31 * scale, 0.65 * scale, 0.85 * scale);
        },
        // `size` is what it is cut from: about two thirds are left.
        .rock => standing(0.62 * given.lane("size", 0, 1.2), 0.72 * given.lane("size", 2, 0.8), 0.68 * given.lane("size", 1, 1)),
        .island => blk: {
            const radius = given.number("radius", 2);
            break :blk .{ .min = .{ -radius, -given.number("height", 3.2), -radius * given.number("depth", 0.85) }, .max = .{ radius, 0.15, radius * given.number("depth", 0.85) } };
        },
        .tree => blk: {
            const height = given.number("height", 3);
            const width = height * @as(f32, if (given.is("kind", "pine")) 0.6 else 0.8);
            break :blk standing(width, height, width);
        },
        .bush => blk: {
            const radius = given.number("radius", 0.6);
            break :blk standing(2 * radius, given.number("height", 1.15 * radius), 2 * radius);
        },
        .crystal => blk: {
            const height = given.number("height", 1);
            break :blk standing(0.75 * height, height, 0.75 * height);
        },
        .lantern => blk: {
            const height = given.number("height", 0.6);
            const radius = given.number("radius", 0.37 * height);
            const post = if (given.is("style", "standing")) given.number("post", 1.2) else 0;
            break :blk standing(2 * radius, height + post, 2 * radius);
        },
        .base_mesh, .character => blk: {
            const height = given.number("height", 1.75);
            break :blk standing(0.5 * height, height, 0.25 * height);
        },
    };
}

const Stage = enum { creature, rock, island, tree, bush, crystal, lantern, base_mesh, character };

/// A box `width` by `depth`, `height` tall, standing on its origin.
fn standing(width: f32, height: f32, depth: f32) gltf.Bounds {
    return .{ .min = .{ -width / 2, 0, -depth / 2 }, .max = .{ width / 2, height, depth / 2 } };
}

/// The stage's parameters, as they were given: checked before this
/// (`stage_params.refusal`), so what does not read takes the default.
const Given = struct {
    object: std.json.ObjectMap,

    fn number(self: Given, key: []const u8, default: f32) f32 {
        return asNumber(self.object.get(key)) orelse default;
    }

    fn lane(self: Given, key: []const u8, index: usize, default: f32) f32 {
        const value = self.object.get(key) orelse return default;
        if (value != .array or index >= value.array.items.len) return default;
        return asNumber(value.array.items[index]) orelse default;
    }

    fn is(self: Given, key: []const u8, word: []const u8) bool {
        const value = self.object.get(key) orelse return false;
        return value == .string and std.mem.eql(u8, value.string, word);
    }

    fn asNumber(value: ?std.json.Value) ?f32 {
        const number_value: f64 = switch (value orelse return null) {
            .float => |float| float,
            .integer => |integer| @floatFromInt(integer),
            .number_string, .string => |text| std.fmt.parseFloat(f64, text) catch return null,
            else => return null,
        };
        if (!std.math.isFinite(number_value) or number_value <= 0 or number_value > 1000) return null;
        return @floatCast(number_value);
    }
};

test {
    _ = @import("stage_box_tests.zig");
}
