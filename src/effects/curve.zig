//! **What changes over time in an effect** (docs/EFFECTS.md -> "Numbers,
//! curves and colours"): a range a particle picks from, a curve and a
//! gradient, with the arithmetic that reads them.
//!
//! Pure data and arithmetic: the CPU simulation, the tables the GPU reads and
//! the file format all use these three.
const std = @import("std");

/// The most keys a curve or a gradient holds.
pub const max_keys = 12;
/// How many samples a curve is read at when it is baked into a table. The
/// shaders read the table with a straight line between two samples.
pub const table_size = 32;

/// A number each particle picks for itself, between two ends. One number is
/// both ends.
pub const Range = struct {
    low: f32 = 0,
    high: f32 = 0,

    /// The same number for everybody.
    pub fn one(value: f32) Range {
        return .{ .low = value, .high = value };
    }

    pub fn between(low: f32, high: f32) Range {
        return .{ .low = low, .high = high };
    }

    /// The value `share` of the way along (0..1).
    pub fn at(self: Range, share: f32) f32 {
        return self.low + (self.high - self.low) * share;
    }

    pub fn middle(self: Range) f32 {
        return self.at(0.5);
    }

    pub fn times(self: Range, factor: f32) Range {
        return .{ .low = self.low * factor, .high = self.high * factor };
    }

    pub fn eql(self: Range, other: Range) bool {
        return self.low == other.low and self.high == other.high;
    }
};

/// One point of a curve.
pub const Key = struct {
    at: f32 = 0,
    value: f32 = 0,
};

/// **A number over a life or a time**, 0..1 along. Between its keys it runs
/// smoothly and never past them (a monotone cubic), so `[0, 1, 0]` is a hump
/// and a flat stretch stays flat. Two keys at one place are a jump.
pub const Curve = struct {
    keys: [max_keys]Key = @splat(.{}),
    count: u8 = 0,

    /// The same number all along.
    pub fn flat(value: f32) Curve {
        var self: Curve = .{ .count = 1 };
        self.keys[0] = .{ .at = 0, .value = value };
        return self;
    }

    /// Values spread evenly over 0..1.
    pub fn even(values: []const f32) Curve {
        var self: Curve = .{};
        const count = @min(values.len, max_keys);
        for (values[0..count], 0..) |value, index| {
            const along: f32 = if (count > 1) @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(count - 1)) else 0;
            self.keys[index] = .{ .at = along, .value = value };
        }
        self.count = @intCast(count);
        return self;
    }

    pub fn slice(self: *const Curve) []const Key {
        return self.keys[0..self.count];
    }

    /// Whether it is one number all along, and which.
    pub fn constant(self: *const Curve) ?f32 {
        if (self.count == 0) return 0;
        const first = self.keys[0].value;
        for (self.slice()) |key| if (key.value != first) return null;
        return first;
    }

    /// The highest value of any key: what a curve never goes above.
    pub fn highest(self: *const Curve) f32 {
        var best: f32 = if (self.count == 0) 0 else self.keys[0].value;
        for (self.slice()) |key| best = @max(best, key.value);
        return best;
    }

    /// The value `along` (0..1).
    pub fn sample(self: *const Curve, along: f32) f32 {
        const keys = self.slice();
        if (keys.len == 0) return 0;
        if (!(along > keys[0].at)) return keys[0].value;
        const last = keys[keys.len - 1];
        if (along >= last.at) return last.value;
        var index: usize = 0;
        while (index + 2 < keys.len and along >= keys[index + 1].at) index += 1;
        const from = keys[index];
        const to = keys[index + 1];
        const width = to.at - from.at;
        if (!(width > 0)) return to.value;
        const share = (along - from.at) / width;
        const start = tangent(keys, index) * width;
        const end = tangent(keys, index + 1) * width;
        const squared = share * share;
        const cubed = squared * share;
        return (2 * cubed - 3 * squared + 1) * from.value +
            (cubed - 2 * squared + share) * start +
            (3 * squared - 2 * cubed) * to.value +
            (cubed - squared) * end;
    }

    /// The area under it, 0..1 along: what a rate that follows it emits, as a
    /// share of its full rate.
    pub fn area(self: *const Curve) f32 {
        var total: f32 = 0;
        const steps = 64;
        for (0..steps) |step| total += self.sample((@as(f32, @floatFromInt(step)) + 0.5) / steps);
        return total / steps;
    }

    pub fn times(self: Curve, factor: f32) Curve {
        var out = self;
        for (out.keys[0..out.count]) |*key| key.value *= factor;
        return out;
    }

    /// Fill `out` with samples spread evenly over 0..1.
    pub fn bake(self: *const Curve, out: *[table_size]f32) void {
        for (out, 0..) |*slot, index| slot.* = self.sample(@as(f32, @floatFromInt(index)) / (table_size - 1));
    }

    pub fn eql(self: *const Curve, other: *const Curve) bool {
        if (self.count != other.count) return false;
        for (self.slice(), other.slice()) |left, right| {
            if (left.at != right.at or left.value != right.value) return false;
        }
        return true;
    }
};

/// The slope a monotone cubic takes through key `index` (Fritsch and
/// Carlson's method, the harmonic mean of the slopes beside it): 0 at a peak
/// or a dip, so a curve never swings past its keys.
fn tangent(keys: []const Key, index: usize) f32 {
    const before: ?f32 = if (index == 0) null else slope(keys[index - 1], keys[index]);
    const after: ?f32 = if (index + 1 >= keys.len) null else slope(keys[index], keys[index + 1]);
    const left = before orelse return after orelse 0;
    const right = after orelse return left;
    if (left * right <= 0) return 0;
    return 2 * left * right / (left + right);
}

fn slope(from: Key, to: Key) f32 {
    const width = to.at - from.at;
    if (!(width > 0)) return 0;
    return (to.value - from.value) / width;
}

/// A colour as light: red, green, blue (linear, and past 1 for something
/// brighter than white paper) and how solid it is.
pub const Color = [4]f32;

pub const white: Color = .{ 1, 1, 1, 1 };

/// The brightest that red, green and blue get in any field of a file.
pub const brightest_light = 64;

/// One stop of a gradient.
pub const ColorKey = struct {
    at: f32 = 0,
    color: Color = white,
};

/// **A colour over a life or a time**, 0..1 along, straight between stops.
pub const Gradient = struct {
    keys: [max_keys]ColorKey = @splat(.{}),
    count: u8 = 0,

    pub fn flat(color: Color) Gradient {
        var self: Gradient = .{ .count = 1 };
        self.keys[0] = .{ .at = 0, .color = color };
        return self;
    }

    /// Colours spread evenly over 0..1.
    pub fn even(colors: []const Color) Gradient {
        var self: Gradient = .{};
        const count = @min(colors.len, max_keys);
        for (colors[0..count], 0..) |color, index| {
            const along: f32 = if (count > 1) @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(count - 1)) else 0;
            self.keys[index] = .{ .at = along, .color = color };
        }
        self.count = @intCast(count);
        return self;
    }

    pub fn slice(self: *const Gradient) []const ColorKey {
        return self.keys[0..self.count];
    }

    /// The colour `along` (0..1); white when there is no stop at all.
    pub fn sample(self: *const Gradient, along: f32) Color {
        const keys = self.slice();
        if (keys.len == 0) return white;
        if (!(along > keys[0].at)) return keys[0].color;
        const last = keys[keys.len - 1];
        if (along >= last.at) return last.color;
        var index: usize = 0;
        while (index + 2 < keys.len and along >= keys[index + 1].at) index += 1;
        const from = keys[index];
        const to = keys[index + 1];
        const width = to.at - from.at;
        if (!(width > 0)) return to.color;
        const share = (along - from.at) / width;
        var out: Color = undefined;
        for (&out, from.color, to.color) |*lane, low, high| lane.* = low + (high - low) * share;
        return out;
    }

    pub fn bake(self: *const Gradient, out: *[table_size]Color) void {
        for (out, 0..) |*slot, index| slot.* = self.sample(@as(f32, @floatFromInt(index)) / (table_size - 1));
    }

    /// Every stop turned the way `from` is turned into `to` (`recolor`).
    pub fn recolored(self: Gradient, from: Color, to: Color, most: f32) Gradient {
        var out = self;
        for (out.keys[0..out.count]) |*key| key.color = recolor(key.color, from, to, most);
        return out;
    }

    pub fn eql(self: *const Gradient, other: *const Gradient) bool {
        if (self.count != other.count) return false;
        for (self.slice(), other.slice()) |left, right| {
            if (left.at != right.at or !std.mem.eql(f32, &left.color, &right.color)) return false;
        }
        return true;
    }
};

// ─── Colours ─────────────────────────────────────────────────────────────────

/// One sRGB channel (0..1) as light.
pub fn linearOf(encoded: f32) f32 {
    if (encoded <= 0.04045) return encoded / 12.92;
    return std.math.pow(f32, (encoded + 0.055) / 1.055, 2.4);
}

/// One channel of light as sRGB (0..1); past 1 stays past 1.
pub fn encodedOf(linear: f32) f32 {
    if (linear <= 0.0031308) return linear * 12.92;
    return 1.055 * std.math.pow(f32, linear, 1.0 / 2.4) - 0.055;
}

/// `#rgb`, `#rrggbb` or `#rrggbbaa` as light; null for anything else.
pub fn parseHex(text: []const u8) ?Color {
    if (text.len == 0 or text[0] != '#') return null;
    const digits = text[1..];
    var channels: [4]u8 = .{ 0, 0, 0, 255 };
    switch (digits.len) {
        3, 4 => for (digits, 0..) |digit, index| {
            const nibble = std.fmt.charToDigit(digit, 16) catch return null;
            channels[index] = nibble * 17;
        },
        6, 8 => for (0..digits.len / 2) |index| {
            const high = std.fmt.charToDigit(digits[index * 2], 16) catch return null;
            const low = std.fmt.charToDigit(digits[index * 2 + 1], 16) catch return null;
            channels[index] = high * 16 + low;
        },
        else => return null,
    }
    var out: Color = undefined;
    for (out[0..3], channels[0..3]) |*lane, channel| lane.* = linearOf(@as(f32, @floatFromInt(channel)) / 255.0);
    out[3] = @as(f32, @floatFromInt(channels[3])) / 255.0;
    return out;
}

/// The colour nearest to `color` that `#rrggbb` can say, as solid as it is.
pub fn nearestHex(color: Color) Color {
    var out = color;
    for (out[0..3]) |*lane| lane.* = linearOf(@round(encodedOf(std.math.clamp(lane.*, 0, 1)) * 255) / 255);
    return out;
}

/// `color` as `#rrggbb` (`#rrggbbaa` when it is not solid), or null when no
/// such text reads back as this colour (light past 1, or between two steps).
pub fn hexOf(color: Color, buffer: *[9]u8) ?[]const u8 {
    var channels: [4]u8 = undefined;
    for (color[0..3], channels[0..3]) |lane, *channel| {
        if (!(lane >= 0 and lane <= 1)) return null;
        channel.* = @intFromFloat(@round(encodedOf(lane) * 255));
    }
    if (!(color[3] >= 0 and color[3] <= 1)) return null;
    channels[3] = @intFromFloat(@round(color[3] * 255));
    const text = if (channels[3] == 255)
        std.fmt.bufPrint(buffer, "#{x:0>2}{x:0>2}{x:0>2}", .{ channels[0], channels[1], channels[2] }) catch return null
    else
        std.fmt.bufPrint(buffer, "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ channels[0], channels[1], channels[2], channels[3] }) catch return null;
    const again = parseHex(text) orelse return null;
    for (again, color) |left, right| if (@abs(left - right) > 1e-4) return null;
    return text;
}

/// A colour by lightness and two opponent axes (Oklab, B. Ottosson 2020):
/// turning the two axes changes the hue and leaves how light it looks.
const Lab = [3]f32;

fn labOf(color: [3]f32) Lab {
    const long = std.math.cbrt(@max(0.4122214708 * color[0] + 0.5363325363 * color[1] + 0.0514459929 * color[2], 0));
    const medium = std.math.cbrt(@max(0.2119034982 * color[0] + 0.6806995451 * color[1] + 0.1073969566 * color[2], 0));
    const short = std.math.cbrt(@max(0.0883024619 * color[0] + 0.2817188376 * color[1] + 0.6299787005 * color[2], 0));
    return .{
        0.2104542553 * long + 0.7936177850 * medium - 0.0040720468 * short,
        1.9779984951 * long - 2.4285922050 * medium + 0.4505937099 * short,
        0.0259040371 * long + 0.7827717662 * medium - 0.8086757660 * short,
    };
}

fn lightOf(lab: Lab) [3]f32 {
    const long = lab[0] + 0.3963377774 * lab[1] + 0.2158037573 * lab[2];
    const medium = lab[0] - 0.1055613458 * lab[1] - 0.0638541728 * lab[2];
    const short = lab[0] - 0.0894841775 * lab[1] - 1.2914855480 * lab[2];
    const l3 = long * long * long;
    const m3 = medium * medium * medium;
    const s3 = short * short * short;
    return .{
        @max(4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3, 0),
        @max(-1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3, 0),
        @max(-0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3, 0),
    };
}

/// **`color` turned the way `from` is turned into `to`.** An effect says which
/// of its colours is the main one (`from`, a colour setting's own value); a
/// game picks another, and every colour the setting drives moves with it: the
/// main one becomes exactly `to`, a white core stays white, a dark edge stays
/// dark. How solid it is stays its own, times `to`'s share of `from`'s. From
/// nearly black the way is a long one: no colour gets brighter than `most`,
/// which is as bright as its field may be.
pub fn recolor(color: Color, from: Color, to: Color, most: f32) Color {
    if (std.mem.eql(f32, &from, &to)) return color;
    const solid = std.math.clamp(if (from[3] > 1e-4) color[3] * to[3] / from[3] else color[3], 0, 1);
    // Not a hair beside it: white has to be white in a file.
    const is_main = std.mem.eql(f32, color[0..3], from[0..3]);
    if (is_main and @max(to[0], @max(to[1], to[2])) <= most) return .{ to[0], to[1], to[2], solid };
    const brightest = @max(@max(color[0], color[1]), @max(color[2], 1));
    const own = labOf(.{ color[0] / brightest, color[1] / brightest, color[2] / brightest });
    const start = labOf(from[0..3].*);
    const goal = labOf(to[0..3].*);
    const lightness = if (start[0] > 1e-4) goal[0] / start[0] else 1;
    var lab: Lab = .{ own[0] * lightness, own[1], own[2] };
    const chroma = start[1] * start[1] + start[2] * start[2];
    if (chroma > 1e-6) {
        // The turn and stretch that takes the main colour's hue to the new one's.
        const along = (goal[1] * start[1] + goal[2] * start[2]) / chroma;
        const across = (goal[2] * start[1] - goal[1] * start[2]) / chroma;
        lab[1] = own[1] * along - own[2] * across;
        lab[2] = own[1] * across + own[2] * along;
    } else {
        // A grey main colour has no hue to turn: the new hue is laid over it.
        const share = if (start[0] > 1e-4) own[0] / start[0] else 0;
        lab[1] += goal[1] * share;
        lab[2] += goal[2] * share;
    }
    const light = lightOf(lab);
    const highest = @max(light[0], @max(light[1], light[2])) * brightest;
    const scale = if (highest > most) brightest * most / highest else brightest;
    var out: Color = .{ 0, 0, 0, solid };
    for (out[0..3], light) |*lane, own_light| lane.* = @min(own_light * scale, most);
    return out;
}

/// How many degrees lie between the hues of two colours. What is nearly grey
/// has none.
pub fn huesApart(one: Color, other: Color) ?f32 {
    const left = labOf(one[0..3].*);
    const right = labOf(other[0..3].*);
    const strong: [2]f32 = .{ std.math.hypot(left[1], left[2]), std.math.hypot(right[1], right[2]) };
    if (@min(strong[0], strong[1]) < 0.06) return null;
    const cosine = (left[1] * right[1] + left[2] * right[2]) / (strong[0] * strong[1]);
    return std.math.radiansToDegrees(std.math.acos(std.math.clamp(cosine, -1, 1)));
}

/// Whether `one` is a shade of `other`: paler or darker, of about the same
/// hue. What is nearly grey is a shade of nothing.
pub fn isShadeOf(one: Color, other: Color) bool {
    return if (huesApart(one, other)) |degrees| degrees < 25 else false;
}

/// The colour halfway from `one` to `other`: white makes blue pale, and green
/// makes yellow lime.
pub fn between(one: Color, other: Color) Color {
    const left = labOf(one[0..3].*);
    const right = labOf(other[0..3].*);
    var middle: Lab = undefined;
    for (&middle, left, right) |*lane, from, to| lane.* = (from + to) / 2;
    const light = lightOf(middle);
    return nearestHex(.{ light[0], light[1], light[2], (one[3] + other[3]) / 2 });
}

test {
    _ = @import("curve_tests.zig");
}
