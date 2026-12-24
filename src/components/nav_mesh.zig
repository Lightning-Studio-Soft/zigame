//! **NavMesh**: how the level's walkable ground is found
//! (docs/NAVIGATION.md → "Sizes", "Tiles"). A scene needs none: without one
//! every number is its default and the mesh is built where agents walk.
//!
//! The first one of a scene (the lowest entity) counts. Its size is that of
//! the body a question without an agent is about (`zigame.nav.nearest` with no
//! size); each agent has a mesh for its own.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// Longest `ignore_layers` text.
pub const max_layers_len: usize = 95;

pub const NavMesh = struct {
    radius: f32 = 0.4,
    height: f32 = 1.8,
    step_height: f32 = 0.3,
    max_slope_deg: f32 = 45,
    /// Side of a cell in metres; 0 is a third of the radius.
    cell: f32 = 0,
    /// Metres round this entity that are built when the scene starts; 0
    /// builds only where agents walk.
    ahead: f32 = 0,
    /// Collision layers that are no ground and no obstacle: `debris, water`.
    ignore_layers: [max_layers_len + 1]u8 = @splat(0),
    ignore_layers_len: u8 = 0,
    /// Whether jumps, drops and ledges are found by rule.
    links: bool = true,

    pub fn getIgnoreLayers(self: *const NavMesh) []const u8 {
        return self.ignore_layers[0..@min(self.ignore_layers_len, max_layers_len)];
    }

    /// Set the ignored layers (truncated at 95 bytes).
    pub fn setIgnoreLayers(self: *NavMesh, text: []const u8) void {
        const length = @min(text.len, max_layers_len);
        self.ignore_layers = @splat(0);
        @memcpy(self.ignore_layers[0..length], text[0..length]);
        self.ignore_layers_len = @intCast(length);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.05, .max = 10, .speed = 0.01, .tooltip = "Half width in metres of the body a question without an agent is about. Each agent has a mesh for its own size." },
    .{ .name = "height", .display_name = "Height", .field_type = .float, .min = 0.1, .max = 60, .speed = 0.01, .tooltip = "How tall that body is, in metres." },
    .{ .name = "step_height", .display_name = "Step Height", .field_type = .float, .min = 0, .max = 10, .speed = 0.01, .tooltip = "The highest ledge it walks up, in metres." },
    .{ .name = "max_slope_deg", .display_name = "Max Slope", .field_type = .float, .min = 0, .max = 85, .speed = 1, .tooltip = "The steepest ground it walks on, in degrees." },
    .{ .name = "cell", .display_name = "Cell", .field_type = .float, .min = 0, .max = 1, .speed = 0.01, .tooltip = "Side of a cell in metres, for every size. Smaller finds narrower ways and takes longer. 0 is a third of the radius." },
    .{ .name = "ahead", .display_name = "Ahead", .field_type = .float, .min = 0, .max = 4000, .speed = 1, .tooltip = "Metres round this entity that are built when the scene starts. 0 builds only where agents walk." },
    .{ .name = "ignore_layers", .display_name = "Ignore Layers", .field_type = .string, .len_field = "ignore_layers_len", .tooltip = "Collision layers that are no ground and no obstacle, by name: debris, water." },
    .{ .name = "links", .display_name = "Links", .field_type = .bool, .tooltip = "Whether jumps, drops and ledges are found by rule, for the agents that can take them." },
};

pub const meta = component_meta.describe(NavMesh, .{
    .name = "NavMesh",
    .category = "Behaviour",
    .description = "The level's navmesh, the ground agents walk on: the size asked about, the cells, what is built ahead and which layers count. Nothing is baked and a scene needs none: the ground is built where agents walk, and again where the level changes.",
    .also = "navigation pathfinding walkable bake",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
