//! **Where a spawner's copies start, and how each one differs** — pure
//! functions of the spawner's settings, its seed and the copy's index.
//!
//! Nothing here reads a clock or keeps a generator: copy 37 of a spawner with
//! seed 9 lands in the same spot with the same colour on every machine, every
//! run, and in the editor's picture of it before Play. That is what lets the
//! editor draw a burst it has not made (`spawner_ghosts`), and what keeps a
//! replay of a 500-ball scene on the same digest.
//!
//! A variation row names `Component.field` (any number, vector or colour field
//! of the copy) or `velocity` (how fast the copy starts, given to its body by
//! the physics step: `spawner_launch`). Each lane is drawn between the row's
//! `min` and `max`; `uniform` draws once for every lane (a size, a grey).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const field_access = @import("../ecs/field_access.zig");
const math = @import("../math/vec.zig");
const clone_mod = @import("clone.zig");

const FieldDescriptor = component_meta.FieldDescriptor;
const ComponentMeta = component_meta.ComponentMeta;
const ComponentRegistry = registry_mod.ComponentRegistry;

/// How the copies are laid out round the spawner.
pub const Layout = enum(u8) { box, grid, ring, line };

/// The settings the layout and the variations read: a view of `Spawner`, so
/// this file needs nothing else of it.
pub const Settings = struct {
    layout: Layout = .box,
    burst: u32 = 0,
    count: u32 = 0,
    area: math.Vec = .{ 0, 0, 0, 0 },
    offset: math.Vec = .{ 0, 0, 0, 0 },
    grid: math.Vec = .{ 0, 0, 0, 0 },
    spacing: math.Vec = .{ 1, 1, 1, 0 },
    radius: f32 = 1,
    to: math.Vec = .{ 0, 0, 0, 0 },
};

/// How many copies the layout spreads over: the burst, else the count, else
/// one (a ring of one, a line of one: the start).
pub fn layoutCount(settings: Settings) u32 {
    if (settings.burst > 0) return settings.burst;
    if (settings.count > 0) return settings.count;
    return 1;
}

/// The grid's cells along x, y and z: a lane at 0 is worked out from the
/// copies it holds — one layer, as square as it can be on x and z.
pub fn gridCells(settings: Settings) [3]u32 {
    const total = layoutCount(settings);
    var cells = [3]u32{ wholeLane(settings.grid[0]), wholeLane(settings.grid[1]), wholeLane(settings.grid[2]) };
    if (cells[1] == 0) cells[1] = 1;
    if (cells[0] == 0) {
        const per_layer = std.math.divCeil(u32, total, cells[1]) catch 1;
        const across = if (cells[2] != 0) std.math.divCeil(u32, per_layer, cells[2]) catch 1 else std.math.sqrt(per_layer -| 1) + 1;
        cells[0] = @max(1, across);
    }
    if (cells[2] == 0) cells[2] = @max(1, std.math.divCeil(u32, total, cells[0] * cells[1]) catch 1);
    return cells;
}

fn wholeLane(value: f32) u32 {
    if (!(value >= 1)) return 0;
    if (value >= 1_000_000) return 1_000_000;
    return @intFromFloat(@round(value));
}

/// Where copy `index` starts: `here` is the spawner's position. The box
/// layout is exactly what the spawner always did (the same sums in the same
/// order, so a scene made before layouts keeps its digest); the others put
/// each copy on its point, then scatter it inside `area` round that point.
pub fn startPosition(here: math.Vec, settings: Settings, seed: u64, index: u32) math.Vec {
    var position = here + settings.offset;
    switch (settings.layout) {
        .box => {},
        .grid => {
            const cells = gridCells(settings);
            const slot = index % (cells[0] * cells[1] * cells[2]);
            const column = slot % cells[0];
            const row = (slot / cells[0]) % cells[2];
            const layer = slot / (cells[0] * cells[2]);
            position[0] += (@as(f32, @floatFromInt(column)) - @as(f32, @floatFromInt(cells[0] - 1)) / 2) * settings.spacing[0];
            position[1] += @as(f32, @floatFromInt(layer)) * settings.spacing[1];
            position[2] += (@as(f32, @floatFromInt(row)) - @as(f32, @floatFromInt(cells[2] - 1)) / 2) * settings.spacing[2];
        },
        .ring => {
            const total = layoutCount(settings);
            const turn = @as(f32, @floatFromInt(index % total)) / @as(f32, @floatFromInt(total));
            const angle = turn * std.math.tau;
            position[0] += settings.radius * @cos(angle);
            position[2] += settings.radius * @sin(angle);
        },
        .line => {
            const total = layoutCount(settings);
            const step = index % total;
            const along: f32 = if (total <= 1) 0 else @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(total - 1));
            const span = settings.to - settings.offset;
            position[0] += span[0] * along;
            position[1] += span[1] * along;
            position[2] += span[2] * along;
        },
    }
    const slot: u64 = index;
    position[0] += settings.area[0] * clone_mod.scatter(seed, slot * 3 + 0);
    position[1] += settings.area[1] * clone_mod.scatter(seed, slot * 3 + 1);
    position[2] += settings.area[2] * clone_mod.scatter(seed, slot * 3 + 2);
    return position;
}

// ─── Variations ──────────────────────────────────────────────────────

/// How many variation rows one spawner holds.
pub const max_variations: usize = 8;
/// The longest target a row may name (`Component.field`).
pub const max_target_len: usize = 63;
/// The target that is not a component field: how fast the copy starts.
pub const velocity_target = "velocity";

/// One row: what to vary on every copy, and between what.
pub const Variation = struct {
    /// `Component.field`, or `velocity`.
    field: [max_target_len + 1]u8 = @splat(0),
    field_len: u8 = 0,
    /// The smallest value, one number a lane.
    min: math.Vec = .{ 0, 0, 0, 0 },
    /// The largest value, one number a lane.
    max: math.Vec = .{ 0, 0, 0, 0 },
    /// One draw for every lane: a size that keeps its shape, a grey.
    uniform: bool = false,

    /// What the row names ("" when nothing).
    pub fn getField(self: *const Variation) []const u8 {
        return self.field[0..@min(self.field_len, max_target_len)];
    }

    /// Name the target (cut at `max_target_len`).
    pub fn setField(self: *Variation, text: []const u8) void {
        const len = @min(text.len, max_target_len);
        @memset(&self.field, 0);
        @memcpy(self.field[0..len], text[0..len]);
        self.field_len = @intCast(len);
    }
};

/// A row's fields, as the drawer, the scene file, the schema and Lua see them.
pub const variation_fields = [_]FieldDescriptor{
    .{ .name = "field", .display_name = "Field", .field_type = .string, .len_field = "field_len", .names = .one, .tooltip = "What each copy gets its own value of: Component.field (a number, vector or colour, e.g. Material.base_color, Transform.scale) or velocity, how fast it starts." },
    .{ .name = "min", .display_name = "Min", .field_type = .vec4, .speed = 0.05, .tooltip = "The smallest value, one number a lane (four numbers; a plain number field reads the first)." },
    .{ .name = "max", .display_name = "Max", .field_type = .vec4, .speed = 0.05, .tooltip = "The largest value, one number a lane." },
    .{ .name = "uniform", .display_name = "Uniform", .field_type = .bool, .tooltip = "One draw for every lane: a size that keeps its shape, a grey rather than a colour." },
};

/// The row table `Spawner` declares (added after 1.0.0: a file leaves it out
/// while it has no rows).
pub const rows_descriptor = component_meta.RowsDescriptor{
    .name = "variations",
    .display_name = "Variations",
    .row_name = "Variation",
    .count_field = "variation_count",
    .fields = &variation_fields,
    .omit_default = true,
    .since = "1.1.0",
    .tooltip = "Each copy gets its own value of these fields, drawn between min and max from the seed: the same copy gets the same value every run. At most 8 rows.",
};

/// Where a row's value goes.
pub const Target = union(enum) {
    /// A field of one of the copy's components (added with its defaults when
    /// the copy has none).
    field: struct { meta: *const ComponentMeta, descriptor: *const FieldDescriptor },
    /// How fast the copy starts: its physics body's velocity, metres a second.
    velocity,
};

/// A refusal, in words, for the person or the agent.
pub const Reason = struct {
    buffer: [200]u8 = undefined,
    len: usize = 0,

    /// The words.
    pub fn text(self: *const Reason) []const u8 {
        return self.buffer[0..self.len];
    }

    fn set(self: *Reason, comptime format: []const u8, format_args: anytype) void {
        const written = std.fmt.bufPrint(&self.buffer, format, format_args) catch self.buffer[0..];
        self.len = written.len;
    }
};

/// What `text` names, or why it names nothing a row can vary.
pub fn resolveTarget(registry: *const ComponentRegistry, text: []const u8, reason: *Reason) ?Target {
    if (std.mem.eql(u8, text, velocity_target)) return .velocity;
    if (text.len == 0) {
        reason.set("names no field: write Component.field (Material.base_color) or velocity", .{});
        return null;
    }
    const dot = std.mem.indexOfScalar(u8, text, '.') orelse {
        reason.set("\"{s}\" is not Component.field (Material.base_color) or velocity", .{text});
        return null;
    };
    const component = text[0..dot];
    const field_name = text[dot + 1 ..];
    const meta = registry.getMetaByName(component) orelse {
        reason.set("\"{s}\": there is no component named {s}", .{ text, component });
        return null;
    };
    const descriptor = meta.field(field_name) orelse {
        reason.set("\"{s}\": {s} has no field \"{s}\"", .{ text, component, field_name });
        return null;
    };
    switch (descriptor.field_type) {
        .float, .int, .vec2, .vec3, .vec4, .color => {},
        else => {
            reason.set("\"{s}\" is a {s} field: only numbers, vectors and colours vary", .{ text, @tagName(descriptor.field_type) });
            return null;
        },
    }
    if (descriptor.quaternion) {
        reason.set("\"{s}\" is a rotation: its four numbers do not vary one by one", .{text});
        return null;
    }
    return .{ .field = .{ .meta = meta, .descriptor = descriptor } };
}

/// Check every row in use; the first bad one's reason, or null when all are
/// good. The ops layer refuses a `set_component` (or an `edit_entities` row)
/// that would leave a bad one; a scene file that has one keeps loading, and
/// the spawner skips that row.
pub fn check(registry: *const ComponentRegistry, rows: []const Variation, reason: *Reason) bool {
    for (rows, 0..) |*row, index| {
        var why: Reason = .{};
        if (resolveTarget(registry, row.getField(), &why) == null) {
            reason.set("Spawner.variations[{d}].field {s}", .{ index, why.text() });
            return false;
        }
    }
    return true;
}

/// The salt that keeps the variations' draws apart from the layout's scatter.
const variation_salt: u64 = 0x5851F42D4C957F2D;

/// Row `row_index`'s value for copy `index`: four lanes between min and max.
pub fn draw(seed: u64, index: u32, row_index: usize, row: *const Variation) [4]f32 {
    var lanes: [4]f32 = undefined;
    const base = (@as(u64, index) * max_variations + row_index) * 4;
    const shared = unit(seed, base);
    inline for (0..4) |lane| {
        const share = if (row.uniform) shared else unit(seed, base + lane);
        lanes[lane] = row.min[lane] + (row.max[lane] - row.min[lane]) * share;
    }
    return lanes;
}

/// A repeatable number in 0 … 1.
fn unit(seed: u64, draw_index: u64) f32 {
    return (clone_mod.scatter(seed ^ variation_salt, draw_index) + 1) * 0.5;
}

/// Write a drawn value into `descriptor`'s field of a component's bytes: a
/// plain number takes the first lane (an int rounded, inside its range).
pub fn write(bytes: [*]u8, descriptor: *const FieldDescriptor, lanes: [4]f32) void {
    switch (descriptor.field_type) {
        .float => field_access.writeFloat(bytes, descriptor, lanes[0]),
        .int => {
            const floor: f64 = if (descriptor.signed) -2147483648.0 else 0.0;
            const low: f64 = @max(descriptor.min, floor);
            const high: f64 = @min(descriptor.max, 2147483647.0);
            const rounded = std.math.clamp(@round(@as(f64, lanes[0])), low, high);
            field_access.writeInt(bytes, descriptor, @intFromFloat(rounded)) catch {};
        },
        .vec2, .vec3, .vec4, .color => field_access.writeLanes(bytes, descriptor, lanes),
        else => {},
    }
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("spawner_layout_tests.zig");
}
