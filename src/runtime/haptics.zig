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
//! - **`Rumble`** — the request: two motor strengths `0 … 1`, a duration, and
//!   which controller. `problem` says what is wrong with one, in words `check`,
//!   the op and a Lua error share.
//! - **`parseText`** — the `value` column of a `rumble` reaction row:
//!   `""`, `"0.8"`, `"1, 0.3"` or `"1, 0.3, 0.5"` (low, high, seconds — the same
//!   order `zigame.input.rumble` takes its arguments in).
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

    /// What is wrong with a request, or null when nothing is.
    pub const Problem = enum {
        low_out_of_range,
        high_out_of_range,
        seconds_out_of_range,
        pad_out_of_range,
        player_out_of_range,
        both_named,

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
            };
        }
    };

    /// The first thing wrong with this request, or null. NaN and infinities
    /// are out of range by construction (every comparison with them is false).
    pub fn problem(self: Rumble) ?Problem {
        if (!inUnit(self.low)) return .low_out_of_range;
        if (!inUnit(self.high)) return .high_out_of_range;
        if (!(self.seconds >= 0 and self.seconds <= max_seconds)) return .seconds_out_of_range;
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
        return self.seconds == 0 or (self.low == 0 and self.high == 0);
    }

    /// What a device is actually handed: SDL's motor levels and milliseconds.
    pub fn motors(self: Rumble) Motors {
        if (self.isStop()) return .{};
        return .{
            .low = level(self.low),
            .high = level(self.high),
            .duration_ms = @intFromFloat(@round(std.math.clamp(self.seconds, 0, max_seconds) * 1000)),
        };
    }
};

fn inUnit(value: f32) bool {
    return value >= 0 and value <= 1;
}

/// The three numbers a controller's rumble call takes (`SDL_RumbleGamepad`):
/// each motor `0 … 0xFFFF` and a duration. The all-zero value stops a rumble.
pub const Motors = struct {
    low: u16 = 0,
    high: u16 = 0,
    duration_ms: u32 = 0,
};

/// A strength `0 … 1` as a motor level `0 … 0xFFFF`, rounded, clamped.
pub fn level(strength: f32) u16 {
    const clamped = if (strength >= 0) @min(strength, 1) else 0;
    return @intFromFloat(@round(clamped * 65535.0));
}

// ─── The `value` column of a `rumble` reaction row ─────────────────────────

pub const ParseError = error{
    /// More than three numbers, or something that is not a number.
    NotNumbers,
};

/// **A reaction row's value, as a request.** The same order the Lua call takes
/// its arguments in, missing trailing ones defaulted:
///
/// ```zig
/// _ = try haptics.parseText("");            // both motors 0.5 for 0.25 s
/// _ = try haptics.parseText("0.8");         // both motors 0.8
/// _ = try haptics.parseText("1, 0.3");      // low 1, high 0.3
/// _ = try haptics.parseText("1, 0.3, 0.5"); // …for half a second
/// ```
///
/// Only the SHAPE is checked here; `Rumble.problem` says whether the numbers
/// are in range, so a row and a script call are judged by one rule.
pub fn parseText(text: []const u8) ParseError!Rumble {
    var numbers: [3]f32 = undefined;
    var count: usize = 0;
    var parts = std.mem.tokenizeAny(u8, text, ", \t");
    while (parts.next()) |part| {
        if (count == numbers.len) return error.NotNumbers;
        numbers[count] = std.fmt.parseFloat(f32, part) catch return error.NotNumbers;
        count += 1;
    }
    var out = Rumble{};
    switch (count) {
        0 => {},
        1 => {
            out.low = numbers[0];
            out.high = numbers[0];
        },
        2 => {
            out.low = numbers[0];
            out.high = numbers[1];
        },
        else => {
            out.low = numbers[0];
            out.high = numbers[1];
            out.seconds = numbers[2];
        },
    }
    return out;
}

// ─── The trace row ─────────────────────────────────────────────────────────

/// Who asked. Part of the trace row so "did the ROW fire, or my script?" has
/// an answer.
pub const Source = enum { reaction, script, op };

/// Longest detail `writeDetail` produces (well inside the event ring's 176).
pub const max_detail_len: usize = 144;

/// **The `rumble` row's detail object** — the values asked for, who asked, and
/// whether the project's switch (`input.haptics`) turned it into a no-op.
/// Nothing in it depends on hardware, so two runs of the same game write the
/// same rows whether or not a controller is plugged in.
pub fn writeDetail(buffer: *[max_detail_len]u8, rumble: Rumble, source: Source, muted: bool) []const u8 {
    var pad_text: [4]u8 = undefined;
    const pad = if (rumble.pad) |number| std.fmt.bufPrint(&pad_text, "{d}", .{number}) catch "null" else "null";
    // Only when it says: a one-player game's rows read as they always did.
    var player_text: [16]u8 = undefined;
    const player = if (rumble.player) |number| std.fmt.bufPrint(&player_text, "\"player\":{d},", .{number}) catch "" else "";
    return std.fmt.bufPrint(buffer, "{{\"low\":{d},\"high\":{d},\"seconds\":{d},\"pad\":{s},{s}\"from\":\"{s}\",\"muted\":{}}}", .{
        rumble.low,
        rumble.high,
        rumble.seconds,
        pad,
        player,
        @tagName(source),
        muted,
    }) catch "{}";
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
    }, fixed.allocator(), text, .{ .ignore_unknown_fields = true }) catch return null;
    return .{
        .low = parsed.low,
        .high = parsed.high,
        .seconds = parsed.seconds,
        .pad = parsed.pad,
        .player = parsed.player,
        .from = std.meta.stringToEnum(Source, parsed.from) orelse .op,
        .muted = parsed.muted,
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

    pub const max_calls: usize = 64;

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

    const vtable = Device.VTable{ .count = countFn, .name = nameFn, .rumble = rumbleFn, .id = idFn };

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
