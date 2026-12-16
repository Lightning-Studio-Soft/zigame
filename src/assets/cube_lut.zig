//! Adobe `.cube` colour LUTs (docs/RENDERING.md → "Stylized post" → "LUT
//! grading"): the text format every grading tool exports, read into a
//! `size`³ table of linear RGB the composite pass samples as a 3D texture.
//!
//! ```
//! TITLE "warm"
//! LUT_3D_SIZE 33
//! DOMAIN_MIN 0.0 0.0 0.0
//! DOMAIN_MAX 1.0 1.0 1.0
//! 0.0 0.0 0.0
//! 0.031 0.0 0.0
//! ...            (size³ rows, red varying fastest, then green, then blue)
//! ```
//!
//! Core tier, no GPU: `parse` is what `zigame check` runs over a
//! `PostProcess.lut`, `sample` is the CPU twin of the shader's trilinear
//! fetch, and `toRgba8` is the bytes the renderer uploads. Bounded like every
//! reader of a stranger's file: a size past `max_size`, a short table or a
//! number that is not one is a `ParseError` with its line.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The largest `LUT_3D_SIZE` read (65³ = 274,625 entries, 3 MB of floats).
pub const max_size: u32 = 65;
/// The largest `.cube` file read.
pub const max_bytes: usize = 16 * 1024 * 1024;

pub const ParseError = error{
    /// No `LUT_3D_SIZE` line, or one outside 2..`max_size`.
    InvalidSize,
    /// A 1D LUT (`LUT_1D_SIZE`): not read.
    Unsupported,
    /// A row that is not three numbers, or a keyword's value that is not.
    InvalidRow,
    /// Fewer rows than `size`³.
    Truncated,
    OutOfMemory,
};

/// What went wrong, and on which line (1-based; 0 when the whole file is).
pub const Diag = struct {
    line: usize = 0,
    buffer: [128]u8 = undefined,
    length: usize = 0,

    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.length];
    }

    fn set(self: *Diag, line: usize, comptime fmt: []const u8, args: anytype) void {
        self.line = line;
        const written = std.fmt.bufPrint(&self.buffer, fmt, args) catch return;
        self.length = written.len;
    }
};

/// A parsed LUT: `size`³ entries of linear RGB, red varying fastest.
pub const Lut = struct {
    size: u32,
    /// `size * size * size * 3` floats.
    rgb: []f32,
    domain_min: [3]f32 = .{ 0, 0, 0 },
    domain_max: [3]f32 = .{ 1, 1, 1 },
    allocator: Allocator,

    pub fn deinit(self: *Lut) void {
        self.allocator.free(self.rgb);
        self.* = undefined;
    }

    /// The entry at integer coordinates.
    pub fn at(self: *const Lut, red: u32, green: u32, blue: u32) [3]f32 {
        const index = (@as(usize, blue) * self.size * self.size + @as(usize, green) * self.size + red) * 3;
        return .{ self.rgb[index], self.rgb[index + 1], self.rgb[index + 2] };
    }

    /// Trilinear lookup of an input colour (each channel clamped into the
    /// domain): the CPU twin of the composite pass's 3D texture sample.
    pub fn sample(self: *const Lut, input: [3]f32) [3]f32 {
        var coords: [3]f32 = undefined;
        for (0..3) |channel| {
            const span = self.domain_max[channel] - self.domain_min[channel];
            const raw = if (std.math.isFinite(span) and span > 0) (input[channel] - self.domain_min[channel]) / span else 0;
            const unit: f32 = if (std.math.isFinite(raw))
                std.math.clamp(raw, 0.0, 1.0)
            else if (std.math.isNan(raw))
                0.0
            else if (raw > 0)
                1.0
            else
                0.0;
            coords[channel] = unit * @as(f32, @floatFromInt(self.size - 1));
        }
        var low: [3]u32 = undefined;
        var frac: [3]f32 = undefined;
        for (0..3) |channel| {
            const floor = @floor(coords[channel]);
            low[channel] = @intFromFloat(floor);
            if (low[channel] >= self.size - 1) {
                low[channel] = self.size - 2;
                frac[channel] = 1;
            } else {
                frac[channel] = coords[channel] - floor;
            }
        }
        var out: [3]f32 = .{ 0, 0, 0 };
        for (0..8) |corner| {
            const dr: u32 = @intCast(corner & 1);
            const dg: u32 = @intCast((corner >> 1) & 1);
            const db: u32 = @intCast((corner >> 2) & 1);
            const weight = (if (dr == 1) frac[0] else 1 - frac[0]) * (if (dg == 1) frac[1] else 1 - frac[1]) * (if (db == 1) frac[2] else 1 - frac[2]);
            const entry = self.at(low[0] + dr, low[1] + dg, low[2] + db);
            for (0..3) |channel| out[channel] += entry[channel] * weight;
        }
        return out;
    }

    /// The table as RGBA8 bytes in texture order (x = red, y = green, z =
    /// blue), what the renderer uploads as a `size`³ 3D texture. Caller frees.
    pub fn toRgba8(self: *const Lut, allocator: Allocator) error{OutOfMemory}![]u8 {
        const entries = @as(usize, self.size) * self.size * self.size;
        const out = try allocator.alloc(u8, entries * 4);
        for (0..entries) |entry| {
            for (0..3) |channel| {
                const value = std.math.clamp(self.rgb[entry * 3 + channel], 0.0, 1.0);
                out[entry * 4 + channel] = @intFromFloat(@round(value * 255.0));
            }
            out[entry * 4 + 3] = 255;
        }
        return out;
    }
};

/// Parse a `.cube` file. `diag`, when given, says what was wrong and where.
pub fn parse(allocator: Allocator, text: []const u8, diag: ?*Diag) ParseError!Lut {
    if (text.len > max_bytes) {
        if (diag) |out| out.set(0, ".cube file exceeds {d} bytes", .{max_bytes});
        return error.InvalidSize;
    }
    var size: ?u32 = null;
    var domain_min: [3]f32 = .{ 0, 0, 0 };
    var domain_max: [3]f32 = .{ 1, 1, 1 };
    var rgb: std.ArrayList(f32) = .empty;
    errdefer rgb.deinit(allocator);
    var expected: usize = 0;
    var line_number: usize = 0;
    var lines = std.mem.splitAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        line_number += 1;
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "TITLE")) continue;
        if (std.mem.startsWith(u8, line, "LUT_1D_SIZE")) {
            if (diag) |out| out.set(line_number, "a 1D LUT (LUT_1D_SIZE); only LUT_3D_SIZE is read", .{});
            return error.Unsupported;
        }
        if (std.mem.startsWith(u8, line, "LUT_3D_SIZE")) {
            if (size != null) {
                if (diag) |out| out.set(line_number, "duplicate LUT_3D_SIZE line", .{});
                return error.InvalidSize;
            }
            const value = std.mem.trim(u8, line["LUT_3D_SIZE".len..], " \t");
            const parsed = std.fmt.parseInt(u32, value, 10) catch {
                if (diag) |out| out.set(line_number, "LUT_3D_SIZE is not a whole number: \"{s}\"", .{value});
                return error.InvalidSize;
            };
            if (parsed < 2 or parsed > max_size) {
                if (diag) |out| out.set(line_number, "LUT_3D_SIZE {d} is outside 2..{d}", .{ parsed, max_size });
                return error.InvalidSize;
            }
            size = parsed;
            expected = @as(usize, parsed) * parsed * parsed;
            // Pre-size only up to what the file's length could possibly hold
            // (each row is at least 5 bytes: "0 0 0"), so a tiny header-only
            // file claiming LUT_3D_SIZE 65 never allocates 3 MiB up front.
            try rgb.ensureTotalCapacity(allocator, @min(expected * 3, (text.len / 5 + 1) * 3));
            continue;
        }
        if (std.mem.startsWith(u8, line, "DOMAIN_MIN")) {
            domain_min = try triple(line["DOMAIN_MIN".len..], line_number, diag);
            continue;
        }
        if (std.mem.startsWith(u8, line, "DOMAIN_MAX")) {
            domain_max = try triple(line["DOMAIN_MAX".len..], line_number, diag);
            continue;
        }
        if (size == null) {
            if (diag) |out| out.set(line_number, "a colour row before LUT_3D_SIZE", .{});
            return error.InvalidSize;
        }
        if (rgb.items.len >= expected * 3) continue; // Extra rows are ignored.
        const row = try triple(line, line_number, diag);
        try rgb.appendSlice(allocator, &row);
    }
    const found = size orelse {
        if (diag) |out| out.set(0, "no LUT_3D_SIZE line", .{});
        return error.InvalidSize;
    };
    if (rgb.items.len < expected * 3) {
        if (diag) |out| out.set(line_number, "{d} colour rows, LUT_3D_SIZE {d} needs {d}", .{ rgb.items.len / 3, found, expected });
        return error.Truncated;
    }
    return .{ .size = found, .rgb = try rgb.toOwnedSlice(allocator), .domain_min = domain_min, .domain_max = domain_max, .allocator = allocator };
}

/// Three floats separated by blanks.
fn triple(text: []const u8, line_number: usize, diag: ?*Diag) ParseError![3]f32 {
    var out: [3]f32 = undefined;
    var fields = std.mem.tokenizeAny(u8, text, " \t");
    for (&out) |*value| {
        const field = fields.next() orelse {
            if (diag) |report| report.set(line_number, "expected three numbers: \"{s}\"", .{std.mem.trim(u8, text, " \t")});
            return error.InvalidRow;
        };
        value.* = std.fmt.parseFloat(f32, field) catch {
            if (diag) |report| report.set(line_number, "not a number: \"{s}\"", .{field});
            return error.InvalidRow;
        };
        if (!std.math.isFinite(value.*)) {
            if (diag) |report| report.set(line_number, "not a finite number: \"{s}\"", .{field});
            return error.InvalidRow;
        }
    }
    if (fields.next() != null) {
        if (diag) |report| report.set(line_number, "more than three numbers: \"{s}\"", .{std.mem.trim(u8, text, " \t")});
        return error.InvalidRow;
    }
    return out;
}

test {
    _ = @import("cube_lut_tests.zig");
}
