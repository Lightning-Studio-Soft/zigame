//! **Where an emitter's particles are and how much they cover**, on average: a
//! few of them live once, in long steps, when an effect is made ready. What
//! drawing it takes from where a camera stands is guessed from that
//! (`gpu/effects_meter.zig`): how far it can get says little, for one spark
//! gets far and the smoke stays.
const std = @import("std");
const params_mod = @import("params.zig");
const sim = @import("sim.zig");
const definition_mod = @import("definition.zig");

const Particle = params_mod.Particle;

/// How many live, and in how many steps.
const count = 16;
const steps = 24;
/// A model is about as large as a person: how high its middle is, and how far
/// from it what starts on it is.
const model_high = 0.9;
const model_wide = 0.7;

pub const Extent = struct {
    /// The middle of what is drawn, in the effect's own directions and metres,
    /// and how far from it that lies along each axis: a box evenly full.
    middle: [3]f32 = .{ 0, 0, 0 },
    wide: f32 = 0,
    /// The same of where they end.
    end: [3]f32 = .{ 0, 0, 0 },
    end_wide: f32 = 0,
    /// How wide one is; the large ones count for more, as they do in what
    /// drawing them takes.
    across: f32 = 0,
    /// Square metres one of its places covers, the time nobody lives there
    /// counted too.
    covers: f32 = 0,

    /// The extent of what `emitter` starts from particles that have this one:
    /// where they are, or where they end.
    pub fn below(self: *const Extent, above: *const Extent, on: definition_mod.EventKind) Extent {
        const at_end = on == .death or on == .hit;
        const from = if (at_end) above.end else above.middle;
        const wide = if (at_end) above.end_wide else above.wide;
        var out = self.*;
        for (&out.middle, &out.end, from) |*middle, *end, lane| {
            middle.* += lane;
            end.* += lane;
        }
        out.wide = std.math.hypot(out.wide, wide);
        out.end_wide = std.math.hypot(out.end_wide, wide);
        return out;
    }

    /// Of what `emitter`, which has `table`, sends out by itself.
    pub fn of(emitter: *const params_mod.Emitter, table: *const params_mod.Table) Extent {
        var own = emitter.*;
        own.places = .{ 0, count, 0, emitter.places[3] };
        own.parent = @splat(0);
        own.contact[2] = 0;
        const longest = @max(emitter.speed_life[3], params_mod.step_seconds);
        const seconds = longest / steps;
        var step: params_mod.Step = .{ .velocity = .{ 0, 0, 0, seconds }, .birth = .{ 0, count, 0, 0 } };
        var particles: [count]Particle = @splat(.{});
        var drawn: Cloud = .{};
        var ends: Cloud = .{};
        var widths: f32 = 0;
        for (0..steps) |number| {
            step.before[3] = seconds * @as(f32, @floatFromInt(number));
            const lived = particles;
            sim.run(&.{ .emitter = &own, .table = table, .step = &step }, &particles);
            step.birth = .{ count, 0, 0, 0 };
            for (&particles, &lived) |*one, *before| {
                if (one.life <= 0) {
                    // (Gone in this step: where it was at its end.)
                    if (before.life > 0) ends.add(one.position, 1);
                    continue;
                }
                const speed = one.speed();
                const size = one.size * @abs(params_mod.lookAt(emitter, table, one.age / one.life, speed).scale[0]);
                const across = size * @abs(emitter.look[1]);
                const area = across * (size + speed * emitter.look[2]);
                drawn.add(one.position, area);
                widths += area * across;
            }
        }
        for (&particles) |*one| if (one.life > 0) ends.add(one.position, 1);
        var out: Extent = .{
            .across = widths / @max(drawn.weight, 1e-9),
            .covers = drawn.weight / (count * steps),
        };
        out.middle, out.wide = drawn.box();
        out.end, out.end_wide = ends.box();
        switch (std.enums.fromInt(definition_mod.ShapeKind, emitter.kinds[0]) orelse .point) {
            .mesh, .skeleton => {
                out.middle[1] += model_high;
                out.end[1] += model_high;
                out.wide += model_wide;
                out.end_wide += model_wide;
            },
            else => {},
        }
        return out;
    }
};

/// Places that count for more or less.
const Cloud = struct {
    weight: f32 = 0,
    sum: @Vector(3, f32) = @splat(0),
    square: @Vector(3, f32) = @splat(0),

    fn add(self: *Cloud, place: [3]f32, weight: f32) void {
        const lanes: @Vector(3, f32) = place;
        const share: @Vector(3, f32) = @splat(weight);
        self.weight += weight;
        self.sum += lanes * share;
        self.square += lanes * lanes * share;
    }

    /// Their middle, and half a side of the box they would fill evenly.
    fn box(self: *const Cloud) struct { [3]f32, f32 } {
        if (!(self.weight > 1e-12)) return .{ .{ 0, 0, 0 }, 0 };
        const share: @Vector(3, f32) = @splat(1 / self.weight);
        const middle = self.sum * share;
        const off = self.square * share - middle * middle;
        return .{ middle, @sqrt(@max(@reduce(.Add, off), 0)) };
    }
};

test {
    _ = @import("extent_tests.zig");
}
