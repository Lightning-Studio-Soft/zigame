//! **The light of a controller** (docs/PROJECT_FORMAT.md -> "The light"): a
//! colour that stays, `"#ff3300"`, or one that is over in a moment,
//! `"#ff3300, 0.3"`. A project may give each player at this machine a colour of
//! their own (`input.lights`), which is what a light goes back to.
//!
//! Pure: `ops/pad_ops.zig` keeps one `Light` a player and tells their
//! controllers when what it shows changes.
const std = @import("std");

pub const Color = [3]u8;

/// The longest a light may be told to last, in seconds.
pub const max_seconds: f32 = 60;

/// What a light can be told, for `check`, a refusal and a script error.
pub const what_it_is = "a light is a colour and how long it lasts: #ff3300, or #ff3300, 0.3 (0 to 60 seconds); nothing is back to the player's own";

/// `#rrggbb`; null for anything else.
pub fn parse(text: []const u8) ?Color {
    if (text.len != 7 or text[0] != '#') return null;
    var out: Color = undefined;
    for (&out, 0..) |*part, index| {
        const high = std.fmt.charToDigit(text[1 + 2 * index], 16) catch return null;
        const low = std.fmt.charToDigit(text[2 + 2 * index], 16) catch return null;
        part.* = high * 16 + low;
    }
    return out;
}

pub fn write(color: Color, buffer: *[7]u8) []const u8 {
    return std.fmt.bufPrint(buffer, "#{x:0>2}{x:0>2}{x:0>2}", .{ color[0], color[1], color[2] }) catch unreachable; // seven letters
}

/// What a row or a script asks of a light.
pub const Ask = struct {
    /// Null: back to the player's own.
    color: ?Color = null,
    /// How long it stays; 0 is until something else is asked.
    seconds: f32 = 0,

    pub fn isWhole(self: Ask) bool {
        return self.seconds >= 0 and self.seconds <= max_seconds;
    }
};

/// The value of a `pad_light` row; null when it is not one.
pub fn parseAsk(text: []const u8) ?Ask {
    var parts = std.mem.splitScalar(u8, text, ',');
    const word = std.mem.trim(u8, parts.first(), " ");
    var out: Ask = .{};
    if (word.len != 0) out.color = parse(word) orelse return null;
    if (parts.next()) |seconds| {
        if (out.color == null) return null;
        out.seconds = std.fmt.parseFloat(f32, std.mem.trim(u8, seconds, " ")) catch return null;
    }
    return if (out.isWhole() and parts.next() == null) out else null;
}

/// What one player's light was asked to show.
pub const Light = struct {
    steady: ?Color = null,
    flash: ?Color = null,
    /// Seconds of the flash that are left.
    left: f32 = 0,

    pub fn ask(self: *Light, wanted: Ask) void {
        if (wanted.color != null and wanted.seconds > 0) {
            self.flash = wanted.color;
            self.left = wanted.seconds;
        } else self.* = .{ .steady = wanted.color };
    }

    pub fn step(self: *Light, seconds: f32) void {
        if (self.flash == null) return;
        self.left -= seconds;
        // A step is a hair less than its share of a second.
        if (self.left <= 1e-4) self.flash = null;
    }

    /// The colour it shows now, or null for the player's own.
    pub fn now(self: *const Light) ?Color {
        return self.flash orelse self.steady;
    }

    pub fn isPlain(self: *const Light) bool {
        return self.flash == null and self.steady == null;
    }
};

/// The most colours a project gives its players, one each.
pub const max_colors: usize = 8;

/// **The colour of each player at this machine**, in their order.
pub const Colors = struct {
    rows: [max_colors]Color = @splat(@splat(0)),
    count: u8 = 0,

    pub fn slice(self: *const Colors) []const Color {
        return self.rows[0..self.count];
    }

    /// Player `player`'s (from 1), or null when the project gives them none.
    pub fn of(self: *const Colors, player: u8) ?Color {
        return if (player >= 1 and player <= self.count) self.rows[player - 1] else null;
    }

    /// False when `text` is no colour or there is no room for it.
    pub fn add(self: *Colors, text: []const u8) bool {
        if (self.count == max_colors) return false;
        self.rows[self.count] = parse(text) orelse return false;
        self.count += 1;
        return true;
    }
};

/// What the colours of a project are, for `check` and a refusal.
pub const what_they_are = "input.lights is up to 8 colours, one a player: [\"#2b7bff\", \"#ff4030\"]";

test {
    _ = @import("pad_light_tests.zig");
}
