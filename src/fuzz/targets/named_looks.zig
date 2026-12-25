//! Fuzz target: a file of the project as the start on a slow driver reads it for
//! its looks (`project/named_looks.zig`), by its words and not as JSON. Any bytes
//! are read to their end; a file names what each part of it names, and read twice
//! nothing more.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const Looks = @import("../../project/named_looks.zig").Looks;

/// A scene, a prefab, a material, a script, or the head of a model.
pub const target = fuzz.Target{
    .name = "named_looks",
    .format = .text,
    .run = runLooks,
    .dictionary = &.{ "\"toon\"", "FaceShading", "alpha\"", "alpha =", "\"BLEND\"", "double_sided", "\"doubleSided\"", "\"Cloth\"", "Animator", "AnimationLayers", "PostProcess", "post_process", "\"Timeline\"", "\"Talk\"" },
};

fn runLooks(_: std.mem.Allocator, input: []const u8) anyerror!void {
    var whole = Looks{};
    whole.add(input);
    var twice = whole;
    twice.add(input);
    if (!std.meta.eql(whole, twice)) return common.oracle("named_looks: a file read again names more", input, "");
    var halves = Looks{};
    halves.add(input[0 .. input.len / 2]);
    halves.add(input[input.len / 2 ..]);
    var scene = Looks{};
    scene.addScene(input);
    inline for (@typeInfo(Looks).@"struct".field_names) |look| {
        if (@field(halves, look) and !@field(whole, look)) return common.oracle("named_looks: a part names what the whole does not", look, input);
        if (@field(whole, look) and !@field(scene, look)) return common.oracle("named_looks: a scene names less than its text", look, input);
    }
    if (!scene.graded and !scene.plain) return common.oracle("named_looks: a scene is a picture of no kind", input, "");
}
