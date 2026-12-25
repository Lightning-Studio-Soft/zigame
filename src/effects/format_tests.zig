//! An effect file: what it reads, what it refuses and how it says so.
const std = @import("std");
const format = @import("format.zig");
const definition_mod = @import("definition.zig");
const curve = @import("curve.zig");
const testing = std.testing;

const camp_fire =
    \\{
    \\  "about": "A small camp fire",
    \\  "length": 2,
    \\  "loop": true,
    \\  "settings": [
    \\    { "name": "color", "color": "#ff7a1a", "drives": ["flames.color", "glow.color"] },
    \\    { "name": "strength", "number": 1, "drives": ["flames.rate", "glow.strength", "flames.forces.noise.strength"] }
    \\  ],
    \\  "emitters": [
    \\    {
    \\      "name": "flames",
    \\      "rate": 40,
    \\      "life": [0.6, 1.1],
    \\      "shape": { "kind": "disc", "radius": 0.3 },
    \\      "speed": [0.5, 1.5],
    \\      "forces": [{ "kind": "noise", "strength": 2, "scale": 0.6 }],
    \\      "size": 0.4,
    \\      "size_over_life": [0.3, 1, 0],
    \\      "color": [[0, "#fff4c8"], [0.3, "#ffb030"], [1, "#ff5a1000"]],
    \\      "blend": "additive"
    \\    },
    \\    { "name": "embers", "parent": { "emitter": "flames", "on": "death", "count": 1 }, "life": 0.5 }
    \\  ],
    \\  "lights": [{ "name": "glow", "color": "#ff7a1a", "strength": 3, "range": 5, "flicker": 0.3 }]
    \\}
;

fn parse(arena: std.mem.Allocator, text: []const u8) !*definition_mod.Definition {
    var diag: format.Diag = .{};
    return format.parse(arena, text, &diag) catch |err| {
        std.debug.print("refused: {s}\n", .{diag.message()});
        return err;
    };
}

/// `text` is refused, with every one of `words` in the sentence.
fn expectRefused(text: []const u8, words: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: format.Diag = .{};
    if (format.parse(arena.allocator(), text, &diag)) |_| return error.TestExpectedRefusal else |err| try testing.expectEqual(error.InvalidEffect, err);
    for (words) |word| {
        if (std.mem.find(u8, diag.message(), word) == null) {
            std.debug.print("the refusal says: {s}\nbut not: {s}\n", .{ diag.message(), word });
            return error.TestUnexpectedResult;
        }
    }
}

test "effects: a file reads as it is written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const effect = try parse(arena.allocator(), camp_fire);
    try testing.expectEqualStrings("A small camp fire", effect.about.slice());
    try testing.expect(effect.loop);
    try testing.expectEqual(@as(usize, 2), effect.emitters.len);
    const flames = &effect.emitters[0];
    try testing.expectEqual(@as(f32, 40), flames.rate);
    try testing.expectEqual(curve.Range.between(0.6, 1.1), flames.life);
    try testing.expectEqual(definition_mod.ShapeKind.disc, flames.shape.kind);
    try testing.expectEqual(@as(f32, 1), flames.size_over_life.sample(0.5));
    try testing.expectEqual(@as(f32, 0), flames.color.sample(1)[3]);
    try testing.expectEqual(definition_mod.Blend.additive, flames.blend);
    try testing.expectEqual(definition_mod.ForceKind.noise, flames.forces[0].kind);
    try testing.expectEqualStrings("flames", effect.emitters[1].parent.?.emitter.slice());
    // What the file leaves out is at its default.
    try testing.expectEqual(@as(f32, 0), flames.gravity);
    try testing.expectEqualStrings("soft", flames.sprite.slice());
}

test "effects: what is written reads back the same, defaults left out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const effect = try parse(arena.allocator(), camp_fire);
    const text = try format.stringify(arena.allocator(), effect);
    const again = try parse(arena.allocator(), text);
    try testing.expect(format.equal(definition_mod.Definition, effect, again));
    try testing.expect(std.mem.find(u8, text, "\"gravity\"") == null);
    try testing.expect(std.mem.find(u8, text, "\"size_over_life\": [0.3, 1, 0]") != null);
    try testing.expect(std.mem.find(u8, text, "\"shape\": { \"kind\": \"disc\", \"radius\": 0.3 }") != null);
    // And written again it is the same text.
    try testing.expectEqualStrings(text, try format.stringify(arena.allocator(), again));
}

test "effects: what nobody could read back is refused before it is a file, in the words the file would get" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const effect = try parse(arena.allocator(), camp_fire);
    var diag: format.Diag = .{};
    try testing.expectEqualStrings(try format.stringify(arena.allocator(), effect), try format.stringifyReadable(arena.allocator(), effect, &diag));
    effect.emitters[0].rate = -5;
    try testing.expectError(error.InvalidEffect, format.stringifyReadable(arena.allocator(), effect, &diag));
    try testing.expectEqualStrings("emitters[0].rate: -5 is out of range: it goes from 0 to 200000", diag.message());
}

test "effects: every field that is not at its default survives a round trip" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var effect: definition_mod.Definition = .{};
    inline for (definition_mod.part_lists) |list| {
        const Part = @typeInfo(@FieldType(definition_mod.Definition, list)).pointer.child;
        const parts = try arena.alloc(Part, 1);
        parts[0] = .{};
        change(Part, &parts[0]);
        parts[0].name = definition_mod.Name.of(list).?;
        @field(effect, list) = parts;
    }
    const forces = try arena.alloc(definition_mod.Force, 1);
    forces[0] = .{};
    change(definition_mod.Force, &forces[0]);
    effect.emitters[0].forces = forces;
    effect.emitters[0].parent = null;
    const pours = try arena.alloc(definition_mod.Pour, 1);
    pours[0] = .{};
    change(definition_mod.Pour, &pours[0]);
    effect.fluids[0].pours = pours;
    effect.fluids[0].instead = definition_mod.Name.of("emitters").?;
    const text = try format.stringify(arena, &effect);
    const again = try parse(arena, text);
    try testing.expect(format.equal(definition_mod.Definition, &effect, again));
}

/// Every plain field of a block, moved off its default inside its limits.
fn change(comptime T: type, block: *T) void {
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const Field = @FieldType(T, name);
        const info: definition_mod.Info = @field(T.info, name);
        const field = &@field(block, name);
        const high = @min(info.most, 1);
        const number = (@max(info.least, 0) + high) / 2 + 0.03125;
        switch (Field) {
            f32 => field.* = if (field.* == number) number + 0.0625 else number,
            u32 => field.* = @intFromFloat(@max(info.least + 1, 3)),
            bool => field.* = !field.*,
            [3]f32 => field.* = .{ 0.5, 0.25, -0.0 + 0.75 },
            curve.Range => field.* = .between(@max(info.least, 0.125), @max(number, 0.5)),
            curve.Curve => field.* = .even(&.{ high / 2, high, high / 4 }),
            curve.Color => field.* = .{ @min(info.most, 2), 0.5, 0.25, 0.5 },
            curve.Gradient => field.* = .even(&.{ .{ 2, 0.5, 0.25, 0.5 }, .{ 0, 0, 0, 0 } }),
            ?curve.Gradient => field.* = .even(&.{ .{ 2, 0.5, 0.25, 0.5 }, .{ 0, 0, 0, 0 } }),
            definition_mod.Shape, definition_mod.Sheet, definition_mod.ParticleLight => change(Field, field),
            ?definition_mod.BySpeed, ?definition_mod.Plays => {
                field.* = .{};
                change(@typeInfo(Field).optional.child, &field.*.?);
            },
            else => switch (@typeInfo(Field)) {
                .@"enum" => |enumeration| field.* = @field(Field, enumeration.field_names[enumeration.field_names.len - 1]),
                .@"struct" => field.* = Field.of("other").?,
                else => {},
            },
        }
    }
}

test "effects: a copy shares nothing with its original" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const effect = try parse(arena.allocator(), camp_fire);
    const copy = try format.clone(arena.allocator(), effect);
    copy.emitters[0].forces[0].strength = 99;
    copy.emitters[0].rate = 99;
    try testing.expectEqual(@as(f32, 2), effect.emitters[0].forces[0].strength);
    try testing.expectEqual(@as(f32, 40), effect.emitters[0].rate);
}

test "effects: a wrong file is refused with where and what" {
    try expectRefused("{\"emitters\": [{\"name\": \"smoke\", \"sise\": 2}]}", &.{ "emitters[0]", "`sise`", "did you mean `size`" });
    try expectRefused("{\"emiters\": []}", &.{ "`emiters`", "`emitters`" });
    try expectRefused("{\"length\": \"long\"}", &.{ "length", "number" });
    try expectRefused("{\"length\": -1}", &.{ "length", "-1", "0.01" });
    try expectRefused("{\"emitters\": [{\"name\": \"a\", \"blend\": \"aditive\"}]}", &.{ "blend", "aditive", "additive" });
    try expectRefused("{\"emitters\": [{\"name\": \"a\", \"color\": \"orange\"}]}", &.{ "color", "orange", "#rrggbb" });
    try expectRefused("{\"emitters\": [{\"name\": \"a\", \"size_over_life\": [[0.5, 1], [0.2, 0]]}]}", &.{ "size_over_life", "backwards" });
    try expectRefused("{\"emitters\": [{\"rate\": 5}]}", &.{ "emitters[0]", "name" });
    try expectRefused("{\"emitters\": [{\"name\": \"a\"}, {\"name\": \"a\"}]}", &.{ "two parts", "`a`" });
    try expectRefused("{\"emitters\": [{\"name\": \"a\", \"shape\": {\"kind\": \"disk\"}}]}", &.{ "shape", "disk", "disc" });
    try expectRefused("[]", &.{"block"});
}

test "effects: a file that breaks off is refused with the line, the column and the mistake" {
    const cases = [_]struct { text: []const u8, says: []const u8 }{
        .{ .text = "{\"length\": 1,}", .says = "line 1, column 14: a comma before a closing bracket" },
        .{ .text = "{\n  \"length\": 1, // a second\n}", .says = "line 2, column 16: JSON has no comments" },
        .{ .text = "{\"length\": 1 /* a second */}", .says = "line 1, column 14: JSON has no comments" },
        .{ .text = "{\"length\": 1,\n \"emitters\": [\n  {\"name\": \"a\", \"rate\": 10},\n  {\"name\": \"b\" \"rate\": 10}\n ]}", .says = "line 4, column 16: a comma or a colon is missing before it" },
        .{ .text = "{\"length\" 1}", .says = "line 1, column 11: a comma or a colon is missing before it" },
        .{ .text = "{\"length\": 1", .says = "line 1, column 13: it ends before everything in it is closed" },
        .{ .text = "", .says = "line 1, column 1: it ends before everything in it is closed" },
        .{ .text = "{\"about\": \"a fire,\n \"length\": 1}", .says = "line 1, column 19: a text is not closed with its quote" },
        .{ .text = "{'length': 1}", .says = "line 1, column 2: a text goes in double quotes" },
        .{ .text = "{length: 1}", .says = "line 1, column 2: a text goes in double quotes, and" },
        .{ .text = "{\"loop\": True}", .says = "line 1, column 10: a text goes in double quotes, and `true`" },
        .{ .text = "{\"loop\": treu}", .says = "line 1, column 12: that is no number, and not `true`" },
        .{ .text = "{\"length\": 1.5s}", .says = "line 1, column 15: that is no number" },
        .{ .text = "{\"length\": }", .says = "line 1, column 12: a value is missing before it" },
        .{ .text = "{\"emitters\": [}", .says = "line 1, column 15: a value is missing before it, or it is another bracket" },
        .{ .text = "{\"length\": 1,\n \"length\": 2}", .says = "a key is written twice in the same block, the second time in line 2" },
        // An address is no comment: the hint is about what stands at the break.
        .{ .text = "{\"about\": \"see https://example.com\", \"length\": 1,}", .says = "column 50: a comma before a closing bracket" },
    };
    for (cases) |case| {
        errdefer std.debug.print("the file: {s}\n", .{case.text});
        try expectRefused(case.text, &.{case.says});
    }
    // Where it is is told in numbers too, and only of a file that breaks off.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: format.Diag = .{};
    try testing.expectError(error.InvalidEffect, format.parse(arena.allocator(), cases[3].text, &diag));
    try testing.expectEqual([2]u32{ 4, 16 }, [2]u32{ diag.line, diag.column });
    try testing.expectError(error.InvalidEffect, format.parse(arena.allocator(), "{\"length\": -1}", &diag));
    try testing.expectEqual([2]u32{ 0, 0 }, [2]u32{ diag.line, diag.column });
}

/// A field of every kind at `number`, and how far it may go.
const Limit = struct { text: []const u8, least: []const u8, most: []const u8, under: []const u8, over: []const u8 };

test "effects: a field takes its least and its most, and nothing past either" {
    // `@` is where the number goes. Most of these are no whole 32 bits: 0.1 is
    // written a hair under the 0.1 a field may go down to.
    const limits = [_]Limit{
        .{ .text = "{\"length\": @}", .least = "0.01", .most = "600", .under = "0.009", .over = "601" },
        .{ .text = "{\"length\": 1, \"size\": @}", .least = "0.001", .most = "1000", .under = "0.0009", .over = "1001" },
        .{ .text = "{\"length\": 1, \"emitters\": [{\"name\": \"a\", \"rate\": @}]}", .least = "0", .most = "200000", .under = "-1", .over = "200001" },
        .{ .text = "{\"length\": 1, \"emitters\": [{\"name\": \"a\", \"rate\": 1, \"life\": [1, @]}]}", .least = "0.01", .most = "120", .under = "0.009", .over = "121" },
        .{ .text = "{\"length\": 1, \"sounds\": [{\"name\": \"s\", \"clip\": \"made:hit\", \"pitch\": @}]}", .least = "0.1", .most = "8", .under = "0.09", .over = "8.5" },
        .{ .text = "{\"length\": 1, \"sounds\": [{\"name\": \"s\", \"clip\": \"made:hit\", \"reach\": @}]}", .least = "0.1", .most = "10000", .under = "0.09", .over = "10001" },
        .{ .text = "{\"length\": 1, \"emitters\": [{\"name\": \"far\", \"rate\": 1}], \"fluids\": [{\"name\": \"a\", \"size\": [@, 1, 1], \"pours\": [{\"smoke\": 1}], \"instead\": \"far\"}]}", .least = "0.05", .most = "200", .under = "0.04", .over = "201" },
    };
    for (limits) |limit| {
        errdefer std.debug.print("the field: {s}\n", .{limit.text});
        for ([_][]const u8{ limit.least, limit.most }) |number| {
            const text = try std.mem.replaceOwned(u8, testing.allocator, limit.text, "@", number);
            defer testing.allocator.free(text);
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            _ = try parse(arena.allocator(), text);
        }
        for ([_][]const u8{ limit.under, limit.over }) |number| {
            const text = try std.mem.replaceOwned(u8, testing.allocator, limit.text, "@", number);
            defer testing.allocator.free(text);
            try expectRefused(text, &.{ number, "out of range" });
        }
    }
}

/// Whether a file with `number` between `before` and `after` is refused for
/// the number's sake (it may want for other things).
fn isOutOfRange(before: []const u8, number: f32, after: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = try std.fmt.allocPrint(arena.allocator(), "{s}{d}{s}", .{ before, number, after });
    var diag: format.Diag = .{};
    _ = format.parse(arena.allocator(), text, &diag) catch |err| {
        try testing.expectEqual(error.InvalidEffect, err);
        return std.mem.find(u8, diag.message(), "out of range") != null;
    };
    return false;
}

/// One field's number at its least, at its most and past both.
fn expectLimits(before: []const u8, after: []const u8, info: definition_mod.Info, count: *usize) !void {
    count.* += 1;
    errdefer std.debug.print("{s}@{s}, which goes from {d} to {d}\n", .{ before, after, info.least, info.most });
    try testing.expect(!try isOutOfRange(before, info.least, after));
    try testing.expect(!try isOutOfRange(before, info.most, after));
    try testing.expect(try isOutOfRange(before, info.least - 0.5 * @abs(info.least) - (if (info.least == 0) @as(f32, 1) else 0), after));
    try testing.expect(try isOutOfRange(before, info.most + 0.5 * @abs(info.most) + 1, after));
}

fn expectLimitsOf(comptime T: type, comptime info: definition_mod.Info, comptime before: []const u8, comptime after: []const u8, count: *usize) !void {
    switch (T) {
        f32, u32, curve.Range, curve.Curve => return expectLimits(before, after, info, count),
        [3]f32, curve.Color, curve.Gradient => return expectLimits(before ++ "[1, 1, ", "]" ++ after, info, count),
        else => switch (@typeInfo(T)) {
            .optional => |optional| try expectLimitsOf(optional.child, info, before, after, count),
            .pointer => |pointer| try expectLimitsOf(pointer.child, info, before ++ "[", "]" ++ after, count),
            .@"struct" => |structure| if (comptime !@hasDecl(T, "max_len")) {
                inline for (structure.field_names) |name| {
                    try expectLimitsOf(@FieldType(T, name), @field(T.info, name), before ++ "{\"" ++ name ++ "\": ", "}" ++ after, count);
                }
            },
            else => {},
        },
    }
}

test "effects: every number of a file is taken at its least and at its most, and refused past them" {
    @setEvalBranchQuota(20_000);
    var count: usize = 0;
    try expectLimitsOf(definition_mod.Definition, .{ .help = "" }, "", "", &count);
    try testing.expect(count > 120);
}

test "effects: names that lead nowhere are refused" {
    try expectRefused("{\"emitters\": [{\"name\": \"a\", \"parent\": {\"emitter\": \"b\"}}]}", &.{ "`a`", "`b`" });
    try expectRefused("{\"emitters\": [{\"name\": \"rocks\", \"plays\": {\"on\": \"hit\"}}]}", &.{ "`rocks`", "does not say which" });
    try expectRefused(
        "{\"emitters\": [{\"name\": \"one\", \"parent\": {\"emitter\": \"two\"}}, {\"name\": \"two\", \"parent\": {\"emitter\": \"one\"}}]}",
        &.{ "chain", "loop" },
    );
    try expectRefused(
        "{\"settings\": [{\"name\": \"strength\", \"number\": 1, \"drives\": [\"flame.rate\"]}], \"emitters\": [{\"name\": \"flames\"}]}",
        &.{ "strength", "flame.rate", "`flames`" },
    );
    try expectRefused(
        "{\"settings\": [{\"name\": \"strength\", \"number\": 1, \"drives\": [\"flames.color\"]}], \"emitters\": [{\"name\": \"flames\"}]}",
        &.{ "strength", "a colour" },
    );
    // A force by its name alone: the whole path is written out.
    try expectRefused(
        "{\"settings\": [{\"name\": \"wind\", \"number\": 1, \"drives\": [\"flames.gusts\"]}], \"emitters\": [{\"name\": \"flames\", \"forces\": [{\"name\": \"gusts\", \"kind\": \"wind\", \"to\": [1, 0, 0]}]}]}",
        &.{ "flames.gusts", "is a force", "`flames.forces.gusts.strength`" },
    );
    try expectRefused(
        "{\"settings\": [{\"name\": \"size\", \"number\": 1, \"drives\": [\"flames.size\"]}], \"emitters\": [{\"name\": \"flames\"}]}",
        &.{ "every effect has `size`", "another name" },
    );
}

test "effects: every field has its help, and says it in one plain line" {
    comptime var blocks: []const type = &.{definition_mod.Definition};
    comptime {
        blocks = blocks ++ .{ definition_mod.Setting, definition_mod.Force, definition_mod.Shape, definition_mod.Sheet, definition_mod.ParentEvent, definition_mod.Plays, definition_mod.BySpeed, definition_mod.ParticleLight };
        for (definition_mod.part_lists) |list| blocks = blocks ++ .{@typeInfo(@FieldType(definition_mod.Definition, list)).pointer.child};
    }
    inline for (blocks) |Block| {
        inline for (@typeInfo(Block).@"struct".field_names) |name| {
            const info: definition_mod.Info = @field(Block.info, name);
            try testing.expect(info.help.len > 10);
            try testing.expect(info.help[info.help.len - 1] == '.');
            try testing.expect(info.least <= info.most);
        }
    }
}
