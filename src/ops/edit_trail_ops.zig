//! **The edit trail on the Session** (docs/HISTORY.md → "The edit trail"): the
//! `edit_trail` op, the trail's file under `.zigame/`, the watcher's changes
//! put on it, and the one call the editor's edit paths make.
//!
//! The trail itself (`edit_trail.zig`) knows nothing of a project; this file
//! is where it meets one. One Session is one copy of the project — the main
//! one in the editor, a lane's in its worker — so each copy's trail is read
//! from and written to its own `.zigame/edit-trail.jsonl`.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const edit_trail = @import("edit_trail.zig");
const watcher_mod = @import("../project/watcher.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;
const EditTrail = edit_trail.EditTrail;

/// Where a compact answer stops adding entries — `mcp/answer_budget.zig`'s
/// `rows_chars`, which the ops layer cannot import.
pub const default_rows_chars: usize = 3_000;

/// Wall-clock milliseconds since 1970: what a trail entry and a file's
/// modification time are both measured in.
pub fn nowMs(io: std.Io) i64 {
    return msOf(std.Io.Timestamp.now(io, .real).nanoseconds);
}

fn msOf(nanoseconds: i96) i64 {
    return @intCast(@divFloor(nanoseconds, std.time.ns_per_ms));
}

/// **The person made an edit** in this copy (owner thread): the editor's
/// edit paths call this, never the agent's. Marked as made while playing
/// when the scene is not stopped.
pub fn recordPerson(session: *Session, edit: edit_trail.PersonEdit) void {
    var marked = edit;
    marked.playing = edit.playing or session.play_state != .stopped;
    // The editor's copy of a lane's world: the edit is on the lane's trail.
    if (session.mirror) |copy| return copy.trail(copy.ctx, marked);
    session.edit_trail.recordPerson(nowMs(session.io), marked);
}

/// **A file the watcher saw change** (owner thread, from hot reload): on the
/// trail unless the agent was acting when it was written, judged once the
/// slack has passed (`settle`). Its modification time says when; a deleted
/// file has none, so the moment it was seen does.
pub fn noteFileChange(session: *Session, change: watcher_mod.Change) void {
    const at_ms = if (change.kind == .deleted) nowMs(session.io) else modifiedMs(session, change.path) orelse nowMs(session.io);
    const kind: edit_trail.Change = switch (change.kind) {
        .created => .created,
        .modified => .modified,
        .deleted => .deleted,
    };
    session.edit_trail.noteFile(at_ms, change.path, kind);
}

/// Once a frame, before the watcher's new changes (`Session.pump`): the
/// changes it reported earlier whose slack has passed go on the trail, or
/// are the agent's.
pub fn settle(session: *Session) void {
    session.edit_trail.settle(nowMs(session.io));
}

fn modifiedMs(session: *Session, rel: []const u8) ?i64 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const path = session.project.resolve(fixed.allocator(), rel) catch return null;
    const stat = std.Io.Dir.cwd().statFile(session.io, path, .{}) catch return null;
    return msOf(stat.mtime.nanoseconds);
}

/// Read this copy's trail back from its file (`Session.open`). A missing or
/// unreadable file is an empty trail.
pub fn load(session: *Session) void {
    var arena_state = std.heap.ArenaAllocator.init(session.allocator);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    const bytes = session.project.readFile(scratch, EditTrail.file_name, EditTrail.max_file_bytes) catch return;
    session.edit_trail.load(scratch, bytes);
}

/// Write the trail's file now, when anything changed (and a project that
/// may write its side files: never a shipped game's).
pub fn save(session: *Session) void {
    if (!session.project.side_files) return;
    const now = nowMs(session.io);
    if (!session.edit_trail.saveDue(now + EditTrail.save_every_ms)) return;
    const bytes = session.edit_trail.serialize(session.allocator, now) catch return;
    defer session.allocator.free(bytes);
    session.project.writeFile(EditTrail.file_name, bytes) catch |err| log.warn("{s}: not written ({s})", .{ EditTrail.file_name, @errorName(err) });
}

/// Once a frame (`Session.pump`): write the file when it is due, so a drag
/// is one write a second at most, not one a frame.
pub fn saveIfDue(session: *Session) void {
    if (!session.project.side_files) return;
    if (!session.edit_trail.saveDue(nowMs(session.io))) return;
    save(session);
}

/// **`edit_trail`**: every kept entry after `since`, oldest first, as JSON
/// (caller frees). Reading it does not count as the agent being told: the
/// MCP door marks that itself (a person's `/edit_trail` must not).
pub fn opEditTrail(ctx: *anyopaque, allocator: Allocator, request: api.EditTrailRequest) api.Error![]u8 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    return session.edit_trail.answerJson(allocator, request.since, request.max_chars orelse default_rows_chars) catch error.OutOfMemory;
}
