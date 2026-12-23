//! **How a trigger pushes back** (docs/PROJECT_FORMAT.md -> "Triggers"): an
//! action says what its trigger feels like, `"feel": "weapon"`, and whichever
//! trigger the player has behind that action feels so while the action counts.
//!
//! | Kind | |
//! | --- | --- |
//! | `resist` | heavier from `from` on: a brake, a bow |
//! | `weapon` | a wall at `from` that gives way at `to`: a gun |
//! | `buzz` | it shakes under the finger from `from` on, `hertz` times a second: a drill |
//!
//! Two kinds of controller can do something with it. A DualSense has a motor
//! that holds the trigger back (`packet`); others have a small motor that
//! shakes it, and get the nearest thing (`Imitation`). Every other one does
//! nothing, and no game is told which it was.
//!
//! Pure: `ops/pad_ops.zig` decides what each trigger feels like, and
//! `platform/gamepad.zig` sends it.
const std = @import("std");
const action_context = @import("action_context.zig");
const action_extras = @import("action_extras.zig");
const action_map = @import("action_map.zig");

pub const Kind = enum { none, resist, weapon, buzz };

pub const max_hertz: f32 = 200;

pub const Feel = struct {
    kind: Kind = .none,
    /// Where along the pull it begins: 0 let go, 1 pulled through.
    from: f32 = 0.3,
    /// Where a weapon's wall gives way.
    to: f32 = 0.6,
    /// How hard it is, 0 to 1.
    strength: f32 = 0.8,
    /// How often a second a `buzz` shakes, 1 to 200.
    hertz: f32 = 30,

    pub fn isNone(self: *const Feel) bool {
        return self.kind == .none or self.strength <= 0;
    }

    /// The same to a finger: a kind's own numbers, and no others.
    pub fn eql(self: *const Feel, other: *const Feel) bool {
        if (self.isNone() or other.isNone()) return self.isNone() and other.isNone();
        if (self.kind != other.kind or self.from != other.from or self.strength != other.strength) return false;
        return switch (self.kind) {
            .none, .resist => true,
            .weapon => self.to == other.to,
            .buzz => self.hertz == other.hertz,
        };
    }

    /// Whether every number is one it can be.
    pub fn isWhole(self: *const Feel) bool {
        for ([_]f32{ self.from, self.to, self.strength }) |share| if (!(share >= 0 and share <= 1)) return false;
        return self.hertz >= 1 and self.hertz <= max_hertz;
    }
};

/// What a feel is, for `check`, a refusal and a script error.
pub const what_it_is = "feel is none, resist, weapon or buzz, or {\"kind\": \"weapon\", \"from\": 0.3, \"to\": 0.6, \"strength\": 0.8}: from, to and strength 0 to 1, and a buzz's \"hertz\" 1 to 200";

/// The same in two parts, for a script that said them apart.
pub const kinds = "a trigger feels none, resist, weapon or buzz";
pub const numbers = "from, to and strength are 0 to 1, and hertz 1 to 200";

const fields = .{ "from", "to", "strength", "hertz" };

/// `"weapon"`, or an object with its numbers; null for anything else.
pub fn read(value: std.json.Value) ?Feel {
    var feel: Feel = .{};
    switch (value) {
        .string => |text| feel.kind = std.meta.stringToEnum(Kind, text) orelse return null,
        .object => |object| {
            const kind = object.get("kind") orelse return null;
            if (kind != .string) return null;
            feel.kind = std.meta.stringToEnum(Kind, kind.string) orelse return null;
            inline for (fields) |name| if (object.get(name)) |number| {
                @field(feel, name) = switch (number) {
                    .integer => |whole| @floatFromInt(whole),
                    .float => |float| @floatCast(float),
                    else => return null,
                };
            };
        },
        else => return null,
    }
    return if (feel.isWhole()) feel else null;
}

/// As short as it can be said: the word alone while its numbers are the
/// ordinary ones.
pub fn write(jws: *std.json.Stringify, feel: *const Feel) std.json.Stringify.Error!void {
    const plain: Feel = .{ .kind = feel.kind };
    var ordinary = true;
    inline for (fields) |name| if (@field(feel, name) != @field(plain, name)) {
        ordinary = false;
    };
    if (ordinary) return jws.write(@tagName(feel.kind));
    try jws.beginObject();
    try jws.objectField("kind");
    try jws.write(@tagName(feel.kind));
    inline for (fields) |name| if (@field(feel, name) != @field(plain, name)) {
        try jws.objectField(name);
        try action_extras.writeNumber(jws, @field(feel, name));
    };
    try jws.endObject();
}

/// Both triggers of one controller.
pub const Pair = struct {
    left: Feel = .{},
    right: Feel = .{},

    pub fn isNone(self: *const Pair) bool {
        return self.left.isNone() and self.right.isNone();
    }

    pub fn eql(self: *const Pair, other: *const Pair) bool {
        return self.left.eql(&other.left) and self.right.eql(&other.right);
    }
};

// ─── What the actions say ──────────────────────────────────────────────────

/// **What a script said of some actions' triggers**, over what the project
/// says of them (`zigame.input.feel`).
pub const Said = struct {
    rows: [max_rows]Row = @splat(.{}),
    count: usize = 0,

    /// As many as four players with a weapon in each hand, twice over.
    pub const max_rows: usize = 16;

    const Row = struct {
        player: u8 = 0,
        action: action_map.Text(action_map.max_name_len) = .{},
        feel: Feel = .{},
    };

    /// Player `player`'s trigger behind `action` feels like this from now on;
    /// null is as the project says again. False when there is no room.
    pub fn set(self: *Said, player: u8, action: []const u8, feel: ?Feel) bool {
        for (self.rows[0..self.count], 0..) |*row, index| {
            if (!isOf(row, player, action)) continue;
            if (feel) |wanted| {
                row.feel = wanted;
            } else {
                self.count -= 1;
                self.rows[index] = self.rows[self.count];
            }
            return true;
        }
        const wanted = feel orelse return true;
        if (self.count == max_rows) return false;
        self.rows[self.count] = .{ .player = player, .feel = wanted };
        self.rows[self.count].action.set(action);
        self.count += 1;
        return true;
    }

    fn of(self: *const Said, player: u8, action: []const u8) ?*const Feel {
        for (self.rows[0..self.count]) |*row| if (isOf(row, player, action)) return &row.feel;
        return null;
    }

    fn isOf(row: *const Row, player: u8, action: []const u8) bool {
        return row.player == player and std.ascii.eqlIgnoreCase(row.action.slice(), action);
    }
};

/// **How both triggers of player `player` feel** with this map, their own
/// buttons in it, while the contexts of `on` are on. A trigger is the action's
/// whose context is the highest, whether or not that one says how it feels;
/// a chord's is not the trigger's own.
pub fn pairOf(map: *const action_map.ActionMap, on: action_context.Set, said: *const Said, player: u8) Pair {
    var out: Pair = .{};
    var highest: [2]?i32 = .{ null, null };
    for (map.slice()) |*action| {
        if (action.contexts != 0 and action.contexts & on == 0) continue;
        if (action_map.isMenuAction(action.getName())) continue;
        const feel = said.of(player, action.getName()) orelse &action.feel;
        for (action.slice()) |*binding| {
            if (binding.source != .axis or binding.isChord()) continue;
            const side: usize = if (std.ascii.eqlIgnoreCase(binding.main(), "lefttrigger")) 0 else if (std.ascii.eqlIgnoreCase(binding.main(), "righttrigger")) 1 else continue;
            const priority = map.contexts.priorityOf(action.contexts, on);
            const which = if (side == 0) &out.left else &out.right;
            if (highest[side]) |best| {
                if (priority < best or priority == best and !which.isNone()) continue;
            }
            highest[side] = priority;
            which.* = feel.*;
        }
    }
    return out;
}

// ─── A DualSense ───────────────────────────────────────────────────────────

/// Bytes of the state a DualSense is sent; SDL puts them in the report.
pub const packet_len: usize = 47;
const effect_len: usize = 11;
/// Where in it each trigger's effect is, and the bits that say it counts.
const right_at: usize = 10;
const left_at: usize = 21;
const right_counts: u8 = 0x04;
const left_counts: u8 = 0x08;

/// The pull is ten steps, and a force eight.
const steps: f32 = 10;

/// **Both triggers as the bytes a DualSense takes**: only they are told, its
/// motors and its light stay as they are.
pub fn packet(pair: *const Pair) [packet_len]u8 {
    var out: [packet_len]u8 = @splat(0);
    out[0] = right_counts | left_counts;
    out[right_at..][0..effect_len].* = effect(&pair.right);
    out[left_at..][0..effect_len].* = effect(&pair.left);
    return out;
}

fn effect(feel: *const Feel) [effect_len]u8 {
    var out: [effect_len]u8 = @splat(0);
    out[0] = 0x05;
    if (feel.isNone()) return out;
    const force: u8 = @intFromFloat(std.math.clamp(@round(feel.strength * 8), 1, 8) - 1);
    switch (feel.kind) {
        .none => {},
        .weapon => {
            // The wall stands on the third to the eighth step and ends after
            // where it begins.
            const start: u4 = @intFromFloat(std.math.clamp(@round(feel.from * steps), 2, 7));
            const end: u4 = @intFromFloat(std.math.clamp(@round(feel.to * steps), @as(f32, @floatFromInt(start)) + 1, 8));
            out[0] = 0x25;
            std.mem.writeInt(u16, out[1..3], (@as(u16, 1) << start) | (@as(u16, 1) << end), .little);
            out[3] = force;
        },
        .resist, .buzz => {
            const first: usize = @intFromFloat(std.math.clamp(@floor(feel.from * steps), 0, steps - 1));
            var which: u16 = 0;
            var forces: u32 = 0;
            for (first..@as(usize, @intFromFloat(steps))) |step| {
                which |= @as(u16, 1) << @intCast(step);
                forces |= @as(u32, force) << @intCast(3 * step);
            }
            out[0] = if (feel.kind == .resist) 0x21 else 0x26;
            std.mem.writeInt(u16, out[1..3], which, .little);
            std.mem.writeInt(u32, out[3..7], forces, .little);
            if (feel.kind == .buzz) out[9] = @intFromFloat(std.math.clamp(@round(feel.hertz), 1, 255));
        },
    }
    return out;
}

// ─── A controller whose triggers only shake ────────────────────────────────

/// **The nearest thing a trigger's small motor can say**: a weapon's wall is a
/// kick as it gives way, a resisting trigger grates while it is pulled
/// further, a buzz is a buzz.
pub const Imitation = struct {
    was: f32 = 0,
    /// Frames of a kick that are left.
    kick: u8 = 0,

    const kick_frames: u8 = 4;

    /// How hard the motor shakes this frame, 0 to 1, with the trigger pulled
    /// this far.
    pub fn step(self: *Imitation, feel: *const Feel, pull: f32) f32 {
        defer self.was = pull;
        self.kick -|= 1;
        if (feel.isNone()) {
            self.kick = 0;
            return 0;
        }
        switch (feel.kind) {
            .none => return 0,
            .weapon => {
                if (self.was < feel.to and pull >= feel.to) self.kick = kick_frames;
                return if (self.kick > 0) feel.strength else 0;
            },
            .resist => return if (pull > feel.from and pull > self.was + 0.005) feel.strength * 0.4 else 0,
            .buzz => return if (pull > feel.from) feel.strength * 0.6 else 0,
        }
    }
};

test {
    _ = @import("trigger_feel_tests.zig");
}
