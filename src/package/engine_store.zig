//! **Engines kept side by side** (docs/PACKAGING.md → "Engines kept side by
//! side"). `project.json` → `engine` is the version a project runs on; this is
//! where the versions other than the running one are kept, and what is believed
//! about them.
//!
//! - **A store is a folder** holding `<version>-<first 16 hex of the
//!   digest>/zigame[.exe]`. There are two: the person's own, `engines` beside
//!   the runtime cache (`runtimes.cacheDir`), and a project's, `.zigame/engine/`,
//!   which `zigame engine keep` fills so the project opens with no network.
//!   `.zigame/` is what every zigame since 1.0.0 already leaves out of git and
//!   out of a packaged game.
//! - **What is believed** is a digest from one of two places: the pins this
//!   zigame carries (`engine_store_pins.zig`: every older release), then the
//!   signed list of releases (`engine_store_list.zig`). A pin wins. An engine
//!   only the list names has a copy of that list beside it, so it can still be
//!   checked with no network and after the list expired.
//! - **Checked before every start**: size and SHA-256. An engine that does not
//!   match is never started, whoever put it there.
//! - **Nothing here is ever deleted or fetched by itself.** `fetch` runs when a
//!   person asked, and replaces only an engine that was found damaged.
//!
//! Everything answered is allocated in the arena the caller hands in.
const std = @import("std");
const builtin = @import("builtin");
const update = @import("update.zig");
const runtimes = @import("runtimes.zig");
const update_engine = @import("update_engine.zig");
const engine_release = @import("engine_release.zig");
const list_mod = @import("engine_store_list.zig");
const pins_mod = @import("engine_store_pins.zig");
const manifest_mod = @import("../project/manifest.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const held_file = @import("../util/held_file.zig");
const log = @import("../util/log.zig").scoped(.engine);

/// The person's store, beside `runtimes/` in the cache folder.
pub const dir_name = "engines";
/// A project's own store.
pub const project_dir = ".zigame/engine";

/// How long a list may take; a version has as long as its bytes keep coming.
pub const budget_ms: u32 = update_engine.budget_ms;
/// How long one place may take to serve the list, a few KB: the next place
/// waits for it.
pub const list_budget_ms: u32 = 15 * 1000;
/// The requests' only `user-agent`: no version, no id.
pub const user_agent = "zigame-engine/1";

/// The person's store: `<cache>/zigame/engines`. Null when this machine names
/// no cache folder, and in a test, which hands in its own. Caller frees.
pub fn personDir(allocator: Allocator) ?[]u8 {
    if (builtin.is_test) return null;
    const cache = runtimes.cacheDir(allocator) orelse return null;
    defer allocator.free(cache);
    return dirBeside(allocator, cache) catch null;
}

/// `engines` beside the runtime cache at `runtimes_dir`. Caller frees.
pub fn dirBeside(allocator: Allocator, runtimes_dir: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ std.fs.path.dirname(runtimes_dir) orelse return error.NoParent, dir_name });
}

/// A release this zigame knows, for one platform.
pub const Release = struct {
    version: []const u8,
    /// The program for the store's platform; null when the release has none.
    entry: ?runtimes.Entry,
    from: From,

    pub const From = enum {
        /// This zigame carries its digest.
        pinned,
        /// The signed list names it.
        listed,
    };
};

/// An engine that was checked just now and may be started.
pub const Engine = struct {
    version: []const u8,
    /// The program, absolute.
    path: []const u8,
    bytes: u64,
    where: Where,
};

pub const Where = enum {
    /// The person's own store.
    person,
    /// The project's `.zigame/engine/`.
    project,
};

/// What `locate` found.
pub const Located = union(enum) {
    ready: Engine,
    /// Released, and not on this machine.
    missing: Release,
    /// On this machine, and not what its release published: never started.
    damaged: struct { release: Release, path: []const u8 },
    /// Released, with no program for this platform.
    no_build: Release,
    /// No release this zigame knows of.
    unknown,
};

/// One engine folder in a store, as `kept` lists it.
pub const Kept = struct {
    version: []const u8,
    path: []const u8,
    bytes: u64,
    where: Where,
};

pub const Store = struct {
    allocator: Allocator,
    io: std.Io,
    /// The person's store, absolute; null when the machine names none.
    dir: ?[]const u8,
    /// The key the list must be signed with.
    public_key: []const u8 = update_engine.public_key,
    /// The pins this zigame carries, as text.
    pins: []const []const u8 = &pins_mod.all,
    /// The releases another one runs the projects of, on one platform.
    stand_ins: []const pins_mod.StandIn = &pins_mod.stand_ins,
    /// The platform engines are kept for; null on one nothing is released for.
    target: ?runtimes.Target = runtimes.Target.host(),
    /// Tests: what this computer's CPU has (`StandIn.needs`); null asks it.
    cpu: ?[]const u8 = null,

    /// Every release known here, oldest first: the pins, then what the list
    /// the store keeps adds.
    pub fn releases(self: *const Store, arena: Allocator) Allocator.Error![]Release {
        var found: std.ArrayList(Release) = .empty;
        for (self.pins) |text| {
            const manifest = runtimes.parse(arena, text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            // A version whose runtimes are not pinned yet names nothing here.
            if (manifest.pinnedCount() == 0) continue;
            const entry = if (self.target) |target| manifest.entry(target) else null;
            try found.append(arena, .{ .version = manifest.engine(), .entry = entry, .from = .pinned });
        }
        if (try self.keptList(arena)) |list| {
            for (list.releases) |*listed| {
                if (indexOf(found.items, listed.version) != null) continue;
                const entry = if (self.target) |target| listed.targets.get(target) else null;
                try found.append(arena, .{ .version = listed.version, .entry = entry, .from = .listed });
            }
        }
        std.mem.sort(Release, found.items, {}, olderFirst);
        return found.items;
    }

    /// The release a project that names `version` runs on, or null: the one
    /// called that, except where another stands in for it (`stand_ins`).
    pub fn release(self: *const Store, arena: Allocator, version: []const u8) Allocator.Error!?Release {
        const all = try self.releases(arena);
        if (self.standInFor(version)) |stand_in| if (indexOf(all, stand_in.by)) |index| {
            if (all[index].entry != null) return all[index];
        };
        return if (indexOf(all, version)) |index| all[index] else null;
    }

    fn standInFor(self: *const Store, version: []const u8) ?pins_mod.StandIn {
        for (self.stand_ins) |stand_in| {
            if (self.target == stand_in.target and std.mem.eql(u8, stand_in.version, version)) return stand_in;
        }
        return null;
    }

    /// The newest fix known for `version`'s own line: 1.0.2 for a 1.0.0
    /// project. Offered, never taken.
    pub fn patchFor(self: *const Store, arena: Allocator, version: []const u8) Allocator.Error!?Release {
        const ours = std.SemanticVersion.parse(version) catch return null;
        var best: ?Release = null;
        // Oldest first, so the last one that fits is the newest.
        for (try self.releases(arena)) |candidate| {
            const theirs = std.SemanticVersion.parse(candidate.version) catch continue;
            if (theirs.pre != null or theirs.major != ours.major or theirs.minor != ours.minor) continue;
            if (theirs.order(ours) != .gt or candidate.entry == null) continue;
            best = candidate;
        }
        return best;
    }

    /// The list the store keeps, if it has one the release key signed.
    fn keptList(self: *const Store, arena: Allocator) Allocator.Error!?list_mod.List {
        const dir = self.dir orelse return null;
        const path = try std.fs.path.join(arena, &.{ dir, list_mod.file_name });
        return self.listAt(arena, path);
    }

    fn listAt(self: *const Store, arena: Allocator, path: []const u8) Allocator.Error!?list_mod.List {
        const bytes = Dir.cwd().readFileAlloc(self.io, path, arena, list_mod.file_limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return list_mod.open(arena, bytes, self.public_key) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("{s} is not a list zigame's release key signed ({s}): nothing in it is believed", .{ path, @errorName(err) });
                return null;
            },
        };
    }

    /// Where the release `version` runs on is: the person's store, then the project's at
    /// `project_root`. Every engine found is hashed here, and the first that
    /// is what its release published is the answer. Where another release
    /// stands in for `version` and is not here, a copy of `version` itself is,
    /// on a CPU it starts on: a project that opened with no network still does.
    pub fn locate(self: *const Store, arena: Allocator, project_root: ?[]const u8, version: []const u8) Allocator.Error!Located {
        if (!engine_release.validVersion(version)) return .unknown;
        const known = try self.release(arena, version);
        const found = try self.search(arena, project_root, version, known);
        if (found == .ready) return found;
        const stand_in = self.standInFor(version) orelse return found;
        if (!hasAll(self.cpu orelse try cpuOf(arena, self.io, stand_in.needs), stand_in.needs)) return found;
        const all = try self.releases(arena);
        const own = try self.search(arena, project_root, version, all[indexOf(all, version) orelse return found]);
        return if (own == .ready) own else found;
    }

    fn search(self: *const Store, arena: Allocator, project_root: ?[]const u8, version: []const u8, known: ?Release) Allocator.Error!Located {
        if (known) |found| if (found.entry == null) return .{ .no_build = found };
        var damaged: ?Located = null;
        for ([_]Where{ .person, .project }) |where| {
            const root = try self.rootOf(arena, where, project_root) orelse continue;
            const wanted = known orelse try self.vouchedFor(arena, root, version) orelse continue;
            const entry = wanted.entry orelse return .{ .no_build = wanted };
            const path = try programPath(arena, root, wanted.version, entry, self.target.?);
            switch (check(arena, self.io, path, entry)) {
                .absent => {},
                .damaged => {
                    log.warn("{s} is not the zigame {s} its release published: it is not started", .{ path, wanted.version });
                    if (damaged == null) damaged = .{ .damaged = .{ .release = wanted, .path = path } };
                },
                .good => return .{ .ready = .{ .version = wanted.version, .path = path, .bytes = entry.size, .where = where } },
            }
        }
        if (damaged) |found| return found;
        return if (known) |found| .{ .missing = found } else .unknown;
    }

    /// The store `where` names, absolute; null when there is none.
    fn rootOf(self: *const Store, arena: Allocator, where: Where, project_root: ?[]const u8) Allocator.Error!?[]const u8 {
        switch (where) {
            .person => return self.dir,
            .project => {
                const root = try projectStore(arena, project_root orelse return null);
                // A link here could name a file that changes after the check.
                const stat = Dir.cwd().statFile(self.io, root, .{ .follow_symlinks = false }) catch return null;
                return if (stat.kind == .directory) root else null;
            },
        }
    }

    /// `version` by the signed list beside an engine kept in `root`: how one
    /// the pins do not know is still checked with no list and no network.
    fn vouchedFor(self: *const Store, arena: Allocator, root: []const u8, version: []const u8) Allocator.Error!?Release {
        const target = self.target orelse return null;
        var dir = Dir.cwd().openDir(self.io, root, .{ .iterate = true }) catch return null;
        defer dir.close(self.io);
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch null) |item| {
            if (item.kind != .directory) continue;
            const named = versionOfFolder(item.name) orelse continue;
            if (!std.mem.eql(u8, named, version)) continue;
            const path = try std.fs.path.join(arena, &.{ root, item.name, list_mod.file_name });
            const list = try self.listAt(arena, path) orelse continue;
            const entry = list.entry(version, target) orelse continue;
            return .{ .version = try arena.dupe(u8, version), .entry = entry, .from = .listed };
        }
        return null;
    }

    /// Every engine folder in the person's store and, when `project_root`
    /// names one, the project's. A list to read: nothing is hashed.
    pub fn kept(self: *const Store, arena: Allocator, project_root: ?[]const u8) Allocator.Error![]Kept {
        var found: std.ArrayList(Kept) = .empty;
        const target = self.target orelse return found.items;
        for ([_]Where{ .person, .project }) |where| {
            const root = try self.rootOf(arena, where, project_root) orelse continue;
            var dir = Dir.cwd().openDir(self.io, root, .{ .iterate = true }) catch continue;
            defer dir.close(self.io);
            var iterator = dir.iterate();
            while (iterator.next(self.io) catch null) |item| {
                if (item.kind != .directory) continue;
                const version = versionOfFolder(item.name) orelse continue;
                const path = try std.fs.path.join(arena, &.{ root, item.name, programName(target) });
                const stat = Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch continue;
                try found.append(arena, .{ .version = try arena.dupe(u8, version), .path = path, .bytes = stat.size, .where = where });
            }
        }
        std.mem.sort(Kept, found.items, {}, keptOlderFirst);
        return found.items;
    }

    // ─── Fetching: only when a person asked ─────────────────────────────────

    pub const FetchOptions = struct {
        fetcher: update.Fetcher,
        version: []const u8,
        /// Where the list is asked for, in this order (`engine_store_list.places`).
        list_urls: []const []const u8 = &list_mod.places,
        /// Tests: the clock the list's `expires` is read against (Unix
        /// seconds); null is the machine's.
        now_seconds: ?i64 = null,
        /// How much has arrived, and the way to stop it.
        watch: ?*update.Watch = null,

        fn stopped(self: *const FetchOptions) bool {
            return if (self.watch) |watch| watch.cancelled() else false;
        }
    };

    /// **Download `version` into the person's store**, checked against what
    /// its release published. A version no pin names is looked up in the
    /// signed list, fetched first. Whatever fails leaves nothing behind.
    pub fn fetch(self: *const Store, arena: Allocator, options: FetchOptions) Allocator.Error!Fetched {
        if (!engine_release.validVersion(options.version)) return .{ .outcome = .unknown_version };
        const dir = self.dir orelse return .{ .outcome = .no_store };
        const target = self.target orelse return .{ .outcome = .no_build };
        switch (try self.locate(arena, null, options.version)) {
            .ready => |engine| return .{ .outcome = .already, .bytes = engine.bytes, .path = engine.path },
            else => {},
        }
        var wanted = try self.release(arena, options.version);
        if (wanted == null or wanted.?.from == .listed) {
            // Only a list that has not expired fetches: it is read again.
            const refreshed = try self.refreshList(arena, options);
            if (refreshed != .refreshed) return .{ .outcome = refreshed };
            wanted = try self.release(arena, options.version);
        }
        const found = wanted orelse return .{ .outcome = .unknown_version };
        const entry = found.entry orelse return .{ .outcome = .no_build };
        const path = try programPath(arena, dir, found.version, entry, target);

        const folder = std.fs.path.dirname(path).?;
        makeFolder(self.io, dir, folder) catch return .{ .outcome = .not_private };
        const outcome = self.download(arena, options, entry, target, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                log.warn("zigame {s} could not be kept: {s}", .{ found.version, @errorName(err) });
                break :blk .write_failed;
            },
        };
        if (outcome == .fetched and found.from == .listed) {
            // The proof for a day with no network and no list.
            self.placeList(arena, dir, folder) catch return .{ .outcome = .write_failed };
        }
        if (outcome != .fetched) {
            // An empty folder is nothing kept; a damaged engine stays.
            Dir.cwd().deleteDir(self.io, folder) catch {};
            return .{ .outcome = outcome };
        }
        log.info("zigame {s} kept in {s}", .{ found.version, folder });
        return .{ .outcome = .fetched, .bytes = entry.size, .path = path };
    }

    /// Fetch the list of releases into the store, when a person asked: from
    /// each place in turn, until one serves a good list that names
    /// `options.version`. With no version named every place is asked, and the
    /// list made last is kept. `.refreshed`, or why no place had a good one;
    /// the list kept before stays then.
    pub fn refreshList(self: *const Store, arena: Allocator, options: FetchOptions) Allocator.Error!Outcome {
        const dir = self.dir orelse return .no_store;
        if (self.public_key.len == 0) return .list_refused;
        const now = options.now_seconds orelse std.Io.Timestamp.now(self.io, .real).toSeconds();
        var newest: ?Served = null;
        var refused: ?Outcome = null;
        for (options.list_urls) |url| {
            if (options.stopped()) return .cancelled;
            const served = switch (try self.listFrom(arena, options, url, now)) {
                .good => |good| good,
                .bad => |why| {
                    refused = worseOf(refused, why);
                    continue;
                },
            };
            if (newest == null or served.list.expires > newest.?.list.expires) newest = served;
            if (options.version.len > 0 and served.list.release(options.version) != null) break;
        }
        if (options.stopped()) return .cancelled;
        const found = newest orelse return refused orelse .list_unreachable;
        // An older list served again would hide a release already known.
        if (try self.keptList(arena)) |before| if (before.expires > found.list.expires) return .refreshed;
        makeFolder(self.io, dir, dir) catch return .not_private;
        const path = try std.fs.path.join(arena, &.{ dir, list_mod.file_name });
        writeWhole(arena, self.io, path, found.bytes) catch return .write_failed;
        return .refreshed;
    }

    /// A list one place served, checked, and its bytes as they came.
    const Served = struct { bytes: []const u8, list: list_mod.List };

    /// The list at `url`: signed by the release key and in date, or why it
    /// counts for nothing.
    fn listFrom(self: *const Store, arena: Allocator, options: FetchOptions, url: []const u8, now: i64) Allocator.Error!union(enum) { good: Served, bad: Outcome } {
        var body: std.Io.Writer.Allocating = .init(arena);
        var guard_buffer: [4096]u8 = undefined;
        var guard = update.Guarded.init(&body.writer, list_mod.max_bytes, &guard_buffer);
        serve(options, url, &guard) catch |err| {
            const too_long = guard.written > guard.limit;
            log.warn("{s}: {s}", .{ url, if (too_long) "longer than any list of releases, so it was not read" else @errorName(err) });
            return .{ .bad = if (too_long) .list_refused else .list_unreachable };
        };
        const bytes = body.written();
        const list = list_mod.open(arena, bytes, self.public_key) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("{s}: {s}: nothing in it is believed", .{ url, @errorName(err) });
                return .{ .bad = .list_refused };
            },
        };
        if (now > list.expires) {
            log.warn("{s}: past the date it was signed for", .{url});
            return .{ .bad = .list_expired };
        }
        return .{ .good = .{ .bytes = bytes, .list = list } };
    }

    /// The whole of what `url` serves as the list, in the time a list may take.
    fn serve(options: FetchOptions, url: []const u8, guard: *update.Guarded) (update.FetchError || std.Io.Writer.Error)!void {
        try options.fetcher.fetchWithin(url, &guard.writer, .{ .budget_ms = list_budget_ms, .watch = options.watch });
        try guard.writer.flush();
    }

    /// Of two places that had no good list, the answer a person has to know
    /// first: one that was altered, then one out of date, then no network.
    fn worseOf(before: ?Outcome, now: Outcome) Outcome {
        const had = before orelse return now;
        for ([_]Outcome{ .list_refused, .list_expired }) |worse| if (had == worse or now == worse) return worse;
        return now;
    }

    fn download(self: *const Store, arena: Allocator, options: FetchOptions, entry: runtimes.Entry, target: runtimes.Target, path: []const u8) !Outcome {
        const partial = try partialPath(arena, self.io, path);
        defer Dir.cwd().deleteFile(self.io, partial) catch {};
        var received: u64 = 0;
        const digest = update.downloadCounting(self.allocator, self.io, options.fetcher, .{
            .key = target.key(),
            .url = entry.url,
            .size = entry.size,
            .sha256 = entry.sha256,
        }, partial, &received, options.watch) catch |err| {
            if (options.watch) |watch| if (watch.cancelled()) return .cancelled;
            if (received > entry.size) return .size_mismatch;
            log.warn("{s}: {s}", .{ entry.url, @errorName(err) });
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.WriteFailed, error.NoSpaceLeft => .write_failed,
                else => .download_failed,
            };
        };
        if (options.watch) |watch| if (watch.cancelled()) return .cancelled;
        const stat = try Dir.cwd().statFile(self.io, partial, .{});
        if (stat.size != entry.size) return .size_mismatch;
        if (!std.mem.eql(u8, &digest, entry.sha256)) return .digest_mismatch;
        if (try runtimes.formatOfFile(self.io, partial) != target.format()) return .not_a_program;
        try Dir.cwd().rename(partial, Dir.cwd(), path, self.io);
        return .fetched;
    }

    /// A copy of the store's list beside an engine only it names.
    fn placeList(self: *const Store, arena: Allocator, from: []const u8, folder: []const u8) !void {
        const source = try std.fs.path.join(arena, &.{ from, list_mod.file_name });
        const bytes = try Dir.cwd().readFileAlloc(self.io, source, arena, list_mod.file_limit);
        try writeWhole(arena, self.io, try std.fs.path.join(arena, &.{ folder, list_mod.file_name }), bytes);
    }
};

/// What a fetch did.
pub const Fetched = struct {
    outcome: Outcome,
    bytes: u64 = 0,
    path: []const u8 = "",
};

pub const Outcome = enum {
    fetched,
    /// It was here already, and is what its release published.
    already,
    /// The list was read (`refreshList` alone answers this).
    refreshed,
    unknown_version,
    no_build,
    no_store,
    not_private,
    list_unreachable,
    list_refused,
    list_expired,
    download_failed,
    write_failed,
    size_mismatch,
    digest_mismatch,
    not_a_program,
    cancelled,

    pub fn ok(self: Outcome) bool {
        return self == .fetched or self == .already or self == .refreshed;
    }

    /// The words a person reads for it.
    pub fn describe(self: Outcome) []const u8 {
        return switch (self) {
            .fetched => "fetched and checked",
            .already => "already on this machine, and checked again",
            .refreshed => "the list of releases is up to date",
            .unknown_version => "no zigame of that version was released",
            .no_build => "that release has no program for this computer",
            .no_store => "this computer names no folder of your own to keep an engine in",
            .not_private => "the folder engines are kept in is not yours alone, so nothing was written there",
            .list_unreachable => "the list of releases could not be fetched; check the network and try again",
            .list_refused => "the list of releases is not signed by zigame's release key, so nothing in it was used",
            .list_expired => "the list of releases is out of date, so nothing was fetched by it",
            .download_failed => "the download failed; check the network and try again",
            .write_failed => "the download could not be written; check the free space",
            .size_mismatch => "what arrived is not the size the release published, so it was thrown away",
            .digest_mismatch => "what arrived is not what the release published, so it was thrown away",
            .not_a_program => "what arrived is not a program for this computer, so it was thrown away",
            .cancelled => "stopped; nothing was kept",
        };
    }
};

// ─── Folders and files ───────────────────────────────────────────────────────

/// The `engine` in `dir`'s `project.json`, or null when there is none to
/// read. Nothing else in the file matters here: a file that cannot be read as
/// a project is explained by the zigame that opens it.
pub fn engineNamed(arena: Allocator, io: std.Io, dir: []const u8) Allocator.Error!?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ dir, manifest_mod.file_name });
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(manifest_mod.max_bytes)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const Named = struct { engine: []const u8 = "" };
    const named = std.json.parseFromSliceLeaky(Named, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    return if (named.engine.len == 0) null else named.engine;
}

/// `<project>/.zigame/engine`.
pub fn projectStore(arena: Allocator, project_root: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(arena, &.{ project_root, project_dir });
}

pub fn programName(target: runtimes.Target) []const u8 {
    return switch (target.os()) {
        .windows => runtimes.cached_stem ++ ".exe",
        .linux, .macos => runtimes.cached_stem,
    };
}

/// `<store>/<version>-<first 16 hex of the digest>/zigame[.exe]`.
pub fn programPath(arena: Allocator, store: []const u8, version: []const u8, entry: runtimes.Entry, target: runtimes.Target) Allocator.Error![]const u8 {
    const folder = try std.fmt.allocPrint(arena, "{s}-{s}", .{ version, entry.sha256[0..runtimes.cache_id_len] });
    return std.fs.path.join(arena, &.{ store, folder, programName(target) });
}

/// The version in an engine folder's name, or null for any other folder.
fn versionOfFolder(name: []const u8) ?[]const u8 {
    const split = std.mem.lastIndexOfScalar(u8, name, '-') orelse return null;
    if (name.len - split - 1 != runtimes.cache_id_len) return null;
    const version = name[0..split];
    return if (engine_release.validVersion(version)) version else null;
}

const Checked = enum { good, damaged, absent };

/// Whether the file at `path` is what its release published: a real file of
/// its size and digest.
fn check(allocator: Allocator, io: std.Io, path: []const u8, entry: runtimes.Entry) Checked {
    const stat = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .absent,
        else => return .damaged,
    };
    if (stat.kind != .file or stat.size != entry.size) return .damaged;
    const digest = update.hashFile(allocator, io, path) catch return .damaged;
    return if (std.mem.eql(u8, &digest, entry.sha256)) .good else .damaged;
}

/// A store and an engine's folder in it, the person's alone (`0700`).
pub fn makeFolder(io: std.Io, store: []const u8, folder: []const u8) update_engine.PrivateError!void {
    try update_engine.ensurePrivate(io, store);
    if (!std.mem.eql(u8, store, folder)) try update_engine.ensurePrivate(io, folder);
}

fn partialPath(arena: Allocator, io: std.Io, path: []const u8) Allocator.Error![]const u8 {
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    return std.fmt.allocPrint(arena, "{s}.partial-{x}", .{ path, nonce });
}

/// Write `bytes` so that a reader sees the old file or the new one. A file that
/// is there keeps its permissions: a script stays a program. One that another
/// program has open is asked for again (`held_file.zig`).
pub fn writeWhole(arena: Allocator, io: std.Io, path: []const u8, bytes: []const u8) !void {
    const partial = try partialPath(arena, io, path);
    errdefer Dir.cwd().deleteFile(io, partial) catch {};
    const permissions: std.Io.File.Permissions = if (Dir.cwd().statFile(io, path, .{})) |stat| stat.permissions else |_| .default_file;
    try Dir.cwd().writeFile(io, .{ .sub_path = partial, .data = bytes, .flags = .{ .permissions = permissions } });
    var tries: held_file.Tries = .{};
    while (true) {
        Dir.cwd().rename(partial, Dir.cwd(), path, io) catch |err| if (tries.again(io, err)) continue else return err;
        return;
    }
}

fn indexOf(releases: []const Release, version: []const u8) ?usize {
    for (releases, 0..) |candidate, index| if (std.mem.eql(u8, candidate.version, version)) return index;
    return null;
}

fn olderFirst(_: void, left: Release, right: Release) bool {
    return versionOrder(left.version, right.version) == .lt;
}

fn keptOlderFirst(_: void, left: Kept, right: Kept) bool {
    const order = versionOrder(left.version, right.version);
    return order == .lt or (order == .eq and left.where == .person and right.where == .project);
}

/// What this computer's CPU has, by the names its system gives it, a space
/// between them. Linux lists them all; macOS answers for one name at a time,
/// so there it is those of `asked` that it has. "" on another system.
pub fn cpuOf(arena: Allocator, io: std.Io, asked: []const []const u8) Allocator.Error![]const u8 {
    switch (comptime builtin.os.tag) {
        .linux => {
            const file = Dir.openFileAbsolute(io, "/proc/cpuinfo", .{}) catch return "";
            defer file.close(io);
            // The first CPU's lines come first.
            const head = try arena.alloc(u8, 16 * 1024);
            return cpuFlags(head[0 .. file.readPositionalAll(io, head, 0) catch return ""]);
        },
        .macos => {
            var found: std.ArrayList(u8) = .empty;
            for (asked) |name| {
                const question = try std.fmt.allocPrintSentinel(arena, "hw.optional.arm.{s}", .{name}, 0);
                var answer: c_int = 0;
                var size: usize = @sizeOf(c_int);
                if (std.c.sysctlbyname(question, &answer, &size, null, 0) != 0 or answer == 0) continue;
                if (found.items.len > 0) try found.append(arena, ' ');
                try found.appendSlice(arena, name);
            }
            return found.items;
        },
        else => return "",
    }
}

/// The words of the first `flags` line of /proc/cpuinfo; "" without one.
pub fn cpuFlags(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..colon], " \t"), "flags")) return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return "";
}

/// Whether every word of `needs` is one of `flags`.
pub fn hasAll(flags: []const u8, needs: []const []const u8) bool {
    for (needs) |need| {
        var words = std.mem.tokenizeScalar(u8, flags, ' ');
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, need)) break;
        } else return false;
    }
    return true;
}

/// Semantic order; text that is no version sorts first.
pub fn versionOrder(left: []const u8, right: []const u8) std.math.Order {
    const left_version = std.SemanticVersion.parse(left) catch return .lt;
    const right_version = std.SemanticVersion.parse(right) catch return .gt;
    return left_version.order(right_version);
}

test {
    _ = @import("engine_store_tests.zig");
    _ = @import("engine_store_list.zig");
    _ = @import("engine_store_pins.zig");
    _ = @import("engine_store_start.zig");
    _ = @import("engine_store_keep.zig");
}
