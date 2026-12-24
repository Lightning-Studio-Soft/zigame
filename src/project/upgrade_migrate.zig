//! **The files brought forward, one version at a time** (docs/PACKAGING.md →
//! "Upgrading a project"). A project on 1.0.0 that moves to 1.1.0 passes
//! through every release between the two, oldest first, and each step runs
//! that version's migrations in the order they are listed. A migration is
//! never deleted: a project from any earlier version takes the same road.
//!
//! - **A format's change** is a step of `formats.zig`, which every reader runs
//!   too: here each file it changes is written anew.
//! - **A migration** (`chain`) is for what is no file format: a file every
//!   project of a version has, a folder that moved.
//! - **A name that changed** (`old_ways.zig`) has no step of its own: the last
//!   one writes the new name wherever a file says an old one.
//! - **What zigame does otherwise now** (`behaviour.zig`) stays as it was for
//!   the project: the last step writes whose behaviour it has.
//!
//! What a step changed is not what its migrations say they changed: the
//! copy's files are read before and after it, and the report names each one
//! that differs. The last step also sets `project.json` → `engine` to the new
//! version, which is what makes the copy that version's project.
//!
//! All three are empty today: no release since 1.0.0 changed a file or a name.
const std = @import("std");
const upgrade = @import("upgrade.zig");
const files_mod = @import("upgrade_files.zig");
const manifest_mod = @import("manifest.zig");
const formats = @import("formats.zig");
const old_names = @import("../scene/old_names.zig");
const old_ways = @import("old_ways.zig");
const behaviour = @import("behaviour.zig");
const components = @import("../components/mod.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const store = @import("../package/engine_store.zig");
const json_depth = @import("../util/json_depth.zig");
const json_rewrite = @import("../util/json_rewrite.zig");
const whole_file = @import("../util/whole_file.zig");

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

/// What a copy is brought forward by: this zigame's own, or a test's.
pub const Chain = struct {
    migrations: []const Migration = &chain,
    /// The components whose old names are looked for; null is the built-in ones.
    registry: ?*const ComponentRegistry = null,
    /// Where it says which file stopped it.
    trouble: ?*files_mod.Trouble = null,
};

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
/// a time: its migrations in their order, then the files whose format it
/// changed; the last one also writes the new name wherever a file says an old
/// one, and sets `engine`. Each step names the files it changed. Lives in `arena`.
pub fn bringForward(arena: Allocator, io: std.Io, root: []const u8, from: []const u8, versions: []const []const u8, by: Chain) Error![]upgrade.Step {
    const watch: files_mod.Watch = .{ .trouble = by.trouble };
    var steps: std.ArrayList(upgrade.Step) = .empty;
    var at = from;
    for (versions, 0..) |version, index| {
        const last = index == versions.len - 1;
        var did: std.ArrayList([]const u8) = .empty;
        var due = formatChanged(at, version);
        for (by.migrations) |migration| due = due or isDue(migration.to, at, version, last);
        // Reading every file costs; a step with nothing to run changes nothing
        // but the last one's `engine`.
        const before = if (due or last) try files_mod.filesWith(arena, io, root, watch) else &.{};
        for (by.migrations) |migration| {
            if (!isDue(migration.to, at, version, last)) continue;
            try migration.run(.{ .arena = arena, .io = io, .root = root });
            try did.append(arena, migration.what);
        }
        // The last one leaves no file behind, whatever version it came from.
        if (!formats.none() and (due or last)) try writeAnew(arena, io, root, if (last) null else version, &did, watch);
        if (last) {
            try writeNewNames(arena, io, root, by.registry, &did, watch);
            try keepBehaviour(arena, io, root, version, &did, watch);
            try setEngine(arena, io, root, version, watch);
        }
        const changed = if (due or last) try files_mod.changes(arena, before, try files_mod.filesWith(arena, io, root, watch)) else &.{};
        try steps.append(arena, .{ .from = at, .to = version, .did = did.items, .changed = changed });
        at = version;
    }
    return steps.items;
}

/// Whether what came with version `to` belongs in the step from `at` to
/// `version`: the first of the road that is not before it. The last step takes
/// what is left (a release candidate has what its release will).
fn isDue(to: []const u8, at: []const u8, version: []const u8, last: bool) bool {
    if (store.versionOrder(to, at) != .gt) return false;
    return last or store.versionOrder(to, version) != .gt;
}

/// Whether some format changed between the two versions, and files with it.
fn formatChanged(at: []const u8, version: []const u8) bool {
    if (formats.none()) return false;
    for (std.enums.values(formats.Which)) |which| {
        if (formats.numberBy(which, at) != formats.numberBy(which, version)) return true;
    }
    return false;
}

/// Write anew every file a format's step changes, up to `version` (all of them
/// for null), and tell each step with how many files it changed.
fn writeAnew(arena: Allocator, io: std.Io, root: []const u8, version: ?[]const u8, did: *std.ArrayList([]const u8), watch: files_mod.Watch) Error!void {
    var told: std.ArrayList(struct { step: *const formats.Step, files: usize }) = .empty;
    var one_file: std.heap.ArenaAllocator = .init(arena);
    defer one_file.deinit();
    for (try files_mod.filesWith(arena, io, root, watch)) |file| {
        if (old_ways.whichAt(file.path) == null) continue;
        _ = one_file.reset(.retain_capacity);
        const scratch = one_file.allocator();
        const absolute = try pathIn(scratch, root, file.path);
        const bytes = Dir.cwd().readFileAlloc(io, absolute, scratch, .limited(old_ways.max_bytes)) catch |err| switch (err) {
            // `writeNewNames` tells it.
            error.StreamTooLong => continue,
            else => return watch.failed(file.path, .read, err),
        };
        var took: std.ArrayList(*const formats.Step) = .empty;
        const now = try old_ways.forward(scratch, file.path, bytes, version, &took) orelse continue;
        whole_file.replace(io, absolute, now, .{}) catch |err| return watch.failed(file.path, .written, err);
        for (took.items) |step| {
            for (told.items) |*seen| {
                if (seen.step != step) continue;
                seen.files += 1;
                break;
            } else try told.append(arena, .{ .step = step, .files = 1 });
        }
    }
    for (told.items) |seen| try did.append(arena, try std.fmt.allocPrint(arena, "{s}: {d} {s}", .{ seen.step.what, seen.files, if (seen.files == 1) "file" else "files" }));
}

/// Write the new name wherever a file says an old one, and tell each name with
/// how many places it was in. One that is left for somebody to look at
/// (`old_names.Found.left`) is told with its line, and a file nobody looked into
/// (`old_ways.unread`) by its path.
fn writeNewNames(arena: Allocator, io: std.Io, root: []const u8, given: ?*const ComponentRegistry, did: *std.ArrayList([]const u8), watch: files_mod.Watch) Error!void {
    var own: ComponentRegistry = .init(arena);
    const registry = given orelse built_in: {
        components.registerBuiltins(&own) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Refused;
        break :built_in &own;
    };
    if (!old_ways.any(registry)) return;
    const look: old_ways.Look = try .at(arena, root, registry);
    var told: std.ArrayList(struct { what: []const u8, places: usize, files: usize, last_file: []const u8 }) = .empty;
    var left: Left = .{ .arena = arena };
    var one_file: std.heap.ArenaAllocator = .init(arena);
    defer one_file.deinit();
    for (try files_mod.filesWith(arena, io, root, watch)) |file| {
        _ = one_file.reset(.retain_capacity);
        const scratch = one_file.allocator();
        if (!old_ways.looksInto(file.path)) continue;
        const absolute = try pathIn(scratch, root, file.path);
        const bytes = Dir.cwd().readFileAlloc(io, absolute, scratch, .limited(old_ways.max_bytes)) catch |err| switch (err) {
            error.StreamTooLong => {
                try left.add("{s}: {s}", .{ file.path, old_ways.unread.too_large });
                continue;
            },
            else => return watch.failed(file.path, .read, err),
        };
        const found = look.namesIn(scratch, file.path, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotLua => {
                try left.add("{s}: {s}", .{ file.path, old_ways.unread.not_lua });
                continue;
            },
        };
        const now = try old_names.rewrite(scratch, bytes, found);
        if (!std.mem.eql(u8, now, bytes)) whole_file.replace(io, absolute, now, .{}) catch |err| return watch.failed(file.path, .written, err);
        for (found) |one| {
            if (one.left.len != 0) {
                try left.add("{s}:{d}: {f}. {s}", .{ file.path, one.line, one.use, one.left });
                continue;
            }
            const what = try std.fmt.allocPrint(arena, "{f}", .{one.use});
            for (told.items) |*seen| {
                if (!std.mem.eql(u8, seen.what, what)) continue;
                seen.places += 1;
                seen.files += @intFromBool(!std.mem.eql(u8, seen.last_file, file.path));
                seen.last_file = file.path;
                break;
            } else try told.append(arena, .{ .what = what, .places = 1, .files = 1, .last_file = file.path });
        }
    }
    for (told.items) |seen| try did.append(arena, try std.fmt.allocPrint(arena, "{s}: {d} {s} in {d} {s}", .{
        seen.what,
        seen.places,
        if (seen.places == 1) "place" else "places",
        seen.files,
        if (seen.files == 1) "file" else "files",
    }));
    try did.appendSlice(arena, left.lines.items);
    if (left.count > left.lines.items.len) try did.append(arena, try std.fmt.allocPrint(arena, "and {d} more to look at, which `zigame check` lists", .{left.count - left.lines.items.len}));
}

/// What a report says is left for somebody to look at.
const Left = struct {
    arena: Allocator,
    lines: std.ArrayList([]const u8) = .empty,
    count: usize = 0,

    /// The most lines a report spends on it.
    const most = 20;

    fn add(self: *Left, comptime format: []const u8, arguments: anytype) error{OutOfMemory}!void {
        self.count += 1;
        if (self.lines.items.len < most) try self.lines.append(self.arena, try std.fmt.allocPrint(self.arena, format, arguments));
    }
};

/// `path` (project-relative, `/`) under `root`, as this system writes it.
fn pathIn(arena: Allocator, root: []const u8, path: []const u8) error{OutOfMemory}![]const u8 {
    const whole = try std.fs.path.join(arena, &.{ root, path });
    if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, whole, '/', std.fs.path.sep);
    return whole;
}

/// `project.json` → `engine` set to `version` in the copy.
pub fn setEngine(arena: Allocator, io: std.Io, root: []const u8, version: []const u8, watch: files_mod.Watch) Error!void {
    return setKey(arena, io, root, "engine", .{ .string = version }, watch);
}

/// **The project goes on as it was** where zigame `version` does something else
/// than the one it is on (`behaviour.zig`): `project.json` → `behaviour` says
/// so, and `did` which. Before `setEngine`, which forgets the version it was on.
fn keepBehaviour(arena: Allocator, io: std.Io, root: []const u8, version: []const u8, did: *std.ArrayList([]const u8), watch: files_mod.Watch) Error!void {
    const before = behaviourAt(arena, io, root) catch |err| return if (err == error.IoFailed) watch.failed(manifest_mod.file_name, .read, err) else err;
    const block = try before.moved(arena, version);
    if (block != null or before.block != null) try setKey(arena, io, root, behaviour.key, block, watch);
    const kept = try behaviourKept(arena, .{ .engine = version, .block = block });
    if (kept.len == 0) return;
    var names: std.ArrayList(u8) = .empty;
    for (kept, 0..) |change, index| try names.print(arena, "{s}{s}", .{ if (index == 0) "" else ", ", change.name });
    try did.append(arena, try std.fmt.allocPrint(arena, "the project still behaves as on zigame {s}: {s}", .{ before.version(), names.items }));
}

/// What the `project.json` at `root` says of its behaviour. In `arena`.
pub fn behaviourAt(arena: Allocator, io: std.Io, root: []const u8) Error!behaviour.Said {
    const path = std.fs.path.join(arena, &.{ root, manifest_mod.file_name }) catch return error.OutOfMemory;
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(manifest_mod.max_bytes)) catch return error.IoFailed;
    const parsed = manifest_mod.parse(arena, bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Refused;
    return .in(&parsed.value);
}

/// What zigame `said.engine` does otherwise and the project does not. In `arena`.
pub fn behaviourKept(arena: Allocator, said: behaviour.Said) Error![]const behaviour.Change {
    var kept: std.ArrayList(behaviour.Change) = .empty;
    for (try said.off(arena)) |change| {
        if (!formats.isAfter(change.since, said.engine)) try kept.append(arena, change);
    }
    return kept.items;
}

/// Set `key` in the copy's `project.json`, or take it out for null. Every other
/// byte stays its own: a person laid the file out.
fn setKey(arena: Allocator, io: std.Io, root: []const u8, key: []const u8, value: ?std.json.Value, watch: files_mod.Watch) Error!void {
    const path = std.fs.path.join(arena, &.{ root, manifest_mod.file_name }) catch return error.OutOfMemory;
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(manifest_mod.max_bytes)) catch |err| return watch.failed(manifest_mod.file_name, .read, err);
    if (json_depth.exceeds(bytes, json_depth.max_depth)) return error.Refused;
    var file = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .parse_numbers = false }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Refused;
    if (file != .object) return error.Refused;
    if (value) |now| try file.object.put(arena, key, now) else _ = file.object.orderedRemove(key);
    const written = try json_rewrite.rewrite(arena, bytes, file);
    if (written.ptr == bytes.ptr) return;
    whole_file.replace(io, path, written, .{}) catch |err| return watch.failed(manifest_mod.file_name, .written, err);
}

fn contains(list: []const []const u8, wanted: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, wanted)) return true;
    return false;
}

fn olderFirst(_: void, left: []const u8, right: []const u8) bool {
    return store.versionOrder(left, right) == .lt;
}
