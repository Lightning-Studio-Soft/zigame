const std = @import("std");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A screen with a root and whatever the test hangs under it.
const Fixture = struct {
    world: World,
    root: u32,
    nodes: std.ArrayList(layout.Node) = .empty,
    theme: theme_mod.Theme,

    fn init() !Fixture {
        var world = World.init(allocator);
        errdefer world.deinit();
        const root = try world.createEntity();
        try world.setName(root, "Screen");
        var screen = components.Screen{};
        screen.setName("test");
        try world.setComponent(root, components.Screen, screen);
        return .{ .world = world, .root = root, .theme = theme_mod.default() };
    }

    fn deinit(self: *Fixture) void {
        self.nodes.deinit(allocator);
        self.world.deinit();
    }

    fn child(self: *Fixture, name: []const u8, parent: u32) !u32 {
        const entity = try self.world.createEntity();
        try self.world.setName(entity, name);
        try self.world.setParent(entity, parent);
        return entity;
    }

    fn run(self: *Fixture, width: u32, height: u32) ![]const layout.Node {
        self.nodes.clearRetainingCapacity();
        try layout.layout(allocator, &self.world, .{
            .width = width,
            .height = height,
            .theme = &self.theme,
        }, &self.nodes);
        return self.nodes.items;
    }

    fn node(self: *Fixture, name: []const u8) !layout.Node {
        for (self.nodes.items) |found| {
            if (std.mem.eql(u8, found.name, name)) return found;
        }
        std.debug.print("no node called \"{s}\"\n", .{name});
        return error.NoSuchNode;
    }
};

test "the screen root fills the window, whatever its shape" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const nodes = try fixture.run(1280, 720);
    try expectEqual(@as(usize, 1), nodes.len);
    try expectEqual(layout.Kind.screen, nodes[0].kind);
    try expectEqual(@as(f32, 1280), nodes[0].rect.w);
    try expectEqual(@as(f32, 720), nodes[0].rect.h);
}

test "anchor pins, pivot places, and offset nudges" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const corner = try fixture.child("Corner", fixture.root);
    try fixture.world.setComponent(corner, components.Panel, .{
        .anchor = .top_right,
        .pivot = .top_right,
        .offset = .{ -24, 24, 0, 0 },
        .size = .{ 200, 100, 0, 0 },
        .width_mode = .pixels,
        .height_mode = .pixels,
    });
    // At 1080 tall the scale is exactly 1, so the numbers are the authored ones.
    _ = try fixture.run(1920, 1080);
    const placed = try fixture.node("Corner");
    try expectEqual(@as(f32, 1920 - 24 - 200), placed.rect.x);
    try expectEqual(@as(f32, 24), placed.rect.y);
    try expectEqual(@as(f32, 200), placed.rect.w);

    // Half the height is half the size and half the nudge — the HUD's rule.
    _ = try fixture.run(960, 540);
    const smaller = try fixture.node("Corner");
    try expectEqual(@as(f32, 100), smaller.rect.w);
    try expectEqual(@as(f32, 12), smaller.rect.y);
    try expectEqual(@as(f32, 960 - 12 - 100), smaller.rect.x);
}

test "a percent size is a share of the parent, and pixels are not" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const half = try fixture.child("Half", fixture.root);
    try fixture.world.setComponent(half, components.Panel, .{
        .anchor = .top_left,
        .pivot = .top_left,
        .size = .{ 50, 100, 0, 0 },
        .width_mode = .percent,
        .height_mode = .percent,
    });
    _ = try fixture.run(1000, 800);
    const placed = try fixture.node("Half");
    try expectEqual(@as(f32, 500), placed.rect.w);
    try expectEqual(@as(f32, 800), placed.rect.h);
}

test "every edge lands on a whole pixel" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const odd = try fixture.child("Odd", fixture.root);
    try fixture.world.setComponent(odd, components.Panel, .{
        .anchor = .center,
        .pivot = .center,
        .size = .{ 101, 37, 0, 0 },
        .width_mode = .pixels,
        .height_mode = .pixels,
    });
    // 733 is a deliberately awkward height: the scale is 0.6787…
    _ = try fixture.run(1001, 733);
    const placed = try fixture.node("Odd");
    try expectEqual(@round(placed.rect.x), placed.rect.x);
    try expectEqual(@round(placed.rect.y), placed.rect.y);
    try expectEqual(@round(placed.rect.w), placed.rect.w);
    try expectEqual(@round(placed.rect.h), placed.rect.h);
}

test "a column stacks its children, centred, gap apart" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const panel = try fixture.child("Menu", fixture.root);
    try fixture.world.setComponent(panel, components.Panel, .{
        .layout = .column,
        .gap = 20,
        .padding = 0,
        .size = .{ 100, 100, 0, 0 },
        .width_mode = .percent,
        .height_mode = .percent,
    });
    const first = try fixture.child("First", panel);
    try fixture.world.setComponent(first, components.Button, .{ .size = .{ 200, 100, 0, 0 } });
    const second = try fixture.child("Second", panel);
    try fixture.world.setComponent(second, components.Button, .{ .size = .{ 200, 100, 0, 0 } });

    _ = try fixture.run(1920, 1080);
    const top = try fixture.node("First");
    const bottom = try fixture.node("Second");
    // 100 + 20 + 100 = 220 tall, centred in 1080 → the first starts at 430.
    try expectEqual(@as(f32, 430), top.rect.y);
    try expectEqual(@as(f32, 550), bottom.rect.y);
    try expectEqual(@as(f32, 20), bottom.rect.y - top.rect.bottom());
    // Both centred horizontally by their own anchor.
    try expectEqual(@as(f32, 860), top.rect.x);
}

test "a button with no height takes the theme's, and a bar takes the bar height" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const button = try fixture.child("Press", fixture.root);
    try fixture.world.setComponent(button, components.Button, .{ .size = .{ 200, 0, 0, 0 } });
    const bar = try fixture.child("Health", fixture.root);
    try fixture.world.setComponent(bar, components.Bar, .{ .size = .{ 300, 0, 0, 0 } });
    _ = try fixture.run(1920, 1080);
    try expectEqual(fixture.theme.button_height, (try fixture.node("Press")).rect.h);
    try expectEqual(fixture.theme.bar_height, (try fixture.node("Health")).rect.h);
}

test "a hidden widget and its children are not laid out at all" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const panel = try fixture.child("Hidden", fixture.root);
    try fixture.world.setComponent(panel, components.Panel, .{ .visible = false });
    const inner = try fixture.child("Inner", panel);
    try fixture.world.setComponent(inner, components.Text, .{});
    const nodes = try fixture.run(1280, 720);
    try expectEqual(@as(usize, 1), nodes.len);
}

test "a bar's fill follows its value and its direction" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const bar = try fixture.child("Health", fixture.root);
    var component = components.Bar{ .size = .{ 400, 40, 0, 0 }, .min = 0, .max = 100 };
    component.value = 25;
    component.resolved = true;
    try fixture.world.setComponent(bar, components.Bar, component);
    _ = try fixture.run(1920, 1080);
    const placed = try fixture.node("Health");
    try expectEqual(@as(f32, 0.25), placed.fill);
    try expectEqual(@as(f32, 100), placed.fill_rect.w);
    try expectEqual(placed.rect.x, placed.fill_rect.x);

    // Right to left fills from the other end.
    const flipped = layout.fillRect(.{ .x = 0, .y = 0, .w = 400, .h = 40 }, 0.25, .right_to_left);
    try expectEqual(@as(f32, 300), flipped.x);
    try expectEqual(@as(f32, 100), flipped.w);
    // An unresolved bar reads empty, never full.
    var broken = components.Bar{};
    try expectEqual(@as(f32, 0), broken.fraction());
    broken.resolved = true;
    broken.value = 50;
    try expectEqual(@as(f32, 0.5), broken.fraction());
}

test "a safe-area widget is kept off the window's edge" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const bar = try fixture.child("Health", fixture.root);
    try fixture.world.setComponent(bar, components.Bar, .{
        .anchor = .top_left,
        .pivot = .top_left,
        .offset = .{ 0, 0, 0, 0 },
        .safe_area = true,
    });
    _ = try fixture.run(1920, 1080);
    const placed = try fixture.node("Health");
    try expectEqual(fixture.theme.safe_area_x, placed.rect.x);
    try expectEqual(fixture.theme.safe_area_y, placed.rect.y);
}

test "the measurer fills in the text width, and nothing does when there is none" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const text = try fixture.child("Line", fixture.root);
    var component = components.Text{ .text_size = 20 };
    component.setText("hello");
    try fixture.world.setComponent(text, components.Text, component);

    _ = try fixture.run(1920, 1080);
    try expectEqual(@as(f32, 0), (try fixture.node("Line")).text_width);

    fixture.nodes.clearRetainingCapacity();
    try layout.layout(allocator, &fixture.world, .{
        .width = 1920,
        .height = 1080,
        .theme = &fixture.theme,
        .measure = layout.syntheticMeasure(),
    }, &fixture.nodes);
    try expectEqual(@as(f32, 5 * 20 * layout.synthetic_advance), (try fixture.node("Line")).text_width);

    // A button drawn in the line takes a button's room, not its characters'.
    const picture = "\u{E0A0}E\u{E0BF}";
    var hold = components.Text{ .text_size = 20 };
    hold.setText("Hold " ++ picture);
    try fixture.world.setComponent(text, components.Text, hold);
    fixture.nodes.clearRetainingCapacity();
    try layout.layout(allocator, &fixture.world, .{
        .width = 1920,
        .height = 1080,
        .theme = &fixture.theme,
        .measure = layout.syntheticMeasure(),
    }, &fixture.nodes);
    const measured = (try fixture.node("Line")).text_width;
    try std.testing.expectApproxEqAbs(20 * @import("button_run.zig").width("Hold " ++ picture, layout.synthetic_advance), measured, 0.001);
    try expect(measured > 5 * 20 * layout.synthetic_advance and measured < 9 * 20 * layout.synthetic_advance);
}

// ─── Sibling order: the tree's, not the ids' ────────────────────────────────

test "children are laid out in the tree's order, not by id and not by creation" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const second = try fixture.child("Second", fixture.root);
    try fixture.world.setComponent(second, components.Panel, .{});
    const first = try fixture.child("First", fixture.root);
    try fixture.world.setComponent(first, components.Panel, .{});
    fixture.world.destroyEntity(second);
    // `Third` takes the destroyed id back, so its id is LOWER than `First`'s,
    // but it was added after it: the tree shows First, Third — and so does
    // the layout.
    const third = try fixture.child("Third", fixture.root);
    try fixture.world.setComponent(third, components.Panel, .{});
    try expect(third < first);

    const nodes = try fixture.run(1280, 720);
    try expectEqual(@as(usize, 3), nodes.len);
    try expectEqualStrings("Screen", nodes[0].name);
    try expectEqualStrings("First", nodes[1].name);
    try expectEqualStrings("Third", nodes[2].name);
}

/// A column menu of three buttons, Play / Options / Quit, the way a title
/// screen is built.
fn threeButtonMenu(fixture: *Fixture) ![3]u32 {
    const panel = try fixture.child("Menu", fixture.root);
    try fixture.world.setComponent(panel, components.Panel, .{
        .layout = .column,
        .gap = 20,
        .padding = 0,
        .size = .{ 100, 100, 0, 0 },
        .width_mode = .percent,
        .height_mode = .percent,
    });
    var buttons: [3]u32 = undefined;
    for (&buttons, [_][]const u8{ "Play", "Options", "Quit" }) |*button, name| {
        button.* = try fixture.child(name, panel);
        try fixture.world.setComponent(button.*, components.Button, .{ .size = .{ 200, 100, 0, 0 } });
    }
    return buttons;
}

test "reordering a column's children in the tree reorders the column, and the focus walk follows" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const buttons = try threeButtonMenu(&fixture);
    const menu = fixture.world.getParent(buttons[0]).?;

    // Quit to the top: what dropping its row above Play does (`ops.reparent`
    // with an index, i.e. `World.setParentAt`).
    try fixture.world.setParentAt(buttons[2], menu, 0);
    _ = try fixture.run(1920, 1080);
    const quit = try fixture.node("Quit");
    const play = try fixture.node("Play");
    const options = try fixture.node("Options");
    // 3 x 100 + 2 x 20 = 340 tall, centred in 1080: rows at 370, 490, 610.
    try expectEqual(@as(f32, 370), quit.rect.y);
    try expectEqual(@as(f32, 490), play.rect.y);
    try expectEqual(@as(f32, 610), options.rect.y);

    // The focus walks by position, so it follows the new order with nothing
    // else told: the first focus is the top button, down goes to the next.
    const navigation = @import("navigation.zig");
    const nodes = fixture.nodes.items;
    try expectEqual(buttons[2], navigation.first(nodes).?);
    try expectEqual(buttons[0], navigation.move(nodes, buttons[2], .down).?);
    try expectEqual(buttons[1], navigation.move(nodes, buttons[0], .down).?);
    try expect(navigation.move(nodes, buttons[2], .up) == null);
}

test "a screen file's children list orders its column" {
    const serialization = @import("../scene/serialization.zig");
    var registry = @import("../ecs/component_registry.zig").ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // The file a person's reorder saves: the ids say Play, Options, Quit and
    // the `children` list says Quit first.
    try serialization.worldFromJson(allocator, &fixture.world, &registry,
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "name": "Screen", "components": {"Screen": {"name": "title"}}},
        \\  {"id": 1, "name": "Menu", "parent": 0, "children": [4, 2, 3], "components": {"Panel": {
        \\    "layout": "column", "gap": 20, "padding": 0, "size": [100, 100],
        \\    "width_mode": "percent", "height_mode": "percent"}}},
        \\  {"id": 2, "name": "Play", "parent": 1, "components": {"Button": {"size": [200, 100]}}},
        \\  {"id": 3, "name": "Options", "parent": 1, "components": {"Button": {"size": [200, 100]}}},
        \\  {"id": 4, "name": "Quit", "parent": 1, "components": {"Button": {"size": [200, 100]}}}
        \\]}
    );
    _ = try fixture.run(1920, 1080);
    try expectEqual(@as(f32, 370), (try fixture.node("Quit")).rect.y);
    try expectEqual(@as(f32, 490), (try fixture.node("Play")).rect.y);
    try expectEqual(@as(f32, 610), (try fixture.node("Options")).rect.y);
}

test "without a Screen root, top-level widgets follow the world's root order" {
    var world = World.init(allocator);
    defer world.deinit();
    var theme = theme_mod.default();
    // Two panels on the same spot: the one laid out LATER is drawn on top and
    // is what a click hits.
    var panels: [2]u32 = undefined;
    for (&panels, [_][]const u8{ "Back", "Front" }) |*panel, name| {
        panel.* = try world.createEntity();
        try world.setName(panel.*, name);
        try world.setComponent(panel.*, components.Panel, .{ .size = .{ 400, 300, 0, 0 } });
    }
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    try layout.layout(allocator, &world, .{ .width = 1920, .height = 1080, .theme = &theme }, &nodes);
    try expectEqualStrings("Front", nodes.items[1].name);

    // "Front" dragged above "Back" in the tree: now it is drawn first.
    try world.setParentAt(panels[1], null, 0);
    nodes.clearRetainingCapacity();
    try layout.layout(allocator, &world, .{ .width = 1920, .height = 1080, .theme = &theme }, &nodes);
    try expectEqualStrings("Front", nodes.items[0].name);
    try expectEqualStrings("Back", nodes.items[1].name);
}

test "a Text outline and shadow scale like a Label's, and a thin one never rounds to nothing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const words = try fixture.child("Words", fixture.root);
    var text = components.Text{ .outline = 2, .shadow = 4 };
    text.setText("Hi");
    try fixture.world.setComponent(words, components.Text, text);

    _ = try fixture.run(1920, 1080);
    try expectEqual(@as(f32, 2), (try fixture.node("Words")).outline);
    try expectEqual(@as(f32, 4), (try fixture.node("Words")).shadow);
    // A quarter of 1080: 2 px is half a pixel, which is one pixel, not none —
    // the rule `hud.itemFor` follows for a Label (`layout.strokePixels`).
    _ = try fixture.run(480, 270);
    try expectEqual(@as(f32, 1), (try fixture.node("Words")).outline);
    try expectEqual(@as(f32, 1), (try fixture.node("Words")).shadow);
    try expectEqual(@as(f32, 0), layout.strokePixels(0, 0.25));
    try expectEqual(@as(f32, 3), layout.strokePixels(6, 0.5));
}

test "a child sized to its card's exact padded box stays inside at 1280x720" {
    const dump = @import("dump.zig");
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Sunset Isles' ending card: 860x688 with 40 px padding, six rows totaling
    // 608 px tall (with 18 px gaps) and 780 px wide — an exact fit at 1080p,
    // scaled by 2/3 at 720p where rounding the outer box and the padding
    // separately used to pinch the content box 2 px narrower and shorter.
    const card = try fixture.child("Card", fixture.root);
    try fixture.world.setComponent(card, components.Panel, .{
        .layout = .column,
        .padding = 40,
        .gap = 18,
        .size = .{ 860, 688, 0, 0 },
        .width_mode = .pixels,
        .height_mode = .pixels,
    });
    const heights = [_]f32{ 210, 88, 44, 40, 68, 68 };
    for (heights, 0..) |row_height, row_index| {
        var name_buf: [16]u8 = undefined;
        const row_name = try std.fmt.bufPrint(&name_buf, "Row{d}", .{row_index});
        const row = try fixture.child(row_name, card);
        try fixture.world.setComponent(row, components.Panel, .{
            .size = .{ 780, row_height, 0, 0 },
            .width_mode = .pixels,
            .height_mode = .pixels,
        });
    }
    for ([_][2]u32{ .{ 800, 600 }, .{ 1280, 720 }, .{ 1920, 1080 } }) |window| {
        const nodes = try fixture.run(window[0], window[1]);
        var findings = try dump.lint(allocator, nodes, "ui/the_end.json");
        defer findings.deinit();
        try expectEqual(@as(usize, 0), findings.items.len);
    }
}

// ─── Styles and glow (docs/UI.md -> "Styles and glow") ─────────────────────

fn setField(buffer: []u8, length: *u8, text: []const u8) void {
    components.ui_common.setString(buffer, length, text);
}

test "a theme style's glow, font and colour reach the words that name it, scaled" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.theme = try theme_mod.overlay(fixture.theme,
        \\{"styles":{"neon":{"font":"Monoton","size":60,"color":"#ff3fb4ff","weight":"bold","outline":2,
        \\  "outline_color":"#2a0030ff","glow":18,"glow_color":"#00f0ffff","glow_strength":1.5}}}
    );
    const words = try fixture.child("Words", fixture.root);
    var text = components.Text{};
    text.setText("AFTERIMAGE");
    setField(&text.style, &text.style_len, "neon");
    try fixture.world.setComponent(words, components.Text, text);

    _ = try fixture.run(960, 540);
    const node = try fixture.node("Words");
    try expectEqualStrings("Monoton", node.font);
    try expectEqual(@as(f32, 30), node.text_size);
    try expect(node.bold);
    try expectEqual(@as(f32, 1), node.text_color[0]);
    try expectEqual(@as(f32, 1), node.outline);
    try expectEqual(@as(f32, 9), node.glow);
    try expectEqual(@as(f32, 0), node.glow_color[0]);
    try expectEqual(@as(f32, 1), node.glow_color[2]);
    try expectEqual(@as(f32, 1.5), node.glow_strength);
}

test "a widget's own field beats its style's, and a glow with no colour is the words' own" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.theme = try theme_mod.overlay(fixture.theme,
        \\{"styles":{"neon":{"size":60,"color":"#ff0000ff","glow":18,"glow_color":"#00ff00ff"}}}
    );
    const words = try fixture.child("Words", fixture.root);
    var text = components.Text{ .text_size = 40, .glow = 6 };
    text.setText("Own");
    setField(&text.style, &text.style_len, "neon");
    setField(&text.color, &text.color_len, "#0000ffff");
    try fixture.world.setComponent(words, components.Text, text);
    const plain = try fixture.child("Plain", fixture.root);
    var bare = components.Text{ .glow = 10 };
    bare.setText("Mine");
    setField(&bare.color, &bare.color_len, "accent");
    try fixture.world.setComponent(plain, components.Text, bare);

    _ = try fixture.run(1920, 1080);
    const own = try fixture.node("Words");
    try expectEqual(@as(f32, 40), own.text_size);
    try expectEqual(@as(f32, 1), own.text_color[2]);
    try expectEqual(@as(f32, 6), own.glow);
    // The style still gives what the widget left unset.
    try expectEqual(@as(f32, 1), own.glow_color[1]);
    const mine = try fixture.node("Plain");
    try expectEqual(fixture.theme.accent, mine.glow_color);
    try expectEqual(@as(f32, 1), mine.glow_strength);
    // No glow at all is 0, and a hostile one is held to the cap.
    try expectEqual(@as(f32, 0), layout.glowPixels(0, 1));
    try expectEqual(theme_mod.max_style_glow, layout.glowPixels(1e30, 1));
    try expectEqual(@as(f32, 0), layout.glowPixels(std.math.nan(f32), 1));
}

test "a theme's text and button styles restyle every widget that names none" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.theme = try theme_mod.overlay(fixture.theme,
        \\{"styles":{"text":{"glow":8},"button":{"glow":12,"glow_color":"accent","font":"mono"}}}
    );
    const words = try fixture.child("Words", fixture.root);
    var text = components.Text{};
    text.setText("Hello");
    try fixture.world.setComponent(words, components.Text, text);
    const play = try fixture.child("Play", fixture.root);
    var button = components.Button{};
    button.setLabel("Play");
    try fixture.world.setComponent(play, components.Button, button);
    const off = try fixture.child("Off", fixture.root);
    var disabled = components.Button{ .enabled = false, .offset = .{ 0, 200, 0, 0 } };
    disabled.setLabel("Locked");
    try fixture.world.setComponent(off, components.Button, disabled);

    _ = try fixture.run(1920, 1080);
    try expectEqual(@as(f32, 8), (try fixture.node("Words")).glow);
    const pressed = try fixture.node("Play");
    try expectEqual(@as(f32, 12), pressed.glow);
    try expectEqual(fixture.theme.accent, pressed.glow_color);
    try expectEqualStrings("mono", pressed.font);
    // A disabled button still reads as disabled.
    try expectEqual(fixture.theme.muted, (try fixture.node("Off")).text_color);
}

test "a panel's style gives it a picture, a nine-slice border and a glow; a bare panel takes none" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.theme = try theme_mod.overlay(fixture.theme,
        \\{"styles":{"seat":{"image":"assets/ui/card.png","image_slice":24,"glow":10,"color":"none"}}}
    );
    const card = try fixture.child("Card", fixture.root);
    var panel = components.Panel{ .border = 2, .size = .{ 300, 200, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels };
    setField(&panel.style, &panel.style_len, "seat");
    setField(&panel.border_color, &panel.border_color_len, "accent");
    try fixture.world.setComponent(card, components.Panel, panel);
    const box = try fixture.child("Box", fixture.root);
    try fixture.world.setComponent(box, components.Panel, components.Panel{});

    _ = try fixture.run(960, 540);
    const node = try fixture.node("Card");
    try expectEqualStrings("assets/ui/card.png", node.texture);
    try expectEqual(@as(f32, 24), node.image_slice);
    try expectEqual(@as(f32, 12), node.image_inset);
    try expectEqual(@as(f32, 5), node.glow);
    // The glow is the border's colour; the style's `none` fill draws nothing.
    try expectEqual(fixture.theme.accent, node.glow_color);
    try expectEqual(@as(f32, 0), node.color[3]);
    const bare = try fixture.node("Box");
    try expectEqualStrings("", bare.texture);
    try expectEqual(@as(f32, 0), bare.glow);
}

test "an Image keeps its own size in every window to 1080p, and from there on it grows with everything beside it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const logo = try fixture.child("Logo", fixture.root);
    try fixture.world.setComponent(logo, components.Image, .{});
    for ([_]struct { [2]u32, f32 }{ .{ .{ 800, 600 }, 1 }, .{ .{ 1920, 1080 }, 1 }, .{ .{ 2560, 1440 }, 4.0 / 3.0 }, .{ .{ 3840, 2160 }, 2 } }) |case| {
        const size, const most = case;
        _ = try fixture.run(size[0], size[1]);
        try std.testing.expectApproxEqAbs(most, (try fixture.node("Logo")).most, 0.001);
    }
}
