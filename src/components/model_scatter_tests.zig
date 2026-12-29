const std = @import("std");
const model_scatter = @import("model_scatter.zig");

test "ModelScatter defaults and simulation fields" {
    const defaults = model_scatter.ModelScatter{};
    try std.testing.expect(defaults.getMesh().len == 0 and defaults.getPlaces().len == 0);
    try std.testing.expect(defaults.cast_shadows and !defaults.solid);
    try std.testing.expectEqual(5, model_scatter.fields.len);
    for (model_scatter.fields, 0..) |field, index| try std.testing.expectEqual(index == 2 or index == 3, field.presentation);
}

test {
    _ = @import("../assets/places.zig");
}
