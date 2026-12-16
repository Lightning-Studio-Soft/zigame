//! The per-user Tripo key file (`key.zig`): where it lives, what it takes,
//! that it is the person's alone. Every file here is in the test's sandbox.
const std = @import("std");
const builtin = @import("builtin");
const key = @import("key.zig");
const signing = @import("../package/signing.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expectEqualStrings = std.testing.expectEqualStrings;

test "tripo key file sits beside signing.json in the per-user config directory" {
    const env: signing.LocationEnv = if (builtin.os.tag == .windows)
        .{ .app_data = "C:\\Users\\me\\AppData\\Roaming" }
    else
        .{ .xdg_config_home = "/home/me/.config" };
    const signing_path = signing.configPathWith(allocator, env).?;
    defer allocator.free(signing_path);
    const path = key.pathWith(allocator, env).?;
    defer allocator.free(path);
    try expectEqualStrings(std.fs.path.dirname(signing_path).?, std.fs.path.dirname(path).?);
    try expectEqualStrings("tripo.json", std.fs.path.basename(path));
    try std.testing.expectEqual(@as(?[]u8, null), key.pathWith(allocator, .{}));
}

test "tripo key clean trims a paste and refuses what is not one key" {
    try expectEqualStrings("tsk_abc123", try key.clean("  tsk_abc123\r\n"));
    try std.testing.expectError(key.KeyError.Empty, key.clean(" \n"));
    try std.testing.expectError(key.KeyError.BadCharacter, key.clean("tsk_abc 123"));
    try std.testing.expectError(key.KeyError.BadCharacter, key.clean("tsk_\x01"));
    const long: [key.max_key_len + 1]u8 = @splat('t');
    try std.testing.expectError(key.KeyError.TooLong, key.clean(&long));
    // The sentences name nothing of what was typed.
    try std.testing.expect(std.mem.indexOf(u8, key.describe(key.KeyError.BadCharacter), "abc") == null);
}

test "tripo key saves, loads, replaces and clears, and the file is the person's alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const path = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "zigame", key.file_name });
    defer allocator.free(path);

    try std.testing.expectEqual(@as(?[]u8, null), try key.load(allocator, io, path));
    try key.save(allocator, io, path, "tsk_first");
    try key.save(allocator, io, path, "tsk_second");
    const loaded = (try key.load(allocator, io, path)).?;
    defer allocator.free(loaded);
    try expectEqualStrings("tsk_second", loaded);

    if (builtin.os.tag != .windows) {
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const stat = try file.stat(io);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }

    try std.testing.expect(try key.clear(io, path));
    try std.testing.expect(!try key.clear(io, path));
    try std.testing.expectEqual(@as(?[]u8, null), try key.load(allocator, io, path));
}

test "tripo key file that is not ours is refused, not read as a key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "tripo.json", .data = "{\"api_key\":\"tsk_x\"}" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const path = try std.fs.path.join(allocator, &.{ buffer[0..length], "tripo.json" });
    defer allocator.free(path);
    try std.testing.expectError(key.LoadError.InvalidKeyFile, key.load(allocator, io, path));
}

/// `<tmp>/config/zigame/tripo.json` in the test's sandbox (caller frees).
fn sandboxPath(tmp: *std.testing.TmpDir) ![]u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    return std.fs.path.join(allocator, &.{ buffer[0..length], "config", "zigame", key.file_name });
}

test "tripo key state says set, not set or not ours, and nothing of the value" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try sandboxPath(&tmp);
    defer allocator.free(path);
    try std.testing.expectEqual(key.State.not_set, try key.state(allocator, io, path));
    try key.save(allocator, io, path, "tsk_state");
    try std.testing.expectEqual(key.State.set, try key.state(allocator, io, path));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"api_key\":\"tsk_x\"}" });
    try std.testing.expectEqual(key.State.not_ours, try key.state(allocator, io, path));
}

test "tripo key default path is never the person's own file in a test build" {
    // The editor's Settings asks for it; a test names its sandbox's file
    // instead (`Session.tripo_host.key_file`).
    try std.testing.expectEqual(@as(?[]u8, null), key.defaultPath(allocator));
}

/// An allocator that counts what is asked of it. A Debug build's `free`
/// already scribbles over what it gives back, but a release build's does
/// not, so a key that passed through the heap stays readable there; the key
/// file's code keeps it on its own wiped stack buffers instead, and this is
/// how a test sees that it does.
const Counting = struct {
    child: std.mem.Allocator,
    allocations: usize = 0,

    fn ally(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.allocations += 1;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "tripo key save and load put the key on the heap only as the copy load hands back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try sandboxPath(&tmp);
    defer allocator.free(path);
    var counting: Counting = .{ .child = allocator };
    const counted = counting.ally();

    // The file's text is written from a buffer `save` wipes.
    try key.save(counted, io, path, "tsk_never_left_behind");
    try std.testing.expectEqual(@as(usize, 0), counting.allocations);
    // The file is read into, and parsed from, buffers `load` wipes: the one
    // allocation is the caller's copy, which the caller wipes (as the CLI and
    // `state` do).
    const loaded = (try key.load(counted, io, path)).?;
    try std.testing.expectEqual(@as(usize, 1), counting.allocations);
    try expectEqualStrings("tsk_never_left_behind", loaded);
    std.crypto.secureZero(u8, loaded);
    counted.free(loaded);
    try std.testing.expectEqual(key.State.set, try key.state(counted, io, path));
    try std.testing.expectEqual(@as(usize, 2), counting.allocations);
}
