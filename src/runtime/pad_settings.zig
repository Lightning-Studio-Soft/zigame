//! **What a project says of its controllers** in `project.json`'s `input`,
//! beside the actions (docs/PROJECT_FORMAT.md -> "Rumble", "A controller that
//! is gone", "Joining during play"):
//!
//! ```json
//! "input": {
//!   "rumbles": [ { "name": "cannon", "beats": [[1, 0.6, 0.15], [0.4, 0.1, 0.3]] } ],
//!   "lights": ["#2b7bff", "#ff4030"],
//!   "lost_controller": "pause",
//!   "drop_in": true
//! }
//! ```
//!
//! An action is always an object and none of these is, so a map that had an
//! action of one of these names keeps it.
const std = @import("std");
const action_extras = @import("action_extras.zig");
const pad_light = @import("pad_light.zig");
const rumble_patterns = @import("rumble_patterns.zig");

pub const rumbles_key = "rumbles";
pub const lights_key = "lights";
pub const lost_controller_key = "lost_controller";
pub const drop_in_key = "drop_in";

/// What happens when the controller of somebody who plays goes away.
pub const Lost = enum {
    /// Nothing: the game goes on, and says so (`controller_left`).
    go_on,
    /// The game waits, and says whose is missing.
    pause,
};

/// What `set_input_map` changes of them; what is null stays.
pub const Change = struct {
    lost: ?Lost = null,
    drop_in: ?bool = null,
    /// A pattern to declare or change; one with no beats is forgotten.
    rumble: ?rumble_patterns.Pattern = null,
    /// The colour of each player's controller, all of them; none is as they come.
    lights: ?pad_light.Colors = null,

    pub fn any(self: *const Change) bool {
        return self.lost != null or self.drop_in != null or self.rumble != null or self.lights != null;
    }
};

pub const PadSettings = struct {
    /// The project's own rumble patterns, over the engine's.
    rumbles: rumble_patterns.Table = .{},
    /// The first row of `rumbles` that is no pattern, and why.
    rumbles_wrong: ?Wrong = null,
    /// The colour of each player's controller.
    lights: pad_light.Colors = .{},
    lights_invalid: bool = false,
    lost: Lost = .go_on,
    lost_invalid: bool = false,
    /// A controller nobody holds takes a free seat while the game plays.
    drop_in: bool = false,
    drop_in_invalid: bool = false,

    pub const Wrong = struct { row: usize = 0, why: rumble_patterns.Wrong };

    /// Whether this row of `input` is one of these settings, and no action.
    pub fn has(name: []const u8, value: std.json.Value) bool {
        if (value == .object) return false;
        for ([_][]const u8{ rumbles_key, lights_key, lost_controller_key, drop_in_key }) |key| if (std.mem.eql(u8, name, key)) return true;
        return false;
    }

    /// Take a row `has` said yes to. One that is not what it should be leaves
    /// the setting at its default, and says so to `zigame check`.
    pub fn read(self: *PadSettings, name: []const u8, value: std.json.Value) void {
        if (std.mem.eql(u8, name, rumbles_key)) {
            self.rumbles_wrong = .{ .why = .not_a_row };
            if (value != .array) return;
            const wrong = rumble_patterns.read(&self.rumbles, value.array.items);
            self.rumbles_wrong = if (wrong) |found| .{ .row = found[0], .why = found[1] } else null;
        } else if (std.mem.eql(u8, name, lights_key)) {
            self.lights = .{};
            self.lights_invalid = value != .array;
            if (value == .array) for (value.array.items) |item| {
                if (item != .string or !self.lights.add(item.string)) self.lights_invalid = true;
            };
        } else if (std.mem.eql(u8, name, lost_controller_key)) {
            const said = if (value == .string) std.meta.stringToEnum(Lost, value.string) else null;
            self.lost_invalid = said == null;
            self.lost = said orelse .go_on;
        } else if (std.mem.eql(u8, name, drop_in_key)) {
            self.drop_in_invalid = value != .bool;
            self.drop_in = value == .bool and value.bool;
        }
    }

    /// Take a change; the reason when it cannot be.
    pub fn change(self: *PadSettings, asked: *const Change) ?[]const u8 {
        if (asked.rumble) |*pattern| {
            if (pattern.count == 0) {
                if (!self.rumbles.remove(pattern.name.slice())) return "input.rumbles has none called that";
            } else if (!self.rumbles.set(pattern)) return rumble_patterns.Wrong.too_many.describe();
            self.rumbles_wrong = null;
        }
        if (asked.lights) |lights| {
            self.lights = lights;
            self.lights_invalid = false;
        }
        if (asked.lost) |lost| {
            self.lost = lost;
            self.lost_invalid = false;
        }
        if (asked.drop_in) |on| {
            self.drop_in = on;
            self.drop_in_invalid = false;
        }
        return null;
    }

    /// As `project.json` keeps them; what is at its default is not written.
    pub fn write(self: *const PadSettings, jws: *std.json.Stringify) std.json.Stringify.Error!void {
        if (self.lost != .go_on) {
            try jws.objectField(lost_controller_key);
            try jws.write(@tagName(self.lost));
        }
        if (self.drop_in) {
            try jws.objectField(drop_in_key);
            try jws.write(true);
        }
        if (self.lights.count != 0) {
            try jws.objectField(lights_key);
            try jws.beginArray();
            var buffer: [7]u8 = undefined;
            for (self.lights.slice()) |color| try jws.write(pad_light.write(color, &buffer));
            try jws.endArray();
        }
        if (self.rumbles.count == 0) return;
        try jws.objectField(rumbles_key);
        try jws.beginArray();
        for (self.rumbles.slice()) |*pattern| {
            try jws.beginObject();
            try jws.objectField("name");
            try jws.write(pattern.name.slice());
            try jws.objectField("beats");
            try jws.beginArray();
            for (pattern.slice()) |*beat| {
                try jws.beginArray();
                for ([_]f32{ beat.low, beat.high, beat.seconds }) |number| try action_extras.writeNumber(jws, number);
                if (beat.left != 0 or beat.right != 0) for ([_]f32{ beat.left, beat.right }) |number| try action_extras.writeNumber(jws, number);
                try jws.endArray();
            }
            try jws.endArray();
            try jws.endObject();
        }
        try jws.endArray();
    }

    /// What `zigame check` says of them.
    pub fn check(self: *const PadSettings, collector: anytype, path: []const u8) error{OutOfMemory}!void {
        if (self.rumbles_wrong) |wrong| try collector.add(.err, path, null, "input.rumbles, row {d}: {s}", .{ wrong.row + 1, wrong.why.describe() });
        if (self.lights_invalid) try collector.add(.err, path, null, "{s}", .{pad_light.what_they_are});
        if (self.lost_invalid) try collector.add(.err, path, null, "input.{s} is \"pause\" or \"go_on\"", .{lost_controller_key});
        if (self.drop_in_invalid) try collector.add(.err, path, null, "input.{s} is whether a controller joins during play: true or false", .{drop_in_key});
    }
};

test {
    _ = @import("pad_light.zig");
    _ = @import("trigger_feel.zig");
    _ = @import("rumble_patterns_tests.zig");
    _ = @import("pad_settings_tests.zig");
}
