//! Fuzz target: a JSON file written again after a change to what it says
//! (`util/json_rewrite.zig`), the way an upgrade's steps write a project's
//! files. With nothing changed it is the same bytes; with a change it is JSON
//! that says what it was told to, however the file was laid out.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const json_depth = @import("../../util/json_depth.zig");
const json_rewrite = @import("../../util/json_rewrite.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const Value = std.json.Value;

/// A JSON file written again after a change (`util/json_rewrite.zig`).
pub const target = Target{
    .name = "json_rewrite",
    .format = .json,
    .run = runRewrite,
    .dictionary = &.{ "name", "entities", "added", "renamed", "\\u0041", "\\\"", "\t", "\r\n", "  ", "{}", "[]", "[ ]", "{ }", "1.50", "-0", "1e400", "null" },
};

fn runRewrite(allocator: Allocator, input: []const u8) anyerror!void {
    if (json_depth.exceeds(input, json_depth.max_depth)) return error.NestedTooDeep;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var file = try common.parseJson(arena, input);
    const untouched = try json_rewrite.rewrite(arena, input, file);
    if (untouched.ptr != input.ptr) return common.oracle("json_rewrite: nothing was changed, and the bytes are others", input, untouched);

    var prng: std.Random.DefaultPrng = .init(std.hash.Wyhash.hash(0, input));
    const random = prng.random();
    for (0..1 + random.uintLessThan(usize, 3)) |_| try change(arena, random, &file);
    const written = try json_rewrite.rewrite(arena, input, file);
    const again = common.parseJson(arena, written) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("json_rewrite: what it wrote is no JSON", written, err);
    };
    if (!common.sameJson(file, again)) return common.oracle("json_rewrite: what it wrote says something else than it was told to", try json_rewrite.encode(arena, file), written);
    const settled = try json_rewrite.rewrite(arena, written, again);
    if (settled.ptr != written.ptr) return common.oracle("json_rewrite: what it wrote is not left as it is", written, settled);
}

/// One change somewhere in `value`, as a step makes them: a member put in,
/// taken out or given another name, an item more or less, another value.
fn change(arena: Allocator, random: std.Random, value: *Value) error{OutOfMemory}!void {
    switch (value.*) {
        .object => |*object| {
            const count = object.count();
            const choice = random.uintLessThan(u8, 6);
            if (count == 0 or choice == 0) return object.put(arena, "added", plain(random));
            const index = random.uintLessThan(usize, count);
            switch (choice) {
                1 => object.orderedRemoveAt(index),
                2 => {
                    var renamed: std.json.ObjectMap = .empty;
                    for (object.keys(), object.values(), 0..) |key, member, at| try renamed.put(arena, if (at == index) "renamed" else key, member);
                    object.* = renamed;
                },
                else => try change(arena, random, &object.values()[index]),
            }
        },
        .array => |*array| {
            const count = array.items.len;
            const choice = random.uintLessThan(u8, 6);
            if (count == 0 or choice == 0) return array.append(plain(random));
            const index = random.uintLessThan(usize, count);
            switch (choice) {
                1 => _ = array.orderedRemove(index),
                2 => try array.insert(index, plain(random)),
                else => try change(arena, random, &array.items[index]),
            }
        },
        else => value.* = plain(random),
    }
}

/// A value no file has: a number, a word, a text that needs escapes, a list.
fn plain(random: std.Random) Value {
    return switch (random.uintLessThan(u8, 5)) {
        0 => .{ .integer = random.int(i32) },
        1 => .{ .float = @as(f64, @floatFromInt(random.int(i32))) / 1024.0 },
        2 => .{ .string = "a \"quoted\"\n\tline \\ of text" },
        3 => .null,
        else => .{ .bool = random.boolean() },
    };
}
