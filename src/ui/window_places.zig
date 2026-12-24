//! **Where a player left a game's windows** (docs/UI.md -> "Windows a player arranges"): a
//! part of their own file (`save/progress.zig`), and of a recording's first line, so that
//! what is pressed in it is pressed where it was.
//!
//! ```json
//! "windows": [
//!   { "screen": "bag", "window": "Bag", "offset": [120, -40], "size": [500, 600], "locked": true }
//! ]
//! ```
//!
//! A window is known by its screen's name and its own widget's. The same places write the
//! same bytes.
const std = @import("std");
const windows = @import("windows.zig");

const Place = windows.Place;
const Stringify = std.json.Stringify;
const Value = std.json.Value;

/// How many windows are remembered; the one put somewhere longest ago gives way.
pub const max_windows: usize = 48;
/// The longest name of a screen or a widget that is.
pub const max_name_len: usize = 63;

/// One window's.
pub const Record = struct {
    screen: [max_name_len]u8 = @splat(0),
    screen_len: u8 = 0,
    window: [max_name_len]u8 = @splat(0),
    window_len: u8 = 0,
    place: Place = .{},

    pub fn getScreen(self: *const Record) []const u8 {
        return self.screen[0..self.screen_len];
    }

    pub fn getWindow(self: *const Record) []const u8 {
        return self.window[0..self.window_len];
    }

    fn is(self: *const Record, screen: []const u8, window: []const u8) bool {
        return std.mem.eql(u8, self.getScreen(), screen) and std.mem.eql(u8, self.getWindow(), window);
    }

    fn isBefore(records: []const Record, left: u8, right: u8) bool {
        const one = &records[left];
        const other = &records[right];
        return switch (std.mem.order(u8, one.getScreen(), other.getScreen())) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, one.getWindow(), other.getWindow()),
        };
    }
};

pub const WindowPlaces = struct {
    /// The one that was put somewhere last is the last of them.
    records: [max_windows]Record = @splat(.{}),
    count: u8 = 0,

    pub fn all(self: *const WindowPlaces) []const Record {
        return self.records[0..@min(self.count, max_windows)];
    }

    pub fn isEmpty(self: *const WindowPlaces) bool {
        return self.count == 0;
    }

    /// Where a window was left; null when it is where its file has it.
    pub fn get(self: *const WindowPlaces, screen: []const u8, window: []const u8) ?Place {
        for (self.all()) |*record| if (record.is(screen, window)) return record.place;
        return null;
    }

    /// Remember a window's place. One that is where its file has it is forgotten, and so
    /// is one whose name is too long to be kept. False when nothing is another than it was.
    pub fn put(self: *WindowPlaces, screen: []const u8, window: []const u8, place: Place) bool {
        const wanted = place.rounded();
        const before = self.get(screen, window);
        if (std.meta.eql(before orelse Place{}, wanted)) return false;
        const kept = self.records[0..@min(self.count, max_windows)];
        for (kept, 0..) |*record, index| {
            if (!record.is(screen, window)) continue;
            self.removeAt(index);
            break;
        }
        if (wanted.isAsWritten()) return before != null;
        if (screen.len == 0 or window.len == 0 or screen.len > max_name_len or window.len > max_name_len) return before != null;
        if (self.count >= max_windows) self.removeAt(0);
        const record = &self.records[self.count];
        record.* = .{ .place = wanted, .screen_len = @intCast(screen.len), .window_len = @intCast(window.len) };
        @memcpy(record.screen[0..screen.len], screen);
        @memcpy(record.window[0..window.len], window);
        self.count += 1;
        return true;
    }

    fn removeAt(self: *WindowPlaces, index: usize) void {
        const last = self.count - 1;
        for (index..last) |at| self.records[at] = self.records[at + 1];
        self.records[last] = .{};
        self.count = last;
    }

    // ─── In a file ───────────────────────────────────────────────────────────

    /// The value of `"windows"`, by the names of the screens and the windows.
    pub fn write(self: *const WindowPlaces, out: *Stringify) Stringify.Error!void {
        var order: [max_windows]u8 = undefined;
        const records = self.all();
        for (0..records.len) |index| order[index] = @intCast(index);
        std.mem.sort(u8, order[0..records.len], records, Record.isBefore);
        try out.beginArray();
        for (order[0..records.len]) |index| {
            const record = &records[index];
            try out.beginObject();
            try out.objectField("screen");
            try out.write(record.getScreen());
            try out.objectField("window");
            try out.write(record.getWindow());
            try out.objectField("offset");
            try out.write(record.place.offset);
            if (record.place.size[0] != 0 or record.place.size[1] != 0) {
                try out.objectField("size");
                try out.write(record.place.size);
            }
            if (record.place.is_locked) {
                try out.objectField("locked");
                try out.write(true);
            }
            try out.endObject();
        }
        try out.endArray();
    }

    /// What `write` wrote. A person may have been at it: what is not a window's place is
    /// passed over, and a number is held to what a screen can have.
    pub fn read(value: Value) WindowPlaces {
        var out = WindowPlaces{};
        const items = switch (value) {
            .array => |array| array.items,
            else => return out,
        };
        for (items) |item| {
            const given = switch (item) {
                .object => |object| object,
                else => continue,
            };
            const screen = textOf(given.get("screen")) orelse continue;
            const window = textOf(given.get("window")) orelse continue;
            _ = out.put(screen, window, .{
                .offset = pairOf(given.get("offset")),
                .size = pairOf(given.get("size")),
                .is_locked = if (given.get("locked")) |locked| locked == .bool and locked.bool else false,
            });
        }
        return out;
    }
};

fn textOf(value: ?Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn pairOf(value: ?Value) [2]f32 {
    var out: [2]f32 = .{ 0, 0 };
    const items = switch (value orelse return out) {
        .array => |array| array.items,
        else => return out,
    };
    for (items[0..@min(items.len, out.len)], 0..) |item, axis| out[axis] = switch (item) {
        .integer => |whole| @floatFromInt(whole),
        // (Of a number no 32 bits hold `Place.rounded` makes none.)
        .float => |real| @floatCast(real),
        else => 0,
    };
    return out;
}

test {
    _ = @import("window_places_tests.zig");
}
