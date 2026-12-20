//! Tests for the AnimationLayers component (struct and descriptors; what the
//! layers do to a pose is `animation/layers_tests.zig`).
const std = @import("std");
const components = @import("mod.zig");
const serialization = @import("../scene/serialization.zig");
const animation_layers = @import("animation_layers.zig");

const AnimationLayers = components.AnimationLayers;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "AnimationLayers defaults: no layers, and a new one is all bones, full weight, override" {
    var stack = AnimationLayers{};
    try expectEqual(@as(usize, 0), stack.list().len);
    const layer = stack.add("Arms", "Slash").?;
    try expectEqualStrings("Arms", layer.getName());
    try expectEqualStrings("Slash", layer.getClip());
    try expectEqualStrings("", layer.getBones());
    try expectEqual(@as(f32, 1), layer.weight);
    try expectEqual(components.AnimationLayerMode.override, layer.mode);
    try expectEqual(@as(f32, 1), layer.fadeWeight());
    try expect(layer.loop and layer.playing and !layer.root_motion);
}

test "add stops at eight layers, and find answers the first of a name" {
    var stack = AnimationLayers{};
    for (0..animation_layers.max_layers) |_| try expect(stack.add("Same", "Walk") != null);
    try expect(stack.add("Ninth", "Walk") == null);
    try expectEqual(@as(usize, 8), stack.list().len);
    try expectEqual(&stack.layers[0], stack.find("Same").?);
    try expect(stack.find("Ninth") == null);
}

test "a row fits what a scene file may carry, and the component what one write stages" {
    const table = components.animation_layers_meta.rowTable("layers").?;
    try expect(table.stride <= serialization.max_row_bytes);
    try expect(components.animation_layers_meta.size <= serialization.max_component_scratch);
}

test "the bone list is read a name at a time: spaces, a dash to leave out, empty parts skipped" {
    var names = animation_layers.BoneNames.init(" Spine , -Head,, - Left Hand ,");
    const spine = names.next().?;
    try expectEqualStrings("Spine", spine.name);
    try expect(!spine.leave_out);
    const head = names.next().?;
    try expectEqualStrings("Head", head.name);
    try expect(head.leave_out);
    const hand = names.next().?;
    try expectEqualStrings("Left Hand", hand.name);
    try expect(hand.leave_out);
    try expect(names.next() == null);
}

test "a layer at rest leaves the engine's own fields out of the file; a running fade is written" {
    const allocator = std.testing.allocator;
    var stack = AnimationLayers{};
    const layer = stack.add("Arms", "Slash").?;
    const written = struct {
        fn of(gpa: std.mem.Allocator, value: *const AnimationLayers) ![]u8 {
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            var jws = std.json.Stringify{ .writer = &out.writer };
            try serialization.writeComponentAs(&jws, &components.animation_layers_meta, @ptrCast(value), &.{}, .file);
            return gpa.dupe(u8, out.written());
        }
    };
    const still = try written.of(allocator, &stack);
    defer allocator.free(still);
    try expect(std.mem.indexOf(u8, still, "\"clip\":\"Slash\"") != null);
    for ([_][]const u8{ "from_", "fade_left", "seen_", "time", "reference" }) |hidden| {
        try expect(std.mem.indexOf(u8, still, hidden) == null);
    }
    layer.fade_left = 0.1;
    layer.from_time = 0.4;
    const fading = try written.of(allocator, &stack);
    defer allocator.free(fading);
    try expect(std.mem.indexOf(u8, fading, "\"fade_left\":0.1") != null);
    try expect(std.mem.indexOf(u8, fading, "\"from_time\":0.4") != null);
}
