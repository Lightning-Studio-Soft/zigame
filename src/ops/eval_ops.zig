//! The `eval` op (docs/SCRIPTING.md → "The console"): one line
//! of Lua against the live world, in the session's own sandboxed state
//! (`scripting/console.zig`). `Session` wires it into the vtable; the console
//! in the editor's log drawer, the agent's read-only `eval` tool and `zigame
//! eval` are all this function.
//!
//! **Read-only is the default and the only mode any door but the person's
//! console can ask for.** In it there is no path to a write (the environment
//! has none), and the digest is checked around the call as well: a line that
//! moved it anyway is reported as a hole in the console's sandbox rather than
//! passed off as a value.
//!
//! **A write is a play-mode edit like any other.** With `allow_writes`, the
//! world is read before the line and compared after (`world_changes`); while
//! the game plays or is paused, each changed component goes into
//! `Session.play_changes` exactly as a drawer edit does, so the Keep card offers
//! it back at Stop. While stopped the change is simply made, and the console
//! makes it one `edit:` checkpoint.
const std = @import("std");
const api = @import("api.zig");
const scripting = @import("../scripting/scripting.zig");
const world_changes = @import("world_changes.zig");
const play_changes_mod = @import("play_changes.zig");
const Session = @import("ops.zig").Session;

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

/// Evaluate `request` against `session`'s world. Owns nothing it returns:
/// both strings are allocated with `allocator` (`Session.freeEvalResult`).
pub fn eval(session: *Session, allocator: Allocator, request: api.EvalRequest) api.Error!api.EvalResult {
    const scripts = session.scripts orelse {
        log.err("eval: the Lua runtime did not start", .{});
        return error.NotSupported;
    };
    var output: [scripting.console.max_output]u8 = undefined;
    if (!request.allow_writes) {
        const before = session.contentDigest();
        const outcome = scripting.console.evaluate(scripts, &session.console_envs, request.source, .read_only, &output);
        if (session.contentDigest() != before) {
            log.err("eval: a read-only line changed the world: {s}", .{request.source});
            return result(allocator, false, "a read-only line changed the world — a hole in the console's sandbox, logged", true, 0);
        }
        return result(allocator, outcome.ok, outcome.text, false, 0);
    }

    var snapshot = try world_changes.Snapshot.take(session.allocator, &session.world, &session.registry);
    defer snapshot.deinit();
    const outcome = scripting.console.evaluate(scripts, &session.console_envs, request.source, .write, &output);
    var changes = try snapshot.diff(session.allocator, &session.world, &session.registry);
    defer changes.deinit();
    const kept = if (session.play_state == .stopped) 0 else keep(session, changes.items);
    return result(allocator, outcome.ok, outcome.text, changes.items.len > 0, kept);
}

/// Record `changes` as play-mode edits; answers how many could be. A spawned
/// or destroyed entity cannot be (Keep re-applies component writes to the
/// stopped scene, whose entities are the ones it had), and the console says
/// so.
pub fn keep(session: *Session, changes: []const world_changes.Change) u32 {
    var kept: u32 = 0;
    for (changes) |change| switch (change.kind) {
        .set => {
            // `record` drops a body too large to keep (half a JSON object is
            // not a smaller edit, it is a broken one), so only what fits counts.
            session.play_changes.record(change.entity, change.component, change.fields_json);
            if (change.fields_json.len <= play_changes_mod.PlayEdit.json_bytes) kept += 1;
        },
        .remove => {
            session.play_changes.recordRemoval(change.entity, change.component);
            kept += 1;
        },
        .spawned, .destroyed => {},
    };
    return kept;
}

fn result(allocator: Allocator, ok: bool, text: []const u8, changed: bool, kept: u32) api.Error!api.EvalResult {
    const value = try allocator.dupe(u8, if (ok) text else "");
    errdefer allocator.free(value);
    const err = try allocator.dupe(u8, if (ok) "" else text);
    return .{ .value = value, .err = err, .changed = changed, .kept = kept };
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// `eval`: one line of Lua against the live world (`eval_ops.zig`).
pub fn opEval(ctx: *anyopaque, allocator: Allocator, request: api.EvalRequest) api.Error!api.EvalResult {
    return eval(from(ctx), allocator, request);
}

/// Release an `eval` answer.
pub fn freeEvalResult(allocator: Allocator, answer: api.EvalResult) void {
    allocator.free(answer.value);
    allocator.free(answer.err);
}

/// **A watch expression, every frame**: `eval` read-only, rendered into
/// `out` with no allocation of its own (the console's watch strip). False
/// with the reason in the returned text when the line failed.
pub fn watch(self: *Session, source: []const u8, out: []u8) struct { ok: bool, text: []const u8 } {
    const scripts = self.scripts orelse return .{ .ok = false, .text = "no Lua runtime" };
    const outcome = scripting.console.evaluate(scripts, &self.console_envs, source, .read_only, out);
    return .{ .ok = outcome.ok, .text = outcome.text };
}
