//! The seven UI components as DATA: defaults, the shared eight, the strings
//! that truncate, and the metadata every generic path reads.
const std = @import("std");
const components = @import("mod.zig");
const ui_common = @import("ui_common.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "every widget declares the same eight placement fields" {
    inline for (.{ components.Panel, components.Bar, components.Image, components.Button, components.Text }) |Widget| {
        const widget = Widget{};
        const box = ui_common.boxOf(widget);
        // `boxOf` is a compile error for a widget that forgot one, so reaching
        // here is the assertion; the values only prove it read the right ones.
        try expect(box.visible);
        try expectEqual(widget.anchor, box.anchor);
        try expectEqual(widget.size[0], box.size[0]);
    }
}

test "the shared descriptors are appended to each widget's own" {
    inline for (.{
        components.panel_mod,
        components.bar_mod,
        components.image_mod,
        components.button_mod,
        components.text_mod,
    }) |module| {
        const fields = module.fields;
        try expect(fields.len > ui_common.common_fields.len);
        const tail = fields[fields.len - ui_common.common_fields.len ..];
        for (tail, ui_common.common_fields) |actual, expected| {
            try expectEqualStrings(expected.name, actual.name);
        }
        // …and `describe` has resolved every one against the real struct.
        for (module.meta.fields) |descriptor| {
            try expect(descriptor.tooltip.len > 0);
        }
    }
}

test "a Bar reads empty until its source resolves, and clamps at both ends" {
    var bar = components.Bar{ .min = 0, .max = 50 };
    try expectEqual(@as(f32, 0), bar.fraction());
    bar.resolved = true;
    bar.value = 25;
    try expectEqual(@as(f32, 0.5), bar.fraction());
    bar.value = -10;
    try expectEqual(@as(f32, 0), bar.fraction());
    bar.value = 900;
    try expectEqual(@as(f32, 1), bar.fraction());
    // An empty range is empty, not a divide by zero.
    bar.max = 0;
    try expectEqual(@as(f32, 0), bar.fraction());
}

test "a Button's authored label survives its resolved one" {
    var button = components.Button{};
    button.setLabel("@play");
    try expectEqualStrings("@play", button.getLabel());
    try expectEqualStrings("@play", button.getText());
    button.setResolved("Play");
    try expectEqualStrings("Play", button.getText());
    try expectEqualStrings("@play", button.getLabel());
    // Writing the label again drops the substitution.
    button.setLabel("Start");
    try expectEqualStrings("Start", button.getText());
}

test "a string field truncates instead of overflowing" {
    var bar = components.Bar{};
    const long: [200]u8 = @splat('x');
    bar.setSource(&long);
    try expectEqual(ui_common.max_source_len, bar.getSource().len);
    try expectEqual(@as(u8, 0), bar.source[ui_common.max_source_len]);

    var screen = components.Screen{};
    screen.setName(&long);
    try expectEqual(@as(usize, 31), screen.getName().len);
}

test "a line too long for what shows it ends with a whole letter, whatever it is written in" {
    // The font code stops the program on half a letter. Four starts of each
    // line put the cut at every place inside one of its letters.
    for ([_][]const u8{ "Нажмите", "กดปุ่ม", "ボタンを押す", "😀🎮", "Bouton préféré " }) |words| {
        for ([_][]const u8{ "", "a", "ab", "abc" }) |start| {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(std.testing.allocator);
            try line.appendSlice(std.testing.allocator, start);
            while (line.items.len < 300) try line.appendSlice(std.testing.allocator, words);
            errdefer std.debug.print("{s}\n", .{line.items});

            var text = components.Text{};
            text.setText(line.items);
            try expectWhole(line.items, text.getTemplate(), ui_common.max_text_len);
            text.setResolved(line.items);
            try expectWhole(line.items, text.getText(), ui_common.max_text_len);
            var button = components.Button{};
            button.setLabel(line.items);
            try expectWhole(line.items, button.getLabel(), ui_common.max_text_len);
            button.setResolved(line.items);
            try expectWhole(line.items, button.getText(), ui_common.max_text_len);
            var label = components.Label{};
            label.setText(line.items);
            try expectWhole(line.items, label.getTemplate(), components.label_mod.max_text_len);
            label.setResolved(line.items);
            try expectWhole(line.items, label.getText(), components.label_mod.max_text_len);
            try expect(label.showsResolved(line.items));
            // A word a script puts into every line that shows it.
            var word: components.variables_mod.Variable = .{ .kind = .text };
            word.setText(line.items);
            try expectWhole(line.items, word.getText(), components.variables_mod.max_text_len);
        }
    }
}

/// `kept` is the start of `line` in `room` bytes, short of it by less than a letter.
fn expectWhole(line: []const u8, kept: []const u8, room: usize) !void {
    try expect(std.unicode.utf8ValidateSlice(kept));
    try expect(std.mem.startsWith(u8, line, kept));
    try expect(kept.len <= room and kept.len + 4 > room);
}

test "a Screens row falls back to ui/<name>.json" {
    var row = components.ScreenRow{};
    row.setName("game_over");
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("ui/game_over.json", row.resolvePath(&buffer));
    row.setPath("ui/menus/over.json");
    try expectEqualStrings("ui/menus/over.json", row.resolvePath(&buffer));
}

test "Screens finds a row by name and defaults the pause action" {
    var screens = components.Screens{};
    screens.screens[0].setName("title");
    screens.screens[1].setName("pause");
    screens.screen_count = 2;
    try expect(screens.find("pause") != null);
    try expect(screens.find("credits") == null);
    try expectEqualStrings("pause", screens.pauseAction());
}

test "the widgets are registered, in one category, with descriptions" {
    var registry = @import("../ecs/component_registry.zig").ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    for ([_][]const u8{ "Panel", "Bar", "Image", "Button", "Text", "Screen", "Screens" }) |name| {
        const meta = registry.getMetaByName(name) orelse {
            std.debug.print("{s} is not registered\n", .{name});
            return error.NotRegistered;
        };
        try expectEqualStrings("UI", meta.category);
        try expect(meta.description.len > 0);
    }
}

test "a Button carries the same four reaction columns every behaviour has" {
    const meta = components.button_meta;
    const table = meta.rowTable("reactions") orelse return error.NoReactionTable;
    try expectEqual(@as(usize, 5), table.fields.len);
    try expectEqual(@sizeOf(components.Reaction), table.stride);
}

test "the label's world flag and offset are described, so the drawer shows them" {
    var found_world = false;
    var found_offset = false;
    for (components.label_meta.fields) |descriptor| {
        if (std.mem.eql(u8, descriptor.name, "world")) found_world = true;
        if (std.mem.eql(u8, descriptor.name, "world_offset")) found_offset = true;
    }
    try expect(found_world);
    try expect(found_offset);
    // The runtime halves are still invisible to serialisation.
    for (components.label_meta.fields) |descriptor| {
        try expect(!std.mem.eql(u8, descriptor.name, "display"));
    }
}
