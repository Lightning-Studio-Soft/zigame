//! **A time line in words** (docs/STORY.md → "Reading one"): what
//! `zigame timeline <project> show` prints and `get_timeline` answers.
//!
//! ```
//! shots[0] { "at": 0, "name": "wide", "position": [4, 5, 11], "look_at": "Gate" }
//! fades[0] { "at": 0, "from": 1, "to": 0 }
//! shots[1] { "at": 3, "frame": ["Guard", "Hero"], "side": 70 }
//! ```
//!
//! The rows of every list in the order of time, so it is read from the top as it is
//! played, each after the name a change calls it by (`timeline_edit.zig`). Or one
//! moment: what is on then, whose words are up, what every key holds.
const std = @import("std");
const file_mod = @import("timeline_file.zig");
const plan_mod = @import("timeline_plan.zig");
const timeline_eval = @import("timeline_eval.zig");
const timeline_edit = @import("timeline_edit.zig");
const timeline_text = @import("timeline_text.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const File = file_mod.File;
const lists = file_mod.lists;

/// Allocating and writing to memory, the two ways this can fail.
pub const Error = error{OutOfMemory} || Writer.Error;

/// A few words about a whole file: `12 s, bars 2.39: 4 shots, 1 line, 3 fades`.
/// `length` is its plan's, in seconds.
pub fn summary(writer: *Writer, file: *const File, length: f64) Writer.Error!void {
    try number(writer, length);
    try writer.writeAll(" s");
    if (file.fps) |fps| try writer.print(", times in frames at {d} a second", .{fps});
    if (file.bars) |bars| try writer.print(", bars {d}", .{bars});
    var count: usize = 0;
    inline for (lists) |list| {
        const rows_there = @field(file, list).len;
        if (rows_there > 0) {
            try writer.print("{s}{d} {s}", .{ if (count == 0) ": " else ", ", rows_there, if (rows_there == 1) singular(list) else list });
            count += 1;
        }
    }
    if (count == 0) try writer.writeAll(", with nothing in it");
}

/// What one row of `list` is called.
fn singular(comptime list: []const u8) []const u8 {
    if (std.mem.eql(u8, list, "music")) return "music";
    if (std.mem.eql(u8, list, "timelines")) return "time line";
    return list[0 .. list.len - 1];
}

/// Which rows to write.
pub const Part = struct {
    /// Of this list alone.
    list: ?[]const u8 = null,
    /// From this one on, in the order of time.
    from: usize = 0,
    /// Stop once this many bytes are written; null writes all.
    budget: ?usize = null,
};

/// How many rows there are in the part of the file asked about, and how many of
/// them, from the first on, are written or before the ones that are.
pub const Written = struct { all: usize, done: usize };

const Row = struct { list: []const u8, index: usize, value: Value };

/// The rows of `file`, as it is written, in the order of time.
pub fn rows(arena: Allocator, writer: *Writer, file: *const ObjectMap, part: Part) Error!Written {
    var found: std.ArrayList(Row) = .empty;
    inline for (lists) |list| {
        if (part.list == null or std.mem.eql(u8, part.list.?, list)) if (file.get(list)) |value| if (value == .array) {
            for (value.array.items, 0..) |row, index| try found.append(arena, .{ .list = list, .index = index, .value = row });
        };
    }
    std.sort.block(Row, found.items, {}, struct {
        fn earlier(_: void, first: Row, second: Row) bool {
            return timeline_edit.timeOf(first.value) < timeline_edit.timeOf(second.value);
        }
    }.earlier);
    var spent: usize = 0;
    var done = @min(part.from, found.items.len);
    for (found.items[done..]) |row| {
        if (part.budget) |budget| if (spent >= budget) break;
        var line: Writer.Allocating = .init(arena);
        try line.writer.print("{s}[{d}] ", .{ row.list, row.index });
        try timeline_text.writeInline(&line.writer, row.value);
        try line.writer.writeAll("\n");
        try writer.writeAll(line.written());
        spent += line.written().len;
        done += 1;
    }
    return .{ .all = found.items.len, .done = done };
}

/// What is on at `seconds`. `written` is the file as it is in the project, `file`
/// the same read, and `plan` laid out.
pub fn moment(arena: Allocator, writer: *Writer, written: *const ObjectMap, file: *const File, plan: *const plan_mod.Plan, seconds: f64) Error!void {
    const time = timeline_eval.snap(seconds, plan.length);
    var teller: Moment = .{ .arena = arena, .writer = writer, .written = written, .file = file, .plan = plan, .time = time };
    try writer.writeAll("At ");
    try number(writer, time);
    try writer.writeAll(" s of ");
    try number(writer, plan.length);
    try writer.writeAll(":\n");
    try teller.shot();
    try teller.keys();
    try teller.others();
    if (teller.count == 0) try writer.writeAll("  nothing is on\n");
}

/// A time as somebody writes it.
fn number(writer: *Writer, value: f64) Writer.Error!void {
    try timeline_text.writeInline(writer, timeline_text.numberValue(value));
}

const Moment = struct {
    arena: Allocator,
    writer: *Writer,
    written: *const ObjectMap,
    file: *const File,
    plan: *const plan_mod.Plan,
    time: f64,
    count: usize = 0,

    /// The places in the file of the rows of a list, in the order of time: what the
    /// reader of the file sorted them by (`timeline_file.zig`).
    fn order(self: *Moment, comptime list: []const u8) Error![]const usize {
        const value = self.written.get(list) orelse return &.{};
        const items = if (value == .array) value.array.items else return &.{};
        const places = try self.arena.alloc(usize, items.len);
        for (places, 0..) |*place, index| place.* = index;
        std.sort.block(usize, places, items, struct {
            fn earlier(all: []const Value, first: usize, second: usize) bool {
                return timeline_edit.timeOf(all[first]) < timeline_edit.timeOf(all[second]);
            }
        }.earlier);
        return places;
    }

    fn begin(self: *Moment, list: []const u8, index: usize) Writer.Error!void {
        self.count += 1;
        try self.writer.print("  {s}[{d}]", .{ list, index });
    }

    fn shot(self: *Moment) Error!void {
        const places = try self.order("shots");
        if (places.len != self.file.shots.len) return;
        var on: ?usize = null;
        for (self.file.shots, 0..) |row, index| if (row.at <= self.time) {
            on = index;
        };
        const index = on orelse return;
        const row = &self.file.shots[index];
        try self.begin("shots", places[index]);
        if (row.name.len > 0) try self.writer.print(" \"{s}\"", .{row.name});
        try self.writer.writeAll(" is the picture");
        const gone = self.time - row.at;
        if (gone < row.blend and index > 0) {
            try self.writer.print(", gliding over from shots[{d}]", .{places[index - 1]});
        }
        try self.writer.writeAll(", from ");
        try number(self.writer, row.at);
        try self.writer.writeAll(" to ");
        try number(self.writer, if (index + 1 < self.file.shots.len) self.file.shots[index + 1].at else self.plan.length);
        try self.writer.writeAll(" s\n");
    }

    /// Every field a key holds, from the time lines inside this one too.
    fn keys(self: *Moment) Error!void {
        for (self.plan.tracks) |*track| {
            // Which component it is of, and so what a rotation's numbers are, is the
            // scene's to say: they are given as the keys give them.
            const value = timeline_eval.valueAt(track, self.time, false) orelse continue;
            self.count += 1;
            try self.writer.print("  {s} {s}.{s} = ", .{ track.entity, track.component, track.field });
            const key: file_mod.Key = .{ .value = value };
            const row = try timeline_text.valueOf(self.arena, file_mod.Key, &key);
            try timeline_text.writeInline(self.writer, row.object.get("value") orelse .{ .integer = 0 });
            try self.writer.writeAll("\n");
        }
    }

    fn others(self: *Moment) Error!void {
        inline for (lists) |list| {
            if (comptime std.mem.eql(u8, list, "shots") or std.mem.eql(u8, list, "keys")) continue;
            const places = try self.order(list);
            const all = @field(self.file, list);
            if (places.len == all.len) for (all, places) |*row, place| {
                const until = self.end(row) orelse continue;
                if (row.at > self.time or until <= self.time) continue;
                try self.begin(list, place);
                try self.writer.writeAll(" ");
                try timeline_text.writeInline(self.writer, try timeline_text.valueOf(self.arena, @TypeOf(row.*), row));
                try self.writer.writeAll("\n");
            };
        }
        const cover = timeline_eval.coverAt(self.plan, self.time);
        if (cover.amount > 0) {
            self.count += 1;
            try self.writer.print("  the picture is {d:.0} % covered\n", .{cover.amount * 100});
        }
    }

    /// When a row is over, or null for one that is a moment: a sound is told for a
    /// second, for how long it is only its file knows.
    fn end(self: *Moment, row: anytype) ?f64 {
        const RowType = std.meta.Child(@TypeOf(row));
        if (RowType == file_mod.Event) return null;
        if (RowType == file_mod.Line) return row.at + (row.@"for" orelse file_mod.readingTime(row.text));
        if (RowType == file_mod.Sound) return row.at + 1;
        if (!@hasField(RowType, "for")) return self.plan.length;
        if (@FieldType(RowType, "for") == f64) return row.at + row.@"for";
        return if (row.@"for") |long| row.at + long else self.plan.length;
    }
};

test {
    _ = @import("timeline_tell_tests.zig");
}
