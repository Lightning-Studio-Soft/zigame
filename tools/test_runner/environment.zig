//! **What of a shell's environment a test run is remembered by** (docs/TESTING.md). A build knows a
//! run again by its program, its arguments and its files, and not by its environment: with
//! `ZIGAME_BACKEND=d3d12` straight after a run on Vulkan every shard that had passed came from the
//! cache, and counted as passed on Direct3D 12. `build.zig` gives each test run a file with this
//! text, so other values make it another run, and the same ones still don't.

const std = @import("std");

/// The backend and the card, the driver and its switches, how busy the machine may be, where a
/// test leaves its pictures. A name that only its beginning tells is here with the next one too.
const beginnings = [_][]const u8{ "ZIGAME_", "VK_", "MESA_", "RADV_", "ACO_", "LP_", "GALLIUM_", "LIBGL_", "WGPU_", "SDL_" };
/// Where the GPU's loader is, which card of two is asked, and whether a window can open: without them tests skip.
const names = [_][]const u8{ "LD_LIBRARY_PATH", "DRI_PRIME", "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR" };

pub fn counts(name: []const u8) bool {
    for (beginnings) |beginning| if (std.ascii.startsWithIgnoreCase(name, beginning)) return true;
    for (names) |one| if (std.ascii.eqlIgnoreCase(name, one)) return true;
    return false;
}

/// The names that are set, and one number over all of their values: one may be a password.
pub fn text(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]u8 {
    var set: std.ArrayList([]const u8) = .empty;
    defer set.deinit(allocator);
    for (environ.keys()) |name| if (counts(name)) try set.append(allocator, name);
    std.mem.sort([]const u8, set.items, {}, struct {
        fn before(_: void, one: []const u8, other: []const u8) bool {
            return std.mem.order(u8, one, other) == .lt;
        }
    }.before);
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (set.items) |name| {
        const value = environ.get(name).?;
        for ([_][]const u8{ name, value }) |part| {
            hash.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, part.len)));
            hash.update(part);
        }
        try out.appendSlice(allocator, name);
        try out.append(allocator, '\n');
    }
    try out.appendSlice(allocator, &std.fmt.bytesToHex(hash.finalResult(), .lower));
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}
