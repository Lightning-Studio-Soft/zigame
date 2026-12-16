//! **`how_to` as an op**: the engine's
//! index, built at the first question and kept with the session, and the
//! project's own files read for this one. `knowhow/knowhow.zig` does the rest.
//!
//! Read-only: files are read as text and nothing of the project is run, so a
//! folder nobody trusted answers too, without its own tools (they are known only
//! once their files ran).
const std = @import("std");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const knowhow = @import("../knowhow/knowhow.zig");
const project_entries = @import("../knowhow/project_entries.zig");
const sources = @import("../knowhow/sources.zig");
const Session = @import("ops.zig").Session;

const Allocator = std.mem.Allocator;

/// What an empty question answers.
const what_to_ask =
    \\Ask how to do something in plain words ("open a door when the player is near"), or name what you know: a component (Door), its field (FollowCamera.distance), a script function (zigame.audio.play), a family of them (zigame.ui, self, t), a tool, a command or a recipe.
    \\
;

/// `how_to` (the vtable entry): the answer's text, `allocator`'s.
pub fn opHowTo(ctx: *anyopaque, allocator: Allocator, request: api.HowToRequest) api.Error![]const u8 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (std.mem.trim(u8, request.about, " \t\r\n").len == 0) return allocator.dupe(u8, what_to_ask);
    if (session.knowhow == null) session.knowhow = try knowhow.Engine.create(session.allocator);
    var arena_state = std.heap.ArenaAllocator.init(session.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try knowhow.answer.write(arena, session.knowhow.?, try projectEntries(session, arena), request);
    return allocator.dupe(u8, text);
}

/// What the open project has: its files, its native components and its tools.
fn projectEntries(session: *Session, arena: Allocator) error{OutOfMemory}![]const knowhow.Entry {
    var entries: std.ArrayList(knowhow.Entry) = .empty;
    for (project_entries.folders) |folder| {
        const absolute = session.project.resolve(arena, folder.dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        var dir = std.Io.Dir.cwd().openDir(session.io, absolute, .{ .iterate = true }) catch continue;
        defer dir.close(session.io);
        var walker = try dir.walk(arena);
        while (walker.next(session.io) catch null) |found| {
            if (entries.items.len == project_entries.max_files) break;
            if (found.kind != .file or !std.mem.endsWith(u8, found.path, folder.extension)) continue;
            const contents = dir.readFileAlloc(session.io, found.path, arena, .limited(project_entries.max_bytes)) catch continue;
            const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder.dir, found.path });
            std.mem.replaceScalar(u8, path, '\\', '/');
            if (try project_entries.file(arena, path, contents)) |entry| try entries.append(arena, entry);
        }
    }
    // Folders are read in the disk's order, which is nobody's.
    std.mem.sort(knowhow.Entry, entries.items, {}, struct {
        fn before(_: void, left: knowhow.Entry, right: knowhow.Entry) bool {
            return std.mem.lessThan(u8, left.path, right.path);
        }
    }.before);
    for (session.registry.allMetas()) |*meta| {
        const builtin = for (&components.builtin_metas) |*ours| {
            if (std.mem.eql(u8, ours.name, meta.name)) break true;
        } else false;
        if (!builtin) try entries.append(arena, try sources.componentEntry(arena, meta, "src/"));
    }
    if (session.trusted) for (session.project_tools.registrations.items) |*tool| try entries.append(arena, .{
        .kind = .project_file,
        .names = try arena.dupe([]const u8, &.{tool.name}),
        .text = try std.fmt.allocPrint(arena, "tool. {s}", .{tool.description}),
        .path = tool.file,
    });
    return entries.items;
}
