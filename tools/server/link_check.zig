//! `server-link-check <binary>`: fails when a binary carries any graphics code.
//!
//! `zig build server` runs it on the `zigame-server` it just built, so a server
//! build that reached wgpu, SDL3, dvui, the editor or the renderer never installs
//! (docs/NETWORKING.md -> "The container"). The server's module is given none of
//! those modules, so such a reach should not even compile; this reads the result
//! to make sure, the way a person would with `nm` and `strings`.
//!
//! It reads names, not imports: the full `zigame` links SDL3 and wgpu-native
//! statically, so its dynamic imports are libc, libm and the loader either way.
//! Every check is a byte search over the whole file. Symbol and debug names are
//! NUL-separated, so a needle that begins with a NUL matches a name that starts
//! with it (`\x00dvui.` is a dvui function's name, never the word in embedded
//! text); on macOS the same names carry a leading underscore (`_dvui.`), read
//! the same way. The two loader names are strings the libraries open at run time
//! (SDL's Wayland client and wgpu's Vulkan loader), so they stay in a stripped
//! binary too.
const std = @import("std");

/// One library and a byte string its code leaves in any binary that links it.
pub const Marker = struct {
    library: []const u8,
    needle: []const u8,
};

/// What must not be in a server binary. Each needle is in the full `zigame`
/// (ReleaseFast, x86_64-linux), checked when this list was written.
pub const forbidden = [_]Marker{
    .{ .library = "SDL3", .needle = "\x00SDL_CreateWindow" },
    .{ .library = "SDL3", .needle = "libwayland-client.so" },
    .{ .library = "wgpu-native", .needle = "\x00wgpuCreateInstance" },
    .{ .library = "wgpu-native", .needle = "libvulkan.so" },
    .{ .library = "dvui", .needle = "\x00dvui." },
    .{ .library = "the editor", .needle = "\x00editor.shell." },
    .{ .library = "the renderer", .needle = "\x00gpu.world_renderer." },
};

/// What must be there: the dedicated server's own code, by name. Without it
/// the binary has no names to read (stripped) and an empty result proves
/// nothing, so that is a failure too.
pub const required = Marker{ .library = "the dedicated server", .needle = "\x00net.server." };

/// What a scan found.
pub const Report = struct {
    /// `found[i]`: `forbidden[i]` is in the binary.
    found: [forbidden.len]bool = @splat(false),
    /// The `required` name is there.
    named: bool = false,

    pub fn clean(self: Report) bool {
        return self.named and std.mem.indexOfScalar(bool, &self.found, true) == null;
    }

    /// One line per problem, or nothing when the binary is clean.
    pub fn write(self: Report, writer: *std.Io.Writer, path: []const u8) std.Io.Writer.Error!void {
        for (forbidden, self.found) |marker, found| {
            if (found) try writer.print("{s} links {s}: it holds \"{f}\"\n", .{ path, marker.library, std.zig.fmtString(marker.needle) });
        }
        if (!self.named) try writer.print("{s} has no \"{f}\" name ({s}): stripped, or not the server, so nothing above can be trusted\n", .{ path, std.zig.fmtString(required.needle), required.library });
    }
};

pub fn scan(bytes: []const u8) Report {
    var report = Report{};
    for (forbidden, &report.found) |marker, *found| found.* = holds(bytes, marker.needle);
    report.named = holds(bytes, required.needle);
    return report;
}

/// Whether `bytes` holds `needle`; a name (a needle that begins with a NUL) is
/// also found with Mach-O's leading underscore, `\x00_net.server.`, since macOS
/// gives every symbol one.
fn holds(bytes: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, bytes, needle) != null) return true;
    if (needle.len < 2 or needle[0] != 0) return false;
    var buffer: [64]u8 = undefined;
    if (needle.len + 1 > buffer.len) return false;
    buffer[0] = 0;
    buffer[1] = '_';
    @memcpy(buffer[2..][0 .. needle.len - 1], needle[1..]);
    return std.mem.indexOf(u8, bytes, buffer[0 .. needle.len + 1]) != null;
}

/// The largest binary it reads. The full `zigame` with its debug info is about
/// 190 MB.
const max_bytes = 1024 * 1024 * 1024;

pub fn main(init: std.process.Init) u8 {
    const arena = init.arena.allocator();
    var err_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buffer);
    const err = &stderr.interface;
    defer err.flush() catch {};
    const args = init.minimal.args.toSlice(arena) catch &.{};
    if (args.len != 2) {
        err.writeAll("usage: server-link-check <binary>\n") catch {};
        return 2;
    }
    const path = args[1];
    const bytes = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(max_bytes)) catch |read_err| {
        err.print("server-link-check: cannot read {s} ({s})\n", .{ path, @errorName(read_err) }) catch {};
        return 2;
    };
    const report = scan(bytes);
    if (report.clean()) return 0;
    report.write(err, path) catch {};
    err.writeAll("server-link-check: the server build must link no graphics code (docs/NETWORKING.md -> \"The container\")\n") catch {};
    return 1;
}
