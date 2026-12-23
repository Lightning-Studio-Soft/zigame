//! **Every template's screens are real screens** — and stay in canonical form.
//!
//! The four `ui/<name>.json` files each template ships are ordinary scene
//! files, so the strongest thing that can be said about them is what is said
//! about `scenes/main.json`: load one, save it again, and the bytes are the
//! same. That makes the templates double as format fixtures for the widgets —
//! a field renamed, reordered or given a new default is a red test here rather
//! than a screen that quietly loses a colour.
//!
//! On a mismatch the test prints the canonical bytes, which is what they were
//! generated from in the first place.
const std = @import("std");
const template_test_support = @import("../project/template_test_support.zig");
const templates = @import("../project/templates.zig");
const serialization = @import("../scene/serialization.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const layout_mod = @import("layout.zig");
const theme_mod = @import("theme.zig");
const dump = @import("dump.zig");
const enlarge = @import("enlarge.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The four every template ships, in the order the `Screens` list names them.
const screen_names = [_][]const u8{ "title", "hud", "pause", "game_over" };

fn screenFile(template: *const templates.Template, name: []const u8) ?[]const u8 {
    var buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "ui/{s}.json", .{name}) catch return null;
    for (template.files) |file| {
        if (std.mem.eql(u8, file.path, path)) return file.contents;
    }
    return null;
}

test "every template ships the four screens, and each one round-trips byte for byte" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    for (&templates.all) |*template| {
        for (screen_names) |name| {
            const contents = screenFile(template, name) orelse {
                std.debug.print("{s} has no ui/{s}.json\n", .{ template.name, name });
                return error.MissingScreen;
            };
            var world = world_mod.World.init(allocator);
            defer world.deinit();
            var diag = serialization.Diag{};
            serialization.worldFromJsonDiag(allocator, &world, &registry, contents, &diag) catch |err| {
                std.debug.print("{s}/ui/{s}.json: {s} ({s})\n", .{ template.name, name, @errorName(err), diag.message() });
                return err;
            };
            const again = try serialization.worldToJson(allocator, &world, &registry);
            defer allocator.free(again);
            if (!std.mem.eql(u8, contents, again)) {
                std.debug.print("--- {s}/ui/{s}.json is not canonical; it should be:\n{s}\n", .{ template.name, name, again });
                return error.NotCanonical;
            }
        }
    }
}

/// The templates that are GAMES: they list their screens and start at the
/// title. `empty` and `sandbox3d` are sandboxes — they ship the same four files
/// so a person can show one, and list none, so opening one of them is opening a
/// scene and not a menu (docs/TEMPLATES.md).
const game_templates = [_][]const u8{ "platformer", "top_down_2d", "platformer_game" };

/// The finished game's skeleton (docs/TEMPLATES.md -> "platformer_game"): the
/// four every template ships and five more a game played through needs.
const finished_template = "platformer_game";
const finished_screen_names = screen_names ++ [_][]const u8{ "level_complete", "the_end", "levels", "options", "credits" };

fn isFinished(name: []const u8) bool {
    return std.mem.eql(u8, name, finished_template);
}

fn isGame(name: []const u8) bool {
    for (game_templates) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

test "every template's Screens list names the four files it ships" {
    for (&templates.all) |*template| {
        const scene = templates.sceneOf(template) orelse return error.NoScene;
        // A template's scene stores its packages' Script field values.
        var loaded = try template_test_support.TemplateRegistry.init(allocator, template.name);
        defer loaded.deinit();
        var world = world_mod.World.init(allocator);
        defer world.deinit();
        try serialization.worldFromJson(allocator, &world, loaded.registry(), scene);

        const listed = components.screens_mod.find(&world) orelse {
            if (!isGame(template.name)) continue;
            std.debug.print("{s}: scenes/main.json has no Screens component\n", .{template.name});
            return error.NoScreens;
        };
        if (!isGame(template.name)) {
            std.debug.print("{s}: a sandbox lists no screens, but this one does\n", .{template.name});
            return error.UnexpectedScreens;
        }
        try expectEqual(if (isFinished(template.name)) finished_screen_names.len else screen_names.len, listed.rows().len);
        var starts: usize = 0;
        for (listed.rows()) |row| {
            var buffer: [96]u8 = undefined;
            const path = row.resolvePath(&buffer);
            if (screenFile(template, row.getName()) == null) {
                std.debug.print("{s}: Screens names \"{s}\" ({s}), which it does not ship\n", .{ template.name, row.getName(), path });
                return error.MissingScreen;
            }
            if (row.show_on_start) starts += 1;
        }
        // Exactly one screen comes up on start, and it is the title: a game
        // that starts on two menus is a game nobody can leave.
        try expectEqual(@as(usize, 1), starts);
        try expect(listed.find("title").?.show_on_start);
        try expectEqualStrings("pause", listed.getPauseScreen());
    }
}

test "every template's screens lay out clean at 800x600, 1280x720 and 1920x1080" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const theme = theme_mod.default();

    for (&templates.all) |*template| {
        for (screen_names) |name| {
            const contents = screenFile(template, name).?;
            var world = world_mod.World.init(allocator);
            defer world.deinit();
            try serialization.worldFromJson(allocator, &world, &registry, contents);

            for ([_][2]u32{ .{ 800, 600 }, .{ 1280, 720 }, .{ 1920, 1080 } }) |size| {
                var nodes: std.ArrayList(layout_mod.Node) = .empty;
                defer nodes.deinit(allocator);
                try layout_mod.layout(allocator, &world, .{
                    .width = size[0],
                    .height = size[1],
                    .theme = &theme,
                    .measure = layout_mod.syntheticMeasure(),
                }, &nodes);
                try expect(nodes.items.len >= 2);

                var findings = try dump.lint(allocator, nodes.items, name);
                defer findings.deinit();
                for (findings.items) |finding| {
                    std.debug.print("{s}/ui/{s}.json at {d}x{d}: {s} {s}: {s}\n", .{
                        template.name,          name,           size[0],         size[1],
                        @tagName(finding.rule), finding.widget, finding.message,
                    });
                }
                try expectEqual(@as(usize, 0), findings.items.len);
            }
        }
    }
}

test "with the largest words every template's screens are still whole, and all but the fullest are larger" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const theme = theme_mod.default();
    var smallest: f32 = 2;
    for (&templates.all) |*template| {
        for (finished_screen_names) |name| {
            const contents = screenFile(template, name) orelse continue;
            var world = world_mod.World.init(allocator);
            defer world.deinit();
            try serialization.worldFromJson(allocator, &world, &registry, contents);
            for ([_][2]u32{ .{ 1920, 1080 }, .{ 800, 600 } }) |size| {
                var options: layout_mod.Options = .{ .width = size[0], .height = size[1], .theme = &theme, .measure = layout_mod.syntheticMeasure() };
                options.enlarged = try enlarge.fitting(allocator, &world, options, 2, null);
                var nodes: std.ArrayList(layout_mod.Node) = .empty;
                defer nodes.deinit(allocator);
                try layout_mod.layout(allocator, &world, options, &nodes);
                var report = try dump.lint(allocator, nodes.items, name);
                defer report.deinit();
                for (report.items) |finding| {
                    std.debug.print("{s}/ui/{s}.json at {d}x{d}, {d:.2} times as large: {s} {s}\n", .{ template.name, name, size[0], size[1], options.enlarged, @tagName(finding.rule), finding.message });
                }
                try expectEqual(@as(usize, 0), report.items.len);
                smallest = @min(smallest, options.enlarged);
                // A window of 800x600 has less room beside what is on it.
                const enough: f32 = if (size[0] == 1920) 1.2 else 1.1;
                if (options.enlarged >= enough) continue;
                std.debug.print("{s}/ui/{s}.json at {d}x{d} is only {d:.2} times as large\n", .{ template.name, name, size[0], size[1], options.enlarged });
                try expect(!std.mem.eql(u8, name, "title") and !std.mem.eql(u8, name, "hud") and !std.mem.eql(u8, name, "pause"));
            }
        }
    }
    std.debug.print("the fullest of the templates' screens is shown {d:.2} times as large\n", .{smallest});
}

test "every template's title screen has a Play and a Quit that do something" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    for (&templates.all) |*template| {
        var world = world_mod.World.init(allocator);
        defer world.deinit();
        try serialization.worldFromJson(allocator, &world, &registry, screenFile(template, "title").?);

        var buttons: usize = 0;
        var rows: usize = 0;
        for (world.entitiesWith(components.Button)) |entity| {
            const button = world.getComponent(entity, components.Button).?;
            buttons += 1;
            rows += button.reaction_count;
            // Every row on a title button reacts to a CLICK: a button whose
            // row is on `enter` never fires, and nothing else would say so.
            for (button.reactions[0..button.reaction_count]) |row| {
                try expectEqual(components.EventKind.click, row.on);
            }
        }
        // Play and Quit; the finished game's title also has Levels, Options
        // and Credits.
        try expectEqual(@as(usize, if (isFinished(template.name)) 5 else 2), buttons);
        try expect(rows >= 3);
    }
}

test "the finished game's nine screens round-trip and lay out clean at 800x600, 1280x720 and 1920x1080" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const theme = theme_mod.default();
    const template = templates.find(finished_template) orelse return error.NoTemplate;
    for (finished_screen_names) |name| {
        const contents = screenFile(template, name) orelse {
            std.debug.print("{s} has no ui/{s}.json\n", .{ template.name, name });
            return error.MissingScreen;
        };
        var world = world_mod.World.init(allocator);
        defer world.deinit();
        try serialization.worldFromJson(allocator, &world, &registry, contents);
        const again = try serialization.worldToJson(allocator, &world, &registry);
        defer allocator.free(again);
        try expectEqualStrings(contents, again);
        for ([_][2]u32{ .{ 800, 600 }, .{ 1280, 720 }, .{ 1920, 1080 } }) |size| {
            var nodes: std.ArrayList(layout_mod.Node) = .empty;
            defer nodes.deinit(allocator);
            try layout_mod.layout(allocator, &world, .{
                .width = size[0],
                .height = size[1],
                .theme = &theme,
                .measure = layout_mod.syntheticMeasure(),
            }, &nodes);
            var findings = try dump.lint(allocator, nodes.items, name);
            defer findings.deinit();
            for (findings.items) |finding| {
                std.debug.print("{s}/ui/{s}.json at {d}x{d}: {s} {s}: {s}\n", .{
                    template.name,          name,           size[0],         size[1],
                    @tagName(finding.rule), finding.widget, finding.message,
                });
            }
            try expectEqual(@as(usize, 0), findings.items.len);
        }
    }
}

/// The `{name}` bindings in `text`, joined in order of appearance
/// ("Pickups: {coins} / {total}" → "{coins}{total}"), into `out`.
fn bindingsOf(out: []u8, text: []const u8) []const u8 {
    var length: usize = 0;
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
        const close = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse break;
        const binding = rest[open .. close + 1];
        if (length + binding.len > out.len) break;
        @memcpy(out[length..][0..binding.len], binding);
        length += binding.len;
        rest = rest[close + 1 ..];
    }
    return out[0..length];
}

/// Every `components.<kind>.text` in a scene file's entities (screen-space
/// Labels only: a Label with `"world": true` floats over an entity).
fn textsOf(parsed: std.json.Value, kind: []const u8, into: *std.ArrayList([]const u8)) !void {
    for (parsed.object.get("entities").?.array.items) |entity| {
        const component = entity.object.get("components").?.object.get(kind) orelse continue;
        if (component.object.get("world")) |world| if (world == .bool and world.bool) continue;
        const text = component.object.get("text") orelse continue;
        if (text == .string) try into.append(allocator, text.string);
    }
}

test "no template or example shows a counter twice: its HUD screen never repeats what a scene's Label already binds" {
    // The first-hour walk (2026-12-05, F22): Top-Down 2D's first frame read
    // "Pickups: 0 / 3" top left (the scene's Label, which counter.lua turns
    // green on a win) and again top right (the HUD screen's Text).
    const every = templates.all ++ templates.examples;
    for (&every) |*template| {
        const scene = templates.sceneOf(template) orelse continue;
        const hud = screenFile(template, "hud") orelse continue;
        var scene_json = try std.json.parseFromSlice(std.json.Value, allocator, scene, .{});
        defer scene_json.deinit();
        var hud_json = try std.json.parseFromSlice(std.json.Value, allocator, hud, .{});
        defer hud_json.deinit();
        var labels: std.ArrayList([]const u8) = .empty;
        defer labels.deinit(allocator);
        var texts: std.ArrayList([]const u8) = .empty;
        defer texts.deinit(allocator);
        try textsOf(scene_json.value, "Label", &labels);
        try textsOf(hud_json.value, "Text", &texts);
        for (texts.items) |text| {
            var text_buffer: [256]u8 = undefined;
            const text_bindings = bindingsOf(&text_buffer, text);
            if (text_bindings.len == 0) continue;
            for (labels.items) |label| {
                var label_buffer: [256]u8 = undefined;
                if (std.mem.eql(u8, text_bindings, bindingsOf(&label_buffer, label))) {
                    std.debug.print("{s}: the HUD's \"{s}\" repeats the scene's \"{s}\"\n", .{ template.name, text, label });
                    return error.CounterShownTwice;
                }
            }
        }
    }
}
