//! **Made-up renames**, for the tests of what an old name does
//! (`ecs/old_name.zig`): a component that was called `Clasp` (and `Hook` before
//! that) and is `Grip` since 1.2.0, with a renamed field, table, row field and
//! word. Nothing real is renamed, so every reader is proved on these.
const std = @import("std");
const component_meta = @import("component_meta.zig");
const component_registry = @import("component_registry.zig");
const reactions = @import("../components/reactions.zig");

const OldWord = component_meta.OldWord;

pub const since = "1.2.0";

pub const Shape = enum(u8) {
    box,
    ball,

    pub const was = [_]OldWord{.{ .word = "cube", .now = "box", .since = since }};
};

pub const Finger = struct {
    /// Was `width`.
    size: f32 = 0.25,
    shape: Shape = .ball,
};

/// Was `Clasp`, and `Hook` before that.
pub const Grip = struct {
    /// Was `range`, and `distance` before that.
    reach: f32 = 1.5,
    shape: Shape = .ball,
    note: [32]u8 = @splat(0),
    note_len: u8 = 0,
    /// `Component.field`, for the names inside a string.
    shows: [64]u8 = @splat(0),
    shows_len: u8 = 0,
    /// Was `digits`.
    fingers: [4]Finger = @splat(.{}),
    finger_count: u8 = 0,
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,
};

pub const grip = component_meta.describeWithRows(
    Grip,
    .{ .name = "Grip", .was = &.{ .{ .name = "Clasp", .since = since }, .{ .name = "Hook", .since = "1.1.0" } }, .category = "Test" },
    &.{
        .{ .name = "reach", .was = &.{ .{ .name = "range", .since = since }, .{ .name = "distance", .since = "1.1.0" } }, .field_type = .float, .min = 0, .max = 100 },
        .{ .name = "shape", .field_type = .enum_field },
        .{ .name = "note", .field_type = .string, .len_field = "note_len" },
        .{ .name = "shows", .field_type = .string, .len_field = "shows_len", .names = .list },
    },
    &.{
        .{
            .name = "fingers",
            .was = &.{.{ .name = "digits", .since = since }},
            .count_field = "finger_count",
            .fields = &.{
                .{ .name = "size", .was = &.{.{ .name = "width", .since = since }}, .field_type = .float },
                .{ .name = "shape", .field_type = .enum_field },
            },
        },
        reactions.rows_descriptor,
    },
);

/// Was `Pin`: a longer name, so a text that says it may outgrow its field.
pub const Fastening = struct {
    shows: [32]u8 = @splat(0),
    shows_len: u8 = 0,
};

pub const fastening = component_meta.describe(
    Fastening,
    .{ .name = "Fastening", .was = &.{.{ .name = "Pin", .since = since }}, .category = "Test" },
    &.{.{ .name = "shows", .field_type = .string, .len_field = "shows_len", .names = .list }},
);

/// `Grip` in `registry`, after whatever is there.
pub fn register(registry: *component_registry.ComponentRegistry) !void {
    try registry.register(grip);
}
