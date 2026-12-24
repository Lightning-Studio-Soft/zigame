//! **An engine kept in the project** (docs/PACKAGING.md → "Engines kept side
//! by side"): `zigame engine keep <dir>` copies the version a project runs on
//! into its `.zigame/engine/`, so the project opens years later with no cache
//! and no network. The folder has the person's store's own layout, and an
//! engine in it is checked like any other before it starts.
//!
//! It is in no checkpoint and no packaged game: every zigame since 1.0.0
//! leaves `.zigame/` out of both, and the folder's own `.gitignore` says so to
//! a project whose `.gitignore` was rewritten.
const std = @import("std");
const runtimes = @import("runtimes.zig");
const store_mod = @import("engine_store.zig");
const list_mod = @import("engine_store_list.zig");
const copy_file = @import("../util/copy_file.zig");
const whole_file = @import("../util/whole_file.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.engine);

pub const ignore_file = ".gitignore";
pub const ignore_contents = "# An engine kept for this project: `zigame engine keep` makes it again.\n*\n";

pub const Outcome = enum {
    kept,
    /// The project has it already.
    already,
    /// `project.json` names no version.
    no_version,
    /// It is not on this computer: keeping fetches nothing.
    not_here,
    damaged,
    no_build,
    unknown_version,
    not_private,
    write_failed,

    pub fn ok(self: Outcome) bool {
        return self == .kept or self == .already;
    }

    pub fn describe(self: Outcome) []const u8 {
        return switch (self) {
            .kept => "kept in the project: it opens with no network",
            .already => "already kept in the project",
            .no_version => "project.json names no engine version",
            .not_here => "that version is not on this computer, and keeping downloads nothing: fetch it first",
            .damaged => "the copy on this computer is not the one that was released: fetch it again first",
            .no_build => "that version has no program for this computer",
            .unknown_version => "no release of that version is known here: fetch it first",
            .not_private => "the project's .zigame/engine folder is a link or belongs to someone else, so nothing was written in it",
            .write_failed => "it could not be written; check the free space",
        };
    }
};

pub const Kept = struct {
    outcome: Outcome,
    /// The version the project runs on; "" for none.
    version: []const u8 = "",
    /// The version it names: another where `version` stands in for it.
    named: []const u8 = "",
    /// What the engine takes in the project's folder.
    bytes: u64 = 0,
    path: []const u8 = "",
};

/// **Copy the version `project_root` runs on into the project.** Reads the
/// stores, fetches nothing, and writes under `.zigame/engine/` alone.
pub fn keep(store: *const store_mod.Store, arena: Allocator, project_root: []const u8) Allocator.Error!Kept {
    const version = try store_mod.engineNamed(arena, store.io, project_root) orelse return .{ .outcome = .no_version };
    var answer: Kept = .{ .outcome = .kept, .version = version, .named = version };
    // The project alone first: an engine that is there is all there is to do.
    const project_only: store_mod.Store = blk: {
        var only = store.*;
        only.dir = null;
        break :blk only;
    };
    const there: ?store_mod.Engine = switch (try project_only.locate(arena, project_root, version)) {
        .ready => |engine| engine,
        else => null,
    };
    const runs_on = if (try store.release(arena, version)) |release| release.version else version;
    if (there) |engine| if (std.mem.eql(u8, engine.version, runs_on)) return already(engine, version);
    const found = try store.locate(arena, null, version);
    // The project has its own version, kept before `runs_on` stood in for it:
    // that is all there is until `runs_on` is here.
    if (there) |engine| if (found != .ready or !std.mem.eql(u8, found.ready.version, runs_on)) return already(engine, version);
    const source = switch (found) {
        .ready => |engine| engine,
        .missing => |release| {
            answer.outcome = .not_here;
            answer.version = release.version;
            if (release.entry) |entry| answer.bytes = entry.size;
            return answer;
        },
        .damaged => |damaged| {
            answer.outcome = .damaged;
            answer.version = damaged.release.version;
            return answer;
        },
        .no_build => {
            answer.outcome = .no_build;
            return answer;
        },
        .unknown => {
            answer.outcome = .unknown_version;
            return answer;
        },
    };
    answer.version = source.version;
    const root = try store_mod.projectStore(arena, project_root);
    const from = std.fs.path.dirname(source.path).?;
    const folder = try std.fs.path.join(arena, &.{ root, std.fs.path.basename(from) });
    const path = try std.fs.path.join(arena, &.{ folder, std.fs.path.basename(source.path) });
    store_mod.makeFolder(store.io, root, folder) catch {
        answer.outcome = .not_private;
        return answer;
    };
    copyInto(store, arena, source.path, from, root, folder, path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        log.warn("{s} was not kept: {s}", .{ path, @errorName(err) });
        answer.outcome = .write_failed;
        return answer;
    };
    // What was written is what will start: checked as a start checks it.
    switch (try project_only.locate(arena, project_root, version)) {
        .ready => |engine| {
            answer.bytes = engine.bytes;
            answer.path = engine.path;
            log.info("zigame {s} kept in {s}", .{ engine.version, folder });
        },
        else => {
            Dir.cwd().deleteFile(store.io, path) catch {};
            answer.outcome = .write_failed;
        },
    }
    return answer;
}

fn already(engine: store_mod.Engine, named: []const u8) Kept {
    return .{ .outcome = .already, .version = engine.version, .named = named, .bytes = engine.bytes, .path = engine.path };
}

fn copyInto(store: *const store_mod.Store, arena: Allocator, source: []const u8, from: []const u8, root: []const u8, folder: []const u8, path: []const u8) !void {
    // Git's word first: the program is never there without it.
    try whole_file.replace(store.io, try std.fs.path.join(arena, &.{ root, ignore_file }), ignore_contents, .{});
    // The proof beside an engine only the signed list names.
    const proof = try std.fs.path.join(arena, &.{ from, list_mod.file_name });
    const list: ?[]const u8 = Dir.cwd().readFileAlloc(store.io, proof, arena, list_mod.file_limit) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (list) |bytes| try whole_file.replace(store.io, try std.fs.path.join(arena, &.{ folder, list_mod.file_name }), bytes, .{});
    try copy_file.copyFile(Dir.cwd(), source, Dir.cwd(), path, store.io, .{});
}

test {
    _ = @import("engine_store_keep_tests.zig");
}
