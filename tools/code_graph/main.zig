//! `zigame-graph`: zigame's structural questions answered from the pinned
//! compiler's own parser. Run it through `tools/graph`, which builds it
//! ReleaseFast when it is missing or older than its sources. The queries,
//! the index and what it cannot answer: docs/TESTING.md -> "Finding code:
//! tools/graph", and the `/graph` skill.
//!
//!   tools/graph show Session.advance src/ops/ops.zig:1394
//!   tools/graph outline src/ops/settings_ops.zig
//!   tools/graph def ds.tooltip -- refs advance --no-tests
//!   tools/graph cap set_theme
//!   tools/graph tests src/ops/settings_ops.zig
//!
//! `--root <dir>` names the checkout (default: the nearest directory up from
//! here holding `build.zig` and `.zigversion`); `--std <dir>` the pinned
//! Zig's `lib/std`; `--no-cache` keeps no index. `hook` reads an agent CLI's
//! event instead of a query (hook.zig).
const std = @import("std");
const cli = @import("cli.zig");
const hook = @import("hook.zig");
const index_mod = @import("index.zig");
const shared = @import("shared.zig");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var out_buffer: [16 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};

    const raw = try init.minimal.args.toSlice(arena);
    var args: std.ArrayList([]const u8) = .empty;
    var root_path: ?[]const u8 = null;
    var std_path: []const u8 = "";
    var use_cache = true;
    var i: usize = 1;
    while (i < raw.len) : (i += 1) {
        const takes_directory = std.mem.eql(u8, raw[i], "--root") or std.mem.eql(u8, raw[i], "--std");
        if (takes_directory) {
            i += 1;
            if (i >= raw.len) {
                try out.print("graph: {s} needs a directory\n", .{raw[i - 1]});
                return 2;
            }
            if (std.mem.eql(u8, raw[i - 1], "--root")) root_path = raw[i] else std_path = raw[i];
        } else if (std.mem.eql(u8, raw[i], "--no-cache")) {
            use_cache = false;
        } else {
            try args.append(arena, raw[i]);
        }
    }

    const cwd = std.Io.Dir.cwd();
    const root_name = root_path orelse (try findRoot(arena, io)) orelse {
        try out.writeAll("graph: no checkout here (no build.zig with .zigversion above this directory); pass --root <dir>\n");
        return 2;
    };
    const root = cwd.openDir(io, root_name, .{ .iterate = true }) catch |err| {
        try out.print("graph: cannot open {s} ({s})\n", .{ root_name, @errorName(err) });
        return 2;
    };
    if (args.items.len == 1 and std.mem.eql(u8, args.items[0], "hook")) {
        var in_buffer: [4096]u8 = undefined;
        var stdin = std.Io.File.stdin().readerStreaming(io, &in_buffer);
        // An event holds the tool's whole output too.
        const event = stdin.interface.allocRemaining(arena, .limited(32 * 1024 * 1024)) catch return 0;
        hook.run(arena, io, event, root.createDirPathOpen(io, shared.cache_path ++ "/hints", .{}) catch null, out) catch {};
        return 0;
    }
    var places: index_mod.Places = .{ .root = root, .root_path = root_name, .std_path = std_path, .std_version = @import("builtin").zig_version_string };
    if (std_path.len > 0) places.std_dir = cwd.openDir(io, std_path, .{ .iterate = true }) catch null;
    if (use_cache) {
        places.cache = root.createDirPathOpen(io, shared.cache_path, .{}) catch null;
        places.shared = shared.open(arena, io, root) catch null;
    }
    return cli.run(init.gpa, io, places, args.items, out);
}

/// The nearest directory up from the working one with `build.zig` and
/// `.zigversion` side by side.
fn findRoot(arena: std.mem.Allocator, io: std.Io) !?[]const u8 {
    var path: []const u8 = try std.process.currentPathAlloc(io, arena);
    while (true) {
        var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return null;
        defer dir.close(io);
        const has_build = if (dir.access(io, "build.zig", .{})) true else |_| false;
        const has_version = if (dir.access(io, ".zigversion", .{})) true else |_| false;
        if (has_build and has_version) return path;
        path = std.fs.path.dirname(path) orelse return null;
    }
}
