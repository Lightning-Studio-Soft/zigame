//! **The Environment card's preset row** (docs/RENDERING.md → "Environment"): under an `Environment`
//! component's fields, three buttons — Noon, Sunset, Night — that set the sky
//! and the sun together with one click.
//!
//! A click is the `set_environment` op, the same call `zigame environment .
//! preset sunset` and the agent's tool make: plain values into the
//! `Environment` and into the scene's first directional `Light`. So it is a
//! person's direct edit with a caption ("Set the sky to sunset", one `edit:`
//! checkpoint), and while the game is playing each of the (up to) three
//! components it wrote goes into the play-mode edit log, so Stop's Keep card
//! can keep it like any other tuned value.
//!
//! This file holds the words, the tags and the write; `inspect_drawer.zig`
//! draws the row (it owns the property grid's label column and margins). The
//! row leads the card, before the eighteen fields, with the three buttons in
//! the value column and no caption of their own.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const presets = @import("../environment/presets.zig");
const serialization = @import("../scene/serialization.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const log = @import("../util/log.zig").scoped(.editor);

const Session = ops_mod.Session;
const Preset = presets.Preset;

/// Every button's tag, in the order they are drawn, so a test (and the gate)
/// presses the real button.
pub const tags = [_][:0]const u8{ "environment-preset-noon", "environment-preset-sunset", "environment-preset-night" };

/// Every preset, in button order.
pub const order = [_]Preset{ .noon, .sunset, .night };

/// What a button says.
pub fn buttonLabel(preset: Preset) [:0]const u8 {
    return switch (preset) {
        .noon => "Noon",
        .sunset => "Sunset",
        .night => "Night",
    };
}

/// The checkpoint's subject for a click.
pub fn caption(buffer: []u8, preset: Preset) []const u8 {
    return std.fmt.bufPrint(buffer, "Set the sky to {s}", .{@tagName(preset)}) catch "Set the sky";
}

/// Apply `preset` through the op and, while playing, record what it wrote.
/// Answers false when the op refused (logged).
pub fn apply(session: *Session, preset: Preset) bool {
    var request_buffer: [48]u8 = undefined;
    const request = std.fmt.bufPrint(&request_buffer, "{{\"preset\":\"{s}\"}}", .{@tagName(preset)}) catch return false;
    session.ops().setEnvironment(request) catch |err| {
        log.err("environment preset {s}: {s}", .{ @tagName(preset), @errorName(err) });
        return false;
    };
    if (session.play_state == .stopped) return true;
    // Playing: Stop would restore the snapshot, so the fields the preset wrote
    // are written down for the Keep card — only those, because a play edit
    // holds 256 bytes of JSON and the whole Environment is three times that.
    if (components.environment_mod.owner(&session.world)) |sky| record(session, sky, components.environment_mod.meta.name, &environment_fields);
    if (presets.firstDirectional(&session.world)) |sun| {
        record(session, sun, "Transform", &.{"rotation"});
        record(session, sun, "Light", &.{ "color", "intensity" });
    }
    return true;
}

/// The `Environment` fields a preset writes (`presets.apply`).
const environment_fields = [_][]const u8{
    "sky",       "zenith_color",  "horizon_color",     "ground_color",
    "fog_color", "sky_intensity", "ambient_intensity", "reflection_intensity",
};

/// Write `fields` of `name` on `entity` into the play-mode edit log as one
/// partial `set_component` body.
fn record(session: *Session, entity: u32, name: []const u8, fields: []const []const u8) void {
    const meta = session.registry.getMetaByName(name) orelse return;
    const ptr = session.world.getComponentByMeta(entity, meta) orelse return;
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    writeFields(&json, meta, ptr, fields) catch {
        log.warn("environment preset: the {s} change is too long for the play-mode log", .{name});
        return;
    };
    inspect_drawer.recordPlayEdit(&session.play_changes, session.play_state, entity, name, writer.buffered());
}

fn writeFields(json: *std.json.Stringify, meta: *const @import("../ecs/component_meta.zig").ComponentMeta, ptr: [*]const u8, fields: []const []const u8) std.json.Stringify.Error!void {
    try json.beginObject();
    for (fields) |field_name| {
        const descriptor = meta.field(field_name) orelse continue;
        try json.objectField(field_name);
        try serialization.writeField(json, descriptor, ptr);
    }
    try json.endObject();
}

test {
    _ = @import("environment_card_tests.zig");
    // The Environment's own glyph in the tree, the rule and a real frame.
    _ = @import("environment_icon_tests.zig");
}
