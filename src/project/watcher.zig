//! Polling file watcher for a project (docs/ARCHITECTURE.md "Threading"): a
//! background thread rescans the watched subtrees (`scenes/`, `prefabs/`,
//! `assets/`, `scripts/`, `src/`, `ui/`, … by default) and the project's own
//! files at the root (`project.json`, `strings.json`) every `interval_ms` (50 ms, or ten times
//! what a scan costs, whichever is longer), comparing each file's mtime and
//! size with the last scan, and queues `Change`s the owner thread collects with
//! `drain` once per frame. A scan that sees something change brings the next
//! one forward to `settle_ms` (20 ms): the save is reported once it held still
//! that long, so it reaches the host within `interval_ms + settle_ms`. No OS watch API is used, so it behaves the same on
//! every platform and on network or virtual file systems.
//!
//! Rules (each one is a unit test in `watcher_tests.zig`):
//!
//! - **Baseline:** `init` scans synchronously before the thread starts, so files
//!   that already exist are never reported as created.
//! - **Debounce:** editors write in bursts (truncate, write, flush; or write a
//!   temp file and rename it over). A file is reported only once the same
//!   `(mtime, size)` has been seen in two consecutive scans (the second one
//!   `settle_ms` after the first), i.e. it was stable for that long. Every
//!   scan that sees a different signature restarts the wait, so a save in
//!   progress is not loaded half-written.
//! - **Deletions** are confirmed the same way: a file absent in two consecutive
//!   scans is `deleted`; one that vanishes and comes back within an interval
//!   (rename-over saves) is a single `modified`.
//! - **Self-write suppression:** `expectWrite(path)` records that the engine is
//!   about to write `path`; the next change reported for it is swallowed. An
//!   entry that is not consumed within `suppress_scans` scans is dropped, so a
//!   write that never happened cannot hide a later edit by the user.
//!   `confirmWrite(path)`, called once the write is done, upgrades the entry
//!   with the file's signature: only a report carrying exactly that signature
//!   is swallowed, however many scans later it arrives (a `git revert` under
//!   load took longer than the budget and the scene reloaded twice), and any
//!   other signature is a real edit that is reported. A second `expectWrite`
//!   before the scan reported a confirmed write keeps that signature beside
//!   its arm: the first write's late report matches its signature and leaves
//!   the arm to the second (`merge_lane` saves the scene, then git writes
//!   the merge; on Windows the save's report used the merge's arm, the merge
//!   came back as an edit and the reload lost what the person changed).
//!   A write confirmed while a scan is under way is later than all that scan
//!   can report, which it saw in the scan before too: that report is dropped,
//!   and the next one is judged by the write's signature (an agent dug fifteen
//!   times, each dig saved the scene, and a save the scan still held came back
//!   as an edit: the scene was loaded again and Play stopped).
//! - **Files the engine applies itself:** `settleFiles(paths)`, called once a
//!   batch is written, takes each as known as it is now and drops what is
//!   queued or armed for it, so a merge of seventy files is loaded once, by
//!   the merge (`ops/merge_lane_ops.zig`), and not again a scan later.
//! - **Paths** are project-relative with forward slashes (`scenes/main.json`),
//!   whatever the OS; `samePath` compares two such paths.
//! - **Git refs** (`Options.git`): the project's `HEAD`, every loose ref under
//!   `refs/` and `packed-refs` are folded into one fingerprint per scan, and a
//!   fingerprint that moved and then held still for one interval is reported
//!   as ONE change whose path is `git_change_path`. That is how a checkpoint,
//!   a version or a fork made by ANOTHER process — the CLI, a terminal agent,
//!   plain git — reaches the checkpoint strip (docs/HISTORY.md → "What the
//!   editor polls"). `settleGit` is the engine's own write: it takes the refs
//!   as they are now as known, so a change the session already announced is
//!   not announced twice.
//!
//! Threading: the scanner state is touched only under `scan_mutex` (the thread,
//! or `scanOnce` from any thread); the queue and the suppression set under
//! `mutex`. `drain` and `expectWrite` are safe from any thread; `deinit` joins.
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const languages = @import("../ui/languages.zig");
const log = @import("../util/log.zig").scoped(.watcher);
const folder_walk = @import("../util/folder_walk.zig");

/// What happened to a file between two scans.
pub const Kind = enum { created, modified, deleted };

/// One reported change. `path` is project-relative with forward slashes and is
/// owned by the allocator `drain` was given (`freeChanges` releases a batch).
pub const Change = struct {
    path: []u8,
    kind: Kind,
};

/// A callback the watcher thread invokes after a scan queued at least one
/// change (the Session wakes its mailbox so a headless `pumpBlocking` host
/// applies the change without waiting for a request).
pub const Wake = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque) void,

    pub fn invoke(self: Wake) void {
        self.call(self.ctx);
    }
};

pub const Options = struct {
    /// Milliseconds between scans while nothing is changing — never less
    /// than ten times the last scan's own cost (`waitNs`), so walking a big
    /// project stays under a tenth of a core.
    interval_ms: u32 = 50,
    /// **The debounce window.** After a scan that saw a file change (or
    /// vanish), the next scan comes this soon rather than a whole interval
    /// later, and the file must look the same in it to be reported. So a
    /// save reaches the host at most `interval_ms + settle_ms` after it lands
    /// (docs/TESTING.md → "Targets": hot reload under 100 ms).
    settle_ms: u32 = 20,
    /// Subdirectories of the root to scan (recursively). Must outlive the watcher.
    /// `src/` is the project's native code: a change there
    /// only marks the loaded build stale, it never builds. `art/` holds the
    /// Blender sources: a saved `.blend` is exported to its `assets/`
    /// twin (`ops/art_ops.zig`). `ui/` holds the game's screens (docs/UI.md):
    /// a shown screen rebuilds from its file (`ops/hot_reload_ops.zig`), and so
    /// do the lists that show a table of `data/`. `timelines/`, `talks/` and `quests/`
    /// hold its stories (docs/STORY.md), `effects/` its effect files (docs/EFFECTS.md).
    subdirs: []const []const u8 = &.{ "scenes", "prefabs", "assets", "scripts", "src", "packages", "tools", "art", "ui", "cues", "data", "timelines", "talks", "quests", "effects" },
    /// Files directly under the root to watch too, by name — a project's own
    /// settings (`project_root_files`): `project.json` (the theme, the input
    /// map, every setting) and `strings.json`. Reported as their bare name.
    /// Must outlive the watcher.
    root_files: []const []const u8 = &project_root_files,
    /// Invoked from the watcher thread after a scan that queued changes.
    wake: ?Wake = null,
    /// Scans an `expectWrite` entry survives unconsumed before it is dropped:
    /// two seconds of 50 ms scans, the window eight 250 ms scans gave before
    /// the interval came down.
    suppress_scans: u32 = 40,
    /// Also watch the project's git refs (`HEAD`, `refs/`, `packed-refs` in
    /// its git directory, a linked worktree's `gitdir:` followed) and report a
    /// change to them as one `Change` at `git_change_path`. Off by default: a
    /// plain folder watcher has no business reading `.git`.
    git: bool = false,
};

/// The path a change to the project's git refs is reported under
/// (`Options.git`). Not a file anyone edits: it names "the history moved".
pub const git_change_path = ".git";

/// **The project's own files at its root** that hot reload follows
/// (`Options.root_files`): the manifest, the strings table and the words of
/// the sounds; the strings tables of the game's other languages go with them,
/// whichever there are (`strings.de.json`, `isLanguage`). The agent files,
/// `.mcp.json` and the rest of the root are not watched.
pub const project_root_files = [_][]const u8{ "project.json", "strings.json", "subtitles.json" };

fn isLanguage(name: []const u8) bool {
    return languages.tagOfFile(name) != null;
}

pub const InitError = Allocator.Error || std.Thread.SpawnError;

/// **Whether this build can watch at all.** The watcher is a thread with
/// 64-bit counters; the browser build (docs/WEB.md) is single-threaded
/// `wasm32-wasi`, which has neither — and nothing edits a web game's files
/// under a running tab. There `Session.open` starts no watcher, exactly as it
/// does when `init` fails, and hot reload is simply off.
pub const available = !builtin.single_threaded;

/// **How long after a scan the next one is due**: `interval_ms`, or
/// `settle_ms` when the scan left a change waiting to hold still — and never
/// less than a multiple of what the scan itself cost (ten times between
/// scans, twice for a settle), so the watcher's thread stays under a tenth of
/// a core however big the project is.
pub fn waitNs(options: Options, last_scan_ns: u64, pending: bool) u64 {
    const floor_ms: u64 = if (pending) options.settle_ms else options.interval_ms;
    const multiple: u64 = if (pending) 2 else 10;
    return @max(floor_ms * std.time.ns_per_ms, last_scan_ns *| multiple);
}

/// The `(mtime, size)` pair that stands for a file's contents between scans.
const Signature = struct {
    mtime_ns: i96,
    size: u64,

    fn eql(left: Signature, right: Signature) bool {
        return left.mtime_ns == right.mtime_ns and left.size == right.size;
    }
};

/// The host's own writes of one path: an announced write swallows the next
/// report (the arm), a confirmed one exactly the report of what it wrote.
/// Both at once when a second write is announced before the scan reported
/// the first (`merge_lane` saves the scene, then git writes the merge): the
/// first's report then matches its signature and leaves the arm to the second.
const Suppression = struct {
    /// Scans the arm has left before it is dropped unused; 0: not armed.
    arm_scans: u32 = 0,
    /// What the last confirmed write left on disk, still unreported.
    signature: ?Signature = null,
    /// Scans `signature` has left before it is dropped unreported.
    signature_scans: u32 = 0,
    /// Which of the watcher's confirmed writes `signature` is (`Watcher.writes`).
    number: u64 = 0,

    fn empty(self: Suppression) bool {
        return self.arm_scans == 0 and self.signature == null;
    }

    /// Whether `report` is the host's own write, or older than it: `before` is
    /// how many writes were confirmed when the scan began. Any other report
    /// moves the file past the confirmed state; only one that is not that
    /// state uses the arm.
    fn swallow(self: *Suppression, report: ?Signature, before: u64) bool {
        const confirmed = if (self.signature) |expected| report != null and expected.eql(report.?) else false;
        if (self.signature != null and !confirmed and self.number > before) return true;
        self.signature = null;
        self.signature_scans = 0;
        if (confirmed) return true;
        if (self.arm_scans == 0) return false;
        self.arm_scans = 0;
        return true;
    }

    /// One scan older: an arm or a signature whose time is up is dropped.
    fn age(self: *Suppression) void {
        if (self.arm_scans > 0) self.arm_scans -= 1;
        if (self.signature != null) {
            if (self.signature_scans > 0) self.signature_scans -= 1;
            if (self.signature_scans == 0) self.signature = null;
        }
    }
};

/// The scanner's knowledge of one file.
const Tracked = struct {
    /// The signature the consumer has been told about (null: never reported,
    /// so the first stable signature is a `created`).
    committed: ?Signature,
    /// A signature seen in the last scan that differs from `committed` and has
    /// not been stable for a full interval yet.
    pending: ?Signature,
    /// Consecutive scans the file was not found in.
    absent_scans: u8,
    /// Marked by the scan in progress; cleared at its end.
    seen: bool,
};

pub const Watcher = struct {
    allocator: Allocator,
    io: std.Io,
    options: Options,
    /// Absolute paths of the watched subdirectories (`root/subdir`); reported
    /// paths are built from the subdir *name*, so the root never leaks into them.
    subdir_paths: [][]u8,
    /// Absolute paths of the watched root files (`root/name`), in
    /// `Options.root_files` order; reported by name.
    root_file_paths: [][]u8,
    /// The project root, for finding its git directory (`Options.git`).
    root: []u8,
    thread: ?std.Thread = null,

    /// Guards `queue`, `suppress` and `stopping`; `wakeup` breaks the thread's sleep.
    mutex: std.Io.Mutex = .init,
    wakeup: std.Io.Condition = .init,
    queue: std.ArrayList(Change) = .empty,
    /// Path → the pending self-write to swallow.
    suppress: std.StringHashMapUnmanaged(Suppression) = .empty,
    /// Writes confirmed so far (`confirmWrite`); guarded by `mutex`.
    writes: u64 = 0,
    stopping: bool = false,

    /// Serialises scans (the thread and `scanOnce`); guards `tracked`.
    scan_mutex: std.Io.Mutex = .init,
    tracked: std.StringHashMapUnmanaged(Tracked) = .empty,
    /// Completed scans, including the baseline.
    scans: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Name of the last scan failure logged, to log each distinct one once.
    last_failure: ?[]const u8 = null,
    /// The refs' fingerprint the consumer has been told about (`Options.git`;
    /// guarded by `scan_mutex`, like `tracked`).
    git_committed: u64 = 0,
    /// A different fingerprint seen by the last scan, not stable for a full
    /// interval yet.
    git_pending: ?u64 = null,
    /// The scan in progress saw a change it has not reported yet (a new or
    /// different signature, a file missing once). Guarded by `scan_mutex`.
    scan_pending: bool = false,
    /// `writes` as the scan in progress began. Guarded by `scan_mutex`.
    scan_writes: u64 = 0,
    /// When the thread's next scan is due: `waitNs` after the last scan
    /// ended, whichever thread ran it. Guarded by `mutex`.
    scan_due: ?std.Io.Clock.Timestamp = null,

    /// Baseline-scan `root_dir`'s watched subdirectories, then start the thread.
    /// Heap-allocated because the thread points back at it; `deinit` releases it.
    pub fn init(allocator: Allocator, io: std.Io, root_dir: []const u8, options: Options) InitError!*Watcher {
        const self = try allocator.create(Watcher);
        errdefer allocator.destroy(self);
        const root = try allocator.dupe(u8, root_dir);
        errdefer allocator.free(root);
        const subdir_paths = try allocator.alloc([]u8, options.subdirs.len);
        var built: usize = 0;
        errdefer {
            for (subdir_paths[0..built]) |path| allocator.free(path);
            allocator.free(subdir_paths);
        }
        for (options.subdirs, 0..) |subdir, index| {
            subdir_paths[index] = try std.fs.path.join(allocator, &.{ root_dir, subdir });
            built += 1;
        }
        const root_file_paths = try allocator.alloc([]u8, options.root_files.len);
        var files_built: usize = 0;
        errdefer {
            for (root_file_paths[0..files_built]) |path| allocator.free(path);
            allocator.free(root_file_paths);
        }
        for (options.root_files, 0..) |name, index| {
            root_file_paths[index] = try std.fs.path.join(allocator, &.{ root_dir, name });
            files_built += 1;
        }
        self.* = .{
            .allocator = allocator,
            .io = io,
            .options = options,
            .subdir_paths = subdir_paths,
            .root_file_paths = root_file_paths,
            .root = root,
        };
        errdefer self.releaseState();
        self.runScan(.baseline);
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
        return self;
    }

    /// Stop the thread (joining it), drop queued changes and free the watcher.
    pub fn deinit(self: *Watcher) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.wakeup.signal(self.io);
        self.mutex.unlock(self.io);
        // (Never started where there are no threads; `join` would not compile there.)
        if (comptime available) {
            if (self.thread) |thread| thread.join();
        }
        self.releaseState();
        const allocator = self.allocator;
        for (self.subdir_paths) |path| allocator.free(path);
        allocator.free(self.subdir_paths);
        for (self.root_file_paths) |path| allocator.free(path);
        allocator.free(self.root_file_paths);
        allocator.free(self.root);
        allocator.destroy(self);
    }

    fn releaseState(self: *Watcher) void {
        for (self.queue.items) |change| self.allocator.free(change.path);
        self.queue.deinit(self.allocator);
        var suppressed = self.suppress.iterator();
        while (suppressed.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.suppress.deinit(self.allocator);
        var tracked = self.tracked.iterator();
        while (tracked.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.tracked.deinit(self.allocator);
    }

    /// Take every change queued since the last call, oldest first, allocated
    /// with `allocator` (release with `freeChanges`). Any thread.
    pub fn drain(self: *Watcher, allocator: Allocator) Allocator.Error![]Change {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const result = try allocator.alloc(Change, self.queue.items.len);
        var copied: usize = 0;
        errdefer {
            for (result[0..copied]) |change| allocator.free(change.path);
            allocator.free(result);
        }
        for (self.queue.items) |change| {
            result[copied] = .{ .path = try allocator.dupe(u8, change.path), .kind = change.kind };
            copied += 1;
        }
        for (self.queue.items) |change| self.allocator.free(change.path);
        self.queue.clearRetainingCapacity();
        return result;
    }

    /// Release a `drain` result.
    pub fn freeChanges(allocator: Allocator, changes: []Change) void {
        for (changes) |change| allocator.free(change.path);
        allocator.free(changes);
    }

    /// The engine is about to write the project-relative `path` (any separator
    /// style): swallow the next change reported for it. A write confirmed
    /// before it and not yet reported is still swallowed by its own
    /// signature, not by this arm. Any thread.
    pub fn expectWrite(self: *Watcher, path: []const u8) Allocator.Error!void {
        const normalized = try normalizeAlloc(self.allocator, path);
        errdefer self.allocator.free(normalized);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = try self.suppress.getOrPut(self.allocator, normalized);
        if (entry.found_existing) {
            self.allocator.free(normalized);
        } else {
            entry.value_ptr.* = .{};
        }
        entry.value_ptr.arm_scans = self.options.suppress_scans;
    }

    /// The engine's write of `path` is complete: remember what the file looks
    /// like now, so exactly that state is swallowed when a scan reports it,
    /// however long that takes, and anything else (a real edit) is reported.
    /// Falls back to the plain `expectWrite` arm when the file cannot be read.
    pub fn confirmWrite(self: *Watcher, path: []const u8) Allocator.Error!void {
        const normalized = try normalizeAlloc(self.allocator, path);
        errdefer self.allocator.free(normalized);
        const signature = self.signatureOf(normalized);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = try self.suppress.getOrPut(self.allocator, normalized);
        if (entry.found_existing) {
            self.allocator.free(normalized);
        } else {
            entry.value_ptr.* = .{};
        }
        // A confirmed write is consumed by the matching report, never by age
        // alone within a generous window (a scan reports it within two intervals).
        const window = self.options.suppress_scans * 4;
        self.writes += 1;
        if (signature) |one| {
            entry.value_ptr.* = .{ .signature = one, .signature_scans = window, .number = self.writes };
        } else {
            entry.value_ptr.arm_scans = window;
        }
    }

    /// Stat the watched file behind a normalized project-relative path; null
    /// when it is not a watched root file or under a watched subdirectory, or
    /// cannot be read right now.
    fn signatureOf(self: *Watcher, normalized: []const u8) ?Signature {
        for (self.options.root_files, self.root_file_paths) |name, absolute| {
            if (!std.mem.eql(u8, normalized, name)) continue;
            const stat = std.Io.Dir.cwd().statFile(self.io, absolute, .{}) catch return null;
            return .{ .mtime_ns = stat.mtime.nanoseconds, .size = stat.size };
        }
        if (isLanguage(normalized)) {
            var root = std.Io.Dir.cwd().openDir(self.io, self.root, .{}) catch return null;
            defer root.close(self.io);
            const stat = root.statFile(self.io, normalized, .{}) catch return null;
            return .{ .mtime_ns = stat.mtime.nanoseconds, .size = stat.size };
        }
        for (self.options.subdirs, self.subdir_paths) |name, absolute_dir| {
            if (normalized.len <= name.len + 1) continue;
            if (!std.mem.startsWith(u8, normalized, name) or normalized[name.len] != '/') continue;
            const rest = normalized[name.len + 1 ..];
            var dir = std.Io.Dir.cwd().openDir(self.io, absolute_dir, .{}) catch return null;
            defer dir.close(self.io);
            const stat = dir.statFile(self.io, rest, .{}) catch return null;
            return .{ .mtime_ns = stat.mtime.nanoseconds, .size = stat.size };
        }
        return null;
    }

    /// Whether a change to the project-relative `path` is one this watcher reports.
    pub fn watches(self: *const Watcher, path: []const u8) bool {
        for (self.options.root_files) |name| {
            if (samePath(path, name)) return true;
        }
        if (isLanguage(path)) return true;
        for (self.options.subdirs) |name| {
            if (path.len > name.len + 1 and std.mem.startsWith(u8, path, name) and (path[name.len] == '/' or path[name.len] == '\\')) return true;
        }
        return false;
    }

    /// Completed scans so far (the baseline counts).
    pub fn scanCount(self: *const Watcher) u64 {
        return self.scans.load(.acquire);
    }

    /// Run one scan now on the calling thread (tests, or a host that wants a
    /// change applied before its next interval). Serialised with the thread's own
    /// scans; queues changes and invokes `wake` like a timed scan.
    pub fn scanOnce(self: *Watcher) void {
        self.runScan(.report);
    }

    /// **The engine moved the refs itself and has already said so** (the
    /// Session bumped the history revision the strip polls): take the refs as
    /// they are now as known, and drop a git report still queued — the
    /// caller's own announcement covers it. Without this every checkpoint the
    /// editor made would re-list the strip twice: once for the op, once for
    /// the scan that saw its commit. Any thread; a no-op without `Options.git`.
    pub fn settleGit(self: *Watcher) void {
        if (!self.options.git) return;
        {
            self.scan_mutex.lockUncancelable(self.io);
            defer self.scan_mutex.unlock(self.io);
            // Out of memory reading the refs: keep the last known state, so the
            // next scan reports a change rather than swallowing one.
            const fingerprint = gitFingerprint(self.allocator, self.io, self.root) catch return;
            self.git_committed = fingerprint;
            self.git_pending = null;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var kept: usize = 0;
        for (self.queue.items) |change| {
            if (std.mem.eql(u8, change.path, git_change_path)) {
                self.allocator.free(change.path);
                continue;
            }
            self.queue.items[kept] = change;
            kept += 1;
        }
        self.queue.shrinkRetainingCapacity(kept);
    }

    /// **The engine wrote these files itself and applies them itself** (a
    /// merge: `ops/merge_lane_ops.zig`): take each as it is on disk now as
    /// known, and drop a report of it still queued or armed, so nothing is
    /// loaded a second time. Call it once every write is done and before the
    /// files are applied: a save that lands on one afterwards is a change
    /// like any other. Paths are project-relative; one that is not watched is
    /// skipped. Any thread.
    pub fn settleFiles(self: *Watcher, paths: []const []const u8) Allocator.Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var settled: std.StringHashMapUnmanaged(void) = .empty;
        try settled.ensureTotalCapacity(arena, std.math.cast(u32, paths.len) orelse return error.OutOfMemory);
        for (paths) |path| settled.putAssumeCapacity(try normalizeAlloc(arena, path), {});
        {
            self.scan_mutex.lockUncancelable(self.io);
            defer self.scan_mutex.unlock(self.io);
            var names = settled.keyIterator();
            while (names.next()) |name| {
                const signature = self.signatureOf(name.*) orelse {
                    if (self.tracked.fetchRemove(name.*)) |gone| self.allocator.free(gone.key);
                    continue;
                };
                const known: Tracked = .{ .committed = signature, .pending = null, .absent_scans = 0, .seen = false };
                if (self.tracked.getPtr(name.*)) |tracked| {
                    tracked.* = known;
                    continue;
                }
                try self.tracked.ensureUnusedCapacity(self.allocator, 1);
                self.tracked.putAssumeCapacity(try self.allocator.dupe(u8, name.*), known);
            }
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var names = settled.keyIterator();
        while (names.next()) |name| {
            if (self.suppress.fetchRemove(name.*)) |armed| self.allocator.free(armed.key);
        }
        var kept: usize = 0;
        for (self.queue.items) |change| {
            if (settled.contains(change.path)) {
                self.allocator.free(change.path);
                continue;
            }
            self.queue.items[kept] = change;
            kept += 1;
        }
        self.queue.shrinkRetainingCapacity(kept);
    }

    /// `baseline` records what exists without reporting it; `report` queues changes.
    const ScanMode = enum { baseline, report };

    fn runScan(self: *Watcher, mode: ScanMode) void {
        self.scan_mutex.lockUncancelable(self.io);
        defer self.scan_mutex.unlock(self.io);
        const started = std.Io.Clock.Timestamp.now(self.io, .awake);
        self.scan_pending = false;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.scan_writes = self.writes;
        }
        self.scan(mode) catch |err| {
            const name = @errorName(err);
            if (self.last_failure == null or !std.mem.eql(u8, self.last_failure.?, name)) {
                log.warn("scan failed: {s} (changes since the last scan may be missed)", .{name});
                self.last_failure = name;
            }
        };
        _ = self.scans.fetchAdd(1, .release);
        const ended = std.Io.Clock.Timestamp.now(self.io, .awake);
        const cost = started.durationTo(ended).raw.nanoseconds;
        const wait = waitNs(self.options, if (cost > 0) @intCast(cost) else 0, self.scan_pending);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.scan_due = ended.addDuration(.{ .raw = .fromNanoseconds(@intCast(wait)), .clock = .awake });
        // A scan on another thread (a host's `scanOnce`) may have moved the
        // deadline closer (a pending change's settle): let the thread look.
        self.wakeup.signal(self.io);
    }

    /// Sleep until the next scan is due (`scan_due`, which every scan moves)
    /// or until stopped, scan, repeat.
    fn threadMain(self: *Watcher) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (!self.stopping) {
                const due = self.scan_due orelse break;
                const left = std.Io.Clock.Timestamp.now(self.io, .awake).durationTo(due).raw.nanoseconds;
                if (left <= 0) break;
                // The deadline, or a signal: stop, or a scan moved the deadline.
                self.wakeup.waitTimeout(self.io, &self.mutex, .{ .deadline = due }) catch {};
            }
            const stop = self.stopping;
            self.mutex.unlock(self.io);
            if (stop) return;
            self.scanOnce();
        }
    }

    // ─── The scan ───────────────────────────────────────────────────────

    /// A change the scan decided to report, before the suppression check.
    const Report = struct { path: []u8, kind: Kind, signature: ?Signature = null };

    fn scan(self: *Watcher, mode: ScanMode) Allocator.Error!void {
        var reports: std.ArrayList(Report) = .empty;
        defer {
            for (reports.items) |report| self.allocator.free(report.path);
            reports.deinit(self.allocator);
        }
        var path_buffer: std.ArrayList(u8) = .empty;
        defer path_buffer.deinit(self.allocator);

        for (self.subdir_paths, self.options.subdirs) |absolute, name| {
            try self.scanSubdir(mode, absolute, name, &path_buffer, &reports);
        }
        for (self.root_file_paths, self.options.root_files) |absolute, name| {
            // Missing (a project with no `strings.json`) is not an error; a
            // tracked one that went missing is settled as a deletion below.
            const stat = std.Io.Dir.cwd().statFile(self.io, absolute, .{}) catch continue;
            if (stat.kind != .file) continue;
            try self.noteFile(mode, name, .{ .mtime_ns = stat.mtime.nanoseconds, .size = stat.size }, &reports);
        }
        try self.scanLanguages(mode, &reports);
        try self.settleAbsent(&reports);
        if (self.options.git) try self.scanGit(mode, &reports);
        try self.publish(&reports);
    }

    /// The files at the root that are a language's by their name.
    fn scanLanguages(self: *Watcher, mode: ScanMode, reports: *std.ArrayList(Report)) Allocator.Error!void {
        var root = std.Io.Dir.cwd().openDir(self.io, self.root, .{ .iterate = true }) catch return;
        defer root.close(self.io);
        var entries = root.iterate();
        while (entries.next(self.io) catch null) |entry| {
            if (entry.kind != .file or !isLanguage(entry.name)) continue;
            const stat = root.statFile(self.io, entry.name, .{}) catch continue;
            try self.noteFile(mode, entry.name, .{ .mtime_ns = stat.mtime.nanoseconds, .size = stat.size }, reports);
        }
    }

    /// Fold the refs into one fingerprint and apply the same debounce a file
    /// gets: a new fingerprint is pending until a second scan sees it again.
    /// A branch switch or a `make main line` moves several refs one after the
    /// other; the debounce reports the burst once, when it is over.
    fn scanGit(self: *Watcher, mode: ScanMode, reports: *std.ArrayList(Report)) Allocator.Error!void {
        const fingerprint = try gitFingerprint(self.allocator, self.io, self.root);
        switch (mode) {
            .baseline => {
                self.git_committed = fingerprint;
                self.git_pending = null;
            },
            .report => {
                if (fingerprint == self.git_committed) {
                    self.git_pending = null;
                } else if (self.git_pending != null and self.git_pending.? == fingerprint) {
                    try reports.append(self.allocator, .{ .path = try self.allocator.dupe(u8, git_change_path), .kind = .modified });
                    self.git_committed = fingerprint;
                    self.git_pending = null;
                } else {
                    self.git_pending = fingerprint;
                    // Unreported, like a file's first sighting: the next scan
                    // comes at the settle interval, not a whole one.
                    self.scan_pending = true;
                }
            },
        }
    }

    fn scanSubdir(self: *Watcher, mode: ScanMode, absolute: []const u8, name: []const u8, path_buffer: *std.ArrayList(u8), reports: *std.ArrayList(Report)) Allocator.Error!void {
        // A project may lack `assets/` or `scripts/`; that is not an error.
        var dir = std.Io.Dir.cwd().openDir(self.io, absolute, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var walker = try dir.walkSelectively(self.allocator);
        defer folder_walk.end(&walker, self.io);
        while (true) {
            const next = walker.next(self.io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // An unreadable directory was popped; keep walking the rest.
                else => continue,
            };
            const entry = next orelse break;
            switch (entry.kind) {
                // A repository inside `assets/` keeps thousands of files in its
                // `.git`, none of them the game's.
                .directory => if (entry.basename[0] != '.') walker.enter(self.io, entry) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                },
                .file => {
                    // The file may vanish between listing and stat: skip it this scan.
                    const stat = entry.dir.statFile(self.io, entry.basename, .{}) catch continue;
                    path_buffer.clearRetainingCapacity();
                    try path_buffer.appendSlice(self.allocator, name);
                    try path_buffer.append(self.allocator, '/');
                    for (entry.path) |byte| try path_buffer.append(self.allocator, if (byte == '\\') '/' else byte);
                    try self.noteFile(mode, path_buffer.items, .{ .mtime_ns = stat.mtime.nanoseconds, .size = stat.size }, reports);
                },
                else => {},
            }
        }
    }

    /// Apply one observed signature to the file's tracked state.
    fn noteFile(self: *Watcher, mode: ScanMode, path: []const u8, signature: Signature, reports: *std.ArrayList(Report)) Allocator.Error!void {
        const slot = try self.tracked.getOrPut(self.allocator, path);
        if (!slot.found_existing) {
            slot.key_ptr.* = self.allocator.dupe(u8, path) catch |err| {
                // The slot still holds the caller's transient key: drop it by value.
                _ = self.tracked.remove(path);
                return err;
            };
            // The baseline is what the consumer already knows; a later sighting is pending.
            slot.value_ptr.* = switch (mode) {
                .baseline => .{ .committed = signature, .pending = null, .absent_scans = 0, .seen = true },
                .report => .{ .committed = null, .pending = signature, .absent_scans = 0, .seen = true },
            };
            if (mode == .report) self.scan_pending = true;
            return;
        }
        const tracked = slot.value_ptr;
        tracked.seen = true;
        tracked.absent_scans = 0;
        if (tracked.committed != null and tracked.committed.?.eql(signature)) {
            // Unchanged, or changed and reverted within one interval.
            tracked.pending = null;
        } else if (tracked.pending != null and tracked.pending.?.eql(signature)) {
            // Stable for one interval: report it.
            try reports.append(self.allocator, .{
                .path = try self.allocator.dupe(u8, path),
                .kind = if (tracked.committed == null) .created else .modified,
                .signature = signature,
            });
            tracked.committed = signature;
            tracked.pending = null;
        } else {
            tracked.pending = signature;
            self.scan_pending = true;
        }
    }

    /// Files the scan did not see: confirm deletions after a second miss.
    fn settleAbsent(self: *Watcher, reports: *std.ArrayList(Report)) Allocator.Error!void {
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.allocator);
        var entries = self.tracked.iterator();
        while (entries.next()) |entry| {
            const tracked = entry.value_ptr;
            if (tracked.seen) {
                tracked.seen = false;
                continue;
            }
            tracked.pending = null;
            tracked.absent_scans +|= 1;
            if (tracked.absent_scans < 2) {
                // Missing once: a deletion to confirm, or a rename-over save
                // coming back. Either way, look again soon.
                self.scan_pending = true;
                continue;
            }
            if (tracked.committed != null) {
                try reports.append(self.allocator, .{ .path = try self.allocator.dupe(u8, entry.key_ptr.*), .kind = .deleted });
            }
            try doomed.append(self.allocator, entry.key_ptr.*);
        }
        for (doomed.items) |key| {
            const removed = self.tracked.fetchRemove(key) orelse continue;
            self.allocator.free(removed.key);
        }
    }

    /// Move the reports into the queue (minus the suppressed ones), age the
    /// suppression entries and wake the host.
    fn publish(self: *Watcher, reports: *std.ArrayList(Report)) Allocator.Error!void {
        var queued: usize = 0;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            try self.queue.ensureUnusedCapacity(self.allocator, reports.items.len);
            for (reports.items) |*report| {
                if (self.suppress.getPtr(report.path)) |entry| {
                    const swallowed = entry.swallow(report.signature, self.scan_writes);
                    if (entry.empty()) {
                        const removed = self.suppress.fetchRemove(report.path).?;
                        self.allocator.free(removed.key);
                    }
                    if (swallowed) continue;
                }
                // Written again before anyone looked: the change already in the queue stands for
                // both, since whoever drains it reads the file as it is then.
                if (report.kind == .modified and self.queuedPresent(report.path)) continue;
                self.queue.appendAssumeCapacity(.{ .path = report.path, .kind = report.kind });
                report.path = &.{};
                queued += 1;
            }
            try self.ageSuppressions();
        }
        if (queued > 0) {
            if (self.options.wake) |wake| wake.invoke();
        }
    }

    /// Whether the last change queued for `path` says the file is there.
    fn queuedPresent(self: *const Watcher, path: []const u8) bool {
        var i = self.queue.items.len;
        while (i > 0) {
            i -= 1;
            const change = self.queue.items[i];
            if (std.mem.eql(u8, change.path, path)) return change.kind != .deleted;
        }
        return false;
    }

    fn ageSuppressions(self: *Watcher) Allocator.Error!void {
        var expired: std.ArrayList([]const u8) = .empty;
        defer expired.deinit(self.allocator);
        var entries = self.suppress.iterator();
        while (entries.next()) |entry| {
            entry.value_ptr.age();
            if (entry.value_ptr.empty()) try expired.append(self.allocator, entry.key_ptr.*);
        }
        for (expired.items) |key| {
            const removed = self.suppress.fetchRemove(key) orelse continue;
            self.allocator.free(removed.key);
        }
    }
};

// ─── Git refs ───────────────────────────────────────────────────────────

/// Where a project's refs live: `HEAD` in `head_dir`, `refs/` and
/// `packed-refs` in `common_dir`. The same folder for an ordinary repository;
/// for a linked worktree (`.git` is a FILE saying `gitdir: …`) HEAD is in the
/// worktree's own folder and the refs in the repository it names in its
/// `commondir` file. Both paths are owned by the allocator given to `find`.
pub const GitDirs = struct {
    head_dir: []u8,
    common_dir: []u8,

    /// Resolve `<root>/.git` by reading files only — no `git` process, since
    /// this runs every scan. Null when the root holds no git directory (or a
    /// `.git` file that does not say where one is).
    pub fn find(allocator: Allocator, io: std.Io, root: []const u8) Allocator.Error!?GitDirs {
        const dot_git = try std.fs.path.join(allocator, &.{ root, ".git" });
        defer allocator.free(dot_git);
        const stat = std.Io.Dir.cwd().statFile(io, dot_git, .{}) catch return null;
        if (stat.kind == .directory) {
            const head_dir = try allocator.dupe(u8, dot_git);
            errdefer allocator.free(head_dir);
            return .{ .head_dir = head_dir, .common_dir = try allocator.dupe(u8, dot_git) };
        }
        var buffer: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
        const text = std.Io.Dir.cwd().readFile(io, dot_git, &buffer) catch return null;
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const marker = "gitdir:";
        if (!std.mem.startsWith(u8, trimmed, marker)) return null;
        const named = std.mem.trim(u8, trimmed[marker.len..], " \t");
        if (named.len == 0) return null;
        const head_dir = if (std.fs.path.isAbsolute(named)) try allocator.dupe(u8, named) else try std.fs.path.join(allocator, &.{ root, named });
        errdefer allocator.free(head_dir);
        const commondir_file = try std.fs.path.join(allocator, &.{ head_dir, "commondir" });
        defer allocator.free(commondir_file);
        var common_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const common_text = std.Io.Dir.cwd().readFile(io, commondir_file, &common_buffer) catch "";
        const common_named = std.mem.trim(u8, common_text, " \t\r\n");
        const common_dir = if (common_named.len == 0)
            try allocator.dupe(u8, head_dir)
        else if (std.fs.path.isAbsolute(common_named))
            try allocator.dupe(u8, common_named)
        else
            try std.fs.path.join(allocator, &.{ head_dir, common_named });
        return .{ .head_dir = head_dir, .common_dir = common_dir };
    }

    /// Release both paths.
    pub fn deinit(self: GitDirs, allocator: Allocator) void {
        allocator.free(self.head_dir);
        allocator.free(self.common_dir);
    }
};

/// Longest loose ref (or `HEAD`) the fingerprint reads. A ref is a sha and a
/// newline, a symbolic one `ref: refs/heads/<name>`; anything longer is not a
/// ref git wrote, and its first bytes still say whether it changed.
const max_ref_bytes: usize = 512;

/// **One number for everything `history` reads from git's refs**: `HEAD` (the
/// branch, or a detached sha), every loose ref under `refs/` by path and
/// content, and `packed-refs` by size and time (git rewrites it whole, through
/// a lock file, so a new one is a new signature). A commit moves a branch ref,
/// a version adds a tag, a fork adds a branch, a switch rewrites `HEAD` — each
/// moves this number. Loose refs are combined order-independently, so the
/// order a directory lists them in cannot move it. 0 when there is no git
/// directory at all. Reads files only; never runs `git`.
pub fn gitFingerprint(allocator: Allocator, io: std.Io, root: []const u8) Allocator.Error!u64 {
    const dirs = (try GitDirs.find(allocator, io, root)) orelse return 0;
    defer dirs.deinit(allocator);
    var hasher = std.hash.Wyhash.init(0x2a);

    var buffer: [max_ref_bytes]u8 = undefined;
    const head_path = try std.fs.path.join(allocator, &.{ dirs.head_dir, "HEAD" });
    defer allocator.free(head_path);
    if (std.Io.Dir.cwd().readFile(io, head_path, &buffer)) |head| {
        hasher.update("HEAD\x00");
        hasher.update(head);
    } else |_| hasher.update("no HEAD\x00");

    const packed_path = try std.fs.path.join(allocator, &.{ dirs.common_dir, "packed-refs" });
    defer allocator.free(packed_path);
    if (std.Io.Dir.cwd().statFile(io, packed_path, .{})) |stat| {
        hasher.update("packed-refs\x00");
        hasher.update(std.mem.asBytes(&stat.size));
        // Widened: an `i96` sits in 16 bytes with 4 of them padding, and
        // hashing padding would make the number differ between two scans of
        // the same file.
        const mtime: i128 = stat.mtime.nanoseconds;
        hasher.update(std.mem.asBytes(&mtime));
    } else |_| {}

    const loose = try looseRefsDigest(allocator, io, dirs.common_dir);
    hasher.update(std.mem.asBytes(&loose.sum));
    hasher.update(std.mem.asBytes(&loose.count));
    return hasher.final() | 1;
}

/// Every file under `<common_dir>/refs`, each hashed with its relative path
/// and contents, summed (so listing order does not matter) and counted.
fn looseRefsDigest(allocator: Allocator, io: std.Io, common_dir: []const u8) Allocator.Error!struct { sum: u64, count: u64 } {
    const refs_path = try std.fs.path.join(allocator, &.{ common_dir, "refs" });
    defer allocator.free(refs_path);
    var sum: u64 = 0;
    var count: u64 = 0;
    var dir = std.Io.Dir.cwd().openDir(io, refs_path, .{ .iterate = true }) catch return .{ .sum = 0, .count = 0 };
    defer dir.close(io);
    var walker = try dir.walkSelectively(allocator);
    defer folder_walk.end(&walker, io);
    var buffer: [max_ref_bytes]u8 = undefined;
    while (true) {
        const next = walker.next(io) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const entry = next orelse break;
        switch (entry.kind) {
            .directory => walker.enter(io, entry) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            },
            .file => {
                // A ref being replaced (`<name>.lock` renamed over it) may be
                // gone between listing and reading: the next scan sees it.
                const contents = entry.dir.readFile(io, entry.basename, &buffer) catch continue;
                var file_hasher = std.hash.Wyhash.init(0x5f);
                for (entry.path) |byte| file_hasher.update(&.{if (byte == '\\') '/' else byte});
                file_hasher.update("\x00");
                file_hasher.update(contents);
                sum +%= file_hasher.final();
                count += 1;
            },
            else => {},
        }
    }
    return .{ .sum = sum, .count = count };
}

// ─── Paths ──────────────────────────────────────────────────────────────

/// `path` with forward slashes and without `.` components, as the scanner
/// reports it. Caller frees.
pub fn normalizeAlloc(allocator: Allocator, path: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (out.items.len > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, part);
    }
    return out.toOwnedSlice(allocator);
}

/// Whether two project-relative paths name the same file, ignoring separator
/// style and `.` components (and ASCII case on Windows, where the file system
/// does).
pub fn samePath(left: []const u8, right: []const u8) bool {
    var left_parts = std.mem.tokenizeAny(u8, left, "/\\");
    var right_parts = std.mem.tokenizeAny(u8, right, "/\\");
    while (true) {
        const left_part = nextComponent(&left_parts);
        const right_part = nextComponent(&right_parts);
        if (left_part == null or right_part == null) return left_part == null and right_part == null;
        const equal = if (builtin.os.tag == .windows)
            std.ascii.eqlIgnoreCase(left_part.?, right_part.?)
        else
            std.mem.eql(u8, left_part.?, right_part.?);
        if (!equal) return false;
    }
}

fn nextComponent(parts: *std.mem.TokenIterator(u8, .any)) ?[]const u8 {
    while (parts.next()) |part| {
        if (!std.mem.eql(u8, part, ".")) return part;
    }
    return null;
}

test {
    _ = @import("watcher_tests.zig");
}
