//! Tests for the `Variables` component: the table, the lookup rules and the
//! `{name}` substitution a `Label` binds through.
const std = @import("std");
const variables = @import("variables.zig");
const label_mod = @import("label.zig");
const World = @import("../ecs/world.zig").World;

const Variables = variables.Variables;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn sceneWithVariables(world: *World) !void {
    const game = try world.createNamedEntity("Game");
    var table = Variables{};
    const coins = table.declare("coins").?;
    coins.number = 3;
    const total = table.declare("total").?;
    total.number = 10;
    const name = table.declare("hero").?;
    name.kind = .text;
    name.setText("Sunny");
    const won = table.declare("won").?;
    won.kind = .flag;
    won.flag = false;
    try world.setComponent(game, Variables, table);
}

test "a variable table declares, finds and counts" {
    var table = Variables{};
    try expectEqual(@as(usize, 0), table.all().len);
    const coins = table.declare("coins").?;
    coins.number = 7;
    // Declaring the same name twice is the same row, not a second one.
    try expect(table.declare("coins") == coins);
    try expectEqual(@as(usize, 1), table.all().len);
    try expectEqualStrings("coins", table.get("coins").?.getName());
    try expect(table.get("nope") == null);
}

test "the table is full at its capacity and says so" {
    var table = Variables{};
    var buffer: [8]u8 = undefined;
    for (0..variables.capacity) |index| {
        const name = try std.fmt.bufPrint(&buffer, "v{d}", .{index});
        try expect(table.declare(name) != null);
    }
    try expect(table.declare("one_more") == null);
}

test "reading and writing through the world" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try sceneWithVariables(&world);

    try expectEqual(@as(?f64, 3), variables.getNumber(&world, "coins"));
    try expect(variables.addNumber(&world, "coins", 2) != null);
    try expectEqual(@as(?f64, 5), variables.getNumber(&world, "coins"));
    try expect(variables.setNumber(&world, "coins", 0) != null);
    try expectEqual(@as(?f64, 0), variables.getNumber(&world, "coins"));

    // A line too long for its variable, cut before a letter that would be
    // half: set to it again, it is what it was.
    const long = "Мост у мельницы рухнул, и никто не перейдёт реку этой ночью.";
    try expect(long.len > variables.max_text_len);
    try expect(variables.setText(&world, "coins", long).?.different);
    try expect(!variables.setText(&world, "coins", long).?.different);
    try expect(variables.setText(&world, "coins", long[0..40]).?.different);

    // A name nothing declared is a typo, not a new variable: the write is
    // refused and the table is unchanged.
    try expect(variables.addNumber(&world, "coinz", 1) == null);
    try expect(variables.getNumber(&world, "coinz") == null);
    try expectEqual(@as(usize, 4), variables.tableConst(&world).?.all().len);
}

test "two tables in one scene: the lowest entity id wins, on every run" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try sceneWithVariables(&world); // "Game" first, so it has the lower id
    const second = try world.createNamedEntity("Second");
    var late = Variables{};
    late.declare("coins").?.number = 99;
    try world.setComponent(second, Variables, late);

    try expectEqual(@as(usize, 2), variables.count(&world));
    try expect(variables.owner(&world).? < second);
    // The first table is the one everything reads, not "whichever the store
    // happened to hand out first" — `zigame check` calls the second an error.
    try expectEqual(@as(?f64, 3), variables.getNumber(&world, "coins"));
}

test "substitution shows numbers, words and flags" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try sceneWithVariables(&world);

    var buffer: [256]u8 = undefined;
    try expectEqualStrings("Coins: 3 / 10", variables.resolve(&world, "Coins: {coins} / {total}", &buffer));
    try expectEqualStrings("Sunny wins: false", variables.resolve(&world, "{hero} wins: {won}", &buffer));

    // Whole numbers have no decimal point; fractions keep theirs.
    _ = variables.setNumber(&world, "coins", 2.5);
    try expectEqualStrings("2.5", variables.resolve(&world, "{coins}", &buffer));
    _ = variables.setNumber(&world, "coins", 12);
    try expectEqualStrings("12", variables.resolve(&world, "{coins}", &buffer));
}

test "a name nothing declares is shown as written, so a typo is visible" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try sceneWithVariables(&world);

    var buffer: [256]u8 = undefined;
    try expectEqualStrings("Coins: {coinz} / 10", variables.resolve(&world, "Coins: {coinz} / {total}", &buffer));
    // ...and with no table at all, the text is left exactly as it is.
    var empty = World.init(std.testing.allocator);
    defer empty.deinit();
    try expectEqualStrings("Coins: {coins}", variables.resolve(&empty, "Coins: {coins}", &buffer));
}

test "braces that are not bindings survive" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try sceneWithVariables(&world);

    var buffer: [256]u8 = undefined;
    try expectEqualStrings("{ literal", variables.resolve(&world, "{{ literal", &buffer));
    try expectEqualStrings("unclosed {coins", variables.resolve(&world, "unclosed {coins", &buffer));
    try expect(!variables.hasBinding("no braces here"));
    try expect(!variables.hasBinding("{{ escaped }}"));
    try expect(variables.hasBinding("Coins: {coins}"));
}

test "a bound Label draws the substituted line and keeps the authored one" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try sceneWithVariables(&world);

    const hud = try world.createNamedEntity("Counter");
    var label = label_mod.Label{};
    label.setText("Coins: {coins} / {total}");
    try world.setComponent(hud, label_mod.Label, label);

    // Before the first resolve, what is drawn is what was typed.
    try expectEqualStrings("Coins: {coins} / {total}", world.getComponent(hud, label_mod.Label).?.getText());

    label_mod.resolveBindings(&world, null);
    const shown = world.getComponent(hud, label_mod.Label).?;
    try expectEqualStrings("Coins: 3 / 10", shown.getText());
    try expectEqualStrings("Coins: {coins} / {total}", shown.getTemplate());

    // It follows the variable.
    _ = variables.addNumber(&world, "coins", 4);
    label_mod.resolveBindings(&world, null);
    try expectEqualStrings("Coins: 7 / 10", world.getComponent(hud, label_mod.Label).?.getText());

    // A label with no binding is untouched (and drops any old substitution).
    world.getComponentMut(hud, label_mod.Label).?.setText("Plain");
    label_mod.resolveBindings(&world, null);
    try expectEqualStrings("Plain", world.getComponent(hud, label_mod.Label).?.getText());
}

test "resolving labels whose line has not changed writes nothing to the world" {
    // A stopped editor resolves every label every frame (`Session.tick`), so
    // a resolve that took a mutable pointer each time bumped
    // `World.write_revision` once a frame per label, and the preview's
    // world-matrix pass snapshotted the whole world on every idle frame
    // (editor/perf_overlay_idle_tests.zig found it: 120 writes in 120 frames).
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try sceneWithVariables(&world);
    const bound = try world.createNamedEntity("Counter");
    var counter = label_mod.Label{};
    counter.setText("Coins: {coins} / {total}");
    try world.setComponent(bound, label_mod.Label, counter);
    const plain = try world.createNamedEntity("Title");
    var title = label_mod.Label{};
    title.setText("Plain words");
    try world.setComponent(plain, label_mod.Label, title);

    label_mod.resolveBindings(&world, null);
    const settled = world.write_revision;
    for (0..3) |_| label_mod.resolveBindings(&world, null);
    try expectEqual(settled, world.write_revision);
    try expectEqualStrings("Coins: 3 / 10", world.getComponent(bound, label_mod.Label).?.getText());

    // A variable that moves is a change, and is written.
    _ = variables.addNumber(&world, "coins", 1);
    const moved = world.write_revision;
    label_mod.resolveBindings(&world, null);
    try expect(world.write_revision != moved);
    try expectEqualStrings("Coins: 4 / 10", world.getComponent(bound, label_mod.Label).?.getText());
}

test "the component's metadata is a row table with a description on every column" {
    try expectEqualStrings("Variables", variables.meta.name);
    try expectEqual(@as(usize, 0), variables.meta.fields.len);
    try expectEqual(@as(usize, 1), variables.meta.rows.len);
    const table = variables.meta.rowTable("vars").?;
    try expectEqual(variables.capacity, table.capacity);
    try expectEqual(@sizeOf(variables.Variable), table.stride);
    try expect(variables.meta.description.len > 0);
    for (table.fields) |field| try expect(field.tooltip.len > 0);
}

// ─── The host's own names ──────────────────────────────────────────────────

/// Answers `{action:jump}` with `<jump>`, as the session does with a button.
fn answerAction(_: *anyopaque, name: []const u8, buffer: []u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, "action:")) return null;
    return std.fmt.bufPrint(buffer, "<{s}>", .{name["action:".len..]}) catch null;
}

test "a host's own names are put into a line whole or not at all, and the rest of it waits for the variables" {
    var nobody: u8 = 0;
    const rows = [_]struct { line: []const u8, shown: []const u8 }{
        .{ .line = "Press {action:jump}, {coins} left", .shown = "Press <jump>, {coins} left" },
        .{ .line = "{action:a}{action:b}", .shown = "<a><b>" },
        .{ .line = "{{action:jump}", .shown = "{{action:jump}" },
        .{ .line = "{action:jump", .shown = "{action:jump" },
        .{ .line = "no names at all", .shown = "no names at all" },
        .{ .line = "", .shown = "" },
    };
    for (rows) |row| {
        var out: [64]u8 = undefined;
        try expectEqualStrings(row.shown, variables.substitute(row.line, &nobody, answerAction, &out));
    }
    // Half a picture is no picture: the line ends before one that does not fit.
    for (0..20) |room| {
        var out: [20]u8 = undefined;
        const shown = variables.substitute("Press {action:jump}", &nobody, answerAction, out[0..room]);
        try expect(std.mem.indexOfScalar(u8, shown, '<') == null or std.mem.endsWith(u8, shown, "<jump>"));
        try expect(std.mem.startsWith(u8, "Press <jump>", shown));
    }
}

test "a label shows the host's names beside the variables, and writes nothing while neither moved" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try sceneWithVariables(&world);
    const hint = try world.createNamedEntity("Hint");
    var label = label_mod.Label{};
    label.setText("{action:grab}: {coins} coins");
    try world.setComponent(hint, label_mod.Label, label);

    var nobody: u8 = 0;
    const prompts: label_mod.Prompts = .{ .ctx = &nobody, .call = answerAction };
    label_mod.resolveWith(&world, null, prompts);
    try expectEqualStrings("<grab>: 3 coins", world.getComponent(hint, label_mod.Label).?.getText());
    try expectEqualStrings("{action:grab}: {coins} coins", world.getComponent(hint, label_mod.Label).?.getTemplate());
    const settled = world.write_revision;
    label_mod.resolveWith(&world, null, prompts);
    try expectEqual(settled, world.write_revision);
    // With nobody to ask it stays as it was written.
    label_mod.resolveBindings(&world, null);
    try expectEqualStrings("{action:grab}: 3 coins", world.getComponent(hint, label_mod.Label).?.getText());
}
