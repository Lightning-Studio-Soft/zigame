//! What a slider, a tick box, tabs and a drop-down hold: `values.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const data = @import("data.zig");
const values = @import("values.zig");
const view_mod = @import("view.zig");
const words = @import("words.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Holder = values.Holder;
const Value = data.Value;

fn add(world: *World, name: []const u8, parent: ?u32, widget: anytype) !u32 {
    const entity = try world.createEntity();
    try world.setName(entity, name);
    if (parent) |above| try world.setParent(entity, above);
    try world.setComponent(entity, @TypeOf(widget), widget);
    return entity;
}

fn radio(value: []const u8, bind: []const u8, on: bool) components.Toggle {
    var made = components.Toggle{ .kind = .radio, .on = on };
    components.ui_common.setString(&made.value, &made.value_len, value);
    components.ui_common.setString(&made.bind, &made.bind_len, bind);
    return made;
}

fn slider(bind: []const u8, value: f32) components.Slider {
    var made = components.Slider{ .value = value };
    made.setBind(bind);
    return made;
}

fn pages(bind: []const u8, value: []const u8) components.Tabs {
    var made = components.Tabs{};
    made.setBind(bind);
    components.ui_common.setString(&made.value, &made.value_len, value);
    _ = made.add(.of("Bag", "bag"));
    _ = made.add(.of("Map", "map"));
    return made;
}

/// A game that knows one name.
const Game = struct {
    name: []const u8 = "volume",
    value: Value = .{ .number = 0.7 },

    fn outside(self: *Game) words.Outside {
        return .{ .ctx = self, .lookup = lookup };
    }

    fn lookup(ctx: *anyopaque, name: []const u8, buffer: []u8) ?Value {
        _ = buffer;
        const self: *Game = @ptrCast(@alignCast(ctx));
        return if (std.mem.eql(u8, name, self.name)) self.value else null;
    }
};

test "ui.values: where a value is kept goes by the name it is bound to" {
    try expectEqual(values.Place.own, values.Place.of(""));
    try expectEqualStrings("page", values.Place.of("screen.page").shared);
    try expectEqualStrings("count", values.Place.of("item.count").row);
    try expectEqualStrings("setting.volume.music", values.Place.of("setting.volume.music").outside);
    // A name that only looks like one of those is the game's.
    try expectEqualStrings("screenshots", values.Place.of("screenshots").outside);
    try expectEqualStrings("items", values.Place.of("items").outside);
}

test "ui.values: a value is what its widget begins with until somebody changes it" {
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try add(&world, "Volume", null, slider("", 0.4));
    var view = view_mod.View.init(allocator);
    defer view.deinit();
    var buffer: [words.value_room]u8 = undefined;
    const holder = Holder.of(&world, entity).?;

    try expectEqual(@as(f64, 0.4), holder.read(0, &view, &.{}, &buffer).number);
    try view.values.putOwn(allocator, .{ .entity = entity }, .{ .number = 0.9 });
    try expectEqual(@as(f64, 0.9), holder.read(0, &view, &.{}, &buffer).number);
    // In a list each row has its own.
    try expectEqual(@as(f64, 0.4), holder.read(7, &view, &.{}, &buffer).number);
    // A picture of the screen with nobody at it shows what it begins with.
    try expectEqual(@as(f64, 0.4), holder.read(0, null, &.{}, &buffer).number);
    // What holds nothing is no holder.
    try expectEqual(null, Holder.of(&world, try add(&world, "Words", null, components.Text{})));
}

test "ui.values: what the game says goes before what the file says, and a name nobody knows says nothing" {
    var world = World.init(allocator);
    defer world.deinit();
    var game = Game{};
    const scope = words.Scope{ .outside = game.outside() };
    var buffer: [words.value_room]u8 = undefined;
    const known = Holder.of(&world, try add(&world, "Known", null, slider("volume", 0.2))).?;
    try expectEqual(@as(f64, 0.7), known.read(0, null, &scope, &buffer).number);
    const unknown = Holder.of(&world, try add(&world, "Unknown", null, slider("volumme", 0.2))).?;
    try expectEqual(@as(f64, 0.2), unknown.read(0, null, &scope, &buffer).number);
}

test "ui.values: in a list a value of the row is the row's own" {
    var world = World.init(allocator);
    defer world.deinit();
    var store = data.Store.init(allocator);
    defer store.deinit();
    const set = try store.open("bag");
    try set.replace(&.{
        &.{ .{ .name = "id", .value = .{ .number = 1 } }, .{ .name = "locked", .value = .{ .boolean = true } } },
        &.{.{ .name = "id", .value = .{ .number = 2 } }},
    });
    var made = components.Toggle{ .on = false };
    components.ui_common.setString(&made.bind, &made.bind_len, "item.locked");
    const holder = Holder.of(&world, try add(&world, "Lock", null, made)).?;
    var buffer: [words.value_room]u8 = undefined;
    try expectEqual(true, holder.read(1, null, &.{ .row = &set.rows.items[0] }, &buffer).boolean);
    // A row that says nothing of it is as the widget begins.
    try expectEqual(false, holder.read(2, null, &.{ .row = &set.rows.items[1] }, &buffer).boolean);
}

test "ui.values: radio buttons with no name of their own go together in one panel" {
    var world = World.init(allocator);
    defer world.deinit();
    const left = try add(&world, "Left", null, components.Panel{});
    const right = try add(&world, "Right", null, components.Panel{});
    const easy = try add(&world, "Easy", left, radio("easy", "", false));
    const hard = try add(&world, "Hard", left, radio("hard", "", true));
    const red = try add(&world, "Red", right, radio("red", "", false));
    var view = view_mod.View.init(allocator);
    defer view.deinit();
    var buffer: [words.value_room]u8 = undefined;

    try expectEqualStrings("hard", Holder.of(&world, easy).?.read(0, &view, &.{}, &buffer).text);
    try expectEqual(Value.none, Holder.of(&world, red).?.read(0, &view, &.{}, &buffer));
    // One of them pressed: the others of its panel know, those of the other do not.
    const holder = Holder.of(&world, easy).?;
    try expectEqual(left, holder.keeper);
    try view.values.putOwn(allocator, .{ .entity = holder.keeper }, .{ .text = "easy" });
    try expectEqualStrings("easy", Holder.of(&world, hard).?.read(0, &view, &.{}, &buffer).text);
    try expectEqual(Value.none, Holder.of(&world, red).?.read(0, &view, &.{}, &buffer));
}

test "ui.values: a name of the screen's begins as the first widget bound to it does, and all of them read it" {
    var world = World.init(allocator);
    defer world.deinit();
    const tabs = try add(&world, "Pages", null, pages("screen.page", "map"));
    const button = try add(&world, "Bag", null, radio("bag", "screen.page", false));
    var view = view_mod.View.init(allocator);
    defer view.deinit();
    var buffer: [words.value_room]u8 = undefined;

    try expect(values.isShared(&world, "page"));
    try expect(!values.isShared(&world, "pages"));
    try expectEqualStrings("map", values.beginsAs(&world, "page").text);
    try expectEqualStrings("map", Holder.of(&world, button).?.read(0, &view, &.{}, &buffer).text);
    try view.values.putShared(allocator, "page", .{ .text = "bag" });
    try expectEqualStrings("bag", Holder.of(&world, tabs).?.read(0, &view, &.{}, &buffer).text);
    try expectEqualStrings("bag", Holder.of(&world, button).?.read(0, &view, &.{}, &buffer).text);
}

test "ui.values: a value is what a tab says, however either of them writes it" {
    try expect(values.says(.{ .text = "hard" }, "hard"));
    try expect(!values.says(.{ .text = "hard" }, "Hard"));
    try expect(values.says(.{ .number = 2 }, "2"));
    try expect(values.says(.{ .number = 2 }, "2.0"));
    try expect(!values.says(.{ .number = 2 }, "two"));
    try expect(values.says(.{ .boolean = true }, "true"));
    try expect(values.says(.{ .boolean = false }, "false"));
    try expect(values.says(.none, ""));
    try expect(!values.says(.none, "hard"));
}

test "ui.values: words are kept in the screen's own memory, and changed ones give theirs back" {
    var kept = values.Values{};
    defer kept.deinit(allocator);
    var text: [4]u8 = "easy".*;
    try kept.putOwn(allocator, .{ .entity = 3 }, .{ .text = &text });
    try kept.putShared(allocator, "level", .{ .text = &text });
    text = "hard".*;
    try expectEqualStrings("easy", kept.own.get(.{ .entity = 3 }).?.text);
    try expectEqualStrings("easy", kept.shared.get("level").?.text);
    // The leak check of the test's allocator is the other half of this one.
    try kept.putOwn(allocator, .{ .entity = 3 }, .{ .text = "hard" });
    try kept.putShared(allocator, "level", .{ .number = 3 });
    try expectEqualStrings("hard", kept.own.get(.{ .entity = 3 }).?.text);
    try expectEqual(@as(f64, 3), kept.shared.get("level").?.number);
    // Only a row's value makes the rows another picture.
    try expectEqual(@as(u32, 0), kept.rows_revision);
    try kept.putOwn(allocator, .{ .entity = 3, .row = 9 }, .{ .boolean = true });
    try expectEqual(@as(u32, 1), kept.rows_revision);
}

test "ui.values: a screen whose file is saved again keeps what its widgets hold, by their names" {
    var before = World.init(allocator);
    defer before.deinit();
    var after = World.init(allocator);
    defer after.deinit();
    const volume = try add(&before, "Volume", null, slider("", 0));
    const gone = try add(&before, "Gone", null, slider("", 0));
    _ = try add(&after, "Title", null, components.Text{});
    const moved = try add(&after, "Volume", null, slider("", 0));
    var kept = values.Values{};
    defer kept.deinit(allocator);
    try kept.putOwn(allocator, .{ .entity = volume }, .{ .number = 0.8 });
    try kept.putOwn(allocator, .{ .entity = gone }, .{ .text = "given back" });
    try kept.putShared(allocator, "page", .{ .text = "map" });

    kept.follow(allocator, &before, &after);
    try expectEqual(@as(usize, 1), kept.own.count());
    try expectEqual(@as(f64, 0.8), kept.own.get(.{ .entity = moved }).?.number);
    try expectEqualStrings("map", kept.shared.get("page").?.text);
}
