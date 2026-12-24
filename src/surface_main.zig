//! `tools/zig build surface [-- print|check|release]`: the engine's public
//! surface (`surface/surface.zig`), from this engine's own code.
//!
//!   print     every line, to stdout
//!   check     what changed since each release this one owes its surface to
//!             (the default); exit 1 when something an old project uses broke
//!   release   write `src/surface/<version>.txt`, once, in the release's commit
//!             (a pre-release freezes nothing: the release it leads to does)
const std = @import("std");
const compare = @import("surface/compare.zig");
const releases = @import("surface/releases.zig");
const version = @import("version.zig");
const whole = @import("surface/whole.zig");

const Action = enum { print, check, release };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};

    const raw = try init.minimal.args.toSlice(arena);
    const action: Action = if (raw.len < 2) .check else std.meta.stringToEnum(Action, raw[1]) orelse {
        try out.print("surface: unknown action `{s}`; say print, check or release\n", .{raw[1]});
        return 2;
    };
    const now = try whole.text(arena);
    switch (action) {
        .print => try out.writeAll(now),
        .check => {
            var broken: usize = 0;
            for (releases.all) |release| {
                if (!releases.holds(version.semantic, release)) continue;
                const changes = try compare.compare(arena, release.surface, now);
                var breaks: usize = 0;
                for (changes) |change| {
                    if (change.kind == .breaks) breaks += 1;
                    try out.print("{s} {s} {s}\n", .{ if (change.kind == .breaks) "BREAKS" else "adds  ", change.name, change.what });
                }
                try out.print("since {s}: {d} added, {d} broken\n", .{ release.version, changes.len - breaks, breaks });
                for (compare.advice(changes)) |sentence| try out.writeAll(sentence);
                broken += breaks;
            }
            if (broken != 0) return 1;
        },
        .release => {
            if (!releases.freezes(version.semantic)) {
                try out.print("surface: {s} is a pre-release, which freezes nothing; the release it leads to writes its file\n", .{version.engine});
                return 1;
            }
            const path = try std.fmt.allocPrint(arena, "src/surface/{s}.txt", .{version.engine});
            const file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| {
                try out.print("surface: {s} not written ({s}); a release's file is written once\n", .{ path, @errorName(err) });
                return 1;
            };
            defer file.close(io);
            try file.writeStreamingAll(io, now);
            try out.print("wrote {s}; add it to src/surface/releases.zig\n", .{path});
        },
    }
    return 0;
}
