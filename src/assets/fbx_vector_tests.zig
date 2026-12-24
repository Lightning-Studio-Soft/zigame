//! ufbx's small vectors never go through a call to it by value: on arm64 they
//! arrive as other numbers (`fbx_vector.zig` says why). Linux on x86_64 can't
//! show the wrong numbers, so a scan holds the rule where they come out right.
const std = @import("std");
const fbx = @import("fbx.zig");
const vector = @import("fbx_vector.zig");
const folder_walk = @import("../util/folder_walk.zig");

const testing = std.testing;
const c = fbx.c;

/// Every ufbx function the importer calls. Another has to be added here, which
/// is what checks its types.
const called = .{
    "ufbx_bake_anim",          "ufbx_find_prop_len",      "ufbx_free_baked_anim",
    "ufbx_free_scene",         "ufbx_generate_indices",   "ufbx_load_memory",
    "ufbx_matrix_determinant", "ufbx_matrix_for_normals", "ufbx_matrix_invert",
    "ufbx_matrix_mul",         "ufbx_open_memory",        "ufbx_triangulate_face",
};

/// Whether a value of `T` in a C call may land in other registers than the ones
/// the other side reads: something of up to four floats, which arm64 passes in
/// its floating-point registers. Larger ones go through memory.
fn strays(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => @sizeOf(T) <= 4 * @sizeOf(f64) and holdsFloat(T),
        else => false,
    };
}

fn holdsFloat(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .float => true,
        .array => |info| holdsFloat(info.child),
        .@"struct", .@"union" => for (std.meta.fieldNames(T)) |name| {
            if (holdsFloat(@FieldType(T, name))) break true;
        } else false,
        else => false,
    };
}

fn callStrays(comptime name: []const u8) bool {
    const info = @typeInfo(@TypeOf(@field(c, name))).@"fn";
    if (strays(info.return_type.?)) return true;
    for (info.param_types) |param| {
        if (strays(param.?)) return true;
    }
    return false;
}

fn isCalled(name: []const u8) bool {
    inline for (called) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

test "fbx_vector: the rule knows a small vector from what may cross" {
    comptime {
        std.debug.assert(strays(c.ufbx_vec2) and strays(c.ufbx_vec3) and strays(c.ufbx_vec4) and strays(c.ufbx_quat));
        // Through memory, as two integers, and as a pointer with a count.
        std.debug.assert(!strays(c.ufbx_matrix) and !strays(c.ufbx_face) and !strays(c.ufbx_baked_vec3_list));
    }
}

test "fbx_vector: no small ufbx vector goes through a call by value" {
    var wrong: usize = 0;
    inline for (called) |name| {
        if (comptime callStrays(name)) {
            std.debug.print("{s} takes or returns a small vector by value: on arm64 it gets other numbers\n", .{name});
            wrong += 1;
        }
    }

    // And nothing in src/ calls one that isn't on the list.
    var dir = std.Io.Dir.cwd().openDir(testing.io, "src", .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read src/ from the working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer dir.close(testing.io);
    var walker = try dir.walk(testing.allocator);
    defer folder_walk.end(&walker, testing.io);
    var calls: usize = 0;
    while (try walker.next(testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try entry.dir.readFileAlloc(testing.io, entry.basename, testing.allocator, .limited(4 * 1024 * 1024));
        defer testing.allocator.free(source);
        const prefix = "c.ufbx_";
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, source, at, prefix)) |found| {
            const start = found + "c.".len;
            at = found + prefix.len;
            while (at < source.len and (std.ascii.isAlphanumeric(source[at]) or source[at] == '_')) at += 1;
            if (at == source.len or source[at] != '(') continue;
            calls += 1;
            if (isCalled(source[start..at])) continue;
            std.debug.print("src/{s} calls {s}, which isn't in the list above\n", .{ entry.path, source[start..at] });
            wrong += 1;
        }
    }
    // A green run that read nothing is not a green run.
    try testing.expect(calls > 10);
    try testing.expectEqual(@as(usize, 0), wrong);
}

// ─── The maths ──────────────────────────────────────────────────────────────

fn vec3(x: f64, y: f64, z: f64) c.ufbx_vec3 {
    return .{ .unnamed_0 = .{ .v = .{ x, y, z } } };
}

fn expectVec3(wanted: [3]f64, have: c.ufbx_vec3) !void {
    for (wanted, have.unnamed_0.v) |want, lane| try testing.expectApproxEqAbs(want, lane, 1e-12);
}

test "fbx_vector: a point turns, grows and moves with its matrix, a direction only turns and grows" {
    // A quarter turn about Z, twice as big, then (100, 200, 300) on.
    var matrix = std.mem.zeroes(c.ufbx_matrix);
    matrix.unnamed_0.v = .{ 0, 2, 0, -2, 0, 0, 0, 0, 2, 100, 200, 300 };
    try expectVec3(.{ 96, 202, 306 }, vector.transformPosition(&matrix, vec3(1, 2, 3)));
    try expectVec3(.{ -4, 2, 6 }, vector.transformDirection(&matrix, vec3(1, 2, 3)));
    // ufbx's own inverse of it, a matrix by value, undoes it.
    const back = c.ufbx_matrix_invert(&matrix);
    try expectVec3(.{ 1, 2, 3 }, vector.transformPosition(&back, vec3(96, 202, 306)));
}

fn key(time: f64, x: f64, flags: c_uint) c.ufbx_baked_vec3 {
    var out = std.mem.zeroes(c.ufbx_baked_vec3);
    out.time = time;
    out.value = vec3(x, 2 * x, 4 * x);
    out.flags = @intCast(flags);
    return out;
}

test "fbx_vector: a baked track runs straight between its keys, holds at its ends and jumps at a step" {
    const keys = [_]c.ufbx_baked_vec3{
        key(1, 10, 0),                           key(2, 20, 0),
        // Held to 4, where it is already the next value.
        key(3, 20, c.UFBX_BAKED_KEY_STEP_LEFT),  key(4, 60, 0),
        // At 4 from the right; only what comes just before 6 is 80.
        key(6, 80, c.UFBX_BAKED_KEY_STEP_RIGHT), key(8, 100, 0),
    };
    const cases = [_]struct { f64, f64 }{
        .{ 0, 10 }, .{ 1, 10 }, .{ 1.25, 12.5 }, .{ 2, 20 }, .{ 3, 20 },  .{ 3.9, 20 },
        .{ 4, 60 }, .{ 5, 80 }, .{ 6, 80 },      .{ 7, 90 }, .{ 8, 100 }, .{ 99, 100 },
    };
    for (cases) |case| {
        const time, const x = case;
        expectVec3(.{ x, 2 * x, 4 * x }, vector.evaluateBaked(&keys, time)) catch |err| {
            std.debug.print("at {d} s\n", .{time});
            return err;
        };
    }
    try expectVec3(.{ 0, 0, 0 }, vector.evaluateBaked(&.{}, 1));
}
