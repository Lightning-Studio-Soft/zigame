//! Fuzz target: a file of an earlier format, brought forward
//! (`project/formats.zig`). The steps are made up, as no format has one yet
//! (`formats_tests.made_up`). What an upgrade writes into the file says what a
//! reader makes of the old one in memory; it has no step left to take; and an
//! upgrade by way of the version between is the same as one straight here. What
//! a reader refuses as a newer zigame's is what a writer leaves alone.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const formats = @import("../../project/formats.zig");
const formats_tests = @import("../../project/formats_tests.zig");
const newer_file = @import("../../project/newer_file.zig");
const json_depth = @import("../../util/json_depth.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const Value = std.json.Value;

/// A file of an earlier format brought forward (`project/formats.zig`).
pub const target = Target{
    .name = "format_steps",
    .format = .json,
    .run = runSteps,
    .dictionary = &.{ "zigame_scene", "zigame_snapshot", "zigame_credits", "zigame_project", "world", "things", "entities", "credits", "name", "title", "count", "path", "1", "2", "3", "4", "1.0", "4294967296", "99999999999999999999" },
};

/// The formats a step is made up for, and one with none.
const tried = [_]formats.Which{ .credits, .scene, .snapshot, .project };

fn runSteps(allocator: Allocator, input: []const u8) anyerror!void {
    if (json_depth.exceeds(input, json_depth.max_depth)) return error.NestedTooDeep;
    const before = formats.pretend(&formats_tests.made_up);
    defer _ = formats.pretend(before);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var refused: ?anyerror = null;
    var read: usize = 0;
    for (tried) |which| {
        _ = arena_state.reset(.retain_capacity);
        if (forward(arena_state.allocator(), which, input)) read += 1 else |err| switch (err) {
            error.OutOfMemory, error.FuzzOracle => return err,
            else => refused = err,
        }
    }
    if (read == 0) return refused.?;
}

fn forward(arena: Allocator, which: formats.Which, input: []const u8) anyerror!void {
    if (common.parseJson(arena, input)) |_| {
        var whole: std.Io.Reader = .fixed(input);
        const left = newer_file.numberIn(arena, which, &whole) != null;
        if (asRead(arena, which, input)) |_| {
            if (left) return common.oracle("format_steps: a file its reader takes is left as a newer zigame's", input, @tagName(which));
        } else |err| {
            // One whose own number is no number may still hold a newer world.
            if (err == error.NewerFile and !left) return common.oracle("format_steps: a file its reader refuses as a newer zigame's may be written over", input, @tagName(which));
        }
    } else |_| {}
    // What a text reader is handed is what a reader of the parsed file has.
    const as_text = formats.text(arena, which, input);
    var took: std.ArrayList(*const formats.Step) = .empty;
    const written = formats.forward(arena, which, input, null, &took) catch |err| {
        if (err != error.OutOfMemory and which != .snapshot) if (as_text) |text| return common.oracle("format_steps: an upgrade refuses a file its reader takes", input, text) else |_| {};
        return err;
    };
    const text = try as_text;
    const file = try asRead(arena, which, input);
    if (which != .snapshot and text.ptr != input.ptr and !common.sameJson(file, try common.parseJson(arena, text))) {
        return common.oracle("format_steps: a file read as text says something else than it does parsed", input, text);
    }
    const upgraded = written orelse input;
    if ((written == null) != (took.items.len == 0)) return common.oracle("format_steps: a file was written anew and no step says why, or the other way round", input, upgraded);
    if (!common.sameJson(file, try asRead(arena, which, upgraded))) return common.oracle("format_steps: the upgraded file says something else than its reader makes of the old one", input, upgraded);
    took.clearRetainingCapacity();
    if (try formats.forward(arena, which, upgraded, null, &took)) |twice| return common.oracle("format_steps: an upgraded file has a step left to take", upgraded, twice);

    const between = try formats.forward(arena, which, input, "1.2.0", &took) orelse input;
    const by_way = try formats.forward(arena, which, between, null, &took) orelse between;
    if (!common.sameJson(try common.parseJson(arena, upgraded), try common.parseJson(arena, by_way))) {
        return common.oracle("format_steps: an upgrade by way of the version between is another one", upgraded, by_way);
    }
}

/// `bytes` as its reader has it: the world in a snapshot is a scene, which is
/// read by that format's own steps.
fn asRead(arena: Allocator, which: formats.Which, bytes: []const u8) !Value {
    const file = try formats.today(arena, which, try common.parseJson(arena, bytes));
    if (which != .snapshot or file != .object) return file;
    const world = file.object.getPtr("world") orelse return file;
    if (world.* == .object) world.* = try formats.today(arena, .scene, world.*);
    return file;
}
