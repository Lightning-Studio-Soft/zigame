//! **A run of calls to one tool is one card.** An agent that loops over a
//! scene's entities calls `set_component` four hundred times in a row; four
//! hundred cards bury the turn, and each one that arrives moves the chat.
//! So consecutive calls to the same tool fold into the first one's row:
//! "set_component ×452 · 140 entities", its dot the run's (working while the
//! newest call runs, else the worst of the run), and the rest of the run has
//! no row at all while the card is closed (`hidden`). Opened, every call is a
//! row of its own again, and the transcript's own window
//! (`transcript_window.zig`) draws only the rows in sight, so a run of five
//! hundred costs one card closed, and what is on screen open.
//!
//! **Playing the game and looking at it is one run too**, whatever the calls
//! (`play_tools`): play, step, screenshot, step, screenshot, get_perf is one
//! thing the agent does, "playtest ×6", not six cards.
//!
//! **Pictures stand side by side** (`stripAt`). The pictures a turn's calls
//! brought are one strip in the first one's row, as long as nothing with a row
//! of its own stands between two of them: the calls folded into the card above
//! do not. So fifteen steps and screenshots are one card and one strip. With
//! the run opened, each picture is under its own call again.
//!
//! The entries stay as they are (the saved chat, the turn's facts, a result
//! finding its call by id): the fold is how they are drawn.
const std = @import("std");
const conversation = @import("conversation.zig");

/// One run of calls, or one strip of pictures: `count` entries, from `first` to
/// `last`. Entries of the other kind may lie between them (`Runs.next`).
pub const Run = struct {
    first: usize,
    count: usize,
    last: usize,
};

/// The engine's tools that play the game or look at it and change nothing in
/// the project.
const play_tools = [_][]const u8{
    "play",
    "play_from_here",
    "play_look",
    "pause",
    "stop",
    "step",
    "inject_input",
    "set_time_controls",
    "screenshot",
    "get_perf",
    "get_state",
    "events",
    "probe_pixels",
};

/// What a run of several of `play_tools` is called.
pub const play_name = "playtest";

/// What a folded card says of its run.
pub const Tally = struct {
    status: conversation.ToolStatus,
    failed: usize,
    /// Distinct `entity` arguments the run's calls named (0: none named one).
    entities: usize,
    /// The run is of several tools (`play_tools`).
    mixed: bool = false,
};

pub const Runs = struct {
    /// How each entry is drawn.
    rows: std.ArrayListUnmanaged(Row) = .empty,
    /// The runs a person opened, by their first entry.
    open: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Distinct entities per run, counted once per call as the run grows.
    entities: std.AutoHashMapUnmanaged(u32, Entities) = .empty,
    /// The entry count of the last `sync`: fewer means the chat was cleared.
    last_count: usize = 0,

    const Row = struct {
        /// The first entry of this one's run or strip (itself when it starts
        /// one, or is in none).
        head: u32,
        /// How many entries the run or strip it starts has, and its last.
        count: u32 = 1,
        last: u32,
        picture: bool = false,
        /// `count` when `changed` was last asked.
        noted: u32 = 0,
    };

    const Entities = struct {
        /// The next entry of the run to read.
        next: u32 = 0,
        seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
    };

    pub fn deinit(self: *Runs, allocator: std.mem.Allocator) void {
        self.rows.deinit(allocator);
        self.open.deinit(allocator);
        self.forgetEntities(allocator);
        self.entities.deinit(allocator);
    }

    fn forgetEntities(self: *Runs, allocator: std.mem.Allocator) void {
        var values = self.entities.valueIterator();
        while (values.next()) |value| value.seen.deinit(allocator);
        self.entities.clearRetainingCapacity();
    }

    /// Find the runs of `entries` and their strips; `folds(entry)` says whether
    /// a tool call may join a run (a lane's group card stands alone).
    pub fn sync(self: *Runs, allocator: std.mem.Allocator, entries: []const conversation.Entry, folds: anytype) !void {
        if (entries.len < self.last_count) {
            // Cleared or cut back: the runs begin again.
            self.open.clearRetainingCapacity();
            self.forgetEntities(allocator);
            self.rows.clearRetainingCapacity();
        }
        self.last_count = entries.len;
        const known = self.rows.items.len;
        try self.rows.resize(allocator, entries.len);
        // The call the next one may join, with nothing but pictures since, and
        // the strip the next picture joins.
        var call: ?usize = null;
        var strip: ?u32 = null;
        for (entries, 0..) |*entry, index| {
            const at: u32 = @intCast(index);
            const row = &self.rows.items[index];
            row.* = .{ .head = at, .last = at, .noted = if (index < known) row.noted else 0 };
            switch (entry.*) {
                .tool => |*tool| {
                    if (call) |before| {
                        if (joins(tool, &entries[before].tool) and folds.folds(index) and folds.folds(before)) row.head = self.rows.items[before].head;
                    }
                    call = index;
                    if (row.head == at or self.open.contains(row.head)) strip = null;
                },
                .screenshot => {
                    row.picture = true;
                    if (strip) |first| row.head = first else strip = at;
                },
                else => {
                    call = null;
                    strip = null;
                },
            }
            if (row.head != at) {
                const head = &self.rows.items[row.head];
                head.count += 1;
                head.last = at;
            }
        }
    }

    /// Whether entry `index` is a call folded into an earlier one's closed
    /// card, or a picture in an earlier one's strip.
    pub fn hidden(self: *const Runs, index: usize) bool {
        if (index >= self.rows.items.len) return false;
        const row = self.rows.items[index];
        return row.head != index and (row.picture or !self.open.contains(row.head));
    }

    /// The run entry `index` starts, when it starts one of two calls or more.
    pub fn runAt(self: *const Runs, index: usize) ?Run {
        return self.startedAt(index, false);
    }

    /// The strip entry `index` starts, when it is a picture with others beside it.
    pub fn stripAt(self: *const Runs, index: usize) ?Run {
        return self.startedAt(index, true);
    }

    fn startedAt(self: *const Runs, index: usize, picture: bool) ?Run {
        if (index >= self.rows.items.len) return null;
        const row = self.rows.items[index];
        if (row.head != index or row.picture != picture or row.count < 2) return null;
        return .{ .first = index, .count = row.count, .last = row.last };
    }

    /// The entry of `run` after `index`; null past its last.
    pub fn next(self: *const Runs, run: Run, index: usize) ?usize {
        var at = index + 1;
        while (at <= run.last) : (at += 1) {
            if (self.rows.items[at].head == run.first) return at;
        }
        return null;
    }

    /// How many pictures the strip entry `index` starts had when this was last
    /// asked, when it has another number now; null when it has not, or it
    /// starts none.
    pub fn changed(self: *Runs, index: usize) ?usize {
        if (index >= self.rows.items.len) return null;
        const row = &self.rows.items[index];
        if (!row.picture or row.head != index or row.count == row.noted) return null;
        defer row.noted = row.count;
        return row.noted;
    }

    /// Whether the run that starts at `first` is open.
    pub fn isOpen(self: *const Runs, first: usize) bool {
        return self.open.contains(@intCast(first));
    }

    pub fn toggle(self: *Runs, allocator: std.mem.Allocator, first: usize) !void {
        const key: u32 = @intCast(first);
        if (self.open.remove(key)) return;
        try self.open.put(allocator, key, {});
    }

    /// The run's dot, failures and entities. The entities are read once per
    /// call (a growing run reads only its new calls).
    pub fn tally(self: *Runs, allocator: std.mem.Allocator, entries: []const conversation.Entry, run: Run) Tally {
        var failed: usize = 0;
        var denied = false;
        var mixed = false;
        const first = &entries[run.first].tool;
        var member: ?usize = run.first;
        while (member) |index| : (member = self.next(run, index)) {
            const tool = &entries[index].tool;
            switch (tool.status) {
                .failed => failed += 1,
                .denied => denied = true,
                .ok, .running => {},
            }
            if (!sameTool(tool, first)) mixed = true;
        }
        const newest = entries[run.last].tool.status;
        const status: conversation.ToolStatus = if (newest == .running) .running else if (failed > 0) .failed else if (denied) .denied else .ok;
        return .{ .status = status, .failed = failed, .entities = if (mixed) 0 else self.countEntities(allocator, entries, run), .mixed = mixed };
    }

    fn countEntities(self: *Runs, allocator: std.mem.Allocator, entries: []const conversation.Entry, run: Run) usize {
        const slot = self.entities.getOrPut(allocator, @intCast(run.first)) catch return 0;
        if (!slot.found_existing) slot.value_ptr.* = .{ .next = @intCast(run.first) };
        const counted = slot.value_ptr;
        while (counted.next <= run.last) : (counted.next += 1) {
            if (self.rows.items[counted.next].head != run.first) continue;
            if (entityKey(entries[counted.next].tool.details)) |key| counted.seen.put(allocator, key, {}) catch {};
        }
        return counted.seen.count();
    }

    /// What a run of several tools is made of, the most called first:
    /// "step ×7, screenshot ×7, get_perf", in `buffer`.
    pub fn parts(self: *const Runs, entries: []const conversation.Entry, run: Run, buffer: []u8) []const u8 {
        const Part = struct { name: []const u8, count: usize };
        var found: [play_tools.len]Part = undefined;
        var count: usize = 0;
        var member: ?usize = run.first;
        while (member) |index| : (member = self.next(run, index)) {
            const name = entries[index].tool.name;
            for (found[0..count]) |*part| {
                if (!std.mem.eql(u8, part.name, name)) continue;
                part.count += 1;
                break;
            } else if (count < found.len) {
                found[count] = .{ .name = name, .count = 1 };
                count += 1;
            }
        }
        // In the order they came where the counts are the same.
        std.mem.sort(Part, found[0..count], {}, struct {
            fn before(_: void, left: Part, right: Part) bool {
                return left.count > right.count;
            }
        }.before);
        var writer: std.Io.Writer = .fixed(buffer);
        for (found[0..count], 0..) |part, index| {
            if (index > 0) writer.writeAll(", ") catch break;
            writer.writeAll(part.name) catch break;
            if (part.count > 1) writer.print(" \u{d7}{d}", .{part.count}) catch break;
        }
        return writer.buffered();
    }
};

/// Whether `tool` goes on with the run `before` is in.
fn joins(tool: *const conversation.Tool, before: *const conversation.Tool) bool {
    return sameTool(tool, before) or (plays(tool) and plays(before));
}

fn plays(tool: *const conversation.Tool) bool {
    for (play_tools) |name| {
        if (std.mem.eql(u8, tool.name, name)) return true;
    }
    return false;
}

/// Two calls to the same tool: the provider's name when both have one.
fn sameTool(tool: *const conversation.Tool, before: *const conversation.Tool) bool {
    if (tool.raw_name.len > 0 or before.raw_name.len > 0) return std.mem.eql(u8, tool.raw_name, before.raw_name);
    return std.mem.eql(u8, tool.name, before.name);
}

/// A key for the `entity` argument of a call's arguments (`details`, its
/// input as JSON), or null when it names none.
pub fn entityKey(details: []const u8) ?u64 {
    // Only the top level's `"entity":`; an argument cut short still names it.
    const marker = "\"entity\"";
    const at = std.mem.indexOf(u8, details, marker) orelse return null;
    var cursor = at + marker.len;
    while (cursor < details.len and (details[cursor] == ' ' or details[cursor] == ':' or details[cursor] == '\n' or details[cursor] == '\t')) cursor += 1;
    if (cursor >= details.len) return null;
    var end = cursor;
    if (details[cursor] == '"') {
        end += 1;
        while (end < details.len and details[end] != '"') : (end += 1) {
            if (details[end] == '\\') end += 1;
        }
        if (end >= details.len) return null;
        end += 1;
    } else {
        while (end < details.len and details[end] != ',' and details[end] != '}' and details[end] != '\n' and details[end] != ' ') end += 1;
    }
    if (end == cursor) return null;
    return std.hash.Wyhash.hash(0x5e7, details[cursor..end]);
}

/// The folded card's name: "set_component ×452".
pub fn title(name: []const u8, count: usize, buffer: []u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s} \u{d7}{d}", .{ name, count }) catch name;
}

/// The folded card's summary: "140 entities · 3 failed", or the newest
/// call's own summary when the calls name no entity.
pub fn summary(tally: Tally, newest: []const u8, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    if (tally.entities > 0) {
        writer.print("{d} {s}", .{ tally.entities, if (tally.entities == 1) "entity" else "entities" }) catch {};
    } else {
        writer.writeAll(newest) catch {};
    }
    if (tally.failed > 0) writer.print("{s}{d} failed", .{ if (writer.end > 0) " \u{b7} " else "", tally.failed }) catch {};
    return writer.buffered();
}
