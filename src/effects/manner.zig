//! **What a part becomes when a word says how it is** (`words.zig`): its
//! colours, its size, its speed and how much of it there is; a colour that
//! turns into another as it grows old; and how a part of one effect gets at
//! home in another.
const std = @import("std");
const definition_mod = @import("definition.zig");
const settings_mod = @import("settings.zig");
const curve = @import("curve.zig");
const compile_mod = @import("compile.zig");
const stage_mod = @import("stage.zig");
const params = @import("params.zig");
const isAny = @import("sentence.zig").isAny;

const Allocator = std.mem.Allocator;
const Definition = definition_mod.Definition;
const Color = curve.Color;

/// What a noun is told to be by the words in front of it.
pub const Manner = struct {
    color: ?Color = null,
    size: f32 = 1,
    speed: f32 = 1,
    strength: f32 = 1,
    /// How bright its colours become: "dark smoke".
    shade: f32 = 1,
    /// Which way it goes: 1 is up, -1 down, 0 as it does.
    way: f32 = 0,

    pub fn isPlain(self: *const Manner) bool {
        return self.color == null and self.size == 1 and self.speed == 1 and self.strength == 1 and self.shade == 1 and self.way == 0;
    }
};

/// `emitter` goes up, or down, whichever way it went.
fn turned(emitter: *definition_mod.Emitter, way: f32) void {
    emitter.direction[1] = way * @abs(emitter.direction[1]);
    emitter.gravity = -way * @abs(emitter.gravity);
    for (emitter.forces) |*force| if (force.kind == .wind) {
        force.to[1] = way * @abs(force.to[1]);
    };
    // What goes up starts at the ground.
    if (way > 0) emitter.offset[1] = @min(emitter.offset[1], if (emitter.shape.kind == .box) 0.5 * emitter.shape.size[1] else 0.1);
}

/// Make one part what `manner` says: its colours, its size, its speed and how
/// much of it there is.
pub fn bend(comptime Part: type, part: *Part, manner: *const Manner) void {
    if (Part == definition_mod.Emitter and manner.way != 0) turned(part, manner.way);
    const own = mainColor(Part, part);
    // What has its colour from how fast it is stays white by its age, or it
    // would get the new one twice.
    var by_age = true;
    if (Part == definition_mod.Emitter) if (part.by_speed) |*by_speed| {
        const fastest = definition_mod.BySpeed.info.speed.most;
        by_speed.speed = .{ .low = @min(by_speed.speed.low * manner.speed, fastest), .high = @min(by_speed.speed.high * manner.speed, fastest) };
        const fast = strongest(&by_speed.color);
        if (manner.color) |color| if (fast.vivid > coloured) {
            by_speed.color = by_speed.color.recolored(fast.color, solid(color), definition_mod.BySpeed.info.color.most);
            by_age = strongest(&part.color).vivid > coloured;
        };
    };
    inline for (@typeInfo(Part).@"struct".field_names) |name| {
        const field = &@field(part, name);
        const info: definition_mod.Info = @field(Part.info, name);
        switch (@FieldType(Part, name)) {
            Color => {
                if (manner.color) |color| field.* = curve.recolor(field.*, own, solid(color), info.most);
                darken(field, manner.shade);
            },
            curve.Gradient => {
                if (manner.color) |color| if (by_age) {
                    field.* = field.recolored(own, solid(color), info.most);
                };
                for (field.keys[0..field.count]) |*key| darken(&key.color, manner.shade);
            },
            ?curve.Gradient => if (field.*) |*gradient| {
                if (manner.color) |color| gradient.* = gradient.recolored(own, solid(color), info.most);
                for (gradient.keys[0..gradient.count]) |*key| darken(&key.color, manner.shade);
            },
            else => {},
        }
        const factor = factorOf(name, manner);
        switch (@FieldType(Part, name)) {
            f32 => field.* = std.math.clamp(field.* * factor, info.least, info.most),
            curve.Range => field.* = .{ .low = std.math.clamp(field.low * factor, info.least, info.most), .high = std.math.clamp(field.high * factor, info.least, info.most) },
            else => {},
        }
    }
}

fn darken(color: *Color, shade: f32) void {
    for (color[0..3]) |*lane| lane.* *= shade;
}

/// How many times as much the field called `name` is made.
fn factorOf(comptime name: []const u8, manner: *const Manner) f32 {
    const which = comptime std.meta.stringToEnum(enum { rate, burst, strength, volume, size, width, range, speed }, name);
    return if (which) |field| switch (field) {
        .rate, .burst, .strength, .volume => manner.strength,
        .size, .width, .range => manner.size,
        .speed => manner.speed,
    } else 1;
}

fn solid(color: Color) Color {
    return .{ color[0], color[1], color[2], 1 };
}

/// The colour a part is known by. What burns has it in its heat, and its
/// `color` is the soot; of a gradient it is the strongest that is no plain
/// white.
fn mainColor(comptime Part: type, part: *const Part) Color {
    if (Part == definition_mod.Emitter) if (part.heat) |*heat| return strongest(heat).color;
    if (Part == definition_mod.Fluid) for (part.pours) |*pour| if (pour.fuel > 0) return strongest(&part.flame).color;
    if (!@hasField(Part, "color")) return curve.white;
    if (@FieldType(Part, "color") == Color) return solid(part.color);
    return strongest(&part.color).color;
}

/// Whether `part` is of about the colour `other` as it is.
pub fn hasColor(comptime Part: type, part: *const Part, other: Color) bool {
    return curve.isShadeOf(mainColor(Part, part), other);
}

/// Whether the world's light falls on `part`: dust, leaves and drops look like
/// what they are, not like the magic they fly about in.
pub fn isLit(comptime Part: type, part: *const Part) bool {
    if (Part != definition_mod.Emitter) return false;
    return part.lit > 0;
}

/// From here on a colour is no white or grey.
const coloured = 0.1;

/// The colour of a gradient that is the farthest from grey, and how far.
fn strongest(gradient: *const curve.Gradient) struct { color: Color, vivid: f32 } {
    var best = solid(gradient.sample(0.5));
    var most: f32 = -1;
    for (0..9) |index| {
        const color = gradient.sample(@as(f32, @floatFromInt(index)) / 8);
        const high = @max(color[0], @max(color[1], color[2]));
        const low = @min(color[0], @min(color[1], color[2]));
        const vivid = (high - low) * color[3];
        if (vivid <= most) continue;
        most = vivid;
        best = solid(color);
    }
    return .{ .color = best, .vivid = most };
}

/// Whatever has the effect's main colour, `first`, has `second` once it is
/// old; how many of its colours do.
pub fn turnOver(made: *Definition, first: Color, second: Color) usize {
    var count: usize = 0;
    const setting = for (made.settings) |*one| {
        if (one.color != null) break one;
    } else {
        for (made.emitters) |*emitter| emitter.color = grownOld(&emitter.color, first, second, definition_mod.Emitter.info.color.most, false);
        return made.emitters.len;
    };
    for (setting.drives) |*path| {
        const slot = settings_mod.find(made, path.slice()) catch continue;
        if (slot.field != .gradient) continue;
        const gradient = slot.field.gradient;
        const part = std.mem.sliceTo(path.slice(), '.');
        const lamp = for (made.lights) |*light| {
            if (light.name.eql(part)) break true;
        } else false;
        if (lamp and made.loop) {
            // A lamp that goes on would jump back at the end of every turn.
            gradient.* = gradient.recolored(first, curve.nearestHex(between(first, second, 0.5)), slot.most);
            continue;
        }
        // What is old is cooler, and slower.
        const cools = std.mem.endsWith(u8, path.slice(), ".heat") or std.mem.endsWith(u8, path.slice(), ".flame") or std.mem.find(u8, path.slice(), ".by_speed.") != null;
        gradient.* = grownOld(gradient, first, second, slot.most, cools);
        count += 1;
    }
    return count;
}

/// `gradient` with its colours turned from `first` to `second` along the way,
/// none brighter than `most`; `cools`: from its end to its start.
fn grownOld(gradient: *const curve.Gradient, first: Color, second: Color, most: f32, cools: bool) curve.Gradient {
    // Its own stops, and a few between them for the turn to be seen.
    var out: curve.Gradient = .{};
    for (gradient.slice()) |*key| addStop(&out, key.at);
    for ([_]f32{ 0, 0.25, 0.5, 0.75, 1 }) |along| addStop(&out, along);
    for (out.keys[0..out.count]) |*key| {
        const own = gradient.sample(key.at);
        // Most things are hardly seen any more by their end.
        const age = std.math.clamp(((if (cools) 1 - key.at else key.at) - 0.15) / 0.55, 0, 1);
        key.color = between(own, curve.recolor(own, first, second, most), age);
    }
    return out;
}

/// One more stop at `along`, in its order, when there is room and none is near.
fn addStop(gradient: *curve.Gradient, along: f32) void {
    var place: usize = 0;
    for (gradient.slice()) |*key| {
        if (@abs(key.at - along) < 0.02) return;
        if (key.at < along) place += 1;
    }
    if (gradient.count == curve.max_keys) return;
    const count: usize = gradient.count;
    std.mem.copyBackwards(curve.ColorKey, gradient.keys[place + 1 .. count + 1], gradient.keys[place..count]);
    gradient.keys[place] = .{ .at = along };
    gradient.count += 1;
}

fn between(from: Color, to: Color, share: f32) Color {
    var out: Color = undefined;
    for (&out, from, to) |*lane, start, end| lane.* = start + (end - start) * share;
    return out;
}

/// Where an effect has its middle. A hit, a spell in the hand, is about its
/// place; a fire and a portal stand on it.
const Stance = struct {
    in_air: bool,
    /// Metres above its place.
    middle: f32 = 0,

    fn of(definition: *const Definition) Stance {
        var out: Stance = .{ .in_air = definition.ribbons.len == 0 };
        var sum: f32 = 0;
        var weight: f32 = 0;
        for (definition.emitters) |*emitter| {
            if (emitter.parent != null) continue;
            const about = switch (emitter.shape.kind) {
                .point, .sphere, .shell => @abs(emitter.offset[1]) < 0.01,
                else => false,
            };
            out.in_air = out.in_air and about;
            // What lies flat on the ground says nothing of how high it is.
            if (emitter.facing == .up) continue;
            sum += emitter.size.high * emitter.offset[1];
            weight += emitter.size.high;
        }
        for (definition.ribbons) |*ribbon| {
            var long: f32 = 0;
            for (ribbon.to, ribbon.from) |to, from| long += (to - from) * (to - from);
            long = @sqrt(long);
            sum += long * 0.5 * (ribbon.from[1] + ribbon.to[1]);
            weight += long;
        }
        // Rain falls from above, but is about a person.
        if (weight > 0) out.middle = std.math.clamp(sum / weight, 0, 1.5);
        return out;
    }
};

/// The effect that is made, as it is before anything is lent to it: what comes
/// first is no measure for what comes next.
pub const Host = struct {
    stance: Stance,
    /// Metres from its place, and seconds after its length, that it is seen.
    reach: f32,
    tail: f32,
    /// Whether it is carried along, as a blade is, and leaves things on its way.
    moves: bool,
    /// Whether it is all round whoever looks at it, as rain is.
    surrounds: bool,

    pub fn of(arena: Allocator, made: *const Definition) error{OutOfMemory}!Host {
        const compiled = try compile_mod.compile(arena, made);
        const all = @as(f32, @floatFromInt(compiled.duration(false))) / params.steps_per_second;
        return .{
            .stance = .of(made),
            .reach = compile_mod.reachOf(made, .born),
            .tail = @max(all - made.length, 0),
            .moves = stage_mod.motionFor(made) != .still,
            .surrounds = stage_mod.surrounds(made),
        };
    }
};

/// `donor` with nothing in it but the parts that `names` name.
fn only(arena: Allocator, donor: *const Definition, names: []const u8) error{OutOfMemory}!Definition {
    var out = donor.*;
    inline for (definition_mod.part_lists) |list| {
        const Part = @typeInfo(@FieldType(Definition, list)).pointer.child;
        var kept: std.ArrayList(Part) = .empty;
        for (@field(donor, list)) |*part| if (isAny(names, part.name.slice())) try kept.append(arena, part.*);
        @field(out, list) = kept.items;
    }
    return out;
}

/// What a part of another effect becomes to be at home in the one that is
/// made: where that one is, as wide, as many of it as there are at its own
/// home, there from the start and over as soon, and of its colour.
pub const Home = struct {
    made: *Definition,
    host: *const Host,
    /// The other effect, with what is lent and nothing else.
    lent: Definition,
    lent_stance: Stance,
    /// How many times as far from the middle it is.
    near: f32 = 1,
    /// The longest its particles may live, in seconds; 0 leaves them.
    lives: f32 = 0,
    /// The colour setting of what shines in the one that is made.
    theme: ?*definition_mod.Setting = null,

    /// `made`, which was `host`, gets the parts of `donor` that `names` name.
    pub fn of(arena: Allocator, made: *Definition, host: *const Host, donor: *const Definition, names: []const u8) error{OutOfMemory}!Home {
        var out: Home = .{ .made = made, .host = host, .lent = try only(arena, donor, names), .lent_stance = .of(donor) };
        const near = 1.25 * host.reach / compile_mod.reachOf(&out.lent, .born);
        // What is about as large stays as it is.
        if (near < 0.7) out.near = @max(near, 0.1);
        if (donor.loop and !made.loop) out.lives = @max(host.tail, 0.8);
        for (made.settings) |*setting| {
            if (setting.color == null) continue;
            if (shines(made, setting)) out.theme = setting;
            break;
        }
        return out;
    }

    /// Whether nobody would find it there: whoever stands in the rain sees rain
    /// all round, and not the one small fire at its middle.
    pub fn isLost(self: *const Home) bool {
        if (!self.host.surrounds or self.lent.emitters.len + self.lent.beams.len == 0) return false;
        return compile_mod.reachOf(&self.lent, .born) < 0.5 * stage_mod.wide;
    }

    pub fn fit(self: *const Home, comptime Part: type, part: *Part) void {
        // What it waited for was in the other effect.
        part.at = 0;
        inline for (.{ "offset", "from", "to" }) |name| if (@hasField(Part, name)) {
            for (&@field(part, name)) |*lane| lane.* *= self.near;
        };
        if (@hasField(Part, "offset")) {
            part.offset[1] += self.lift(part.offset[1]);
        } else if (@hasField(Part, "from")) {
            const up = self.lift(0.5 * (part.from[1] + part.to[1]));
            part.from[1] += up;
            part.to[1] += up;
        }
        if (Part == definition_mod.Decal) part.size = part.size.times(self.near);
        if (Part == definition_mod.Emitter) self.fitEmitter(part);
    }

    /// How much higher a part belongs that is `height` above its place: at the
    /// middle of what is in the air, and at the middle of what stands when it
    /// comes from the air itself.
    fn lift(self: *const Home, height: f32) f32 {
        if (self.host.stance.in_air) return -height;
        return if (self.lent_stance.in_air) self.host.stance.middle else 0;
    }

    fn fitEmitter(self: *const Home, part: *definition_mod.Emitter) void {
        const info = definition_mod.Emitter.info;
        part.lasts = 0;
        for (&part.shape.size) |*lane| lane.* *= self.near;
        part.shape.radius *= self.near;
        if (self.host.stance.in_air) {
            // There is no ground to lie on, or to stand on in a ring.
            if (part.facing == .up) part.facing = .camera;
            if (part.shape.kind == .disc) part.shape.kind = .sphere;
            if (part.shape.kind == .ring) part.shape.kind = .shell;
        }
        // What stays where it is leaves nothing on its way.
        if (!self.host.moves) part.per_metre = 0;
        const lives = part.life.middle();
        // How many of them there are at once, and for how many there is room:
        // enough to be seen. A few large pictures, flames or a halo, are
        // smaller instead, and sparks take no room.
        const several = part.rate * lives + part.burst.middle();
        const few = several <= 6 and part.size.high >= 1;
        if (few) {
            part.size = part.size.times(self.near);
            // How near a wall it fades, and how far in front it is, go by how
            // large it is.
            if (part.soft) |*soft| soft.* *= self.near;
            part.nearer *= self.near;
        }
        const share: f32 = if (few or part.size.high <= 0.1) 1 else @max(self.near, 0.4);
        part.rate *= share;
        if (self.made.loop) {
            // What bursts there goes on here; a wave or a flash, gone at once,
            // comes every turn.
            if (part.rate == 0 and (several >= 5 or lives > 1)) {
                part.rate = @min(@max(0.5 * several * share, 1.3) / lives, info.rate.most);
                part.burst = .{};
            }
            // It appears as if it had always been there.
            if (part.rate > 0 and self.made.warm > 0) self.made.warm = @max(self.made.warm, part.life.high);
            return;
        }
        if (part.rate == 0) return;
        // As if it had gone on for a while: a hit is over before the first
        // flame of a camp fire is there. What is swung leaves them on its way.
        if (part.per_metre == 0) part.burst = .one(@max(@round(several * share), 1));
        if (self.lives == 0 or part.life.high <= self.lives) return;
        const sooner = self.lives / part.life.high;
        part.life = .{ .low = @max(part.life.low * sooner, 0.01), .high = self.lives };
        part.rate = @min(part.rate / sooner, info.rate.most);
    }

    /// Give `part` the colour of the one that is made, when it is of its own
    /// effect's colour and not `has_it` as it is, and let the setting reach it.
    pub fn color(self: *const Home, arena: Allocator, comptime Part: type, part: *Part, has_it: bool) error{OutOfMemory}!void {
        const theme = self.theme orelse return;
        for (self.lent.settings) |*setting| {
            if (setting.color == null) continue;
            for (setting.drives) |path| {
                if (!part.name.eql(std.mem.sliceTo(path.slice(), '.')) or theme.drives.len >= definition_mod.max_drives) continue;
                if (!has_it) bend(Part, part, &.{ .color = theme.color });
                var drives = try std.ArrayList(definition_mod.Path).initCapacity(arena, theme.drives.len + 1);
                drives.appendSliceAssumeCapacity(theme.drives);
                drives.appendAssumeCapacity(path);
                theme.drives = drives.items;
                return;
            }
        }
    }
};

/// Whether `setting` is the colour of something that shines: a glow, a flame,
/// a light. Of dust and stone it is the dust's alone.
pub fn shines(made: *const Definition, setting: *const definition_mod.Setting) bool {
    for (setting.drives) |path| {
        const name = std.mem.sliceTo(path.slice(), '.');
        for (made.lights) |*part| if (part.name.eql(name)) return true;
        for (made.beams) |*part| if (part.name.eql(name)) return true;
        for (made.ribbons) |*part| if (part.name.eql(name)) return true;
        for (made.emitters) |*part| if (part.name.eql(name) and (part.blend == .additive or part.heat != null or part.glow > 1)) return true;
    }
    return false;
}
