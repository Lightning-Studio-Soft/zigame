//! **What `zigame turbo` prints** (docs/COMMANDS.md):
//! this user's policies, one policy's rules as the run would
//! read them, and the run logs with their summaries. Turbo mode is the
//! person's own per-user state, like the trusted list (`zigame trust`): no
//! project file, and no agent tool reads or changes it (`turbo` is in
//! `forbidden_tool_names`).
const std = @import("std");
const turbo = @import("turbo.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// `zigame turbo ls`: the built-in policy, then each file in `dir`, with
/// what keeps a broken one from loading.
pub fn writeList(out: *Writer, allocator: Allocator, io: std.Io, dir: ?[]const u8) !void {
    const listed = try turbo.list(allocator, io, dir);
    defer turbo.freeList(allocator, listed);
    for (listed) |entry| {
        if (entry.problem) |problem| {
            try out.print("{s}  ({s})\n", .{ entry.name, problem });
        } else if (entry.built_in) {
            try out.print("{s}  (built in)\n", .{entry.name});
        } else {
            try out.print("{s}\n", .{entry.name});
        }
    }
    if (dir) |folder| {
        try out.print("policies are read from {s}\n", .{folder});
    } else {
        try out.writeAll("no per-user config folder here: only the built-in policy\n");
    }
}

/// `zigame turbo check <name>`: the rules a run under `name` would follow,
/// or why it does not load. False: it does not.
pub fn writeCheck(out: *Writer, allocator: Allocator, io: std.Io, dir: ?[]const u8, name: []const u8) !bool {
    var loaded = try turbo.load(allocator, io, dir, name);
    defer loaded.deinit(allocator);
    const policy = switch (loaded) {
        .problem => |problem| {
            try out.print("{s}\n", .{problem});
            return false;
        },
        .policy => |*policy| policy,
    };
    try out.print("{s}{s}\n", .{ policy.name, if (policy.built_in) " (built in)" else "" });
    try out.writeAll("  projects: ");
    try writeNames(out, policy.projects, "none (it runs nowhere)");
    try out.writeAll("\n  allowed without asking: ");
    try writeNames(out, policy.allow, "nothing beyond what never asks");
    try out.writeAll("\n  code that runs as you: ");
    try writeNames(out, policy.code_as_you, "none");
    try out.print("\n  limits: {d} min", .{policy.max_minutes});
    if (policy.max_cost_usd) |cost| try out.print(", ${d:.2}", .{cost});
    if (policy.max_tokens) |tokens| try out.print(", {d} tokens", .{tokens});
    try out.print(", {d} turns\n", .{policy.max_turns});
    var money_buffer: [turbo.money_text_bytes]u8 = undefined;
    if (policy.moneyElsewhere(&money_buffer)) |text| try out.print("  money: {s}\n", .{text});
    try out.writeAll("  questions: the agent decides and writes why in DESIGN.md under \"Decisions\"\n");
    try out.print("  never, whatever a policy says: {s}\n", .{never_text});
    return true;
}

/// What no policy grants, in a person's words (`turbo.neverReason`,
/// `inputNever`): `check` and the Permissions page say it.
pub const never_text = "publishing, code signing, paid generation, the person's permission and trust files, a trust card, game networking beyond this computer";

/// `zigame turbo new <name>`: a copy of the built-in policy under `name`, a
/// file to edit (`turbo.newFromSafe`), and where it is. False: none was made
/// (the reason is printed).
pub fn writeNew(out: *Writer, allocator: Allocator, io: std.Io, dir: ?[]const u8, name: []const u8) !bool {
    var made = try turbo.newFromSafe(allocator, io, dir, name);
    defer made.deinit(allocator);
    switch (made) {
        .problem => |problem| {
            try out.print("no policy made: {s}\n", .{problem});
            return false;
        },
        .made => |path| {
            try out.print("made {s}, a copy of safe: edit it, then `zigame turbo check {s}`\n", .{ path, name });
            return true;
        },
    }
}

fn writeNames(out: *Writer, names: []const []const u8, none: []const u8) !void {
    if (names.len == 0) return out.writeAll(none);
    for (names, 0..) |name, index| try out.print("{s}{s}", .{ if (index == 0) "" else ", ", name });
}

/// The summary line a run's log ends with (`turbo.endLine`).
const End = struct {
    end: []const u8 = "",
    reason: []const u8 = "",
    minutes: f64 = 0,
    turns: u32 = 0,
    cost_usd: f64 = 0,
    tokens: u64 = 0,
    allowed: u32 = 0,
    refused: u32 = 0,
    questions_decided: u32 = 0,
};

/// `zigame turbo log [run-id]`: every run, oldest first, with how it ended;
/// or one run's log, line by line. False: no such run.
pub fn writeLogs(out: *Writer, allocator: Allocator, io: std.Io, logs_dir: ?[]const u8, run_id: ?[]const u8) !bool {
    const folder = logs_dir orelse {
        try out.writeAll("no per-user state folder here, so no run was logged\n");
        return run_id == null;
    };
    if (run_id) |id| {
        if (!validRunId(id)) {
            try out.print("no Turbo run is called {s}\n", .{id});
            return false;
        }
        const path = try turbo.logPath(allocator, folder, id);
        defer allocator.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 << 20)) catch {
            try out.print("no Turbo run is called {s} (in {s})\n", .{ id, folder });
            return false;
        };
        defer allocator.free(bytes);
        try out.writeAll(bytes);
        return true;
    }
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    if (std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (iterator.next(io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            const copy = try allocator.dupe(u8, entry.name[0 .. entry.name.len - ".jsonl".len]);
            names.append(allocator, copy) catch |err| {
                allocator.free(copy);
                return err;
            };
        }
    } else |_| {}
    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, left: []u8, right: []u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    if (names.items.len == 0) {
        try out.print("no Turbo runs yet ({s})\n", .{folder});
        return true;
    }
    for (names.items) |name| {
        const path = try turbo.logPath(allocator, folder, name);
        defer allocator.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 << 20)) catch {
            try out.print("{s}  (unreadable)\n", .{name});
            continue;
        };
        defer allocator.free(bytes);
        try out.print("{s}  ", .{name});
        try writeEnd(out, allocator, bytes);
        try out.writeByte('\n');
    }
    try out.print("{d} run(s) in {s}; `zigame turbo log <run-id>` prints one\n", .{ names.items.len, folder });
    return true;
}

/// How the run in `bytes` ended, from its last summary line; a log without
/// one is a run still going, or one the editor did not get to end.
fn writeEnd(out: *Writer, allocator: Allocator, bytes: []const u8) !void {
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"reason\":") == null) continue;
        const parsed = std.json.parseFromSlice(End, allocator, line, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        const end = parsed.value;
        try out.print("ended: {s}, {d:.1} min, ${d:.2}, {d} tokens, {d} turn(s), {d} allowed, {d} refused, {d} question(s) decided", .{
            end.reason, end.minutes, end.cost_usd, end.tokens, end.turns, end.allowed, end.refused, end.questions_decided,
        });
        return;
    }
    try out.writeAll("no summary: still going, or the editor closed before it ended");
}

/// `20261210-141502-<folder>[-2]`: what `turbo.runId` makes.
fn validRunId(id: []const u8) bool {
    if (id.len < 17 or id.len > 96) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

test {
    _ = @import("turbo_report_tests.zig");
}
