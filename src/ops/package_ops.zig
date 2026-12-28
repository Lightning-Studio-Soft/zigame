//! **The package ops** (docs/PROJECT_FORMAT.md → "Packages"):
//! `list_packages`, `add_package`, `update_package`, `remove_package` over
//! `src/packages/`. `Session` wires them into the vtable; the CLI's `zigame add`
//! and `zigame packages`, the MCP tools and the editor's `/` commands are all
//! these four functions.
//!
//! The three that write share one shape: refuse while playing (the files are
//! scripts the running game may be reading), fetch or take the package into a
//! scratch folder under `.zigame/packages/`, read its `package.json`, lay it
//! down as `packages/<name>/`, write `project.json` → `packages` through
//! `Project.setManifestKey` (every other key kept as it was), make ONE `edit:`
//! checkpoint, and delete the scratch folder whatever happened. A refusal says
//! why in the request's `failure`, in words a person or an agent can act on.
const std = @import("std");
const api = @import("api.zig");
const packages = @import("../packages/packages.zig");
const history_mod = @import("../history/history.zig");
const left_out = @import("../history/left_out.zig");
const written_over = @import("../history/written_over.zig");
const private_files = @import("../project/private_files.zig");
const Session = @import("ops.zig").Session;

const Allocator = std.mem.Allocator;
const entries = packages.entries;
const install = packages.install;
const log = @import("../util/log.zig").scoped(.packages);
const shell_word = @import("../util/shell_word.zig");

/// `list_packages` (the vtable entry).
pub fn opList(ctx: *anyopaque, allocator: Allocator) api.Error!api.PackageList {
    return list(sessionOf(ctx), allocator);
}
/// `add_package` (the vtable entry).
pub fn opAdd(ctx: *anyopaque, allocator: Allocator, request: api.AddPackageRequest) api.PackageError!api.PackageChange {
    return add(sessionOf(ctx), allocator, request);
}
/// `update_package` (the vtable entry).
pub fn opUpdate(ctx: *anyopaque, allocator: Allocator, request: api.UpdatePackageRequest) api.PackageError!api.PackageChange {
    return update(sessionOf(ctx), allocator, request);
}
/// `remove_package` (the vtable entry).
pub fn opRemove(ctx: *anyopaque, allocator: Allocator, request: api.RemovePackageRequest) api.PackageError!api.PackageChange {
    return remove(sessionOf(ctx), allocator, request);
}

fn sessionOf(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// A refusal: the words into `failure` (and the log), the error out.
fn refuse(failure: ?*api.PackageFailure, err: api.PackageError, comptime format: []const u8, format_args: anytype) api.PackageError {
    var local: api.PackageFailure = .{};
    const target = failure orelse &local;
    target.set(format, format_args);
    log.warn("package: {s}", .{target.message()});
    return err;
}

// ─── list ────────────────────────────────────────────────────────────────

/// Every package and where it stands (`verify.inspect`).
pub fn list(session: *Session, allocator: Allocator) api.Error!api.PackageList {
    var report = try packages.verify.inspect(session.allocator, session.io, session.project.root, session.project.manifest().packages);
    defer report.deinit();
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }
    const scratch = arena.allocator();
    const rows = try scratch.alloc(api.PackageInfo, report.packages.len);
    for (report.packages, rows) |package, *row| {
        const entry = package.entry;
        row.* = .{
            .name = try scratch.dupe(u8, package.name),
            .state = switch (package.state) {
                .ok => .ok,
                .modified => .modified,
                .missing => .missing,
                .invalid => .invalid,
                .unrecorded => .unrecorded,
            },
            .url = try scratch.dupe(u8, if (entry) |found| found.url else ""),
            .rev = try scratch.dupe(u8, if (entry) |found| found.rev else ""),
            .hash = try scratch.dupe(u8, if (entry) |found| found.hash else ""),
            .actual_hash = try scratch.dupe(u8, package.actual_hash),
            .version = try scratch.dupe(u8, package.version),
            .description = try scratch.dupe(u8, package.description),
            .scripts = try dupeList(scratch, package.scripts),
            .prefabs = try dupeList(scratch, package.prefabs),
            .problem = try scratch.dupe(u8, package.problem),
        };
    }
    const skipped = try scratch.alloc([]const u8, report.skipped.len);
    for (report.skipped, skipped) |item, *line| {
        line.* = try std.fmt.allocPrint(scratch, "project.json packages[{d}]{s}{s}: {s}", .{
            item.index,
            if (item.name.len > 0) " " else "",
            item.name,
            item.why,
        });
    }
    return .{ .arena = arena, .packages = rows, .skipped = skipped };
}

fn dupeList(scratch: Allocator, items: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const out = try scratch.alloc([]const u8, items.len);
    for (items, out) |item, *slot| slot.* = try scratch.dupe(u8, item);
    return out;
}

// ─── add / update ────────────────────────────────────────────────────────

/// Where a package's files are while an add or an update works on them.
const Staged = struct {
    /// The scratch checkout to delete afterwards; null for a carried package.
    scratch: ?[]u8 = null,
    source: install.Source,
    /// `package.json` as read from the staged files.
    parsed: packages.package_json.Parsed,
    /// The url and rev to record (static, or in `parsed`'s arena).
    url: []const u8,
    rev: []const u8,

    fn deinit(self: *Staged, session: *Session) void {
        self.parsed.deinit();
        if (self.scratch) |path| {
            install.discard(session.io, path);
            session.allocator.free(path);
        }
    }
};

/// `url` split from a trailing `#rev`; `rev` wins over the fragment.
const Reference = struct { url: []const u8, rev: ?[]const u8 };

fn splitReference(url: []const u8, rev: ?[]const u8) Reference {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    const hash = std.mem.lastIndexOfScalar(u8, trimmed, '#') orelse return .{ .url = trimmed, .rev = rev };
    const fragment = trimmed[hash + 1 ..];
    return .{ .url = trimmed[0..hash], .rev = rev orelse (if (fragment.len > 0) fragment else null) };
}

/// Fetch (or take from the binary) what `reference` names, and read its
/// `package.json`. The caller owns the `Staged` and must `deinit` it.
fn stage(session: *Session, reference: Reference, failure: ?*api.PackageFailure) api.PackageError!Staged {
    if (packages.builtin.fromUrl(reference.url)) |carried| {
        return stageFiles(session, carried, failure);
    }
    if (std.mem.startsWith(u8, reference.url, entries.builtin_scheme)) {
        return refuse(failure, error.InvalidPackageReference, "\"{s}\" is not a package this engine carries (it carries zigame:coins, zigame:camera and zigame:pickups)", .{reference.url});
    }
    if (!entries.validUrl(reference.url)) {
        return refuse(failure, error.InvalidPackageReference, "\"{s}\" is not a URL this engine hands git: one line, 1-512 bytes, not starting with '-'", .{reference.url});
    }
    if (reference.rev) |rev| if (!entries.validRev(rev)) {
        return refuse(failure, error.InvalidPackageReference, "\"{s}\" is not a revision this engine hands git: a branch, a tag or a commit, not starting with '-'", .{rev});
    };
    const url = try absoluteUrl(session.allocator, session.io, reference.url);
    defer session.allocator.free(url);
    const scratch = try install.scratchPath(session.allocator, session.io, session.project.root, "fetch");
    errdefer {
        install.discard(session.io, scratch);
        session.allocator.free(scratch);
    }
    var fetch_failure: packages.fetch.Failure = .{};
    const fetched = packages.fetch.fetch(session.allocator, session.io, scratch, url, reference.rev, &fetch_failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidReference => return refuse(failure, error.InvalidPackageReference, "\"{s}\" cannot be handed to git", .{url}),
        error.IoFailed => return refuse(failure, error.IoFailed, "could not make a scratch folder under .zigame/packages/", .{}),
        error.FetchFailed => return refuse(failure, error.FetchFailed, "git could not fetch {s}{s}{s}: {s}", .{
            url,
            if (reference.rev != null) " at " else "",
            reference.rev orelse "",
            fetch_failure.message(),
        }),
    };
    var parsed = try readPackageJson(session, scratch, failure);
    errdefer parsed.deinit();
    const owned = parsed.arena.allocator();
    return .{
        .scratch = scratch,
        .source = .{ .dir = scratch },
        .url = try owned.dupe(u8, url),
        .rev = try owned.dupe(u8, &fetched.commit),
        .parsed = parsed,
    };
}

fn stageFiles(session: *Session, carried: *const packages.builtin.Package, failure: ?*api.PackageFailure) api.PackageError!Staged {
    const manifest = for (carried.files) |file| {
        if (std.mem.eql(u8, file.path, packages.package_json.file_name)) break file.contents;
    } else return refuse(failure, error.NotAPackage, "the carried package {s} has no package.json", .{carried.name});
    var result = try packages.package_json.parse(session.allocator, manifest);
    switch (result) {
        .refused => |problem| return refuse(failure, error.NotAPackage, "{s}", .{problem.words()}),
        .ok => |*parsed| return .{
            .source = .{ .files = carried.files },
            .parsed = parsed.*,
            .url = packages.builtin.urlOf(carried),
            .rev = packages.builtin.rev,
        },
    }
}

/// A local repository named by a relative path is made absolute against the
/// engine's working directory (git runs in the scratch folder, where a
/// relative path would mean something else). A URL is kept as it is.
fn absoluteUrl(allocator: Allocator, io: std.Io, url: []const u8) error{OutOfMemory}![]u8 {
    const looks_remote = std.mem.indexOf(u8, url, "://") != null or isScpLike(url);
    if (looks_remote or std.fs.path.isAbsolute(url)) return allocator.dupe(u8, url);
    return std.Io.Dir.cwd().realPathFileAlloc(io, url, allocator) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Not a folder here either: let git say what it makes of it.
        else => allocator.dupe(u8, url),
    };
}

/// `git@host:path` — user@host before the first colon, and not a drive letter.
fn isScpLike(url: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return false;
    if (colon <= 1) return false;
    const slash = std.mem.indexOfAny(u8, url, "/\\") orelse url.len;
    return colon < slash;
}

fn readPackageJson(session: *Session, dir: []const u8, failure: ?*api.PackageFailure) api.PackageError!packages.package_json.Parsed {
    const path = try std.fs.path.join(session.allocator, &.{ dir, packages.package_json.file_name });
    defer session.allocator.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(session.io, path, session.allocator, .limited(packages.package_json.max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(failure, error.NotAPackage, "what was fetched is not a package: it has no package.json at its root ({{\"name\", \"version\", \"description\"}})", .{}),
    };
    defer session.allocator.free(bytes);
    var result = try packages.package_json.parse(session.allocator, bytes);
    switch (result) {
        .refused => |problem| {
            var words: [packages.package_json.max_words]u8 = undefined;
            return refuse(failure, error.NotAPackage, "what was fetched is not a package this zigame uses: {s}", .{packages.package_json.whyNot(problem, session.allocator, bytes, &words)});
        },
        .ok => |*parsed| return parsed.*,
    }
}

/// Current entries, parsed from the manifest (owned by the caller's list).
fn currentEntries(session: *Session) error{OutOfMemory}!entries.List {
    return entries.read(session.allocator, session.project.manifest().packages);
}

/// Write `list` as `project.json` → `packages` (the key goes when it is empty).
fn writeEntries(session: *Session, next_entries: []const entries.Entry, failure: ?*api.PackageFailure) api.PackageError!void {
    if (next_entries.len == 0) {
        session.project.setManifestKey(session.allocator, entries.key, null) catch |err| return manifestFailure(err, failure);
        return;
    }
    const text = entries.render(session.allocator, next_entries) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidEntry => return refuse(failure, error.InvalidPackageReference, "an entry would not validate (name, url, rev, hash)", .{}),
    };
    defer session.allocator.free(text);
    session.project.setManifestKey(session.allocator, entries.key, text) catch |err| return manifestFailure(err, failure);
}

fn manifestFailure(err: anyerror, failure: ?*api.PackageFailure) api.PackageError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return refuse(failure, error.IoFailed, "project.json could not be written ({s})", .{@errorName(err)});
}

fn refuseWhilePlaying(session: *Session, failure: ?*api.PackageFailure) api.PackageError!void {
    if (session.play_state != .stopped) {
        return refuse(failure, error.PlayInProgress, "the scene is playing and a package's scripts may be running; Stop first", .{});
    }
    if (!session.project.side_files) {
        return refuse(failure, error.NotSupported, "this project is read-only (a packaged game)", .{});
    }
}

/// Fetch a package and pin it (`add_package`).
pub fn add(session: *Session, allocator: Allocator, request: api.AddPackageRequest) api.PackageError!api.PackageChange {
    try refuseWhilePlaying(session, request.failure);
    const reference = splitReference(request.url, request.rev);
    if (reference.url.len == 0) return refuse(request.failure, error.InvalidPackageReference, "no URL: give a git URL, a local repository or zigame:<name>", .{});
    var current = try currentEntries(session);
    defer current.deinit();
    // A carried package's name is known before anything is copied.
    if (packages.builtin.fromUrl(reference.url)) |carried| {
        if (current.find(carried.name) != null) return alreadyAdded(carried.name, request.failure);
    }
    var staged = try stage(session, reference, request.failure);
    defer staged.deinit(session);
    const info = staged.parsed.info;
    if (current.find(info.name) != null) return alreadyAdded(info.name, request.failure);
    const folder = try install.relativeFolder(session.allocator, info.name);
    defer session.allocator.free(folder);
    if (session.project.exists(folder)) {
        return refuse(request.failure, error.PackageExists, "{s}/ is already there and project.json does not name it; delete the folder (or move it into scripts/) first", .{folder});
    }
    return landAndCommit(session, allocator, &staged, current.entries, .{ .verb = "Add", .previous_rev = "" }, request.failure);
}

fn alreadyAdded(name: []const u8, failure: ?*api.PackageFailure) api.PackageError {
    return refuse(failure, error.PackageExists, "the project already has the package {s}; update_package (zigame packages update {f}) fetches a newer revision", .{ name, shell_word.ofProject(name, "<package>") });
}

/// **A `.env` that somebody put into a package's folder** goes with the folder, and
/// no checkpoint has it (`history/left_out.zig`): they move it away first. What else is
/// in no checkpoint there is kept aside (`Own`). Forced or not:
/// `force` is about the files that still name the package.
fn requireNoEnvIn(session: *Session, folder: []const u8, failure: ?*api.PackageFailure) api.PackageError!void {
    var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = session.project.root;
    const inside = try std.mem.concat(arena, u8, &.{ folder, "/" });
    var there: std.ArrayList([]const u8) = .empty;
    for (try private_files.envFiles(arena, session.io, root)) |file| {
        if (std.mem.startsWith(u8, file, inside)) try there.append(arena, file);
    }
    if (there.items.len == 0) return;
    const lost = left_out.onlyHere(arena, session.io, root, there.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Without a history no checkpoint has any.
        error.GitFailed, error.IoFailed => there.items,
    };
    if (lost.len == 0) return;
    return refuse(failure, error.EnvInTheWay, "{s} is in no checkpoint and would be gone with {s}: move it out of there first", .{ lost[0], inside });
}

/// **What somebody has in a package's folder and in no checkpoint**, moved aside before the
/// folder goes. It comes back with an Undo of that, as after any write of the history.
/// Without a history nobody can say what is the person's: then the edits go, and the
/// answer says so (`PackageChange.editsText`).
const Own = struct {
    history: ?history_mod.History = null,
    kept: written_over.Both = .{},

    fn moveAside(session: *Session, arena: Allocator, folder: []const u8, as_pinned: bool, failure: ?*api.PackageFailure) api.PackageError!Own {
        return tryMove(session, arena, folder, as_pinned) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotARepository => .{},
            else => refuse(failure, error.IoFailed, "somebody has files of their own in {s}/ that no checkpoint has, and they can't be kept aside ({s})", .{ folder, @errorName(err) }),
        };
    }

    fn tryMove(session: *Session, arena: Allocator, folder: []const u8, as_pinned: bool) history_mod.Error!Own {
        const found = try history_mod.Location.find(arena, session.io, session.project.root);
        var history = try history_mod.History.openAt(arena, session.io, found);
        const head = try history.runner.probe(arena, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) orelse return error.NotARepository;
        const files = try written_over.onlyOnDisk(arena, &history.runner, folder, as_pinned);
        errdefer history.unfinished.end(&history, arena);
        const kept = try written_over.keep(&history, arena, files, written_over.reason_over, head, head);
        return .{ .history = history, .kept = .{ .over = kept } };
    }

    fn putBack(self: *Own, arena: Allocator) void {
        if (self.history) |*history| self.kept.putBack(history, arena);
    }

    /// Whatever came of it.
    fn end(self: *Own, arena: Allocator) void {
        if (self.history) |*history| history.unfinished.end(history, arena);
    }

    /// It is done: say in `change` where they are.
    fn settle(self: *Own, arena: Allocator, change: *api.PackageChange) error{OutOfMemory}!void {
        const history = if (self.history) |*opened| opened else return;
        change.has_history = true;
        if (change.commit.len > 0) self.kept.settle(history, arena);
        const one = self.kept.over orelse return;
        // A repository or a link of theirs is no change to the files that were fetched.
        change.was_modified = true;
        const words = change.arena.allocator();
        change.aside = try words.dupe(u8, one.id);
        change.kept = try std.fmt.allocPrint(words, "{f}", .{one});
    }
};

/// Fetch a newer revision of an added package (`update_package`).
pub fn update(session: *Session, allocator: Allocator, request: api.UpdatePackageRequest) api.PackageError!api.PackageChange {
    try refuseWhilePlaying(session, request.failure);
    var current = try currentEntries(session);
    defer current.deinit();
    const entry = current.find(request.name) orelse
        return refuse(request.failure, error.NotFound, "the project has no package called \"{s}\" (list_packages lists them; add_package adds one)", .{request.name});
    // Was it edited by hand? Said in the answer, since this replaces the edits.
    var was_modified = false;
    var as_pinned = false;
    const folder = try install.absoluteFolder(session.allocator, session.project.root, entry.name);
    defer session.allocator.free(folder);
    if (packages.content_hash.ofDir(session.allocator, session.io, folder)) |hash| {
        as_pinned = std.mem.eql(u8, &hash, entry.hash);
        was_modified = !as_pinned;
    } else |_| {}
    const folder_rel = try install.relativeFolder(session.allocator, entry.name);
    defer session.allocator.free(folder_rel);
    if (!as_pinned) try requireNoEnvIn(session, folder_rel, request.failure);

    const carried = packages.builtin.fromUrl(entry.url);
    const reference: Reference = if (carried != null)
        .{ .url = entry.url, .rev = null }
    else
        .{ .url = entry.url, .rev = request.rev };
    var staged = try stage(session, reference, request.failure);
    defer staged.deinit(session);
    if (!std.mem.eql(u8, staged.parsed.info.name, entry.name)) {
        return refuse(request.failure, error.PackageRenamed, "{s} at that revision is the package \"{s}\", not \"{s}\"; remove_package {s} and add_package the new one", .{ entry.url, staged.parsed.info.name, entry.name, entry.name });
    }
    var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
    defer arena_state.deinit();
    var own: Own = try .moveAside(session, arena_state.allocator(), folder_rel, as_pinned, request.failure);
    defer own.end(arena_state.allocator());
    var change = landAndCommit(session, allocator, &staged, current.entries, .{ .verb = "Update", .previous_rev = entry.rev }, request.failure) catch |err| {
        own.putBack(arena_state.allocator());
        return err;
    };
    errdefer change.deinit();
    change.was_modified = was_modified;
    try own.settle(arena_state.allocator(), &change);
    return change;
}

const Landing = struct {
    /// `Add` or `Update`: the checkpoint caption's first word.
    verb: []const u8,
    previous_rev: []const u8,
};

/// Lay the staged package down, pin it, tell the live session, checkpoint.
fn landAndCommit(session: *Session, allocator: Allocator, staged: *Staged, current: []const entries.Entry, landing: Landing, failure: ?*api.PackageFailure) api.PackageError!api.PackageChange {
    const info = staged.parsed.info;
    const hash = install.layDown(session.allocator, session.io, session.project.root, info.name, staged.source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return refuse(failure, error.PackageTooLarge, "{s} is larger than a package may be (4096 files, 64 MiB a file)", .{info.name}),
        error.IoFailed => return refuse(failure, error.IoFailed, "packages/{s}/ could not be written", .{info.name}),
    };
    const entry: entries.Entry = .{ .name = info.name, .url = staged.url, .rev = staged.rev, .hash = &hash };
    const next = try entries.with(session.allocator, current, entry);
    defer session.allocator.free(next);
    try writeEntries(session, next, failure);

    var result = try newChange(allocator, entry, info.version, landing.previous_rev);
    errdefer result.deinit();
    const scratch = result.arena.allocator();
    // What it offers, as a Script names it — and the live session told, so a
    // Script already pointing at an updated file picks the new one up.
    var report = try packages.verify.inspect(session.allocator, session.io, session.project.root, session.project.manifest().packages);
    defer report.deinit();
    if (report.find(info.name)) |landed| {
        result.scripts = try dupeList(scratch, landed.scripts);
        for (landed.scripts) |path| session.onScriptChanged(path, .modified);
        for (landed.prefabs) |path| session.onPrefabChanged(path, .modified);
    }
    const landed_folder = try install.absoluteFolder(scratch, session.project.root, info.name);
    if (packages.content_hash.listFiles(session.allocator, session.io, landed_folder)) |listed| {
        result.files = @intCast(listed.len);
        packages.content_hash.freeList(session.allocator, listed);
    } else |_| {}
    session.noteBehavioursChanged();
    log.info("{s} package {s} {s} ({s} @ {s}, {d} files)", .{ landing.verb, info.name, info.version, staged.url, staged.rev, result.files });

    var caption_buffer: [160]u8 = undefined;
    const caption = std.fmt.bufPrint(&caption_buffer, "{s} package {s} {s}", .{ landing.verb, info.name, info.version }) catch "Package change";
    commit(session, scratch, &result, caption);
    return result;
}

fn newChange(allocator: Allocator, entry: entries.Entry, version: []const u8, previous_rev: []const u8) error{OutOfMemory}!api.PackageChange {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }
    const scratch = arena.allocator();
    return .{
        .arena = arena,
        .name = try scratch.dupe(u8, entry.name),
        .version = try scratch.dupe(u8, version),
        .url = try scratch.dupe(u8, entry.url),
        .rev = try scratch.dupe(u8, entry.rev),
        .hash = try scratch.dupe(u8, entry.hash),
        .previous_rev = try scratch.dupe(u8, previous_rev),
    };
}

/// One `edit:` checkpoint; a failure (no git) is said in the answer, not thrown.
fn commit(session: *Session, scratch: Allocator, result: *api.PackageChange, caption: []const u8) void {
    const done = session.ops().checkpoint(scratch, .{ .summary = caption, .kind = .direct_edit }) catch |err| {
        result.checkpoint_error = err;
        return;
    };
    result.commit = done.commit;
    result.files_changed = done.files_changed;
}

// ─── remove ──────────────────────────────────────────────────────────────

/// Delete a package and its entry (`remove_package`).
pub fn remove(session: *Session, allocator: Allocator, request: api.RemovePackageRequest) api.PackageError!api.PackageChange {
    try refuseWhilePlaying(session, request.failure);
    var current = try currentEntries(session);
    defer current.deinit();
    const entry = current.find(request.name) orelse
        return refuse(request.failure, error.NotFound, "the project has no package called \"{s}\" (list_packages lists them)", .{request.name});
    const folder_rel = try install.relativeFolder(session.allocator, entry.name);
    defer session.allocator.free(folder_rel);

    var used_by: std.ArrayList([]u8) = .empty;
    defer {
        for (used_by.items) |path| session.allocator.free(path);
        used_by.deinit(session.allocator);
    }
    try findUses(session, entry.name, &used_by);
    if (used_by.items.len > 0 and !request.force) {
        return refuse(request.failure, error.PackageInUse, "{d} file(s) still name {s}/ ({s}{s}); point them elsewhere first, or force it", .{
            used_by.items.len,
            folder_rel,
            used_by.items[0],
            if (used_by.items.len > 1) ", ..." else "",
        });
    }
    var was_modified = false;
    var as_pinned = false;
    const folder = try install.absoluteFolder(session.allocator, session.project.root, entry.name);
    defer session.allocator.free(folder);
    if (packages.content_hash.ofDir(session.allocator, session.io, folder)) |hash| {
        as_pinned = std.mem.eql(u8, &hash, entry.hash);
        was_modified = !as_pinned;
    } else |_| {}
    if (!as_pinned) try requireNoEnvIn(session, folder_rel, request.failure);
    var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
    defer arena_state.deinit();
    var own: Own = try .moveAside(session, arena_state.allocator(), folder_rel, as_pinned, request.failure);
    defer own.end(arena_state.allocator());
    install.remove(session.allocator, session.io, session.project.root, entry.name) catch |err| {
        own.putBack(arena_state.allocator());
        return if (err == error.OutOfMemory) error.OutOfMemory else refuse(request.failure, error.IoFailed, "{s}/ could not be deleted", .{folder_rel});
    };
    const next = try entries.without(session.allocator, current.entries, entry.name);
    defer session.allocator.free(next);
    try writeEntries(session, next, request.failure);

    var result = try newChange(allocator, entry, "", "");
    errdefer result.deinit();
    const scratch = result.arena.allocator();
    result.was_modified = was_modified;
    const uses = try scratch.alloc([]const u8, used_by.items.len);
    for (used_by.items, uses) |path, *slot| slot.* = try scratch.dupe(u8, path);
    result.used_by = uses;
    session.noteBehavioursChanged();
    log.info("removed package {s}{s}", .{ entry.name, if (used_by.items.len > 0) " (forced: files still name it)" else "" });

    var caption_buffer: [120]u8 = undefined;
    const caption = std.fmt.bufPrint(&caption_buffer, "Remove package {s}", .{entry.name}) catch "Remove a package";
    commit(session, scratch, &result, caption);
    try own.settle(arena_state.allocator(), &result);
    return result;
}

/// The scene, screen, prefab, cue and story files (and other packages' prefabs) that
/// name `packages/<name>/` — as text, the way an asset's where-used count reads
/// them: a `Script.path`, an instance's `prefab`, a clip, a cue's `effect`.
fn findUses(session: *Session, name: []const u8, out: *std.ArrayList([]u8)) error{OutOfMemory}!void {
    var needle_buffer: [packages.package_json.max_name_len + 16]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buffer, "packages/{s}/", .{name}) catch unreachable;
    const folders = [_][]const u8{ "scenes", "ui", "prefabs", "cues", "effects", "timelines", "talks", "quests" };
    for (folders) |folder| try scanFolder(session, folder, needle, out);
    // Another package's prefab may place this one's.
    var report = try packages.verify.inspect(session.allocator, session.io, session.project.root, session.project.manifest().packages);
    defer report.deinit();
    for (report.packages) |package| {
        if (std.mem.eql(u8, package.name, name)) continue;
        for (package.prefabs) |path| try scanFile(session, path, needle, out);
    }
}

fn scanFolder(session: *Session, folder: []const u8, needle: []const u8, out: *std.ArrayList([]u8)) error{OutOfMemory}!void {
    const absolute = session.project.resolve(session.allocator, folder) catch return;
    defer session.allocator.free(absolute);
    const files = packages.content_hash.listFiles(session.allocator, session.io, absolute) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer packages.content_hash.freeList(session.allocator, files);
    for (files) |rel| {
        if (!std.mem.endsWith(u8, rel, ".json")) continue;
        const path = try std.fmt.allocPrint(session.allocator, "{s}/{s}", .{ folder, rel });
        defer session.allocator.free(path);
        try scanFile(session, path, needle, out);
    }
}

fn scanFile(session: *Session, path: []const u8, needle: []const u8, out: *std.ArrayList([]u8)) error{OutOfMemory}!void {
    const bytes = session.project.readFile(session.allocator, path, 32 * 1024 * 1024) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer session.allocator.free(bytes);
    if (std.mem.indexOf(u8, bytes, needle) == null) return;
    try out.append(session.allocator, try session.allocator.dupe(u8, path));
}

// ─── On open ─────────────────────────────────────────────────────────────

/// **Every load checks every package**: one log line per package whose
/// files are not the ones `project.json` pins — an error for modified,
/// missing or invalid, a warning for a folder nothing pins. The game still
/// opens and plays: the files are the project's, and `check` (which a publish
/// runs) is where a mismatch stops anything.
///
/// Answers how many lines it wrote (packages not as pinned, entries skipped).
///
/// A shipped game — a bundle or the web page, opened read-only
/// (`side_files = false`) — does not look: `build` refused a package that was
/// not as pinned, and nothing may change a bundle after that.
pub fn verifyOnOpen(session: *Session) usize {
    if (!session.project.side_files) return 0;
    var report = packages.verify.inspect(session.allocator, session.io, session.project.root, session.project.manifest().packages) catch return 0;
    defer report.deinit();
    var lines: usize = 0;
    for (report.packages) |package| {
        switch (package.state) {
            .ok => continue,
            .unrecorded => log.warn("{s}", .{package.problem}),
            .modified, .missing, .invalid => log.err("{s}", .{package.problem}),
        }
        lines += 1;
    }
    for (report.skipped) |item| log.warn("project.json packages[{d}]: {s}", .{ item.index, item.why });
    return lines + report.skipped.len;
}

test {
    _ = @import("package_ops_tests.zig");
}
