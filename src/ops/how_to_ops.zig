//! **`how_to` as an op**: the engine's index, built at the first question and
//! kept with the session, the project's own files read for this one, and what
//! this computer has looked up when an answer is about to say it
//! (`this_computer.zig`). `knowhow/knowhow.zig` does the rest.
//!
//! Read-only: files are read as text and nothing of the project is run, so a
//! folder nobody trusted answers too, without its own tools (they are known only
//! once their files ran).
const std = @import("std");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const features = @import("../project/features.zig");
const knowhow = @import("../knowhow/knowhow.zig");
const offers = @import("../project/offers.zig");
const project_entries = @import("../knowhow/project_entries.zig");
const sources = @import("../knowhow/sources.zig");
const Session = @import("ops.zig").Session;
const folder_walk = @import("../util/folder_walk.zig");
const ThisComputer = @import("this_computer.zig");

const Allocator = std.mem.Allocator;

/// What an empty question answers.
const what_to_ask =
    \\Ask how to do something in plain words ("open a door when the player is near"), or name what you know: a component (Door), its field (FollowCamera.distance), a script function (zigame.audio.play), a family of them (zigame.ui, self, t), a tool, a command or a recipe.
    \\What a person asks about zigame itself is answered too: "what can it do", "where are the settings", "can I sell my game".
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
    const computer: ThisComputer = .of(session);
    var here = computer.here();
    here.design = try projectDesign(session, arena);
    const text = try knowhow.answer.writeHere(arena, session.knowhow.?, try projectEntries(session, arena), here, request);
    const links = if (session.links_open) try linksOf(arena, request.about, text) else "";
    return std.mem.concat(allocator, u8, &.{ text, links });
}

/// The most links an answer comes with.
const most_links = 3;

/// **The links to what an answer is about**, for the reply in the editor's chat:
/// a press on one shows the person the thing where it is (`features.show_link`).
/// One line; none for an answer about the API.
fn linksOf(arena: Allocator, asked: []const u8, text: []const u8) error{OutOfMemory}![]const u8 {
    if (knowhow.about.isOverview(asked)) return "In zigame's chat, a link in your reply shows the person the whole list: [What zigame can do](" ++ features.list_link ++ ")\n";
    var buffer: [most_links]*const features.Feature = undefined;
    const rows = features.rowsIn(text, &buffer);
    if (rows.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    // An agent in a terminal can be connected to this editor too: it learns
    // where the link works.
    try out.appendSlice(arena, "In zigame's chat, a link in your reply shows the person the place:");
    for (rows) |feature| try out.print(arena, " [{s}]({s}{s})", .{ feature.name, features.show_link, feature.key });
    try out.append(arena, '\n');
    return out.items;
}

/// The project's design, where the person's answers to offers are kept; empty
/// when there is none.
fn projectDesign(session: *Session, arena: Allocator) error{OutOfMemory}![]const u8 {
    return session.project.readFile(arena, offers.path, project_entries.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => "",
    };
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
        defer folder_walk.end(&walker, session.io);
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

test {
    _ = ThisComputer;
}
