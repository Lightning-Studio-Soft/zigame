//! What a setting does to the fields it drives.
const std = @import("std");
const format = @import("format.zig");
const settings = @import("settings.zig");
const definition_mod = @import("definition.zig");
const curve = @import("curve.zig");
const testing = std.testing;

const text =
    \\{
    \\  "settings": [
    \\    { "name": "color", "color": "#ff7a1a", "drives": ["flames.color", "glow.color"] },
    \\    { "name": "strength", "number": 2, "least": 0, "most": 8, "drives": ["flames.rate", "flames.life", "flames.shape.radius", "flames.forces.0.strength", "flames.size_over_life"] }
    \\  ],
    \\  "emitters": [{
    \\    "name": "flames", "rate": 40, "life": [1, 2], "color": ["#ffffff", "#ff7a1a"],
    \\    "shape": { "kind": "disc", "radius": 0.5 }, "size_over_life": [1, 0.5],
    \\    "forces": [{ "kind": "pull", "strength": 3 }]
    \\  }],
    \\  "lights": [{ "name": "glow", "color": "#ff7a1a" }]
    \\}
;

fn load(arena: std.mem.Allocator) !*definition_mod.Definition {
    var diag: format.Diag = .{};
    return format.parse(arena, text, &diag);
}

test "effects: a setting at the file's own value changes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const effect = try load(arena.allocator());
    const copy = try format.clone(arena.allocator(), effect);
    var values: settings.Values = .{};
    try settings.set(&values, effect, "strength", .{ .number = 2 });
    try settings.set(&values, effect, "color", .{ .color = curve.parseHex("#ff7a1a").? });
    try testing.expect(values.isPlain());
    settings.apply(copy, &values);
    try testing.expect(format.equal(definition_mod.Definition, effect, copy));
}

test "effects: a number multiplies what it drives, ranges, curves and all" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const effect = try load(arena.allocator());
    var values: settings.Values = .{};
    try settings.set(&values, effect, "strength", .{ .number = 4 });
    settings.apply(effect, &values);
    const flames = &effect.emitters[0];
    try testing.expectEqual(@as(f32, 80), flames.rate);
    try testing.expectEqual(curve.Range.between(2, 4), flames.life);
    try testing.expectEqual(@as(f32, 1), flames.shape.radius);
    try testing.expectEqual(@as(f32, 6), flames.forces[0].strength);
    try testing.expectEqual(@as(f32, 1), flames.size_over_life.sample(1));
}

test "effects: a colour recolours what it drives" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const effect = try load(arena.allocator());
    const blue = curve.parseHex("#2a6bff").?;
    var values: settings.Values = .{};
    try settings.set(&values, effect, "color", .{ .color = blue });
    settings.apply(effect, &values);
    for (effect.lights[0].color.sample(0), blue) |got, wanted| try testing.expectApproxEqAbs(wanted, got, 0.01);
    const core = effect.emitters[0].color.sample(0);
    try testing.expectApproxEqAbs(core[0], core[2], 0.02);
}

test "effects: a value outside a setting's limits is kept inside, and nonsense is the file's own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const effect = try load(arena.allocator());
    var values: settings.Values = .{};
    try settings.set(&values, effect, "strength", .{ .number = 1000 });
    try testing.expectEqual(@as(f32, 8), values.list[1].?.number);
    try settings.set(&values, effect, "strength", .{ .number = std.math.nan(f32) });
    try testing.expectEqual(@as(?settings.Value, null), values.list[1]);
    try testing.expectError(error.NoSuchSetting, settings.set(&values, effect, "colour", .{ .number = 1 }));
    try testing.expectError(error.WrongKind, settings.set(&values, effect, "color", .{ .number = 1 }));
}

test "effects: every number a setting could drive in any part is found by its path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const effect = try load(arena.allocator());
    inline for (@typeInfo(definition_mod.Emitter).@"struct".field_names) |name| {
        const Field = @FieldType(definition_mod.Emitter, name);
        if (Field == f32 or Field == curve.Range or Field == curve.Curve) {
            const slot = try settings.find(effect, "flames." ++ name);
            try testing.expect(!slot.isColor());
        }
    }
    try testing.expectError(error.NotDriven, settings.find(effect, "flames.blend"));
    try testing.expectError(error.NoSuchField, settings.find(effect, "flames.heat"));
    try testing.expectError(error.NoSuchField, settings.find(effect, "flames.shape"));
    try testing.expectError(error.NoSuchField, settings.find(effect, "flames.forces.9.strength"));
    try testing.expectError(error.NoSuchPart, settings.find(effect, "smoke.rate"));
}

test "effects: a setting reaches what a thing looks like by its speed, when the file says that" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: format.Diag = .{};
    const effect = try format.parse(arena.allocator(),
        \\{ "settings": [{ "name": "color", "color": "#ff2000", "drives": ["sparks.by_speed.color"] },
        \\               { "name": "wild", "number": 1, "most": 9, "drives": ["sparks.speed", "sparks.by_speed.speed"] }],
        \\  "emitters": [{ "name": "sparks", "burst": 9, "speed": [2, 8], "by_speed": { "speed": [2, 8], "color": ["#ff2000", "#ffffff"] } }] }
    , &diag);
    const by_speed = &effect.emitters[0].by_speed.?;
    var values: settings.Values = .{};
    try settings.set(&values, effect, "color", .{ .color = curve.parseHex("#0020ff").? });
    try settings.set(&values, effect, "wild", .{ .number = 3 });
    settings.apply(effect, &values);
    const slow = by_speed.color.sample(0);
    try testing.expect(slow[2] > 4 * slow[0]);
    // The curves still run from the slowest of them to the fastest.
    try testing.expectEqual(effect.emitters[0].speed, by_speed.speed);
    try testing.expectEqual(@as(f32, 24), by_speed.speed.high);
    effect.emitters[0].by_speed = null;
    try testing.expectError(error.NoSuchField, settings.find(effect, "sparks.by_speed.color"));
}

test "effects: settings a file does not have are told by name, with those it has" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const definition = try load(arena.allocator());
    var why: format.Diag = .{};
    var named: [4]settings.Named = undefined;
    for ([_][2][]const u8{
        .{ "colour=#00ff00", "it has no setting called `colour`; it has size speed seed weather_wind color strength" },
        .{ "size=2 colour=3", "it has no setting called `colour`; it has size speed seed weather_wind color strength" },
        .{ "color=3", "`color` is the other kind of setting (a number or a colour)" },
        .{ "strength=#00ff00", "`strength` is the other kind of setting (a number or a colour)" },
        .{ "size=#00ff00", "`size` is a number" },
    }) |row| {
        errdefer std.debug.print("{s}\n", .{row[0]});
        try testing.expectError(error.InvalidEffect, settings.check(definition, try settings.parseText(row[0], &named, &why), &why));
        try testing.expectEqualStrings(row[1], why.message());
    }
    // A number past its limits is kept inside them, as in a game.
    for ([_][]const u8{ "", "size=2 speed=0.5 seed=4 color=#00ff00", "weather_wind=0", "strength=9000" }) |right| {
        try settings.check(definition, try settings.parseText(right, &named, &why), &why);
    }
    // What every effect has is asked for alike, however many of those there are.
    for (@import("definition.zig").own_settings) |own| {
        // (Where it points to is an entity or a place, no number.)
        if (std.mem.eql(u8, own, "target")) continue;
        errdefer std.debug.print("{s}: {s}\n", .{ own, why.message() });
        try settings.check(definition, &.{.{ .name = own, .value = .{ .number = 1 } }}, &why);
    }
}

test "effects: settings on one line, and what is wrong with a bad one" {
    var out: [4]settings.Named = undefined;
    var why: format.Diag = .{};
    const list = try settings.parseText("  size=2 color=#ff0000\tstrength=.5 ", &out, &why);
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqualStrings("size", list[0].name);
    try testing.expectEqual(@as(f32, 2), list[0].value.number);
    try testing.expectEqual(@as(f32, 1), list[1].value.color[0]);
    try testing.expectEqual(@as(f32, 0), list[1].value.color[1]);
    try testing.expectEqual(@as(f32, 0.5), list[2].value.number);
    try testing.expectEqual(@as(usize, 0), (try settings.parseText("", &out, &why)).len);
    const bad = [_][2][]const u8{
        .{ "size", "\"size\" is not a setting: write name=value, as in size=2 or color=#ff8800" },
        .{ "size=big", "size: \"big\" is neither a number nor a colour (#rrggbb)" },
        .{ "size=inf", "size: \"inf\" is neither a number nor a colour (#rrggbb)" },
        .{ "color=#12", "color: \"#12\" is not a colour (#rrggbb or #rrggbbaa)" },
        .{ "=3", "\"=3\" has no name before its =" },
        .{ "a=1 b=1 c=1 d=1 e=1", "more than 4 settings" },
    };
    for (bad) |pair| {
        try testing.expectError(error.InvalidEffect, settings.parseText(pair[0], &out, &why));
        try testing.expectEqualStrings(pair[1], why.message());
    }
}
