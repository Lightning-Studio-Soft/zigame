//! JSON merge patches for project settings. Returned values borrow both input
//! documents; allocations for object entries live in the caller's arena.
const std = @import("std");
const json_depth = @import("../util/json_depth.zig");

pub const Error = error{ OutOfMemory, InvalidPatch };

/// Apply a bounded merge patch using arena storage; null removes an object key.
pub fn apply(allocator: std.mem.Allocator, target: *std.json.Value, patch: std.json.Value) Error!void {
    return applyDepth(allocator, target, patch, 0);
}

fn applyDepth(allocator: std.mem.Allocator, target: *std.json.Value, patch: std.json.Value, depth: usize) Error!void {
    if (depth > 64) return error.InvalidPatch;
    if (patch != .object) {
        target.* = patch;
        return;
    }
    if (target.* != .object) target.* = .{ .object = .empty };
    var fields = patch.object.iterator();
    while (fields.next()) |field| {
        const name = field.key_ptr.*;
        if (field.value_ptr.* == .null) {
            _ = target.object.orderedRemove(name);
        } else {
            var value = target.object.get(name) orelse .null;
            try applyDepth(allocator, &value, field.value_ptr.*, depth + 1);
            try target.object.put(allocator, name, value);
        }
    }
}

/// Return an owned document preserving fields outside the supplied patch.
pub fn mergeBytes(allocator: std.mem.Allocator, document_json: []const u8, patch_json: []const u8) Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    // Both are re-encoded below; std.json.Stringify panics past depth 256.
    if (json_depth.exceeds(document_json, json_depth.max_depth) or json_depth.exceeds(patch_json, json_depth.max_depth)) return error.InvalidPatch;
    var document = std.json.parseFromSliceLeaky(std.json.Value, scratch, document_json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidPatch,
    };
    const patch = std.json.parseFromSliceLeaky(std.json.Value, scratch, patch_json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidPatch,
    };
    if (document != .object or patch != .object) return error.InvalidPatch;
    try apply(scratch, &document, patch);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(document, .{ .whitespace = .indent_2 }, &writer.writer) catch return error.OutOfMemory;
    writer.writer.writeByte('\n') catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}
