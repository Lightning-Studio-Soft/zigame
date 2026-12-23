//! **Rumble** — a controller's haptics as a request the engine can verify
//! without a controller (docs/PROJECT_FORMAT.md → "Input map" → "Rumble").
//!
//! A rumble is OUTPUT: nothing the game reads ever depends on it, so it cannot
//! move a state digest and a replay cannot diverge over it. That is what lets
//! it be treated like a sound — fire and forget — while still being checked
//! by numbers: every request, from a reaction row, from `zigame.input.rumble`
//! or from the `rumble` op, becomes one `rumble` row in the event trace with
//! the values it asked for, whether or not a pad was there to feel it.
//!
//! Three parts, all pure (no SDL, core tier):
//!
//! - **`Rumble`** — the request: a pattern by its name
//!   (`runtime/rumble_patterns.zig`), or two motor strengths `0 … 1` and a
//!   duration; and which controller. `problem` says what is wrong with one, in
//!   words `check`, the op and a Lua error share.
//! - **`parseText`** — the `value` column of a `rumble` reaction row:
//!   `"hit"`, `"hit, 0.5"`, `""`, `"0.8"`, `"1, 0.3"` or `"1, 0.3, 0.5"` (low,
//!   high, seconds — the same order `zigame.input.rumble` takes its arguments in).
//! - **`Device`** — what a host hands the session: how many controllers it
//!   has, what each is called, and "rumble this one". `platform/gamepad.zig`
//!   is the SDL one; `RecordingDevice` is the one every test (and the `/input`
//!   sheet's pane test) uses, and a host with neither — headless, CI, a play
//!   test — hands over nothing and the request is only recorded.
//!
//! **Which controller.** A rumble goes to the controllers of a player: `player`,
//! and player 1 when it does not say — every one of them in a one-player game
//! (`runtime/local_players.zig`, whose `send` this is). `pad = N` is controller
//! N, the number the `/input` sheet lists it under.
const std = @import("std");
const input = @import("../scripting/input.zig");
const pad_light = @import("pad_light.zig");
const rumble_patterns = @import("rumble_patterns.zig");
const trigger_feel = @import("trigger_feel.zig");

/// Strength both motors get when a request does not say (a reaction row with
/// an empty value, `zigame.input.rumble()` with no arguments).
pub const default_strength: f32 = 0.5;
/// How long a rumble lasts when a request does not say, in seconds: long
/// enough to feel as a bump, short enough not to smear two hits into one.
pub const default_seconds: f32 = 0.25;
/// The longest one request may ask for. A rumble that outlives the moment is
/// a bug more often than a feature, and SDL caps its own duration anyway.
pub const max_seconds: f32 = 10;
/// The highest controller number a request may name (`pad`).
pub const max_pad: u8 = 8;
/// The highest player number a request may name (`scripting/input.zig`).
pub const max_player: u8 = input.max_players;

/// One rumble request.
pub const Rumble = struct {
    /// The heavy, low-frequency motor (the left grip on most pads): 0 … 1.
    low: f32 = default_strength,
    /// The light, high-frequency motor (the right grip): 0 … 1.
    high: f32 = default_strength,
    /// How long, in seconds: 0 … `max_seconds`. Zero (or both motors at zero)
    /// stops whatever is rumbling.
    seconds: f32 = default_seconds,
    /// Which controller, by its number; null is a player's.
    pad: ?u8 = null,
    /// Whose controllers, when `pad` does not say: null is player 1.
    player: ?u8 = null,
    /// The small motors in the triggers, 0 … 1, on a controller that has them.
    left: f32 = 0,
    right: f32 = 0,
    /// A pattern by its name, in place of the numbers above; empty is none.
    pattern: rumble_patterns.Name = .{},
    /// How much of the pattern: 0 … 1.
    strength: f32 = 1,

    /// What is wrong with a request, or null when nothing is.
    pub const Problem = enum {
        low_out_of_range,
        high_out_of_range,
        seconds_out_of_range,
        pad_out_of_range,
        player_out_of_range,
        both_named,
        triggers_out_of_range,
        strength_out_of_range,

        /// The sentence, the same one the op logs, a Lua error raises and
        /// `check` reports.
        pub fn describe(self: Problem) []const u8 {
            return switch (self) {
                .low_out_of_range => "low is a strength from 0 to 1",
                .high_out_of_range => "high is a strength from 0 to 1",
                .seconds_out_of_range => "seconds is 0 to 10",
                .pad_out_of_range => "pad is a controller number from 1 to 8 (omit it for player 1)",
                .player_out_of_range => "player is a player number from 1 to 16 (omit it for player 1)",
                .both_named => "name a pad or a player, not both",
                .triggers_out_of_range => "left and right are the triggers' strengths, from 0 to 1",
                .strength_out_of_range => "a pattern's strength is from 0 to 1",
            };
        }
    };

    /// The first thing wrong with this request, or null. NaN and infinities
    /// are out of range by construction (every comparison with them is false).
    pub fn problem(self: Rumble) ?Problem {
        if (!inUnit(self.low)) return .low_out_of_range;
        if (!inUnit(self.high)) return .high_out_of_range;
        if (!(self.seconds >= 0 and self.seconds <= max_seconds)) return .seconds_out_of_range;
        if (!inUnit(self.left) or !inUnit(self.right)) return .triggers_out_of_range;
        if (!inUnit(self.strength)) return .strength_out_of_range;
        if (self.pad) |pad| {
            if (pad < 1 or pad > max_pad) return .pad_out_of_range;
            if (self.player != null) return .both_named;
        }
        if (self.player) |player| {
            if (player < 1 or player > max_player) return .player_out_of_range;
        }
        return null;
    }

    /// Whether this request STOPS a rumble rather than starting one.
    pub fn isStop(self: Rumble) bool {
        return self.seconds == 0 or (self.low == 0 and self.high == 0 and self.left == 0 and self.right == 0);
    }

    /// What a device is actually handed: SDL's motor levels and milliseconds.
    /// A pattern's are its first beat's (`ofBeat`).
    pub fn motors(self: Rumble) Motors {
        if (self.isStop()) return .{};
        return .{
            .low = level(self.low),
            .high = level(self.high),
            .left = level(self.left),
            .right = level(self.right),
            .duration_ms = @intFromFloat(@round(std.math.clamp(self.seconds, 0, max_seconds) * 1000)),
        };
    }

    /// One beat of a pattern as a request of its own.
    pub fn ofBeat(beat: *const rumble_patterns.Beat) Rumble {
        return .{ .low = beat.low, .high = beat.high, .seconds = beat.seconds, .left = beat.left, .right = beat.right };
    }
};

fn inUnit(value: f32) bool {
    return value >= 0 and value <= 1;
}

/// The numbers a controller's rumble calls take (`SDL_RumbleGamepad` and
/// `SDL_RumbleGamepadTriggers`): each motor `0 … 0xFFFF` and a duration. The
/// all-zero value stops a rumble.
pub const Motors = struct {
    low: u16 = 0,
    high: u16 = 0,
    duration_ms: u32 = 0,
    /// The triggers' own motors; a controller without them does the rest.
    left: u16 = 0,
    right: u16 = 0,

    /// As much of it as `share` (0 … 1) says: the player's own `pad.rumble`.
    pub fn scaled(self: Motors, share: f32) Motors {
        if (share >= 1) return self;
        const part = if (share > 0) share else return .{};
        return .{
            .low = shareOf(self.low, part),
            .high = shareOf(self.high, part),
            .duration_ms = self.duration_ms,
            .left = shareOf(self.left, part),
            .right = shareOf(self.right, part),
        };
    }

    fn shareOf(motor: u16, part: f32) u16 {
        return @intFromFloat(@round(@as(f32, @floatFromInt(motor)) * part));
    }
};

/// A strength `0 … 1` as a motor level `0 … 0xFFFF`, rounded, clamped.
pub fn level(strength: f32) u16 {
    const clamped = if (strength >= 0) @min(strength, 1) else 0;
    return @intFromFloat(@round(clamped * 65535.0));
}

/// A pattern's name by value; null for what can be no name.
pub fn patternNamed(name: []const u8) ?rumble_patterns.Name {
    return rumble_patterns.Name.of(name);
}

// ─── The `value` column of a `rumble` reaction row ─────────────────────────

pub const ParseError = error{
    /// More than five numbers, or something that is neither a number nor a
    /// pattern's name (`not_a_value` says it in words).
    NotNumbers,
};

/// What `error.NotNumbers` means, for a log and for `check`.
pub const not_a_value = "the value is a pattern's name and its strength (hit, 0.5), or up to five numbers: low, high, seconds, left trigger, right trigger";

/// **A reaction row's value, as a request.** The same order the Lua call takes
/// its arguments in, missing trailing ones defaulted:
///
/// ```zig
/// _ = try haptics.parseText("hit");         // the pattern called "hit"
/// _ = try haptics.parseText("hit, 0.5");    // …at half its strength
/// _ = try haptics.parseText("");            // both motors 0.5 for 0.25 s
/// _ = try haptics.parseText("0.8");         // both motors 0.8
/// _ = try haptics.parseText("1, 0.3");      // low 1, high 0.3
/// _ = try haptics.parseText("1, 0.3, 0.5"); // …for half a second
/// _ = try haptics.parseText("1, 0.3, 0.5, 0, 1"); // …with the right trigger
/// ```
///
/// Only the SHAPE is checked here; `Rumble.problem` says whether the numbers
/// are in range, and the project whether it has the pattern, so a row and a
/// script call are judged by one rule.
pub fn parseText(text: []const u8) ParseError!Rumble {
    var numbers: [5]f32 = undefined;
    var count: usize = 0;
    var out = Rumble{};
    var parts = std.mem.tokenizeAny(u8, text, ", \t");
    while (parts.next()) |part| {
        if (count == numbers.len) return error.NotNumbers;
        numbers[count] = std.fmt.parseFloat(f32, part) catch {
            if (count != 0 or out.pattern.len != 0) return error.NotNumbers;
            out.pattern = rumble_patterns.Name.of(part) orelse return error.NotNumbers;
            continue;
        };
        count += 1;
    }
    if (out.pattern.len != 0) {
        if (count > 1) return error.NotNumbers;
        if (count == 1) out.strength = numbers[0];
        return out;
    }
    if (count >= 1) out.low = numbers[0];
    if (count >= 1) out.high = numbers[if (count >= 2) 1 else 0];
    if (count >= 3) out.seconds = numbers[2];
    if (count >= 4) out.left = numbers[3];
    if (count >= 4) out.right = numbers[if (count >= 5) 4 else 3];
    return out;
}

// ─── The trace row ─────────────────────────────────────────────────────────

/// Who asked. Part of the trace row so "did the ROW fire, or my script?" has
/// an answer.
pub const Source = enum { reaction, script, op };

/// Longest detail `writeDetail` produces: what a row of the event ring holds.
pub const max_detail_len: usize = 176;

/// **The `rumble` row's detail object** — the values asked for, who asked, and
/// whether the project's switch (`input.haptics`) turned it into a no-op.
/// Nothing in it depends on hardware, so two runs of the same game write the
/// same rows whether or not a controller is plugged in. A pattern's numbers
/// are the most either motor gets and how long the whole of it lasts.
pub fn writeDetail(buffer: *[max_detail_len]u8, rumble: Rumble, source: Source, muted: bool) []const u8 {
    var pad_text: [4]u8 = undefined;
    const pad = if (rumble.pad) |number| std.fmt.bufPrint(&pad_text, "{d}", .{number}) catch "null" else "null";
    // Only when it says: a one-player game's rows read as they always did.
    var player_text: [16]u8 = undefined;
    const player = if (rumble.player) |number| std.fmt.bufPrint(&player_text, "\"player\":{d},", .{number}) catch "" else "";
    var more_text: [64]u8 = undefined;
    const more = if (rumble.pattern.len != 0)
        std.fmt.bufPrint(&more_text, "\"pattern\":\"{s}\",\"strength\":{d},", .{ rumble.pattern.slice(), thousandths(rumble.strength) }) catch ""
    else if (rumble.left != 0 or rumble.right != 0)
        std.fmt.bufPrint(&more_text, "\"left\":{d},\"right\":{d},", .{ thousandths(rumble.left), thousandths(rumble.right) }) catch ""
    else
        "";
    return std.fmt.bufPrint(buffer, "{{\"low\":{d},\"high\":{d},\"seconds\":{d},\"pad\":{s},{s}{s}\"from\":\"{s}\",\"muted\":{}}}", .{
        rumble.low,
        rumble.high,
        rumble.seconds,
        pad,
        player,
        more,
        @tagName(source),
        muted,
    }) catch "{}";
}

/// Short enough for a row, and as much as a hand can tell.
pub fn thousandths(value: f32) f32 {
    return @round(value * 1000) / 1000;
}

/// A `rumble` row read back: what `t.rumbles()` hands a play test.
pub const Detail = struct {
    low: f32 = 0,
    high: f32 = 0,
    seconds: f32 = 0,
    pad: ?u8 = null,
    player: ?u8 = null,
    from: Source = .op,
    muted: bool = false,
    left: f32 = 0,
    right: f32 = 0,
    pattern: rumble_patterns.Name = .{},
    strength: f32 = 1,
};

/// Read a detail object `writeDetail` wrote. Null for anything else.
pub fn parseDetail(text: []const u8) ?Detail {
    var buffer: [512]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const parsed = std.json.parseFromSliceLeaky(struct {
        low: f32,
        high: f32,
        seconds: f32,
        pad: ?u8 = null,
        player: ?u8 = null,
        from: []const u8 = "op",
        muted: bool = false,
        left: f32 = 0,
        right: f32 = 0,
        pattern: []const u8 = "",
        strength: f32 = 1,
    }, fixed.allocator(), text, .{ .ignore_unknown_fields = true }) catch return null;
    return .{
        .low = parsed.low,
        .high = parsed.high,
        .seconds = parsed.seconds,
        .pad = parsed.pad,
        .player = parsed.player,
        .from = std.meta.stringToEnum(Source, parsed.from) orelse .op,
        .muted = parsed.muted,
        .left = parsed.left,
        .right = parsed.right,
        .pattern = rumble_patterns.Name.of(parsed.pattern) orelse .{},
        .strength = parsed.strength,
    };
}

// ─── The device a host supplies ────────────────────────────────────────────

/// Longest controller name a device reports.
pub const max_name_len: usize = 63;

/// Which controller is which (`runtime/local_players.zig`). A zero is unknown.
pub const DeviceId = struct {
    /// This controller for as long as it stays plugged in.
    handle: u64 = 0,
    /// The same controller after it is unplugged and plugged back in.
    key: u64 = 0,
};

/// **The controllers a host has**, as the session sees them. A vtable rather
/// than an import: the SDL device lives above the core tier, and a test must
/// be able to stand in for it.
pub const Device = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Which controller `index` (0-based) is, across frames and plug-ins.
        id: *const fn (ctx: *anyopaque, index: usize) DeviceId,
        /// How many controllers are connected right now.
        count: *const fn (ctx: *anyopaque) usize,
        /// Controller `index`'s name (0-based), written into `buffer`; "" when
        /// there is no such controller.
        name: *const fn (ctx: *anyopaque, index: usize, buffer: []u8) []const u8,
        /// Rumble controller `index` (0-based). False when it has no motors or
        /// is gone; the request is still in the trace either way.
        rumble: *const fn (ctx: *anyopaque, index: usize, motors: Motors) bool,
        /// From here on, until it is told something else, its triggers feel
        /// like this. Null where no controller has triggers that can.
        feel: ?*const fn (ctx: *anyopaque, index: usize, pair: *const trigger_feel.Pair) void = null,
        /// The colour of its light; null is the one it came with.
        light: ?*const fn (ctx: *anyopaque, index: usize, color: ?pad_light.Color) void = null,
        /// Whose it is, 1 to 8: the small lights that say so.
        player: ?*const fn (ctx: *anyopaque, index: usize, player: u8) void = null,
        /// Whether to feel it turn, and report that as axes (`runtime/gyro.zig`).
        motion: ?*const fn (ctx: *anyopaque, index: usize, on: bool) void = null,
    };

    pub fn count(self: Device) usize {
        return self.vtable.count(self.ctx);
    }

    pub fn name(self: Device, index: usize, buffer: []u8) []const u8 {
        return self.vtable.name(self.ctx, index, buffer);
    }

    pub fn id(self: Device, index: usize) DeviceId {
        return self.vtable.id(self.ctx, index);
    }

    pub fn rumbleAt(self: Device, index: usize, motors: Motors) bool {
        return self.vtable.rumble(self.ctx, index, motors);
    }

    pub fn feelAt(self: Device, index: usize, pair: *const trigger_feel.Pair) void {
        if (self.vtable.feel) |feel| feel(self.ctx, index, pair);
    }

    pub fn lightAt(self: Device, index: usize, color: ?pad_light.Color) void {
        if (self.vtable.light) |light| light(self.ctx, index, color);
    }

    pub fn playerAt(self: Device, index: usize, number: u8) void {
        if (self.vtable.player) |player| player(self.ctx, index, number);
    }

    pub fn motionAt(self: Device, index: usize, on: bool) void {
        if (self.vtable.motion) |motion| motion(self.ctx, index, on);
    }

    /// Where the controller the host knows by `handle` is in its list now.
    pub fn indexOf(self: Device, handle: u64) ?usize {
        for (0..self.count()) |index| if (self.id(index).handle == handle) return index;
        return null;
    }
};

/// What one request reached.
pub const Delivery = struct {
    /// Controllers the host had when it was asked.
    connected: u8 = 0,
    /// How many of them took it.
    delivered: u8 = 0,
};

/// Stop every controller the device has (Stop, a scene load).
pub fn silence(device: Device) void {
    for (0..device.count()) |index| _ = device.rumbleAt(index, .{});
}

/// **A device with no hardware behind it**: named controllers that remember
/// every call. It is what proves a host forwards a request, in the core tests
/// and in the `/input` sheet's pane test, without a pad on the desk.
pub const RecordingDevice = struct {
    /// Controllers "connected", by name.
    names: []const []const u8 = &.{ "Test Pad A", "Test Pad B" },
    /// Controllers that report no motors (index → true): what a pad without
    /// rumble answers.
    without_motors: [max_calls]bool = @splat(false),
    calls: [max_calls]Call = @splat(.{}),
    call_count: usize = 0,
    /// What each was told last, and how often anything but a rumble was told.
    feels: [max_told]trigger_feel.Pair = @splat(.{}),
    lights: [max_told]?pad_light.Color = @splat(null),
    players: [max_told]u8 = @splat(0),
    motion: [max_told]bool = @splat(false),
    told: usize = 0,

    pub const max_calls: usize = 64;
    pub const max_told: usize = max_pad;

    /// One forwarded call.
    pub const Call = struct {
        index: usize = 0,
        motors: Motors = .{},
    };

    pub fn device(self: *RecordingDevice) Device {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// The calls forwarded so far, oldest first.
    pub fn slice(self: *const RecordingDevice) []const Call {
        return self.calls[0..@min(self.call_count, max_calls)];
    }

    /// Forget the calls.
    pub fn clear(self: *RecordingDevice) void {
        self.call_count = 0;
    }

    const vtable = Device.VTable{ .count = countFn, .name = nameFn, .rumble = rumbleFn, .id = idFn, .feel = feelFn, .light = lightFn, .player = playerFn, .motion = motionFn };

    fn feelFn(ctx: *anyopaque, index: usize, pair: *const trigger_feel.Pair) void {
        from(ctx).told += 1;
        if (index < max_told) from(ctx).feels[index] = pair.*;
    }

    fn lightFn(ctx: *anyopaque, index: usize, color: ?pad_light.Color) void {
        from(ctx).told += 1;
        if (index < max_told) from(ctx).lights[index] = color;
    }

    fn playerFn(ctx: *anyopaque, index: usize, player: u8) void {
        from(ctx).told += 1;
        if (index < max_told) from(ctx).players[index] = player;
    }

    fn motionFn(ctx: *anyopaque, index: usize, on: bool) void {
        from(ctx).told += 1;
        if (index < max_told) from(ctx).motion[index] = on;
    }

    fn from(ctx: *anyopaque) *RecordingDevice {
        return @ptrCast(@alignCast(ctx));
    }

    /// Its name is who it is: a test that takes a name out of `names` and puts
    /// it back has unplugged that controller and plugged it in again.
    fn idFn(ctx: *anyopaque, index: usize) DeviceId {
        const self = from(ctx);
        if (index >= self.names.len) return .{};
        const hash = std.hash.Wyhash.hash(0, self.names[index]) | 1;
        return .{ .handle = hash, .key = hash };
    }

    fn countFn(ctx: *anyopaque) usize {
        return from(ctx).names.len;
    }

    fn nameFn(ctx: *anyopaque, index: usize, buffer: []u8) []const u8 {
        const self = from(ctx);
        if (index >= self.names.len) return buffer[0..0];
        const text = self.names[index];
        const length = @min(text.len, buffer.len);
        @memcpy(buffer[0..length], text[0..length]);
        return buffer[0..length];
    }

    fn rumbleFn(ctx: *anyopaque, index: usize, motors: Motors) bool {
        const self = from(ctx);
        if (index >= self.names.len) return false;
        if (index < max_calls and self.without_motors[index]) return false;
        if (self.call_count < max_calls) self.calls[self.call_count] = .{ .index = index, .motors = motors };
        self.call_count += 1;
        return true;
    }
};

test {
    _ = @import("haptics_tests.zig");
}
