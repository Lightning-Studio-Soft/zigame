//! What `zigame effect` takes besides the options other commands share
//! (docs/EFFECTS.md, docs/COMMANDS.md).
const std = @import("std");

/// `zigame effect <dir> <action>`.
pub const Action = enum { ls, show, make, strip, check, bake, sprites };

/// How many words follow the action.
pub fn arityOf(action: Action) struct { min: usize, max: usize } {
    return switch (action) {
        .ls, .sprites => .{ .min = 0, .max = 0 },
        .show, .strip, .bake => .{ .min = 1, .max = 1 },
        // `make --file F --name N` needs no sentence; `check` alone is all.
        .make, .check => .{ .min = 0, .max = 1 },
    };
}

/// The flags only `effect` has.
pub const Flag = enum { like, set, light, motion, lift, fluid, sheet, side, start, replace, no_strip, simple };

/// Whether `flag` does something for `action`.
fn takes(action: Action, flag: Flag) bool {
    return switch (flag) {
        .set => action == .make or action == .strip,
        .like, .replace, .no_strip => action == .make,
        .light, .motion, .lift, .simple => action == .strip,
        .fluid, .sheet, .side, .start => action == .bake,
    };
}

/// Whether a `--sheet` with `after` behind it is `effect bake`'s, which says
/// how many frames (`8x8`), and not the switch of another command.
pub fn sheetHasValue(command: []const u8, after: []const []const u8) bool {
    return std.mem.eql(u8, command, "effect") or (after.len > 0 and framesOf(after[0]) != null);
}

/// `8x8` as frames across and down.
fn framesOf(value: []const u8) ?[2]u32 {
    const cross = std.mem.findScalar(u8, value, 'x') orelse return null;
    return .{
        std.fmt.parseInt(u32, value[0..cross], 10) catch return null,
        std.fmt.parseInt(u32, value[cross + 1 ..], 10) catch return null,
    };
}

/// How often `--set` may be given.
pub const most_sets = 8;

/// The options only `effect` has.
pub const Options = struct {
    /// `make --like fire`.
    like: ?[]const u8 = null,
    /// `make|strip --set "size=2 color=#3388ff"`, or each with a `--set` of
    /// its own.
    sets: [most_sets][]const u8 = @splat(""),
    /// `strip --light auto|day|dusk|night`.
    light: ?[]const u8 = null,
    /// `strip --motion still|swing|fly`.
    motion: ?[]const u8 = null,
    /// `strip --lift M`.
    lift: ?f32 = null,
    /// `bake --fluid flames`.
    fluid: ?[]const u8 = null,
    /// `bake --sheet 8x8`: frames across and down.
    columns: ?u32 = null,
    rows: ?u32 = null,
    /// `bake --side 128`: pixels of one frame.
    side: ?u32 = null,
    /// `bake --start 0.2`: seconds in where the first frame is.
    start: ?f32 = null,
    /// `make --replace`, `make --no-strip`.
    replace: bool = false,
    no_strip: bool = false,
    /// `strip --simple`: as a browser draws it.
    simple: bool = false,

    /// Take `--key value` when it is one of these.
    pub fn take(self: *Options, key: []const u8, value: []const u8) error{InvalidOptionValue}!bool {
        const which = std.meta.stringToEnum(enum { like, set, light, motion, lift, fluid, sheet, side, start }, key) orelse return false;
        if (value.len == 0) return error.InvalidOptionValue;
        switch (which) {
            .like => self.like = value,
            .set => for (&self.sets) |*slot| {
                if (slot.len > 0) continue;
                slot.* = value;
                break;
            } else return error.InvalidOptionValue,
            .light => self.light = value,
            .motion => self.motion = value,
            .lift => self.lift = try finite(value),
            .fluid => self.fluid = value,
            .sheet => {
                const across, const down = framesOf(value) orelse return error.InvalidOptionValue;
                self.columns = across;
                self.rows = down;
            },
            .side => self.side = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue,
            .start => self.start = try finite(value),
        }
        return true;
    }

    /// Whether `flag` was typed.
    pub fn given(self: *const Options, flag: Flag) bool {
        return switch (flag) {
            .like => self.like != null,
            .set => self.sets[0].len > 0,
            .light => self.light != null,
            .motion => self.motion != null,
            .lift => self.lift != null,
            .fluid => self.fluid != null,
            .sheet => self.columns != null,
            .side => self.side != null,
            .start => self.start != null,
            .replace => self.replace,
            .no_strip => self.no_strip,
            .simple => self.simple,
        };
    }

    /// Whether each of these that was typed does something for `action`. Null
    /// is another command than `effect`: it has none of them.
    pub fn fit(self: *const Options, action: ?Action) bool {
        for (std.enums.values(Flag)) |flag| {
            if (!self.given(flag)) continue;
            if (!takes(action orelse return false, flag)) return false;
        }
        return true;
    }

    /// Every `--set` in one text, as the engine reads them.
    pub fn settings(self: *const Options, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        var count: usize = 0;
        while (count < self.sets.len and self.sets[count].len > 0) count += 1;
        return std.mem.join(arena, " ", self.sets[0..count]);
    }

    /// Take a switch when it is one of these.
    pub fn takeSwitch(self: *Options, arg: []const u8) bool {
        if (std.mem.eql(u8, arg, "--replace")) {
            self.replace = true;
        } else if (std.mem.eql(u8, arg, "--no-strip")) {
            self.no_strip = true;
        } else if (std.mem.eql(u8, arg, "--simple")) {
            self.simple = true;
        } else return false;
        return true;
    }
};

fn finite(value: []const u8) error{InvalidOptionValue}!f32 {
    const number = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
    return if (std.math.isFinite(number)) number else error.InvalidOptionValue;
}

test {
    _ = @import("effect_args_tests.zig");
    _ = @import("effect_examples_tests.zig");
}
