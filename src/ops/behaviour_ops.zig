//! **Whose behaviour the project has** (docs/PROJECT_FORMAT.md -> "Behaviour"):
//! what `get_behaviour`, `set_behaviour`, `zigame behaviour` and Settings all
//! call. The changes, and what `project.json` says of them, are
//! `project/behaviour.zig`.
//!
//! Turning one writes `project.json` and makes one `edit:` checkpoint, so Undo
//! turns it back.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const behaviour = @import("../project/behaviour.zig");
const formats = @import("../project/formats.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// What `set_behaviour` takes for every change at once.
pub const every = "all";

/// Why nothing is turned while the game plays, in every door's words.
pub const while_playing = "the game is playing; stop it first (a run keeps the behaviour it started with)";

const caption_start = "Behaviour: ";

/// What every door shows.
pub const Answer = struct {
    /// The version the project is on.
    engine: []const u8,
    /// The version whose behaviour it has, where a change does not say for itself.
    as: []const u8,
    changes: []const One,
    note: []const u8,
    /// Of what a call turned; none when nothing had to be.
    checkpoint: ?Checkpoint = null,

    pub const One = struct {
        name: []const u8,
        on: bool,
        since: []const u8,
        now: []const u8,
        before: []const u8,
    };
    pub const Checkpoint = struct { commit: []const u8, files_changed: u32 };
};

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// The vtable's entry: `act`, as JSON. Caller frees.
pub fn opBehaviour(ctx: *anyopaque, allocator: Allocator, request: api.BehaviourRequest) api.Error![]u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    return answerJson(allocator, try act(from(ctx), arena.allocator(), request));
}

/// The answer as JSON. Caller frees.
pub fn answerJson(allocator: Allocator, answer: Answer) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(allocator, answer, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
}

/// **One call**: list the changes, or turn what `request` names first. Lives in
/// `arena`.
pub fn act(session: *Session, arena: Allocator, request: api.BehaviourRequest) api.Error!Answer {
    const name = request.turn orelse return listed(session, arena, "");
    const caption = try turn(session, arena, name, request.on) orelse return listed(session, arena, try std.fmt.allocPrint(arena, "{s} is {s} already", .{
        if (std.mem.eql(u8, name, every)) "everything" else name,
        if (request.on) "on" else "off",
    }));
    const turned = caption[caption_start.len..];
    if (session.ops().checkpoint(arena, .{ .summary = caption, .kind = .direct_edit })) |done| {
        var answer = try listed(session, arena, turned);
        if (done.commit.len != 0) answer.checkpoint = .{ .commit = done.commit, .files_changed = done.files_changed };
        return answer;
    } else |err| {
        // The file has it; a project without git keeps no history.
        log.warn("set_behaviour: no checkpoint ({s}); project.json has it", .{@errorName(err)});
        return listed(session, arena, turned);
    }
}

/// **The change called `name` on or off**, or every one for `every`, in
/// `project.json` and nowhere else: the checkpoint is the caller's to make,
/// under the words this answers. Null when it was so already. For the editor,
/// which saves an edit once the hands are off it.
pub fn turn(session: *Session, arena: Allocator, name: []const u8, on: bool) api.Error!?[]const u8 {
    const one: ?[]const u8 = if (std.mem.eql(u8, name, every)) null else name;
    if (one != null and behaviour.find(name) == null) {
        log.err("set_behaviour: nothing is called \"{s}\" ({s})", .{ name, try names(arena) });
        return error.InvalidField;
    }
    if (session.play_state != .stopped) {
        log.err("set_behaviour: " ++ while_playing, .{});
        return error.PlayInProgress;
    }

    const said: behaviour.Said = .in(session.project.manifest());
    var differs = false;
    for (behaviour.rows()) |change| {
        if (one == null or std.mem.eql(u8, name, change.name)) differs = differs or said.isOn(change) != on;
    }
    if (!differs) return null;

    const block = try said.turned(arena, one, on);
    const text = if (block) |value| try std.json.Stringify.valueAlloc(arena, value, .{}) else null;
    session.project.setManifestKey(session.allocator, behaviour.key, text) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => error.InvalidField,
        else => failed: {
            log.err("set_behaviour: project.json: {s}", .{@errorName(err)});
            break :failed error.IoFailed;
        },
    };
    // The theme in use was read before it, and the preview shows it at once.
    session.theme = ops_mod.readTheme(session.allocator, &session.project);
    // And so are the shadows and all else that the world is told of.
    procgen_ops.tellSky(session);
    return try std.fmt.allocPrint(arena, caption_start ++ "{s} is {s}", .{ if (one == null) "every change" else name, if (on) "on" else "off" });
}

fn listed(session: *Session, arena: Allocator, what: []const u8) error{OutOfMemory}!Answer {
    const said: behaviour.Said = .in(session.project.manifest());
    const rows = behaviour.rows();
    const changes = try arena.alloc(Answer.One, rows.len);
    var off: usize = 0;
    var by_hand: usize = 0;
    var unknown: usize = 0;
    for (rows, changes) |change, *slot| {
        slot.* = .{ .name = change.name, .on = said.isOn(change), .since = change.since, .now = change.now, .before = change.before };
        off += @intFromBool(!slot.on);
        // The version it is as did this one the new way already.
        by_hand += @intFromBool(!slot.on and !said.isFromBefore(change));
        unknown += @intFromBool(formats.isAfter(change.since, said.engine));
    }
    const state = if (unknown != 0)
        // That version plays it, whatever its project.json says of a later one.
        try std.fmt.allocPrint(arena, "the project is on zigame {s}, which came before {s}: one that is on counts once the project is upgraded (`zigame upgrade`)", .{ said.engine, if (unknown == 1) "one of these" else "some of these" })
    else if (off == 0)
        "it does everything the way the newest zigame does"
    else
        try std.fmt.allocPrint(arena, "{d} of {d} {s} still the way {s} did it", .{
            off,
            rows.len,
            if (off == 1) "is" else "are",
            if (by_hand == 0) try std.fmt.allocPrint(arena, "zigame {s}", .{said.version()}) else "an older zigame",
        });
    return .{
        .engine = said.engine,
        .as = said.version(),
        .changes = changes,
        .note = if (what.len == 0) state else try std.fmt.allocPrint(arena, "{s}; {s}", .{ what, state }),
    };
}

fn names(arena: Allocator) error{OutOfMemory}![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    for (behaviour.rows()) |change| try list.print(arena, "{s}, ", .{change.name});
    try list.appendSlice(arena, "or " ++ every);
    return list.items;
}

test {
    _ = @import("behaviour_ops_tests.zig");
}
