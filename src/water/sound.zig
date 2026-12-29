//! **What wading sounds like** (docs/AUDIO.md → "Wading"), made and not recorded: a
//! leg that is drawn through the water, and something that falls in. The water that
//! is torn is a noise that falls; the air it closes over rings as it comes up, each
//! bubble at a note of its own that rises a little as it goes (Minnaert, "On musical
//! air-bubbles and the sounds of running water", 1933; van den Doel, "Physically
//! based models for liquid sounds", 2005).
const std = @import("std");
const synth = @import("../sound_design/synth.zig");

pub const Kind = enum {
    step,
    splash,

    /// The name the mixer keeps it by.
    pub fn clip(self: Kind) []const u8 {
        return switch (self) {
            .step => "water:step",
            .splash => "water:splash",
        };
    }

    fn seconds(self: Kind) f32 {
        return switch (self) {
            .step => 0.55,
            .splash => 1.3,
        };
    }
};

const Bubble = struct {
    from: usize,
    phase: f32 = 0,
    hertz: f32,
    /// How much of its note it gains a second.
    rises: f32,
    level: f32,
    falls: f32,
};

/// The samples of `kind`: mono, `synth.sample_rate` a second, the caller's.
pub fn render(allocator: std.mem.Allocator, kind: Kind) error{OutOfMemory}![]f32 {
    const out = try allocator.alloc(f32, @intFromFloat(kind.seconds() * synth.rate));
    var rng = synth.Rng.init(switch (kind) {
        .step => 71,
        .splash => 72,
    });
    var bubbles: [70]Bubble = undefined;
    const count: usize = if (kind == .step) 18 else bubbles.len;
    for (bubbles[0..count]) |*bubble| {
        // Small ones are many, and the first come up at once.
        const small = rng.unit();
        const hertz = if (kind == .step) 420 + 1900 * small * small else 240 + 2300 * small * small;
        const late = rng.unit();
        const last: f32 = if (kind == .step) 0.36 else 0.95;
        bubble.* = .{
            .from = @intFromFloat((0.02 + late * late * last) * synth.rate),
            .hertz = hertz,
            .rises = 0.4 + 1.6 * rng.unit(),
            .level = (if (kind == .step) @as(f32, 0.075) else 0.09) * (0.3 + 0.7 * rng.unit()),
            // A large one rings longer.
            .falls = synth.decayFactor(14.0 / hertz),
        };
    }
    var torn: synth.Filter = .{};
    var body: synth.Filter = .{};
    const length: f32 = @floatFromInt(out.len);
    for (out, 0..) |*sample, index| {
        const at = @as(f32, @floatFromInt(index)) / synth.rate;
        if (index % 64 == 0) {
            const gone = at / kind.seconds();
            torn.tune(if (kind == .step) 2600 - 1700 * gone else 5200 - 4300 * @min(gone * 1.6, 1), 1.1);
            body.tune(if (kind == .step) 420 else 330, 0.9);
        }
        const noise = rng.signed();
        const rise = @min(at / (if (kind == .step) @as(f32, 0.09) else 0.006), 1);
        const fall = synth.pow2(-at / (if (kind == .step) @as(f32, 0.09) else 0.14));
        const loud: f32 = if (kind == .step) 0.34 else 0.75;
        var sum = (torn.process(noise).band * 0.8 + body.process(noise).band * 0.9) * rise * fall * loud;
        for (bubbles[0..count]) |*bubble| {
            if (index < bubble.from or bubble.level < 1e-4) continue;
            sum += synth.sine(bubble.phase) * bubble.level;
            bubble.phase += bubble.hertz / synth.rate;
            bubble.phase -= @floor(bubble.phase);
            bubble.hertz *= 1 + bubble.rises / synth.rate;
            bubble.level *= bubble.falls;
        }
        // Nothing is cut off at its end.
        const left = (length - @as(f32, @floatFromInt(index))) / (0.05 * synth.rate);
        sample.* = std.math.clamp(sum * @min(left, 1), -1, 1);
    }
    return out;
}

test "wading sounds: each is heard at once, dies away, and is the same every time" {
    for (std.enums.values(Kind)) |kind| {
        const once = try render(std.testing.allocator, kind);
        defer std.testing.allocator.free(once);
        const again = try render(std.testing.allocator, kind);
        defer std.testing.allocator.free(again);
        try std.testing.expectEqualSlices(f32, once, again);
        const third = once.len / 3;
        const loud = level(once[0..third]);
        const quiet = level(once[once.len - third ..]);
        errdefer std.debug.print("\n[wading] {s}: {d:.4}, then {d:.4}\n", .{ @tagName(kind), loud, quiet });
        try std.testing.expect(loud > 0.02 and loud < 0.4);
        try std.testing.expect(quiet < loud * 0.5);
        try std.testing.expect(@abs(once[once.len - 1]) < 0.01);
    }
}

fn level(samples: []const f32) f32 {
    var sum: f32 = 0;
    for (samples) |sample| sum += sample * sample;
    return @sqrt(sum / @as(f32, @floatFromInt(samples.len)));
}
