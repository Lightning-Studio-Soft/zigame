//! **Changing a time line's file** (docs/STORY.md → "Changing one"): a key moved, a
//! row added or taken out, a setting of the whole, on the JSON as it is written.
//!
//! A row is called by its place in its list (`keys[3]`) or, where it has a name, by
//! that (`shots[yard]`); a dot and one of its keys (`keys[3].at`) is one thing on it.
//! `keys.3.at` is the same, for a shell that takes the brackets for its own.
//! In one call every row is called what it was before the call, however many others
//! come and go. Afterwards each list that changed is in the order of time again, and
//! `Changed` says where every row that was touched is now.
//!
//! A row is read the way the engine reads it as soon as it is changed, so a mistake
//! is told in the words the caller used, and nothing is written. A file that does
//! not read can be put right this way: only what comes out has to.
const std = @import("std");
const story_json = @import("story_json.zig");
const file_mod = @import("timeline_file.zig");
const timeline_text = @import("timeline_text.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Diag = story_json.Diag;
const Error = story_json.Error;
const lists = file_mod.lists;

/// What to do with what `Edit.path` names.
pub const Op = enum {
    /// Give it this value; `null` takes it off again.
    set,
    /// Put this row, or each row of this list, in the list.
    add,
    /// Take the row, the list or the setting out.
    remove,
};

pub const Edit = struct {
    op: Op = .set,
    /// `keys[3].at`, `shots[yard]`, `keys` to add to, `length`.
    path: []const u8,
    value: Value = .null,
};

/// A row that is not what it was.
pub const Changed = struct {
    /// Where it is now: `keys[2]`.
    list: []const u8,
    index: usize,
    row: Value,
};

/// What somebody typed, as JSON. A word that is none is text: `close` is "close".
pub fn valueOf(arena: Allocator, typed: []const u8, diag: *Diag) Error!Value {
    const text = std.mem.trim(u8, typed, " \t\r\n");
    if (text.len == 0) {
        diag.set("there is no value", .{});
        return error.InvalidField;
    }
    return story_json.parseText(arena, text, file_mod.max_bytes, diag) catch |err| switch (text[0]) {
        // It was meant to be JSON.
        '{', '[', '"', '-', '0'...'9' => return err,
        else => if (err == error.OutOfMemory) return err else return .{ .string = try arena.dupe(u8, text) },
    };
}

const Row = struct {
    value: Value,
    /// It was in the file before the call.
    was_there: bool = false,
    touched: bool = false,
    gone: bool = false,
};

/// What a call did.
pub const Done = struct {
    /// The rows that are not what they were, as and where they are now.
    changed: []const Changed,
    /// How many were taken out, with none put in their place.
    gone: usize,
};

/// Change `file`, the JSON of a time line, as `edits` say, all or none: after an
/// error it is of no use any more. Everything lives on `arena`.
pub fn apply(arena: Allocator, file: *Value, edits: []const Edit, diag: *Diag) Error!Done {
    diag.length = 0;
    if (file.* != .object) {
        diag.set("a time line is an object with length, shots, keys, sounds and so on", .{});
        return error.InvalidJson;
    }
    var editor: Editor = .{ .arena = arena, .file = &file.object, .diag = diag };
    for (&editor.rows, list_names) |*rows, list| {
        const written = editor.file.get(list) orelse continue;
        if (written != .array) continue;
        for (written.array.items) |row| try rows.append(arena, .{ .value = row, .was_there = true });
    }
    for (edits) |*edit| try editor.applyOne(edit);
    return editor.finish();
}

/// `lists`, for one that is known only when the program runs.
const list_names: [lists.len][]const u8 = blk: {
    var out: [lists.len][]const u8 = undefined;
    for (lists, 0..) |list, index| out[index] = list;
    break :blk out;
};

/// A row in seconds as the file at hand would have it: in frames when it counts
/// those, `fps` a second.
pub fn rowOf(arena: Allocator, comptime RowType: type, row: *const RowType, fps: ?f64) error{OutOfMemory}!Value {
    var value = try timeline_text.valueOf(arena, RowType, row);
    if (fps) |rate| {
        inline for (RowType.times) |time| {
            if (value.object.getPtr(time)) |said| Editor.scale(said, rate);
        }
    }
    return value;
}

/// When a row begins, in the file's own unit.
pub fn timeOf(row: Value) f64 {
    if (row != .object) return 0;
    return story_json.numberOf(row.object.get("at") orelse return 0) orelse 0;
}

const Editor = struct {
    arena: Allocator,
    file: *ObjectMap,
    diag: *Diag,
    rows: [lists.len]std.ArrayList(Row) = @splat(.empty),
    /// Lists that are not what they were.
    changed: [lists.len]bool = @splat(false),

    fn refuse(self: *Editor, comptime format: []const u8, args: anytype) Error {
        self.diag.set(format, args);
        return error.InvalidField;
    }

    fn applyOne(self: *Editor, edit: *const Edit) Error!void {
        const place = try self.placeOf(edit.path);
        const value: Value = if (edit.op == .remove) .null else edit.value;
        const list = place.list orelse {
            if (edit.op == .add) return self.refuse("{s} is not a list: only a list is added to", .{edit.path});
            if (std.mem.eql(u8, edit.path, "fps")) try self.recount(value);
            if (value == .null) _ = self.file.orderedRemove(edit.path) else try self.file.put(self.arena, edit.path, value);
            return;
        };
        self.changed[list] = true;
        const row = place.row orelse return self.applyList(edit, list, value);
        if (edit.op == .add) return self.refuse("{s}: a row is added to the list, \"{s}\"", .{ edit.path, list_names[list] });
        if (row.gone) return self.refuse("{s}: that row is taken out in the same call", .{edit.path});
        if (place.key.len == 0 and value == .null) {
            row.gone = true;
            return;
        }
        row.touched = true;
        if (place.key.len == 0) {
            row.value = value;
        } else {
            if (row.value != .object) return self.refuse("{s}: that row is not an object with keys", .{edit.path});
            // Its own copy: what the caller gave stays as it was.
            var object = try row.value.object.clone(self.arena);
            if (value == .null) _ = object.orderedRemove(place.key) else try object.put(self.arena, place.key, value);
            row.value = .{ .object = object };
        }
        try self.check(list, row.value, "{s}", .{edit.path[0..place.row_len]});
    }

    /// Rows added to a list, or the whole of it given anew.
    fn applyList(self: *Editor, edit: *const Edit, list: usize, value: Value) Error!void {
        const name = list_names[list];
        const given: []const Value = switch (value) {
            .array => |array| array.items,
            .object => if (edit.op == .add) &.{value} else return self.refuse("{s} is a list: name one of its rows ({s}[0]), or add this one", .{ name, name }),
            .null => if (edit.op == .add) return self.refuse("{s}: there is no row to add", .{name}) else &.{},
            else => return self.refuse("{s}: a row is an object with keys, such as {{\"at\": 2}}", .{name}),
        };
        if (edit.op != .add) for (self.rows[list].items) |*row| {
            row.gone = true;
        };
        for (given, 0..) |row, index| {
            if (given.len == 1) try self.check(list, row, "the new row of {s}", .{name}) else try self.check(list, row, "new row {d} of {s}", .{ index, name });
            try self.rows[list].append(self.arena, .{ .value = row, .touched = true });
        }
    }

    /// The file counts its times another way from here on: they are all said anew,
    /// and the time line plays as it did.
    fn recount(self: *Editor, value: Value) Error!void {
        const before = story_json.numberOf(self.file.get("fps") orelse .null) orelse 1;
        const after = if (value == .null) 1 else story_json.numberOf(value) orelse return;
        if (!(after > 0) or !(before > 0)) return;
        const times = after / before;
        if (self.file.getPtr("length")) |length| scale(length, times);
        inline for (lists, 0..) |name, index| {
            for (self.rows[index].items) |*row| {
                if (row.value != .object) continue;
                var object = try row.value.object.clone(self.arena);
                inline for (std.meta.Child(@FieldType(file_mod.File, name)).times) |time| {
                    if (object.getPtr(time)) |said| scale(said, times);
                }
                row.value = .{ .object = object };
                self.changed[index] = true;
            }
        }
    }

    fn scale(value: *Value, times: f64) void {
        const number = story_json.numberOf(value.*) orelse return;
        value.* = timeline_text.numberValue(number * times);
    }

    /// Read a row as the engine will.
    fn check(self: *Editor, list: usize, value: Value, comptime where: []const u8, args: anytype) Error!void {
        var reader: story_json.Reader = .{ .arena = self.arena, .diag = self.diag };
        const mark = reader.enter(where, args);
        defer reader.leave(mark);
        inline for (lists, 0..) |name, index| {
            if (index == list) _ = try reader.readValue(std.meta.Child(@FieldType(file_mod.File, name)), value, null);
        }
    }

    const Place = struct {
        /// Which list, or null for a setting of the file.
        list: ?usize = null,
        row: ?*Row = null,
        /// How much of the path names the row.
        row_len: usize = 0,
        key: []const u8 = "",
    };

    fn placeOf(self: *Editor, path: []const u8) Error!Place {
        const open = std.mem.findAny(u8, path, "[.") orelse {
            if (listNamed(path)) |list| return .{ .list = list };
            if (isSetting(path)) return .{};
            return self.unknown(path);
        };
        const list = listNamed(path[0..open]) orelse return self.unknown(path[0..open]);
        // `keys.0.at` is `keys[0].at`: a shell takes the brackets for its own.
        const is_dotted = path[open] == '.';
        const close = if (is_dotted)
            std.mem.findScalarPos(u8, path, open + 1, '.') orelse path.len
        else
            std.mem.findScalarPos(u8, path, open, ']') orelse return self.refuse("{s}: the ] is missing", .{path});
        const row_len = if (is_dotted) close else close + 1;
        const rest = path[row_len..];
        if (rest.len > 0 and (rest[0] != '.' or rest.len == 1)) {
            return self.refuse("{s}: after a row comes a dot and one of its keys ({s}.at)", .{ path, path[0..row_len] });
        }
        const row = try self.rowNamed(list, std.mem.trim(u8, path[open + 1 .. close], " \""), path);
        return .{ .list = list, .row = row, .row_len = row_len, .key = if (rest.len > 0) rest[1..] else "" };
    }

    fn rowNamed(self: *Editor, list: usize, which: []const u8, path: []const u8) Error!*Row {
        const name = list_names[list];
        var written: usize = 0;
        for (self.rows[list].items) |*row| written += @intFromBool(row.was_there);
        // The new ones are after them.
        const rows = self.rows[list].items[0..written];
        if (written == 0) return self.refuse("{s}: the file has no {s}", .{ path, name });
        if (std.fmt.parseInt(usize, which, 10)) |index| {
            if (index < written) return &rows[index];
            return self.refuse("{s}: the last of the {s} is {s}[{d}]", .{ path, name, name, written - 1 });
        } else |_| {}
        var found: ?*Row = null;
        var nearest: Nearest = .init(which);
        for (rows) |*row| {
            if (row.value != .object) continue;
            const called = row.value.object.get("name") orelse continue;
            if (called != .string) continue;
            nearest.consider(called.string);
            if (!std.mem.eql(u8, called.string, which)) continue;
            if (found != null) return self.refuse("{s}: more than one of the {s} is called that; say which by its number", .{ path, name });
            found = row;
        }
        if (found) |row| return row;
        if (nearest.best) |best| return self.refuse("{s}: none of the {s} is called that (did you mean \"{s}\"?)", .{ path, name, best });
        return self.refuse("{s}: none of the {s} is called that; say which by its number ({s}[0])", .{ path, name, name });
    }

    fn listNamed(name: []const u8) ?usize {
        for (list_names, 0..) |list, index| if (std.mem.eql(u8, list, name)) return index;
        return null;
    }

    fn isSetting(name: []const u8) bool {
        inline for (@typeInfo(file_mod.File).@"struct".field_names) |field| if (std.mem.eql(u8, field, name)) return true;
        return false;
    }

    fn unknown(self: *Editor, name: []const u8) Error {
        const shown = name[0..@min(name.len, 40)];
        var nearest: Nearest = .init(name);
        inline for (@typeInfo(file_mod.File).@"struct".field_names) |field| nearest.consider(field);
        if (nearest.best) |best| return self.refuse("a time line has no \"{s}\" (did you mean \"{s}\"?)", .{ shown, best });
        return self.refuse("a time line has no \"{s}\"; it has length, fps, bars, hud, note, and lists: shots, keys, lines and so on", .{shown});
    }

    /// Put the lists back, each one that changed in the order of time, and say which
    /// rows are not what they were.
    fn finish(self: *Editor) Error!Done {
        var changed: std.ArrayList(Changed) = .empty;
        var gone: usize = 0;
        for (&self.rows, list_names, self.changed) |*rows, list, is_changed| {
            // What nobody touched stays in the order somebody wrote it.
            if (!is_changed) continue;
            var written: std.json.Array = .init(self.arena);
            std.sort.block(Row, rows.items, {}, isEarlier);
            var fewer: usize = 0;
            var more: usize = 0;
            for (rows.items) |row| {
                fewer += @intFromBool(row.gone and row.was_there);
                more += @intFromBool(!row.gone and !row.was_there);
                if (row.gone) continue;
                if (row.touched) try changed.append(self.arena, .{ .list = list, .index = written.items.len, .row = row.value });
                try written.append(row.value);
            }
            gone += fewer -| more;
            if (written.items.len > 0) try self.file.put(self.arena, list, .{ .array = written }) else _ = self.file.orderedRemove(list);
        }
        // The file as a whole: what the edits did not touch, and how much is in it.
        _ = try file_mod.parseValue(self.arena, .{ .object = self.file.* }, self.diag);
        return .{ .changed = changed.items, .gone = gone };
    }

    fn isEarlier(_: void, first: Row, second: Row) bool {
        return timeOf(first.value) < timeOf(second.value);
    }
};

test {
    _ = @import("timeline_edit_tests.zig");
}
