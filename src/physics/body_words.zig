//! **What is wrong with a body file, in words** (docs/PHYSICS.md → "A body
//! from a skeleton"): one sentence for each thing `body_plan.put` found, the
//! same in `zigame check`, in the agent's answer and in the log.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const layer_names = @import("../animation/layer_names.zig");
const body_plan = @import("body_plan.zig");
const skeleton_body = @import("skeleton_body.zig");

const Body = skeleton_body.Body;
const Problem = body_plan.Problem;

/// Room for the longest sentence: three names and a hint.
pub const capacity = 512;

/// Whether the row does nothing as it is written (an error), rather than
/// something else than it says (a warning).
pub fn isError(kind: Problem.Kind) bool {
    return switch (kind) {
        .no_bone, .twice, .no_size => true,
        .apart, .backwards, .far, .weight, .no_pair => false,
    };
}

/// The table of the file the row is in, and its place there: for its line.
pub fn tableOf(kind: Problem.Kind) []const u8 {
    return if (kind == .no_pair) "ignore" else "parts";
}

/// The sentence for `problem`, in `buffer` (`capacity` holds any).
pub fn write(buffer: []u8, model: *const gltf.Model, body: *const Body, problem: Problem) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writeTo(&writer, model, body, problem) catch {};
    return writer.buffered();
}

fn writeTo(writer: *std.Io.Writer, model: *const gltf.Model, body: *const Body, problem: Problem) std.Io.Writer.Error!void {
    if (problem.kind == .no_pair) {
        const pair = &body.ignored()[problem.row];
        const name = if (problem.other == 0) pair.getPart() else pair.getOther();
        return writer.print("ignore names \"{s}\", which has no part: the pair is left as it is", .{name});
    }
    const part = &body.list()[problem.row];
    const bone = part.getBone();
    switch (problem.kind) {
        .no_bone => {
            if (bone.len == 0) return writer.print("part {d} names no bone: it is left out", .{problem.row + 1});
            try writer.print("the model has no bone \"{s}\"", .{bone});
            if (layer_names.nearestBone(model, bone)) |near| try writer.print(" (did you mean \"{s}\"?)", .{near});
            try writer.writeAll(": its part is left out");
        },
        .twice => try writer.print("two parts are for \"{s}\": the first is used", .{bone}),
        .no_size => try writer.print("the part of \"{s}\" has no size: {s}; it is left out", .{ bone, switch (part.shape) {
            .capsule, .sphere => "it needs a radius",
            .box => "a box needs a width, a depth, and from and to apart",
        } }),
        .apart => try writer.print("no part is above \"{s}\", so it hangs from \"{s}\": give the bone that joins them a part", .{ bone, body.list()[problem.other].getBone() }),
        .backwards => try writer.print("\"{s}\" has a range the wrong way round: the least angle comes first", .{bone}),
        .far => try writer.print("the part of \"{s}\" is not where its bone is: from and to are places on the model at rest, in metres", .{bone}),
        .weight => try writer.print("\"{s}\" weighs {d:.2} kg and \"{s}\" above it {d:.2} kg: more than twenty times apart, and the joint gives", .{
            bone, part.mass, body.list()[problem.other].getBone(), body.list()[problem.other].mass,
        }),
        .no_pair => unreachable,
    }
}

test {
    _ = @import("body_words_tests.zig");
}
