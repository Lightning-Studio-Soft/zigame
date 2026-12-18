//! **Two lanes, end to end** (L1's proof): real `zigame
//! worker` processes started from the zigame executable this build made, a
//! main session whose MCP door routes `lane` to them, and the checks the
//! design promises — a call naming a lane changes only that lane's copy; a
//! worker killed under it leaves the other lane and the main copy answering,
//! and the next call starts it again; nothing under `.claude/worktrees/` is
//! part of the main project's assets or its check; and the picture ring is
//! read here, from another process than the one that writes it.
//!
//! Every worker's home, settings and trust files point into the test's
//! temporary folder (AGENTS.md rule 5).
const std = @import("std");
const builtin = @import("builtin");
const lane_paths = @import("lane_paths");
/// The zigame this build made; a build without one (no GPU deps) skips these tests.
const zigame_exe: ?[]const u8 = if (@hasDecl(lane_paths, "zigame_exe")) lane_paths.zigame_exe else null;
const tools = @import("../mcp/tools.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const git_mod = @import("../history/git.zig");
const workers_mod = @import("workers.zig");
const picture_ring = @import("picture_ring.zig");
const waitServing = @import("person_door_e2e_tests.zig").waitServing;
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    base: []u8,
    root: []u8,
    environ: std.process.Environ.Map,
    session: *ops_mod.Session,
    workers: *workers_mod.Workers,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *Fixture) !void {
        if (zigame_exe == null) return error.SkipZigTest;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        self.base = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(self.base);
        self.root = try std.fs.path.join(allocator, &.{ self.base, "proj" });
        errdefer allocator.free(self.root);
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "proj", .{ .git = true });
        project.deinit();
        var runner: git_mod.Runner = .{ .io = io, .root = self.root };
        if (!(runner.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) return error.SkipZigTest;

        // Nothing of the worker's reaches this machine's own files.
        self.environ = try std.testing.environ.createMap(allocator);
        errdefer self.environ.deinit();
        try self.tmp.dir.createDirPath(io, "home");
        const home = try std.fs.path.join(allocator, &.{ self.base, "home" });
        defer allocator.free(home);
        for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA" }) |name| try self.environ.put(name, home);
        for ([_][2][]const u8{
            .{ "ZIGAME_TRUSTED_PROJECTS", "trusted.json" },
            .{ "ZIGAME_PERMISSIONS", "permissions.json" },
            .{ "ZIGAME_EDITOR_SETTINGS", "settings.json" },
            .{ "ZIGAME_RECENT_PROJECTS", "recent.json" },
        }) |pair| {
            const path = try std.fs.path.join(allocator, &.{ home, pair[1] });
            defer allocator.free(path);
            try self.environ.put(pair[0], path);
        }
        try self.environ.put("ZIGAME_AUDIO", "none");

        self.session = try ops_mod.Session.open(allocator, io, self.root);
        errdefer self.session.deinit();
        const verbose = if (std.testing.environ.getAlloc(allocator, "ZIGAME_LANES_VERBOSE")) |flag| blk: {
            allocator.free(flag);
            break :blk true;
        } else |_| false;
        // A call that starts a lane's worker again waits for it however long
        // that takes (the copy's load and the renderer's on a busy machine).
        self.workers = try workers_mod.Workers.create(allocator, io, .{ .exe_path = zigame_exe.?, .environ = &self.environ, .quiet = !verbose, .start_timeout_ms = std.math.maxInt(u32) });
        self.session.lanes.workers = self.workers.laneWorkers();
        self.arena_state = .init(allocator);
    }

    fn deinit(self: *Fixture) void {
        self.workers.destroy();
        self.arena_state.deinit();
        self.session.deinit();
        self.environ.deinit();
        allocator.free(self.root);
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    fn call(self: *Fixture, name: []const u8, arguments_json: []const u8) ![]const u8 {
        const arena = self.arena_state.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        tools.call(.{
            .arena = arena,
            .io = io,
            .ops = self.session.ops(),
            .project_dir = self.root,
            .lanes = self.workers.router(),
        }, name, arguments.object, &out, &problem) catch |err| {
            std.debug.print("{s}: {s} ({s})\n", .{ name, @errorName(err), problem });
            return err;
        };
        const reply = (try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{})).object;
        var text: std.Io.Writer.Allocating = .init(arena);
        for (reply.get("content").?.array.items) |block| {
            if (block.object.get("text")) |value| {
                try text.writer.writeAll(value.string);
                try text.writer.writeByte('\n');
            }
        }
        return text.written();
    }

    fn exists(self: *Fixture, relative: []const u8) bool {
        const path = std.fs.path.join(allocator, &.{ self.root, relative }) catch return false;
        defer allocator.free(path);
        std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
        return true;
    }

    fn pidOf(self: *Fixture, lane: []const u8) !i64 {
        const status = try self.workers.status(self.arena_state.allocator(), lane);
        return status.pid;
    }
};

fn makeLane(fixture: *Fixture, name: []const u8) !void {
    const answer = try fixture.session.ops().laneNew(allocator, .{ .name = name });
    defer answer.deinit();
    try testing.expectEqualStrings("", answer.refused);
    try waitServing(fixture.workers, fixture.arena_state.allocator(), name);
}

/// Whether `lane`'s worker draws: one with no GPU refuses a render at once
/// ("no renderer in this session") and publishes no picture, so a test has
/// nothing to wait for.
fn workerDraws(fixture: *Fixture, lane: []const u8) !bool {
    const arguments = try std.fmt.allocPrint(fixture.arena_state.allocator(), "{{\"lane\":\"{s}\",\"render_width\":64,\"render_height\":36}}", .{lane});
    const answer = try fixture.call("probe_pixels", arguments);
    return std.mem.indexOf(u8, answer, "no renderer") == null;
}

test "two lanes: a call naming one changes only its copy; a killed worker leaves the other lane and the main copy answering, and comes back on the next call" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // signals: the Linux and macOS tiers
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try makeLane(&fixture, "a");
    try makeLane(&fixture, "b");
    const listed = try fixture.call("lane_ls", "{}");
    try expect(std.mem.indexOf(u8, listed, "a: .claude/worktrees/a on lane/a, worker running") != null);
    try expect(std.mem.indexOf(u8, listed, "b: .claude/worktrees/b on lane/b, worker running") != null);

    // Isolation: a scene made in lane a is a's file alone.
    _ = try fixture.call("create_scene", "{\"path\":\"scenes/only_a.json\",\"lane\":\"a\"}");
    _ = try fixture.call("spawn", "{\"name\":\"OnlyInA\",\"lane\":\"a\"}");
    try expect(fixture.exists(".claude/worktrees/a/scenes/only_a.json"));
    try expect(!fixture.exists(".claude/worktrees/b/scenes/only_a.json"));
    try expect(!fixture.exists("scenes/only_a.json"));
    try expect(std.mem.indexOf(u8, try fixture.call("list_entities", "{\"lane\":\"a\"}"), "OnlyInA") != null);
    try expect(std.mem.indexOf(u8, try fixture.call("list_entities", "{\"lane\":\"b\"}"), "OnlyInA") == null);
    try expect(std.mem.indexOf(u8, try fixture.call("list_entities", "{}"), "OnlyInA") == null);

    // Never part of the game: the main copy's assets and check do not see the lanes.
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    for (try fixture.session.ops().listAssets(arena_state.allocator())) |asset| try expect(std.mem.indexOf(u8, asset.path, ".claude") == null);
    const checked = try fixture.session.ops().check(arena_state.allocator());
    for (checked.diagnostics) |diagnostic| if (diagnostic.path) |path| try expect(std.mem.indexOf(u8, path, ".claude") == null);

    // Crash containment: lane a's worker killed under it. SIGKILL, not
    // SIGABRT: on macOS an aborted process raises the system's "quit
    // unexpectedly" dialog on the person's screen (a person saw one,
    // 2026-12-11), and a killed one raises nothing. Any end the editor did
    // not ask for is a crash to it, so the test proves the same thing.
    const a_pid = try fixture.pidOf("a");
    try std.posix.kill(@intCast(a_pid), .KILL);
    var patience: Patience = .start(io, "the killed worker's end to be seen");
    while ((try fixture.workers.status(fixture.arena_state.allocator(), "a")).state != .crashed) {
        _ = patience.due();
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    const after_kill = try fixture.call("lane_ls", "{}");
    try expect(std.mem.indexOf(u8, after_kill, "a: .claude/worktrees/a on lane/a, worker crashed") != null);
    try expect(std.mem.indexOf(u8, try fixture.call("list_entities", "{\"lane\":\"b\"}"), "OnlyInA") == null);
    try expect(std.mem.indexOf(u8, try fixture.call("list_entities", "{}"), "OnlyInA") == null);

    // The next call naming a starts it again, from the lane's files.
    const again = try fixture.call("list_scenes", "{\"lane\":\"a\"}");
    try expect(std.mem.startsWith(u8, again, "zigame: lane 'a''s worker had crashed"));
    try expect(std.mem.indexOf(u8, again, "only_a.json") != null);
    try expect(try fixture.pidOf("a") != a_pid);
}

test "a lane's picture is read from its ring by another process than the worker that writes it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try makeLane(&fixture, "view");
    // No GPU on this machine: the worker says so, and publishes nothing.
    if (!try workerDraws(&fixture, "view")) return error.SkipZigTest;
    const pid: i64 = if (builtin.os.tag == .linux) std.os.linux.getpid() else 1;
    const ring_path = try picture_ring.defaultPath(allocator, io, fixture.base, "view", pid);
    defer allocator.free(ring_path);
    defer std.Io.Dir.deleteFileAbsolute(io, ring_path) catch {};

    // A grid view's size for eight lanes at the person's screen.
    const width = 790;
    const height = 604;
    const line = try std.fmt.allocPrint(allocator, "picture {s} {d} {d} 33\n", .{ ring_path, width, height });
    defer allocator.free(line);
    try expect(fixture.workers.control("view", line));

    var pixels: std.ArrayList(u8) = .empty;
    defer pixels.deinit(allocator);
    var seen: u64 = 0;
    var frames: u32 = 0;
    var render_us: u64 = 0;
    var publish_us: u64 = 0;
    var patience: Patience = .start(io, "the lane's pictures");
    while (frames < 8) {
        const frame = picture_ring.readLatest(io, allocator, ring_path, seen, &pixels) catch null orelse {
            if (patience.due()) std.debug.print("  {d} of 8 pictures so far\n", .{frames});
            try io.sleep(.fromMilliseconds(10), .awake);
            continue;
        };
        try testing.expectEqual(@as(u32, width), frame.width);
        try testing.expectEqual(@as(usize, width * height * 4), pixels.items.len);
        seen = frame.sequence;
        frames += 1;
        render_us += frame.render_us;
        publish_us += frame.publish_us;
    }
    // The measured numbers, printed only when asked for.
    if (std.testing.environ.getAlloc(allocator, "ZIGAME_LANES_MEASURE")) |flag| {
        allocator.free(flag);
        const status = try fixture.workers.status(fixture.arena_state.allocator(), "view");
        std.debug.print("lane picture {d}x{d}: render and read-back {d} us, copy into the ring {d} us a frame (mean of {d}); worker RSS {d} MB, GPU memory {d} MB\n", .{
            width, height, render_us / frames, publish_us / frames, frames, status.rss_bytes / (1024 * 1024), gpuMemoryKib(status.pid) / 1024,
        });
    } else |_| {}
    // The lane is stopped and nobody touches it: its worker stops drawing the
    // same picture thirty times a second (`picture_pace.zig`). Judged over the
    // time that really passed, so a sleep a busy machine stretches asks for
    // nothing more.
    const still_from = seen;
    const still_started = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try io.sleep(.fromMilliseconds(1_200), .awake);
    if (try picture_ring.readLatest(io, allocator, ring_path, seen, &pixels)) |frame| seen = frame.sequence;
    const still_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() - still_started;
    // Every 33 ms before, which is 27 and more in 1.2 s; now at most 9 in
    // each 1.2 s.
    const drawn = seen - still_from;
    if (drawn * 1_200 > 9 * @as(u64, @intCast(@max(still_ms, 1_200)))) {
        std.debug.print("a still lane's worker drew {d} pictures in {d} ms\n", .{ drawn, still_ms });
        return error.DrawsAStillPicture;
    }
    try expect(fixture.workers.control("view", "picture off\n"));
}

/// The newest frame of a lane's picture once two whole frames in a row are the
/// same: what the worker draws when nothing in it moves. Its worker draws
/// (`workerDraws`), so the frames come however late.
fn settledPicture(ring_path: []const u8, seen: *u64, into: *std.ArrayList(u8)) !void {
    var newest: std.ArrayList(u8) = .empty;
    defer newest.deinit(allocator);
    var same: u32 = 0;
    var patience: Patience = .start(io, "the lane's picture to settle");
    while (same < 2) {
        const frame = picture_ring.readLatest(io, allocator, ring_path, seen.*, &newest) catch null orelse {
            _ = patience.due();
            try io.sleep(.fromMilliseconds(10), .awake);
            continue;
        };
        seen.* = frame.sequence;
        same = if (std.mem.eql(u8, newest.items, into.items)) same + 1 else 0;
        into.clearRetainingCapacity();
        try into.appendSlice(allocator, newest.items);
    }
}

test "a stopped lane's picture shows a bound label's value, not its braces, as the main view does" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try makeLane(&fixture, "words");
    // No GPU on this machine: the worker says so, and publishes nothing.
    if (!try workerDraws(&fixture, "words")) return error.SkipZigTest;
    const spawned = try fixture.call("spawn", "{\"lane\":\"words\",\"name\":\"Score\",\"components\":{\"Variables\":{\"vars\":[{\"name\":\"coins\",\"number\":7}]},\"Label\":{\"text\":\"Coins: {coins}\",\"size\":120}}}");
    const id_start = std.mem.indexOfAny(u8, spawned, "0123456789") orelse return error.NoEntityId;
    var id_end = id_start;
    while (id_end < spawned.len and std.ascii.isDigit(spawned[id_end])) id_end += 1;
    const id = spawned[id_start..id_end];
    const pid: i64 = if (builtin.os.tag == .linux) std.os.linux.getpid() else 1;
    const ring_path = try picture_ring.defaultPath(allocator, io, fixture.base, "words", pid);
    defer allocator.free(ring_path);
    defer std.Io.Dir.deleteFileAbsolute(io, ring_path) catch {};
    const line = try std.fmt.allocPrint(allocator, "picture {s} 640 360 33\n", .{ring_path});
    defer allocator.free(line);
    try expect(fixture.workers.control("words", line));

    var seen: u64 = 0;
    var bound: std.ArrayList(u8) = .empty;
    defer bound.deinit(allocator);
    try settledPicture(ring_path, &seen, &bound);
    // The same line written out by hand, then one that differs, so the check can fail.
    for ([_]struct { text: []const u8, same: bool }{ .{ .text = "Coins: 7", .same = true }, .{ .text = "Coins: 8", .same = false } }) |row| {
        const arguments = try std.fmt.allocPrint(allocator, "{{\"lane\":\"words\",\"entity\":{s},\"component\":\"Label\",\"fields\":{{\"text\":\"{s}\"}}}}", .{ id, row.text });
        defer allocator.free(arguments);
        _ = try fixture.call("set_component", arguments);
        var written: std.ArrayList(u8) = .empty;
        defer written.deinit(allocator);
        try settledPicture(ring_path, &seen, &written);
        testing.expectEqual(row.same, std.mem.eql(u8, bound.items, written.items)) catch |err| {
            std.debug.print("the bound label's picture against \"{s}\"\n", .{row.text});
            return err;
        };
    }
    try expect(fixture.workers.control("words", "picture off\n"));
}

/// A process's GPU memory as the Linux DRM driver counts it (`drm-total-*` or
/// `drm-memory-*` in `/proc/<pid>/fdinfo`, each client once), in KiB; 0 elsewhere.
fn gpuMemoryKib(pid: i64) u64 {
    if (builtin.os.tag != .linux) return 0;
    var path_buffer: [64]u8 = undefined;
    const folder_path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/fdinfo", .{pid}) catch return 0;
    var folder = std.Io.Dir.openDirAbsolute(io, folder_path, .{ .iterate = true }) catch return 0;
    defer folder.close(io);
    var seen: [16]u64 = undefined;
    var seen_count: usize = 0;
    var total: u64 = 0;
    var entries = folder.iterate();
    while (entries.next(io) catch null) |entry| {
        var buffer: [4096]u8 = undefined;
        const text = folder.readFile(io, entry.name, &buffer) catch continue;
        var client: ?u64 = null;
        var sum_total: u64 = 0;
        var sum_memory: u64 = 0;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const key = line[0..colon];
            var words = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
            const value = std.fmt.parseInt(u64, words.next() orelse continue, 10) catch continue;
            if (std.mem.eql(u8, key, "drm-client-id")) client = value;
            if (std.mem.startsWith(u8, key, "drm-total-")) sum_total += value;
            if (std.mem.startsWith(u8, key, "drm-memory-")) sum_memory += value;
        }
        const id = client orelse continue;
        if (std.mem.indexOfScalar(u64, seen[0..seen_count], id) != null or seen_count == seen.len) continue;
        seen[seen_count] = id;
        seen_count += 1;
        total += if (sum_total > 0) sum_total else sum_memory;
    }
    return total;
}
