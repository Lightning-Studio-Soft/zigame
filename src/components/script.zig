//! Lua script attached to an entity (Phase 4 implementation).
//!
//! Besides the two fields below, a `Script` carries whatever its own file
//! declares with `zigame.fields { speed = { 5, min = 0, max = 20 } }`: those
//! values live in `values`, and `scripting/script_fields.zig` describes them at
//! runtime through the registry's `DynamicFields` hook. So an agent-written
//! behaviour is tweakable from the drawer the moment it exists, and the number
//! lives in the scene file, never in the script (docs/SCRIPTING.md).
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Bytes reserved for the declared fields' values: 32 numbers take 128, so
/// the rest is room for vectors (16), colours (16) and strings (33) among
/// them (docs/SCRIPTING.md).
/// `script_fields.values_capacity` reads this buffer's size.
pub const values_capacity: usize = 256;

pub const ScriptComponent = struct {
    /// Script file path, project-relative (e.g. `scripts/player.lua`).
    path: [128]u8 = @splat(0),
    path_len: u8 = 0,
    /// Whether the script is enabled.
    enabled: bool = true,
    /// **Keeps running while a screen pauses the world** (docs/SCRIPTING.md
    /// -> "While the world is paused"): its `on_update`, timers and
    /// coroutines go on behind a pause or options screen, where every other
    /// script's wait (every script's listeners hear events either way). Off by
    /// default.
    runs_while_paused: bool = false,
    /// **The declared fields' values**, laid out by the script's own
    /// `zigame.fields` declaration. Opaque here on purpose: this file must not
    /// know what any given script declares, and the descriptors that do come
    /// from the registry. All zero when a script declares nothing.
    values: [values_capacity]u8 = @splat(0),

    pub fn setPath(self: *ScriptComponent, script_path: []const u8) void {
        const copy_len = @min(script_path.len, 127);
        @memcpy(self.path[0..copy_len], script_path[0..copy_len]);
        self.path[copy_len] = 0;
        self.path_len = @intCast(copy_len);
    }

    pub fn getPath(self: *const ScriptComponent) []const u8 {
        return self.path[0..self.path_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "path", .display_name = "Script", .field_type = .string, .len_field = "path_len", .tooltip = "Project-relative Lua file, e.g. scripts/player.lua." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off stops the script (its on_destroy runs); on starts it fresh." },
    .{ .name = "runs_while_paused", .display_name = "Runs while paused", .field_type = .bool, .omit_default = true, .tooltip = "Keeps running (on_update, its timers and coroutines) while a screen pauses the world: a pause or options menu's own script." },
};

pub const meta = component_meta.describe(ScriptComponent, .{
    .name = "Script",
    .category = "Scripting",
    .description = "Lua script attached to this entity.",
    .also = "code behaviour logic program",
}, &fields);
