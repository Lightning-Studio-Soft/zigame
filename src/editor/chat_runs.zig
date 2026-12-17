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
//! The entries stay as they are (the saved chat, the turn's facts, a result
//! finding its call by id): the fold is how they are drawn.
const std = @import("std");
const conversation = @import("conversation.zig");

/// One run: entries `first ..< first + count`.
pub const Run = struct {
    first: usize,
    count: usize,
};

/// What a folded card says of its run.
pub const Tally = struct {
    status: conversation.ToolStatus,
    failed: usize,
    /// Distinct `entity` arguments the run's calls named (0: none named one).
    entities: usize,
};

pub const Runs = struct {
    /// For each entry, the first entry of its run (itself when it starts one,
    /// or is no tool call).
    heads: std.ArrayListUnmanaged(u32) = .empty,
    /// The runs a person opened, by their first entry.
    open: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Distinct entities per run, counted once per call as the run grows.
    entities: std.AutoHashMapUnmanaged(u32, Entities) = .empty,
    /// The entry count of the last `sync`: fewer means the chat was cleared.
    last_count: usize = 0,

    const Entities = struct {
        /// Calls of the run already read.
        counted: u32 = 0,
        seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
    };

    pub fn deinit(self: *Runs, allocator: std.mem.Allocator) void {
        self.heads.deinit(allocator);
        self.open.deinit(allocator);
        self.forgetEntities(allocator);
        self.entities.deinit(allocator);
    }

    fn forgetEntities(self: *Runs, allocator: std.mem.Allocator) void {
        var values = self.entities.valueIterator();
        while (values.next()) |value| value.seen.deinit(allocator);
        self.entities.clearRetainingCapacity();
    }

    /// Find the runs of `entries`; `folds(entry)` says whether a tool call
    /// may join a run (a lane's group card stands alone).
    pub fn sync(self: *Runs, allocator: std.mem.Allocator, entries: []const conversation.Entry, folds: anytype) !void {
        if (entries.len < self.last_count) {
            // Cleared or cut back: the runs begin again.
            self.open.clearRetainingCapacity();
            self.forgetEntities(allocator);
        }
        self.last_count = entries.len;
        try self.heads.resize(allocator, entries.len);
        for (entries, 0..) |*entry, index| {
            self.heads.items[index] = @intCast(index);
            if (index == 0) continue;
            const tool = switch (entry.*) {
                .tool => |*tool| tool,
                else => continue,
            };
            const before = switch (entries[index - 1]) {
                .tool => |*before| before,
                else => continue,
            };
            if (!sameTool(tool, before) or !folds.folds(index) or !folds.folds(index - 1)) continue;
            self.heads.items[index] = self.heads.items[index - 1];
        }
    }

    /// Whether entry `index` is a call folded into an earlier one's closed card.
    pub fn hidden(self: *const Runs, index: usize) bool {
        if (index >= self.heads.items.len) return false;
        const head = self.heads.items[index];
        return head != index and !self.open.contains(head);
    }

    /// The run entry `index` starts, when it starts one of two calls or more.
    pub fn runAt(self: *const Runs, index: usize) ?Run {
        const heads = self.heads.items;
        if (index >= heads.len or heads[index] != index) return null;
        var end = index + 1;
        while (end < heads.len and heads[end] == index) end += 1;
        if (end - index < 2) return null;
        return .{ .first = index, .count = end - index };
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
        for (entries[run.first..][0..run.count]) |entry| switch (entry.tool.status) {
            .failed => failed += 1,
            .denied => denied = true,
            .ok, .running => {},
        };
        const newest = entries[run.first + run.count - 1].tool.status;
        const status: conversation.ToolStatus = if (newest == .running) .running else if (failed > 0) .failed else if (denied) .denied else .ok;
        return .{ .status = status, .failed = failed, .entities = self.countEntities(allocator, entries, run) };
    }

    fn countEntities(self: *Runs, allocator: std.mem.Allocator, entries: []const conversation.Entry, run: Run) usize {
        const slot = self.entities.getOrPut(allocator, @intCast(run.first)) catch return 0;
        if (!slot.found_existing) slot.value_ptr.* = .{};
        const counted = slot.value_ptr;
        while (counted.counted < run.count) : (counted.counted += 1) {
            const entry = entries[run.first + counted.counted];
            if (entityKey(entry.tool.details)) |key| counted.seen.put(allocator, key, {}) catch {};
        }
        return counted.seen.count();
    }
};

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
