//! **The settings of an effect** (docs/EFFECTS.md -> "Settings a game sets"):
//! numbers and colours a file names and says what they drive, so one fire is
//! a blue one, a small one and a dying one without three files. Also what a
//! file must hold together: every name it uses is one it has.
//!
//! A setting changes nothing at its own value. A number multiplies what it
//! drives by (value / its own); a colour turns what it drives the way the
//! file's own colour is turned into the new one (`curve.recolor`).
const std = @import("std");
const definition_mod = @import("definition.zig");
const curve_mod = @import("curve.zig");
const format = @import("format.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;

const Definition = definition_mod.Definition;
const Setting = definition_mod.Setting;
const Emitter = definition_mod.Emitter;
const Force = definition_mod.Force;
const Info = definition_mod.Info;
const Color = curve_mod.Color;
const Diag = format.Diag;

/// The value of one setting.
pub const Value = union(enum) {
    number: f32,
    color: Color,

    pub fn eql(self: Value, other: Value) bool {
        return switch (self) {
            .number => |number| other == .number and other.number == number,
            .color => |color| other == .color and std.mem.eql(f32, &other.color, &color),
        };
    }
};

/// What a game set, one place for each setting of the file; null is the
/// file's own value.
pub const Values = struct {
    list: [definition_mod.max_settings]?Value = @splat(null),

    pub fn isPlain(self: *const Values) bool {
        for (self.list) |value| if (value != null) return false;
        return true;
    }

    pub fn eql(self: *const Values, other: *const Values) bool {
        for (self.list, other.list) |left, right| {
            if (left == null or right == null) {
                if (left != null or right != null) return false;
            } else if (!left.?.eql(right.?)) return false;
        }
        return true;
    }
};

/// A setting by its name, and its value.
pub const Named = struct { name: []const u8, value: Value };

/// Settings written on one line: `size=2 color=#ff8800`, spaces between them.
/// What a reaction row, an animation event and a command line carry. The
/// names point into `text`; whether the effect has them is not looked at.
pub fn parseText(text: []const u8, out: []Named, why: *Diag) error{InvalidEffect}![]Named {
    var count: usize = 0;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| {
        if (count == out.len) {
            why.set("more than {d} settings", .{out.len});
            return error.InvalidEffect;
        }
        const equals = std.mem.findScalar(u8, word, '=') orelse {
            why.set("\"{s}\" is not a setting: write name=value, as in size=2 or color=#ff8800", .{word});
            return error.InvalidEffect;
        };
        const name = word[0..equals];
        const value = word[equals + 1 ..];
        if (name.len == 0) {
            why.set("\"{s}\" has no name before its =", .{word});
            return error.InvalidEffect;
        }
        if (value.len > 0 and value[0] == '#') {
            const color = curve_mod.parseHex(value) orelse {
                why.set("{s}: \"{s}\" is not a colour (#rrggbb or #rrggbbaa)", .{ name, value });
                return error.InvalidEffect;
            };
            out[count] = .{ .name = name, .value = .{ .color = color } };
        } else {
            const number = std.fmt.parseFloat(f32, value) catch std.math.nan(f32);
            if (!std.math.isFinite(number)) {
                why.set("{s}: \"{s}\" is neither a number nor a colour (#rrggbb)", .{ name, value });
                return error.InvalidEffect;
            }
            out[count] = .{ .name = name, .value = .{ .number = number } };
        }
        count += 1;
    }
    return out[0..count];
}

/// Which setting of `definition` is called `name`.
pub fn indexOf(definition: *const Definition, name: []const u8) ?usize {
    for (definition.settings, 0..) |*setting, index| if (setting.name.eql(name)) return index;
    return null;
}

pub const SetError = error{ NoSuchSetting, WrongKind };

/// Put `value` under `name`. A number is kept inside the setting's limits.
pub fn set(values: *Values, definition: *const Definition, name: []const u8, value: Value) SetError!void {
    const index = indexOf(definition, name) orelse return error.NoSuchSetting;
    const setting = &definition.settings[index];
    switch (value) {
        .number => |number| {
            const own = setting.number orelse return error.WrongKind;
            const kept = if (std.math.isFinite(number)) std.math.clamp(number, setting.least, setting.most) else own;
            values.list[index] = if (kept == own) null else .{ .number = kept };
        },
        .color => |color| {
            const own = setting.color orelse return error.WrongKind;
            var kept: Color = undefined;
            for (&kept, color, own) |*lane, given, plain| lane.* = if (std.math.isFinite(given)) std.math.clamp(given, 0, curve_mod.brightest_light) else plain;
            kept[3] = @min(kept[3], 1);
            values.list[index] = if (std.mem.eql(f32, &kept, &own)) null else .{ .color = kept };
        },
    }
}

/// Change `definition` (a copy of the file's own) to what `values` say.
pub fn apply(definition: *Definition, values: *const Values) void {
    for (definition.settings, 0..) |*setting, index| {
        const value = values.list[index] orelse continue;
        for (setting.drives) |*path| {
            const slot = find(definition, path.slice()) catch continue;
            switch (value) {
                .number => |number| slot.scale(number / (setting.number orelse continue)),
                .color => |color| slot.recolor(setting.color orelse continue, color),
            }
        }
    }
}

/// Make `value` the file's own under `name`: what it drives is changed for
/// good. A colour becomes the setting's own; a number stays at its own number,
/// so a game that sets nothing gets the file as it now is.
pub fn settle(definition: *Definition, name: []const u8, value: Value) SetError!void {
    var values: Values = .{};
    try set(&values, definition, name, value);
    apply(definition, &values);
    const index = indexOf(definition, name).?;
    if (values.list[index]) |kept| if (kept == .color) {
        definition.settings[index].color = kept.color;
    };
}

/// Refuse settings `definition` does not have, or has as the other kind. A
/// game plays an effect without them, and only its log says so; who asks for a
/// picture of one wants to know.
pub fn check(definition: *const Definition, given: []const Named, why: *Diag) format.Error!void {
    for (given) |*one| {
        // These every effect has, and they are numbers.
        if (std.meta.stringToEnum(enum { size, speed, seed, weather_wind }, one.name) != null) {
            if (one.value == .number) continue;
            return refuse(why, "`{s}` is a number", .{one.name});
        }
        var values: Values = .{};
        set(&values, definition, one.name, one.value) catch |err| return explain(definition, one.name, err, why);
    }
}

/// Why `definition` does not take what was given under `name`.
pub fn explain(definition: *const Definition, name: []const u8, err: SetError, why: *Diag) format.Error {
    switch (err) {
        error.WrongKind => return refuse(why, "`{s}` is the other kind of setting (a number or a colour)", .{name}),
        error.NoSuchSetting => {
            var list: [160]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&list);
            for (definition.settings) |*setting| writer.print(" {s}", .{setting.name.slice()}) catch break;
            return refuse(why, "it has no setting called `{s}`; it has size speed seed weather_wind{s}", .{ name, writer.buffered() });
        },
    }
}

/// A field a setting drives.
pub const Slot = struct {
    field: union(enum) {
        number: *f32,
        count: *u32,
        range: *curve_mod.Range,
        curve: *curve_mod.Curve,
        color: *Color,
        gradient: *curve_mod.Gradient,
    },
    least: f32,
    most: f32,

    pub fn isColor(self: Slot) bool {
        return self.field == .color or self.field == .gradient;
    }

    fn scale(self: Slot, factor: f32) void {
        switch (self.field) {
            .number => |number| number.* = self.keep(number.* * factor),
            .count => |count| count.* = @intFromFloat(self.keep(@round(@as(f32, @floatFromInt(count.*)) * factor))),
            .range => |range| range.* = .{ .low = self.keep(range.low * factor), .high = self.keep(range.high * factor) },
            .curve => |shape| for (shape.keys[0..shape.count]) |*key| {
                key.value = self.keep(key.value * factor);
            },
            .color, .gradient => {},
        }
    }

    fn recolor(self: Slot, from: Color, to: Color) void {
        switch (self.field) {
            .color => |color| color.* = curve_mod.recolor(color.*, from, to, self.most),
            .gradient => |gradient| gradient.* = gradient.recolored(from, to, self.most),
            else => {},
        }
    }

    fn keep(self: Slot, value: f32) f32 {
        return std.math.clamp(value, self.least, self.most);
    }
};

pub const FindError = error{ NoSuchPart, NoSuchField, NotDriven };

/// The field `path` (`part.field`, `part.shape.radius`,
/// `part.forces.noise.strength`) names.
pub fn find(definition: *Definition, path: []const u8) FindError!Slot {
    const dot = std.mem.findScalar(u8, path, '.') orelse return error.NoSuchField;
    const part_name = path[0..dot];
    const rest = path[dot + 1 ..];
    inline for (definition_mod.part_lists) |list| {
        for (@field(definition, list)) |*part| {
            if (part.name.eql(part_name)) return findField(@TypeOf(part.*), part, rest);
        }
    }
    return error.NoSuchPart;
}

fn findField(comptime T: type, block: *T, path: []const u8) FindError!Slot {
    const dot = std.mem.findScalar(u8, path, '.');
    const name = if (dot) |at| path[0..at] else path;
    const rest: []const u8 = if (dot) |at| path[at + 1 ..] else "";
    inline for (@typeInfo(T).@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, field_name, name)) {
            const info: Info = @field(T.info, field_name);
            const field = &@field(block, field_name);
            const Field = @FieldType(T, field_name);
            switch (Field) {
                f32 => return leaf(rest, .{ .field = .{ .number = field }, .least = info.least, .most = info.most }),
                u32 => return leaf(rest, .{ .field = .{ .count = field }, .least = info.least, .most = info.most }),
                curve_mod.Range => return leaf(rest, .{ .field = .{ .range = field }, .least = info.least, .most = info.most }),
                curve_mod.Curve => return leaf(rest, .{ .field = .{ .curve = field }, .least = info.least, .most = info.most }),
                Color => return leaf(rest, .{ .field = .{ .color = field }, .least = info.least, .most = info.most }),
                curve_mod.Gradient => return leaf(rest, .{ .field = .{ .gradient = field }, .least = info.least, .most = info.most }),
                ?curve_mod.Gradient => {
                    if (field.* == null) return error.NoSuchField;
                    return leaf(rest, .{ .field = .{ .gradient = &field.*.? }, .least = info.least, .most = info.most });
                },
                []Force => {
                    const next = std.mem.findScalar(u8, rest, '.') orelse return error.NoSuchField;
                    const force = findForce(field.*, rest[0..next]) orelse return error.NoSuchField;
                    return findField(Force, force, rest[next + 1 ..]);
                },
                []definition_mod.Pour => {
                    const next = std.mem.findScalar(u8, rest, '.') orelse return error.NoSuchField;
                    const number = std.fmt.parseInt(usize, rest[0..next], 10) catch return error.NoSuchField;
                    if (number >= field.len) return error.NoSuchField;
                    return findField(definition_mod.Pour, &field.*[number], rest[next + 1 ..]);
                },
                definition_mod.Shape, definition_mod.Sheet, definition_mod.ParticleLight => return findField(Field, field, rest),
                ?definition_mod.ParentEvent, ?definition_mod.Plays, ?definition_mod.BySpeed => {
                    if (field.* == null) return error.NoSuchField;
                    return findField(@typeInfo(Field).optional.child, &field.*.?, rest);
                },
                else => return error.NotDriven,
            }
        }
    }
    return error.NoSuchField;
}

fn leaf(rest: []const u8, slot: Slot) FindError!Slot {
    return if (rest.len == 0) slot else error.NoSuchField;
}

/// The force called `name`, of that kind, or at that place in the list.
fn findForce(forces: []Force, name: []const u8) ?*Force {
    for (forces) |*force| if (force.name.len > 0 and force.name.eql(name)) return force;
    for (forces) |*force| if (std.mem.eql(u8, @tagName(force.kind), name)) return force;
    const index = std.fmt.parseInt(usize, name, 10) catch return null;
    return if (index < forces.len) &forces[index] else null;
}

/// The emitter of `definition` called `name`.
pub fn emitterNamed(definition: *const Definition, name: []const u8) ?usize {
    for (definition.emitters, 0..) |*emitter, index| if (emitter.name.eql(name)) return index;
    return null;
}

/// How many emitters stand between this one and one that starts by itself.
pub const max_generations = 3;

/// The generation of emitter `index`: 0 when nothing starts it but time; null
/// when the chain is a loop or longer than `max_generations`.
pub fn generationOf(definition: *const Definition, index: usize) ?u32 {
    var at = index;
    var generation: u32 = 0;
    while (definition.emitters[at].parent) |*parent| {
        generation += 1;
        if (generation >= max_generations) return null;
        at = emitterNamed(definition, parent.emitter.slice()) orelse return null;
    }
    return generation;
}

fn refuse(diag: *Diag, comptime text: []const u8, args: anytype) format.Error {
    diag.set(text, args);
    return error.InvalidEffect;
}

/// Whether `name` can be a part's or a setting's: letters, digits, `_`, `-`.
fn isPlainName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    return true;
}

/// Refuse a definition whose names do not hold together.
pub fn validate(definition: *Definition, diag: *Diag) format.Error!void {
    // Every part has a name of its own.
    var seen: [definition_mod.part_lists.len * definition_mod.max_parts][]const u8 = undefined;
    var count: usize = 0;
    inline for (definition_mod.part_lists) |list| {
        for (@field(definition, list), 0..) |*part, index| {
            const name = part.name.slice();
            if (name.len == 0) return refuse(diag, "{s}[{d}] has no `name`", .{ list, index });
            if (!isPlainName(name)) return refuse(diag, "{s}[{d}]: `{s}` is not a name; use letters, digits, `_` and `-`", .{ list, index, name });
            for (seen[0..count]) |other| {
                if (std.mem.eql(u8, other, name)) return refuse(diag, "two parts are called `{s}`; each needs a name of its own", .{name});
            }
            seen[count] = name;
            count += 1;
        }
    }
    for (definition.emitters) |*emitter| {
        const parent = if (emitter.parent) |*parent| parent else continue;
        const wanted = parent.emitter.slice();
        if (emitterNamed(definition, wanted) == null) {
            var nearest = Nearest.init(wanted);
            for (definition.emitters) |*other| nearest.consider(other.name.slice());
            if (nearest.best) |best| return refuse(diag, "`{s}` comes from `{s}`, which is no emitter; did you mean `{s}`?", .{ emitter.name.slice(), wanted, best });
            return refuse(diag, "`{s}` comes from `{s}`, which is no emitter of this file", .{ emitter.name.slice(), wanted });
        }
    }
    for (definition.emitters) |*emitter| {
        const plays = if (emitter.plays) |*plays| plays else continue;
        if (plays.effect.len == 0) return refuse(diag, "`{s}` plays another effect, and `plays` does not say which: write `\"plays\": {{\"effect\": \"explosion\"}}`", .{emitter.name.slice()});
    }
    for (definition.emitters, 0..) |*emitter, index| {
        if (generationOf(definition, index) == null) {
            return refuse(diag, "`{s}` is too far down a chain of `parent` emitters, or the chain is a loop; at most {d} follow each other", .{ emitter.name.slice(), max_generations });
        }
    }
    for (definition.fluids) |*fluid| {
        if (fluid.pours.len == 0) return refuse(diag, "`{s}` has no `pours`: nothing comes into its box", .{fluid.name.slice()});
        const wanted = fluid.instead.slice();
        if (wanted.len == 0 or emitterNamed(definition, wanted) != null) continue;
        var nearest = Nearest.init(wanted);
        for (definition.emitters) |*other| nearest.consider(other.name.slice());
        if (nearest.best) |best| return refuse(diag, "`{s}` is drawn as `{s}` where it cannot flow, which is no emitter; did you mean `{s}`?", .{ fluid.name.slice(), wanted, best });
        return refuse(diag, "`{s}` is drawn as `{s}` where it cannot flow, which is no emitter of this file", .{ fluid.name.slice(), wanted });
    }
    for (definition.settings, 0..) |*setting, index| try validateSetting(definition, setting, index, diag);
}

/// Whether a setting may be there for what the particles play alone.
pub fn handsOn(definition: *const Definition) bool {
    for (definition.emitters) |*emitter| if (emitter.plays != null) return true;
    return false;
}

fn validateSetting(definition: *Definition, setting: *const Setting, index: usize, diag: *Diag) format.Error!void {
    const name = setting.name.slice();
    if (!isPlainName(name)) return refuse(diag, "settings[{d}] needs a `name` of letters, digits, `_` and `-`", .{index});
    for (definition_mod.own_settings) |own| {
        if (std.mem.eql(u8, own, name)) return refuse(diag, "every effect has `{s}` already; a setting of the file needs another name", .{own});
    }
    for (definition.settings[0..index]) |*other| {
        if (other.name.eql(name)) return refuse(diag, "two settings are called `{s}`", .{name});
    }
    if ((setting.number == null) == (setting.color == null)) return refuse(diag, "the setting `{s}` needs a `number` or a `color`, one of the two", .{name});
    if (setting.number) |number| {
        if (!(number > 0)) return refuse(diag, "the setting `{s}` multiplies by (value / {d}); its own `number` must be above 0", .{ name, number });
        if (!(setting.least <= number and number <= setting.most)) return refuse(diag, "the setting `{s}` is {d} by itself, outside its own `least` {d} and `most` {d}", .{ name, number, setting.least, setting.most });
    }
    if (setting.drives.len == 0 and !handsOn(definition)) return refuse(diag, "the setting `{s}` drives nothing; list fields as `part.field`", .{name});
    for (setting.drives) |*path| {
        const text = path.slice();
        const slot = find(definition, text) catch |err| switch (err) {
            error.NoSuchPart => {
                var nearest = Nearest.init(text[0 .. std.mem.findScalar(u8, text, '.') orelse text.len]);
                inline for (definition_mod.part_lists) |list| for (@field(definition, list)) |*part| nearest.consider(part.name.slice());
                if (nearest.best) |best| return refuse(diag, "the setting `{s}` drives `{s}`, but no part has that name; did you mean `{s}`?", .{ name, text, best });
                return refuse(diag, "the setting `{s}` drives `{s}`, but no part has that name", .{ name, text });
            },
            error.NoSuchField => {
                const dot = std.mem.findScalar(u8, text, '.') orelse text.len;
                const rest = text[@min(dot + 1, text.len)..];
                const first = rest[0 .. std.mem.findScalar(u8, rest, '.') orelse rest.len];
                for (definition.emitters) |*emitter| {
                    if (!emitter.name.eql(text[0..dot]) or findForce(emitter.forces, first) == null) continue;
                    return refuse(diag, "the setting `{s}` drives `{s}`, but `{s}` is a force: write `{s}.forces.{s}.strength`", .{ name, text, first, text[0..dot], first });
                }
                return refuse(diag, "the setting `{s}` drives `{s}`, but that part has no such field (write `part.field`)", .{ name, text });
            },
            error.NotDriven => return refuse(diag, "the setting `{s}` cannot drive `{s}`: it is not a number or a colour", .{ name, text }),
        };
        if (slot.isColor() != (setting.color != null)) {
            const wants: []const u8 = if (slot.isColor()) "a colour" else "a number";
            return refuse(diag, "the setting `{s}` drives `{s}`, which is {s}", .{ name, text, wants });
        }
    }
}

test {
    _ = @import("settings_tests.zig");
}
