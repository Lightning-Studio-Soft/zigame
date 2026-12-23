//! **Which line a script's time goes to** (docs/SCRIPTING.md → "What a script
//! costs"): the time from one line to the next, added up by file and line,
//! over a few frames someone asked for (`ScriptRuntime.lookForLines`). A line
//! that calls the engine is billed for the call; one that calls another Lua
//! function is billed for its own part, and the function's lines for theirs.
//!
//! Lua tells of every line, call and return through its debug hook while a
//! finder is at work, which slows a script several times over: a frame with
//! such a call in it is no measure of the game, and is left out wherever
//! frames are timed (`ScriptRuntime.was_watched`). A runtime without a finder
//! sets the count hook alone, as ever. The script sees none of it.
const std = @import("std");
const bench = @import("../harness/bench.zig");
const costs = @import("costs.zig");

/// Lines told apart, and the files they are in: powers of two. Past three
/// quarters full there is no room for a new one (`no_room`).
const max_rows = 4096;
const max_sources = 1024;
/// Calls one inside the other that the finder can come back from.
const max_depth = 200;
const max_path_bytes = 128;
/// The longest text of which Lua keeps one copy (`LUAI_MAXSHORTLEN`).
const shared_name_bytes = 40;

const At = struct {
    source: u16,
    line: u32,
};

/// Where the time of a line goes that there is no room for: it is the
/// script's, and which line's it is nobody knows. Lua counts lines from 1.
const no_room: At = .{ .source = 0, .line = 0 };

const Row = struct {
    /// 0: a free row. Else the script's place (`costs.zig`) plus one.
    script: u32 = 0,
    at: At = undefined,
    ns: u64 = 0,
};

const Source = struct {
    /// Lua's own string: the same chunk always names itself with this one.
    /// 0: a free place.
    key: usize = 0,
    bytes: [max_path_bytes]u8 = undefined,
    len: u8 = 0,
};

pub const Found = struct {
    /// Project-relative: the script itself, or a module it requires.
    path: []const u8,
    line: u32,
    /// How much of the script's time was in the line, 0..1.
    share: f64,
};

pub const LineFinder = struct {
    clock: bench.Clock,
    rows: [max_rows]Row = @splat(.{}),
    used: u32 = 0,
    sources: [max_sources]Source = @splat(.{}),
    source_count: u32 = 0,
    /// The scripts it looks at, by their place in the costs. Null: all.
    wanted: ?std.StaticBitSet(costs.max_files) = null,
    /// The scripts whose lines are known, by their place: what they do in a
    /// usual frame was watched.
    known: std.StaticBitSet(costs.max_files) = .empty,
    /// The lines the calls going on were made from.
    stack: [max_depth]?At = undefined,
    depth: u32 = 0,
    /// The script whose call runs, and the line it is at since `since`.
    script: u32 = 0,
    at: ?At = null,
    since: i96 = 0,

    /// A call into the script at `script` begins.
    pub fn start(self: *LineFinder, script: u32) void {
        self.script = script;
        self.depth = 0;
        self.at = null;
        self.since = self.clock.now();
    }

    /// The call is over.
    pub fn stop(self: *LineFinder) void {
        self.bill();
        self.at = null;
    }

    /// Lua is about to run `line` of the chunk called `name` ("@scripts/a.lua").
    pub fn line(self: *LineFinder, name: [:0]const u8, number: u32) void {
        self.bill();
        // "@" is Lua's mark for a chunk read from a file. The engine's own Lua
        // (`limits.zig` wraps `string.rep`) has none: its caller's line goes on.
        if (std.mem.startsWith(u8, name, "@")) {
            self.at = if (self.sourceOf(name)) |source| .{ .source = source, .line = number } else no_room;
        }
        self.since = self.clock.now();
    }

    pub fn call(self: *LineFinder) void {
        self.bill();
        if (self.depth < max_depth) self.stack[self.depth] = self.at;
        self.depth += 1;
        // Until the function has a line of its own, the caller's is billed.
        self.since = self.clock.now();
    }

    pub fn ret(self: *LineFinder) void {
        self.bill();
        if (self.depth > 0) {
            self.depth -= 1;
            if (self.depth < max_depth) self.at = self.stack[self.depth];
        }
        self.since = self.clock.now();
    }

    /// The line the script at `script` spent the most time on. Null: it ran
    /// none, or it was longer in lines there was no room for.
    pub fn top(self: *const LineFinder, script: u32) ?Found {
        var total: u64 = 0;
        var unknown: u64 = 0;
        var best: ?*const Row = null;
        for (&self.rows) |*row| {
            if (row.script != script + 1) continue;
            total += row.ns;
            if (row.at.line == no_room.line) unknown = row.ns else if (best == null or row.ns > best.?.ns) best = row;
        }
        const found = best orelse return null;
        if (total == 0 or unknown > found.ns) return null;
        const source = &self.sources[found.at.source];
        return .{
            .path = source.bytes[0..source.len],
            .line = found.at.line,
            .share = @as(f64, @floatFromInt(found.ns)) / @as(f64, @floatFromInt(total)),
        };
    }

    /// The time since the last event is the line's it was at.
    fn bill(self: *LineFinder) void {
        const at = self.at orelse return;
        const elapsed = self.clock.now() - self.since;
        if (elapsed <= 0) return;
        const row = self.rowOf(at) orelse self.rowOf(no_room) orelse return;
        row.ns += @intCast(@min(elapsed, std.math.maxInt(u64)));
    }

    fn rowOf(self: *LineFinder, at: At) ?*Row {
        const key = (@as(u64, self.script) << 48) ^ (@as(u64, at.source) << 32) ^ at.line;
        // The last quarter is for the lines without a room of their own.
        const room: u32 = if (at.line == no_room.line) max_rows - 1 else max_rows / 4 * 3;
        var index: usize = @truncate(std.hash.int(key));
        while (true) : (index += 1) {
            const row = &self.rows[index % max_rows];
            if (row.script == self.script + 1 and row.at.source == at.source and row.at.line == at.line) return row;
            if (row.script != 0) continue;
            if (self.used >= room) return null;
            self.used += 1;
            row.* = .{ .script = self.script + 1, .at = at };
            return row;
        }
    }

    fn sourceOf(self: *LineFinder, name: [:0]const u8) ?u16 {
        // Lua keeps one copy of a short name and one more of a long name each
        // time an entity loads the script: that one is known by what it says.
        const key: usize = if (name.len <= shared_name_bytes) @intFromPtr(name.ptr) else @as(usize, @truncate(std.hash.Wyhash.hash(0, name))) | 1;
        var index: usize = @truncate(std.hash.int(@as(u64, key)));
        while (true) : (index += 1) {
            const place = index % max_sources;
            const source = &self.sources[place];
            if (source.key == key) return @intCast(place);
            if (source.key != 0) continue;
            if (self.source_count >= max_sources / 4 * 3) return null;
            const path = name[1..];
            source.key = key;
            source.len = @intCast(@min(path.len, max_path_bytes));
            @memcpy(source.bytes[0..source.len], path[0..source.len]);
            self.source_count += 1;
            return @intCast(place);
        }
    }
};
