//! `tools/zig build changelog -- [update|check|release [<version>] [--date YYYY-MM-DD]] [--repo <dir>]`
//!
//! Keeps `CHANGELOG.md` from the commit history (`changelog.zig` has the
//! rules; docs/RELEASING.md says when each action runs):
//!
//!   update   (default) add an entry for every conventional commit since the
//!            newest `v*` release tag (before the file's first release, its
//!            `changelog: base`) that the file does not name yet, then check
//!            the file; a file with a release and no tag reachable adds
//!            nothing and says why (`changelog.lowerBound`)
//!   check    check the file is Keep a Changelog in this repository's shape;
//!            also SAY how many commits are not in it yet (never a failure:
//!            a shallow clone has no history to ask)
//!   release  move the Unreleased section under `## [<version>] - <date>`;
//!            the version defaults to `src/version.zig`'s and must equal it,
//!            the date to today (UTC)
//!
//! Exit 0 on success, 1 when the file is wrong or an action is refused, 2 on
//! a usage error.
const std = @import("std");
const changelog = @import("changelog.zig");

const Action = enum { update, check, release };

const usage =
    \\usage: changelog [update|check|release [<version>] [--date YYYY-MM-DD]] [--repo <dir>]
    \\  update   add the commits the file does not name yet (default)
    \\  check    validate CHANGELOG.md; report commits not yet in it
    \\  release  move Unreleased under the version in src/version.zig
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var out_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};

    const raw = try init.minimal.args.toSlice(arena);
    var action: Action = .update;
    var repo: []const u8 = ".";
    var version_arg: ?[]const u8 = null;
    var date_arg: ?[]const u8 = null;
    var index: usize = 1;
    var saw_action = false;
    while (index < raw.len) : (index += 1) {
        const arg = raw[index];
        if (std.mem.eql(u8, arg, "--repo") or std.mem.eql(u8, arg, "--date")) {
            index += 1;
            if (index >= raw.len) {
                try out.print("changelog: {s} needs a value\n{s}", .{ arg, usage });
                return 2;
            }
            if (std.mem.eql(u8, arg, "--repo")) repo = raw[index] else date_arg = raw[index];
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try out.writeAll(usage);
            return 0;
        } else if (!saw_action) {
            action = std.meta.stringToEnum(Action, arg) orelse {
                try out.print("changelog: unknown action `{s}`\n{s}", .{ arg, usage });
                return 2;
            };
            saw_action = true;
        } else if (action == .release and version_arg == null) {
            version_arg = arg;
        } else {
            try out.print("changelog: unexpected argument `{s}`\n{s}", .{ arg, usage });
            return 2;
        }
    }

    const cwd = std.Io.Dir.cwd();
    const file_path = try std.fs.path.join(arena, &.{ repo, changelog.file_name });
    const text = cwd.readFileAlloc(io, file_path, arena, .limited(16 * 1024 * 1024)) catch |err| {
        try out.print("changelog: cannot read {s} ({s})\n", .{ file_path, @errorName(err) });
        return 1;
    };

    switch (action) {
        .check => {
            const ok = try report(arena, out, file_path, text);
            if (ok) try reportPending(arena, io, out, repo, text);
            return if (ok) 0 else 1;
        },
        .update => {
            const commits = history(arena, io, repo, text) catch |err| switch (err) {
                error.Untagged => {
                    // The private history before the public repository, or a
                    // clone without its tags: nothing after the release to read.
                    const version = changelog.newestReleaseIn(text).?;
                    try out.print("{s}: {s} is the newest release and no v* tag is reachable here, so there is no history after it to read; nothing added (`git fetch --tags` in a clone without them)\n", .{ file_path, version });
                    return if (try report(arena, out, file_path, text)) 0 else 1;
                },
                else => {
                    try out.print("changelog: cannot read the history with git ({s}); nothing added\n", .{@errorName(err)});
                    return 1;
                },
            };
            const roadmap_path = try std.fs.path.join(arena, &.{ repo, "docs", "ROADMAP.md" });
            const roadmap = cwd.readFileAlloc(io, roadmap_path, arena, .limited(16 * 1024 * 1024)) catch "";
            const phases = try changelog.parsePhases(arena, roadmap);
            const planned = try changelog.entriesFor(arena, text, commits, phases);
            var updated = text;
            if (planned.entries.len > 0) {
                updated = try changelog.insert(arena, text, phases, planned.entries);
                try cwd.writeFile(io, .{ .sub_path = file_path, .data = updated });
            }
            var by_kind: [@typeInfo(changelog.Kind).@"enum".field_names.len]usize = @splat(0);
            var placed: usize = 0;
            for (planned.entries) |entry| {
                by_kind[@backingInt(entry.kind)] += 1;
                if (entry.phase != null) placed += 1;
            }
            try out.print("{s}: {d} entr{s} added", .{ file_path, planned.entries.len, if (planned.entries.len == 1) "y" else "ies" });
            if (planned.entries.len > 0) {
                try out.writeAll(" (");
                var first = true;
                for (by_kind, 0..) |count, kind_index| {
                    if (count == 0) continue;
                    if (!first) try out.writeAll(", ");
                    first = false;
                    try out.print("{d} {s}", .{ count, @as(changelog.Kind, @fromBackingInt(@intCast(kind_index))).title() });
                }
                try out.print("; {d} placed in a phase)", .{placed});
            }
            try out.print("; {d} already in it, {d} left out by kind (docs, test, ci, …), {d} not conventional\n", .{ planned.recorded, planned.left_out, planned.unconventional });
            return if (try report(arena, out, file_path, updated)) 0 else 1;
        },
        .release => {
            const source_path = try std.fs.path.join(arena, &.{ repo, "src", "version.zig" });
            const source = cwd.readFileAlloc(io, source_path, arena, .limited(1024 * 1024)) catch |err| {
                try out.print("changelog: cannot read {s} ({s})\n", .{ source_path, @errorName(err) });
                return 1;
            };
            const engine = changelog.engineVersionFromSource(source) orelse {
                try out.print("changelog: {s} has no `pub const engine = \"…\";`\n", .{source_path});
                return 1;
            };
            const version = version_arg orelse engine;
            if (!std.mem.eql(u8, version, engine)) {
                try out.print("changelog: {s} is not the engine's version ({s} in src/version.zig): bump that first (docs/RELEASING.md)\n", .{ version, engine });
                return 1;
            }
            var date_buffer: [10]u8 = undefined;
            const date = date_arg orelse blk: {
                const millis = std.Io.Timestamp.now(io, .real).toMilliseconds();
                break :blk changelog.isoDate(&date_buffer, @intCast(@divFloor(millis, 1000)));
            };
            const released = changelog.release(arena, text, version, date) catch |err| {
                const why = switch (err) {
                    error.InvalidVersion => "is not a semantic version",
                    error.NotNewer => "is not newer than the newest release in the file",
                    error.NothingToRelease => "has nothing to release: the Unreleased section has no entry",
                    error.InvalidDate => "cannot be dated: the date is not YYYY-MM-DD",
                    error.NoUnreleasedSection => "cannot be released: the file has no ## [Unreleased]",
                    error.OutOfMemory => return err,
                };
                try out.print("changelog: {s} {s}\n", .{ version, why });
                return 1;
            };
            try cwd.writeFile(io, .{ .sub_path = file_path, .data = released });
            try out.print("{s}: released {s} dated {s}; tag it v{s} (docs/RELEASING.md)\n", .{ file_path, version, date, version });
            return if (try report(arena, out, file_path, released)) 0 else 1;
        },
    }
}

/// Validate and print the verdict. True when the file has no problem.
fn report(arena: std.mem.Allocator, out: *std.Io.Writer, path: []const u8, text: []const u8) !bool {
    const result = try changelog.validate(arena, text);
    for (result.problems) |problem| try out.print("{s}:{d}: error: {s}\n", .{ path, problem.line, problem.message });
    if (result.problems.len > 0) {
        try out.print("{s}: {d} problem(s)\n", .{ path, result.problems.len });
        return false;
    }
    try out.print("{s}: Keep a Changelog, {d} release(s), {d} unreleased entr{s}\n", .{ path, result.releases, result.unreleased_entries, if (result.unreleased_entries == 1) "y" else "ies" });
    return true;
}

/// How many conventional commits of a listed kind are not in the file yet.
/// Informational: without the history (a shallow clone) it says so and moves on.
fn reportPending(arena: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, repo: []const u8, text: []const u8) !void {
    const commits = history(arena, io, repo, text) catch |err| {
        if (err == error.Untagged) {
            try out.print("(no v* tag reachable here, so no history after {s} to compare with)\n", .{changelog.newestReleaseIn(text).?});
        } else try out.writeAll("(no git history here to compare with; `update` needs one)\n");
        return;
    };
    const planned = try changelog.entriesFor(arena, text, commits, &.{});
    if (planned.entries.len == 0) {
        try out.writeAll("every notable commit is in it\n");
    } else {
        try out.print("{d} notable commit(s) not in it yet: `tools/zig build changelog` adds them\n", .{planned.entries.len});
    }
}

/// The commits since the newest release tag (else, before any release, the
/// file's base), oldest first. `error.Untagged` when the file has a release
/// but no tag is reachable here (`changelog.lowerBound`).
fn history(arena: std.mem.Allocator, io: std.Io, repo: []const u8, text: []const u8) ![]changelog.Commit {
    const base = switch (try lowerBound(arena, io, repo, text)) {
        .tag => |tag| tag,
        .base => |sha| sha,
        .untagged => return error.Untagged,
        .none => return error.NoBase,
    };
    const range = try std.fmt.allocPrint(arena, "{s}..HEAD", .{base});
    const output = try git(arena, io, repo, &.{ "log", "--reverse", "--no-merges", "--name-only", changelog.log_format, range });
    return changelog.parseLog(arena, output);
}

fn lowerBound(arena: std.mem.Allocator, io: std.Io, repo: []const u8, text: []const u8) !changelog.LowerBound {
    var newest_tag: ?[]const u8 = null;
    if (git(arena, io, repo, &.{ "describe", "--tags", "--abbrev=0", "--match", "v[0-9]*" })) |tag| {
        const trimmed = std.mem.trim(u8, tag, " \r\n");
        if (trimmed.len > 0) newest_tag = trimmed;
    } else |_| {}
    return changelog.lowerBound(text, newest_tag);
}

fn git(arena: std.mem.Allocator, io: std.Io, repo: []const u8, args: []const []const u8) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "git", "-C", repo });
    try argv.appendSlice(arena, args);
    const result = try std.process.run(arena, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    if (!result.term.success()) return error.GitFailed;
    return result.stdout;
}
