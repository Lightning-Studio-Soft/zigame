//! **The files brought forward, one version at a time** (docs/PACKAGING.md →
//! "Upgrading a project"). A project on 1.0.0 that moves to 1.1.0 passes
//! through every release between the two, oldest first, and each step runs
//! that version's migrations in the order they are listed. A migration is
//! never deleted: a project from any earlier version takes the same road.
//!
//! What a step changed is not what its migrations say they changed: the
//! copy's files are read before and after it, and the report names each one
//! that differs. The last step also sets `project.json` → `engine` to the new
//! version, which is what makes the copy that version's project.
//!
//! The chain is empty today: no release since 1.0.0 changed a file format.
const std = @import("std");
const upgrade = @import("upgrade.zig");
const files_mod = @import("upgrade_files.zig");
const json_patch = @import("json_patch.zig");
const manifest_mod = @import("manifest.zig");
const store = @import("../package/engine_store.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// What a migration is handed: the copy, and memory for the step.
pub const Context = struct {
    arena: Allocator,
    io: std.Io,
    /// The copy's folder, absolute.
    root: []const u8,
};

pub const Error = error{ OutOfMemory, IoFailed, Refused };

/// One change a version makes to the project's files.
pub const Migration = struct {
    /// The version that brings it: it runs in the step that reaches it.
    to: []const u8,
    /// One line for the report: what it does.
    what: []const u8,
    run: *const fn (context: Context) Error!void,
};

/// **Every migration zigame has**, oldest first. Never deleted (D57).
pub const chain = [_]Migration{};

/// The versions a project on `from` passes through to reach `to`: every
/// version of `known` after `from` and before `to`, oldest first, then `to`.
/// Lives in `arena`.
pub fn road(arena: Allocator, known: []const []const u8, from: []const u8, to: []const u8) Allocator.Error![]const []const u8 {
    var versions: std.ArrayList([]const u8) = .empty;
    for (known) |version| {
        if (store.versionOrder(version, from) != .gt) continue;
        if (store.versionOrder(version, to) != .lt) continue;
        if (contains(versions.items, version)) continue;
        try versions.append(arena, version);
    }
    std.mem.sort([]const u8, versions.items, {}, olderFirst);
    try versions.append(arena, to);
    return versions.items;
}

/// **Bring the copy at `root` from `from` to `to`**, one version of `road` at
/// a time, running `migrations` in their order; then `engine` is `to`. Each
/// step names the files it changed. Lives in `arena`.
pub fn bringForward(arena: Allocator, io: std.Io, root: []const u8, from: []const u8, versions: []const []const u8, migrations: []const Migration) Error![]upgrade.Step {
    var steps: std.ArrayList(upgrade.Step) = .empty;
    var at = from;
    for (versions, 0..) |version, index| {
        const last = index == versions.len - 1;
        var did: std.ArrayList([]const u8) = .empty;
        var due = false;
        for (migrations) |migration| due = due or std.mem.eql(u8, migration.to, version);
        // Reading every file costs; a step with nothing to run changes nothing
        // but the last one's `engine`.
        const before = if (due or last) try files_mod.files(arena, io, root) else &.{};
        for (migrations) |migration| {
            if (!std.mem.eql(u8, migration.to, version)) continue;
            try migration.run(.{ .arena = arena, .io = io, .root = root });
            try did.append(arena, migration.what);
        }
        if (last) try setEngine(arena, io, root, version);
        const changed = if (due or last) try files_mod.changes(arena, before, try files_mod.files(arena, io, root)) else &.{};
        try steps.append(arena, .{ .from = at, .to = version, .did = did.items, .changed = changed });
        at = version;
    }
    return steps.items;
}

/// `project.json` → `engine` set to `version` in the copy, every other key kept.
pub fn setEngine(arena: Allocator, io: std.Io, root: []const u8, version: []const u8) Error!void {
    const path = std.fs.path.join(arena, &.{ root, manifest_mod.file_name }) catch return error.OutOfMemory;
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(manifest_mod.max_bytes)) catch return error.IoFailed;
    const patch = std.fmt.allocPrint(arena, "{{\"engine\":{f}}}", .{std.json.fmt(version, .{})}) catch return error.OutOfMemory;
    const merged = json_patch.mergeBytes(arena, bytes, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Refused,
    };
    store.writeWhole(arena, io, path, merged) catch return error.IoFailed;
}

fn contains(list: []const []const u8, wanted: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, wanted)) return true;
    return false;
}

fn olderFirst(_: void, left: []const u8, right: []const u8) bool {
    return store.versionOrder(left, right) == .lt;
}
