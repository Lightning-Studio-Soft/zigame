//! **The AnimationStates card's read-only State line** (docs/EDITOR.md →
//! "The inspector"; docs/RENDERING.md → "State machines"): where each layer's
//! machine is, as one line under the Machine field — "Walk 1.2 s · Arms:
//! Attack → Rest 40%". The engine writes these rows every frame, so they are
//! read, never edited; a stopped scene shows where each layer will start.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const theme_dvui = @import("theme_dvui.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const drawer_widgets = @import("drawer_widgets.zig");
const components = @import("../components/mod.zig");
const animation = @import("../animation/animation.zig");
const component_meta = @import("../ecs/component_meta.zig");
const Session = @import("../ops/ops.zig").Session;

const Entity = @import("../ops/api.zig").Entity;
const ComponentMeta = component_meta.ComponentMeta;
const AnimationStates = components.AnimationStates;
const Machine = animation.Machine;
const row_height = inspect_drawer.row_height;

/// The line's label: shorter than "Machine", the card's one field, so the
/// measured label column always holds it.
pub const label = "State";

/// Bytes the line can hold: nine layers of two names and their numbers.
pub const max_line = 512;

/// Draw the State line on an `AnimationStates` card; nothing on any other.
pub fn drawMachineState(session: *Session, entity: Entity, meta: *const ComponentMeta, index: usize, column: f32) void {
    if (meta.type_id != components.typeId(AnimationStates)) return;
    const states = session.world.getComponent(entity, AnimationStates) orelse return;
    if (states.getMachine().len == 0) return;
    var buffer: [max_line]u8 = undefined;
    const text = summary(&buffer, states, session.animation_library.machine(states.getMachine()));

    const theme = ds.tokens.current;
    const key = index * 256 + 254;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = row_height },
    });
    defer row.deinit();
    var label_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = key,
        .min_size_content = .{ .w = column, .h = row_height },
        .max_size_content = .{ .w = column, .h = dvui.max_float_safe },
        .gravity_y = 0.5,
    });
    dvui.labelNoFmt(@src(), label, .{}, .{
        .id_extra = key,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.muted) },
        .gravity_y = 0.5,
    });
    label_box.deinit();
    var wrap = drawer_widgets.valueWrap(@src(), key, .horizontal);
    defer wrap.deinit();
    // State and layer names, which a narrow drawer may cut with "…": the
    // whole of it is the `animation_states` tool's.
    theme_dvui.oneLine(@src(), text, .{}, .{
        .id_extra = key,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        .gravity_y = 0.5,
        .expand = .horizontal,
    });
}

/// The line's words: each layer the machine plays on, in the file's order,
/// with its state, the seconds in it and any running transition; a layer
/// not entered yet says where it starts.
pub fn summary(buffer: []u8, states: *const AnimationStates, machine: ?*const Machine) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    const found = machine orelse {
        writer.writeAll("the machine file cannot be read (zigame check says why)") catch {};
        return writer.buffered();
    };
    var names: [components.animation_states_mod.max_machine_layers][]const u8 = undefined;
    const layers = found.layerNames(&names);
    if (layers.len == 0) {
        writer.writeAll("the machine has no states") catch {};
        return writer.buffered();
    }
    for (layers, 0..) |layer, position| {
        if (position > 0) writer.writeAll(" · ") catch break;
        if (layer.len > 0) writer.print("{s}: ", .{layer}) catch break;
        const row = rowOf(states, layer) orelse {
            writer.print("starts in {s}", .{found.firstStateOf(layer).?.getName()}) catch break;
            continue;
        };
        if (row.getFrom().len > 0) {
            writer.print("{s} → {s} {d:.0}%", .{ row.getFrom(), row.getState(), row.fadeWeight() * 100 }) catch break;
        } else {
            writer.print("{s} {d:.1} s", .{ row.getState(), row.time }) catch break;
        }
    }
    return writer.buffered();
}

fn rowOf(states: *const AnimationStates, layer: []const u8) ?*const components.AnimationLayerState {
    for (states.layerList()) |*row| {
        if (std.mem.eql(u8, row.getLayer(), layer)) return row;
    }
    return null;
}

test {
    _ = @import("drawer_states_tests.zig");
}
