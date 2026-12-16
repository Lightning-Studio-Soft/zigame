//! The slot picker with no Session and no files: a screen world, a list of
//! saves handed in, and the rows, the layout, the clicks and the confirmation
//! that follow (docs/UI.md → "Saved games: the slot picker"). End to end, through
//! the ops and the template's title, is `src/ops/save_picker_tests.zig`.
const std = @import("std");
const save_slots = @import("save_slots.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const dump = @import("dump.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const event_bus = @import("../components/event_bus.zig");
const reactions = @import("../components/reactions.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Three saves, newest first — the order `list_saves` answers in.
const three = [_]save_slots.Slot{
    .{ .slot = "charlie", .scene = "scenes/main.json", .playtime = 3725, .written_at = 1_758_700_000 },
    .{ .slot = "bravo", .scene = "scenes/cave.json", .playtime = 65.4, .written_at = 1_758_600_000 },
    .{ .slot = "alpha", .scene = "scenes/main.json", .playtime = 9, .written_at = 1_758_500_000 },
};

/// A screen with a `SaveSlots` under its root, the way a person builds one
/// from the palette.
const Fixture = struct {
    world: World,
    registry: registry_mod.ComponentRegistry,
    bus: event_bus.Bus,
    root: Entity,
    slots: Entity,
    theme: theme_mod.Theme,
    nodes: std.ArrayList(layout.Node) = .empty,
    /// What the last `press` asked the host for. The slot is COPIED out of the
    /// context, which lives only as long as `press`.
    last_save: ?reactions.SaveRequest = null,
    last_save_buffer: [64]u8 = undefined,
    last_screens: u8 = 0,
    last_screen: reactions.ScreenRequest = .{},

    fn init(slots: components.SaveSlots) !Fixture {
        var registry = registry_mod.ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        var world = World.init(allocator);
        errdefer world.deinit();
        const root = try world.createNamedEntity("Screen");
        var screen = components.Screen{};
        screen.setName("title");
        try world.setComponent(root, components.Screen, screen);
        const entity = try world.createNamedEntity("Saves");
        try world.setParent(entity, root);
        try world.setComponent(entity, components.SaveSlots, slots);
        return .{
            .world = world,
            .registry = registry,
            .bus = event_bus.Bus.init(allocator),
            .root = root,
            .slots = entity,
            .theme = theme_mod.default(),
        };
    }

    fn deinit(self: *Fixture) void {
        self.nodes.deinit(allocator);
        self.bus.deinit();
        self.world.deinit();
        self.registry.deinit();
    }

    fn widget(self: *Fixture) *components.SaveSlots {
        return self.world.getComponentMut(self.slots, components.SaveSlots).?;
    }

    fn refresh(self: *Fixture, slots: []const save_slots.Slot, revision: u32, focused: Entity) !Entity {
        return save_slots.refresh(&self.world, .{ .slots = slots, .revision = revision }, focused);
    }

    fn run(self: *Fixture, width: u32, height: u32) ![]const layout.Node {
        self.nodes.clearRetainingCapacity();
        try layout.layout(allocator, &self.world, .{
            .width = width,
            .height = height,
            .theme = &self.theme,
            .measure = layout.syntheticMeasure(),
        }, &self.nodes);
        return self.nodes.items;
    }

    fn node(self: *Fixture, name: []const u8) ?layout.Node {
        for (self.nodes.items) |found| {
            if (std.mem.eql(u8, found.name, name)) return found;
        }
        return null;
    }

    fn label(self: *Fixture, entity: Entity) []const u8 {
        return self.world.getComponent(entity, components.Button).?.getLabel();
    }

    /// One UI frame of the picker: `events` drained, then `react`.
    fn press(self: *Fixture, events: []const event_bus.Event, back: bool) save_slots.Picked {
        var ctx = reactions.Context{ .world = &self.world, .registry = &self.registry, .bus = &self.bus };
        const picked = save_slots.react(&ctx, events, back);
        self.last_save = null;
        if (ctx.requestedSave()) |request| {
            @memcpy(self.last_save_buffer[0..request.slot.len], request.slot);
            self.last_save = .{ .slot = self.last_save_buffer[0..request.slot.len], .load = request.load };
        }
        self.last_screens = ctx.screen_request_count;
        if (ctx.requestedScreens().len > 0) self.last_screen = ctx.requestedScreens()[0];
        return picked;
    }
};

fn click(entity: Entity) event_bus.Event {
    return .{ .kind = .click, .source = entity };
}

fn focusOn(entity: Entity) event_bus.Event {
    return .{ .kind = .focus, .source = entity };
}

// ─── The words on a row ───────────────────────────────────────────────────

test "a row's words fill in the slot, the scene, the playtime and when, and leave other braces for the variables" {
    var buffer: [128]u8 = undefined;
    try expectEqualStrings(
        "charlie · main · 1:02:05 · 2025-09-24 07:46 {coins}",
        save_slots.format("{slot} · {scene} · {playtime} · {when} {coins}", three[0], &buffer),
    );
    // Under an hour is minutes and seconds; the seconds are floored, never
    // rounded up into a minute that has not been played.
    try expectEqualStrings("bravo 1:05", save_slots.format("{slot} {playtime}", three[1], &buffer));
    try expectEqualStrings("0:09", save_slots.format("{playtime}", three[2], &buffer));
    // A file with no time says nothing rather than 1970.
    const unknown = save_slots.Slot{ .slot = "x", .written_at = 0 };
    try expectEqualStrings("[]", save_slots.format("[{when}]", unknown, &buffer));
    // An unclosed brace and a doubled one are left as written.
    try expectEqualStrings("{slot x", save_slots.format("{slot {slot}", unknown, &buffer));
}

test "a playtime too large for a counter still prints, and a title screen still shows" {
    // A hand-edited or damaged save's `playtime: 1e20` passed `isFinite` and
    // reached `@intFromFloat` into a u64: a panic every time the slot list drew
    // `{playtime}`, so the game could not get past its title.
    var buffer: [128]u8 = undefined;
    const huge = save_slots.Slot{ .slot = "x", .playtime = 1e20 };
    const text = save_slots.format("{playtime}", huge, &buffer);
    try expect(text.len > 0);
    const endless = save_slots.Slot{ .slot = "x", .playtime = std.math.inf(f64) };
    try expectEqualStrings("0:00", save_slots.format("{playtime}", endless, &buffer));
}

// ─── The rows ──────────────────────────────────────────────────────────────

test "a list makes a Load and a Delete per save, newest first, and lays them out top down" {
    var fixture = try Fixture.init(.{ .size = .{ 720, 0, 0, 0 } });
    defer fixture.deinit();
    _ = try fixture.refresh(&three, 1, null_entity);

    const widget = fixture.widget();
    try expect(widget.expanded);
    try expect(!widget.collapsed);
    try expectEqual(@as(usize, 3), widget.shownRows().len);
    try expectEqualStrings("charlie", widget.shownRows()[0].getSlot());
    try expectEqualStrings("alpha", widget.shownRows()[2].getSlot());
    try expectEqualStrings("charlie · 1:02:05", fixture.label(widget.shownRows()[0].load));
    try expectEqualStrings("Delete", fixture.label(widget.shownRows()[0].delete));

    const nodes = try fixture.run(1920, 1080);
    // Screen, the widget, three rows of (box, load, delete).
    try expectEqual(@as(usize, 2 + 3 * 3), nodes.len);
    const list = fixture.node("Saves").?;
    try expectEqual(layout.Kind.save_slots, list.kind);
    const first = fixture.node("charlie").?;
    const second = fixture.node("bravo").?;
    const third = fixture.node("alpha").?;
    // Top down from the widget's own top, the theme's button height tall and
    // `gap` apart — newest at the top.
    try expectEqual(list.rect.y, first.rect.y);
    try expectEqual(fixture.theme.button_height, first.rect.h);
    try expectEqual(first.rect.bottom() + 12, second.rect.y);
    try expectEqual(second.rect.bottom() + 12, third.rect.y);
    // The load is centred, the delete hangs off its right; both focusable.
    const delete = fixture.node("charlie.delete").?;
    try expect(first.focusable and delete.focusable);
    try expect(delete.rect.x > first.rect.right());
    // Centred under the widget, so a centred menu's slots line up with its
    // other buttons (and `ui_down` reaches them — see `load_share`).
    try expect(@abs((first.rect.x + first.rect.w / 2) - (list.rect.x + list.rect.w / 2)) <= 1);
    try expect(delete.rect.right() <= list.rect.right());
    // The widget grew to what it holds: three rows, not its most (four).
    try expectEqual(3 * fixture.theme.button_height + 2 * 12, list.rect.h);
}

test "an empty list says so, and takes no room when it has nothing to say" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    _ = try fixture.refresh(&.{}, 1, null_entity);
    _ = try fixture.run(1280, 720);
    const empty = fixture.node("Saves.empty").?;
    try expectEqual(layout.Kind.text, empty.kind);
    try expectEqualStrings("No saved games", empty.text);
    try expect(!empty.focusable);

    // No words for "empty": the widget is not there at all, so a column it
    // sits in closes up around it.
    fixture.widget().setEmptyText("");
    _ = try fixture.refresh(&.{}, 2, null_entity);
    try expect(fixture.widget().collapsed);
    const nodes = try fixture.run(1280, 720);
    try expectEqual(@as(usize, 1), nodes.len);
}

test "latest is one Continue for the newest save that reads, and nothing without one" {
    var slots = components.SaveSlots{ .mode = .latest };
    slots.setRowText("Continue ({slot})");
    var fixture = try Fixture.init(slots);
    defer fixture.deinit();

    // The newest file is damaged: Continue skips it rather than offering a
    // load that cannot work.
    var saves = three;
    saves[0].damaged = true;
    _ = try fixture.refresh(&saves, 1, null_entity);
    try expectEqual(@as(usize, 1), fixture.widget().shownRows().len);
    try expectEqualStrings("Continue (bravo)", fixture.label(fixture.widget().shownRows()[0].load));
    try expectEqual(null_entity, fixture.widget().shownRows()[0].delete);
    _ = try fixture.run(1280, 720);
    try expect(fixture.node("bravo.continue").?.focusable);

    _ = try fixture.refresh(&.{}, 2, null_entity);
    try expect(fixture.widget().collapsed);
    const nodes = try fixture.run(1280, 720);
    try expectEqual(@as(usize, 1), nodes.len);
}

test "a damaged save is listed and says so, and its row cannot load" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    var saves = three;
    saves[1].damaged = true;
    _ = try fixture.refresh(&saves, 1, null_entity);
    const row = fixture.widget().shownRows()[1];
    try expect(row.damaged);
    try expectEqualStrings("bravo · cannot be read", fixture.label(row.load));
    try expect(!fixture.world.getComponent(row.load, components.Button).?.enabled);
    // …but it can still be thrown away.
    try expect(fixture.world.getComponent(row.delete, components.Button).?.enabled);
}

test "max_rows caps the list, and an empty delete word leaves the delete out" {
    var slots = components.SaveSlots{ .max_rows = 2 };
    slots.setDeleteText("");
    var fixture = try Fixture.init(slots);
    defer fixture.deinit();
    _ = try fixture.refresh(&three, 1, null_entity);
    try expectEqual(@as(usize, 2), fixture.widget().shownRows().len);
    try expectEqual(null_entity, fixture.widget().shownRows()[0].delete);
    _ = try fixture.run(1920, 1080);
    // The load takes the whole row when there is no delete beside it.
    try expectEqual(fixture.node("Saves").?.rect.w, fixture.node("charlie").?.rect.w);
}

test "refresh leaves fresh rows alone and rebuilds stale ones in list order" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    _ = try fixture.refresh(&three, 1, null_entity);
    const before = fixture.widget().shownRows()[0].load;
    try expect(!save_slots.needsRefresh(&fixture.world, 1));
    _ = try fixture.refresh(&three, 1, null_entity);
    try expectEqual(before, fixture.widget().shownRows()[0].load);

    // A new revision (a save written, one deleted) rebuilds — and the ids go
    // up in list order, so the layout's id-ordered walk shows newest first
    // even though destroyed ids are recycled last-in first-out.
    try expect(save_slots.needsRefresh(&fixture.world, 2));
    _ = try fixture.refresh(three[1..], 2, null_entity);
    const rows = fixture.widget().shownRows();
    try expectEqual(@as(usize, 2), rows.len);
    try expect(rows[0].container < rows[0].load and rows[0].load < rows[0].delete);
    try expect(rows[0].delete < rows[1].container);
    _ = try fixture.run(1280, 720);
    try expect(fixture.node("bravo").?.rect.y < fixture.node("alpha").?.rect.y);
    // Nothing of the old rows is left in the world.
    try expect(fixture.node("charlie") == null);
    var count: usize = 0;
    var iter = fixture.world.entityIterator();
    while (iter.next()) |_| count += 1;
    try expectEqual(@as(usize, 2 + 2 * 3), count);
}

test "the focus survives a rebuild: the same row, or the one above when its row went" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    _ = try fixture.refresh(&three, 1, null_entity);
    const on_delete = fixture.widget().shownRows()[2].delete;
    // Alpha (the last row) is deleted: the focus moves to the delete of the
    // row that is now last.
    const moved = try fixture.refresh(three[0..2], 2, on_delete);
    try expectEqual(fixture.widget().shownRows()[1].delete, moved);
    // Focus on something that is not the picker's is not the picker's to move.
    try expectEqual(@as(Entity, fixture.root), try fixture.refresh(three[0..1], 3, fixture.root));
    // …and with nothing left, there is nowhere to put it.
    try expectEqual(null_entity, try fixture.refresh(&.{}, 4, fixture.widget().shownRows()[0].load));
}

// ─── Pressing ──────────────────────────────────────────────────────────────

test "a click on a row asks for its load, then runs the widget's own click rows" {
    var slots = components.SaveSlots{};
    slots.reactions[0] = .{ .on = .click, .do = .hide_screen };
    slots.reaction_count = 1;
    var fixture = try Fixture.init(slots);
    defer fixture.deinit();
    _ = try fixture.refresh(&three, 1, null_entity);

    const picked = fixture.press(&.{click(fixture.widget().shownRows()[1].load)}, false);
    try expect(picked.requestedDelete() == null);
    const request = fixture.last_save orelse return error.NoLoadRequested;
    try expect(request.load);
    try expectEqualStrings("bravo", request.slot);
    // `hide_screen` with no target is the screen the widget is on.
    try expectEqual(@as(u8, 1), fixture.last_screens);
    try expectEqualStrings("title", fixture.last_screen.getName());
}

test "delete asks twice, and a double-click is not two presses" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    _ = try fixture.refresh(&three, 1, null_entity);
    const row = fixture.widget().shownRows()[0];

    // First press: the question, and nothing deleted.
    var picked = fixture.press(&.{click(row.delete)}, false);
    try expect(picked.requestedDelete() == null);
    try expectEqual(@as(u8, 0), fixture.widget().armed);
    try expectEqualStrings("Delete charlie?", fixture.label(row.load));
    try expectEqualStrings("Confirm", fixture.label(row.delete));
    // The question is not a load button while it is asked.
    try expect(!fixture.world.getComponent(row.load, components.Button).?.enabled);

    // A second press on the very next frame is a double-click: ignored.
    picked = fixture.press(&.{click(row.delete)}, false);
    try expect(picked.requestedDelete() == null);
    try expectEqual(@as(u8, 0), fixture.widget().armed);

    // Once the question has been up long enough, the press deletes.
    for (0..save_slots.confirm_frames) |_| _ = fixture.press(&.{}, false);
    picked = fixture.press(&.{click(row.delete)}, false);
    try expectEqualStrings("charlie", picked.requestedDelete().?);
    try expect(fixture.last_save == null);
}

test "moving the focus away or ui_back takes the question back" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    _ = try fixture.refresh(&three, 1, null_entity);
    const row = fixture.widget().shownRows()[0];

    _ = fixture.press(&.{click(row.delete)}, false);
    try expectEqual(@as(u8, 0), fixture.widget().armed);
    _ = fixture.press(&.{focusOn(fixture.widget().shownRows()[1].load)}, false);
    try expectEqual(save_slots.no_row, fixture.widget().armed);
    try expectEqualStrings("charlie · 1:02:05", fixture.label(row.load));
    try expectEqualStrings("Delete", fixture.label(row.delete));
    try expect(fixture.world.getComponent(row.load, components.Button).?.enabled);

    _ = fixture.press(&.{click(row.delete)}, false);
    try expectEqual(@as(u8, 0), fixture.widget().armed);
    _ = fixture.press(&.{}, true);
    try expectEqual(save_slots.no_row, fixture.widget().armed);
}

// ─── The editor's view, and the lint ───────────────────────────────────────

test "a SaveSlots not yet filled draws a placeholder where its rows will go" {
    var fixture = try Fixture.init(.{ .max_rows = 3 });
    defer fixture.deinit();
    // No refresh: a screen file open in the editor.
    const nodes = try fixture.run(1920, 1080);
    try expectEqual(@as(usize, 2), nodes.len);
    const placeholder = fixture.node("Saves").?;
    try expect(!placeholder.focusable);
    try expect(placeholder.border > 0);
    try expectEqualStrings("No saved games", placeholder.text);
    // It reserves the most it will show, so the screen is laid out for it.
    try expectEqual(3 * fixture.theme.button_height + 2 * 12, placeholder.rect.h);
}

test "three saves lay out clean at 800x600, 1280x720 and 1920x1080" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    _ = try fixture.refresh(&three, 1, null_entity);
    for ([_][2]u32{ .{ 800, 600 }, .{ 1280, 720 }, .{ 1920, 1080 } }) |size| {
        const nodes = try fixture.run(size[0], size[1]);
        var findings = try dump.lint(allocator, nodes, "ui/title.json");
        defer findings.deinit();
        for (findings.items) |finding| std.debug.print("{d}x{d}: {s} {s}: {s}\n", .{ size[0], size[1], @tagName(finding.rule), finding.widget, finding.message });
        try expectEqual(@as(usize, 0), findings.items.len);
    }
}
