const std = @import("std");
const ui_validate = @import("ui_validate.zig");
const project_mod = @import("project.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");
const serialization = @import("../scene/serialization.zig");
const components = @import("../components/mod.zig");
const strings_mod = @import("../ui/strings.zig");
const fields_registry = @import("../scripting/fields_registry.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A throwaway top-down project, its default scene loaded — the same starting
/// point `zigame check` has.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    project: project_mod.Project,
    /// The registry `check` has: the built-ins and every script field the
    /// project's (packages') scripts declare. Heap: it must not move.
    fields: *fields_registry.FieldsRegistry,
    world: world_mod.World,
    table: strings_mod.Table,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "top_down_2d", "Check", .{ .git = false });
        errdefer project.deinit();

        const fields = try allocator.create(fields_registry.FieldsRegistry);
        errdefer allocator.destroy(fields);
        try fields.init(allocator, root);
        errdefer fields.deinit();

        var world = world_mod.World.init(allocator);
        errdefer world.deinit();
        const scene = try project.readFile(allocator, "scenes/main.json", 1 << 20);
        defer allocator.free(scene);
        try serialization.worldFromJson(allocator, &world, &fields.registry, scene);

        return .{
            .tmp = tmp,
            .root = root,
            .project = project,
            .fields = fields,
            .world = world,
            .table = strings_mod.empty(allocator),
        };
    }

    fn deinit(self: *Fixture) void {
        self.table.deinit();
        self.world.deinit();
        self.fields.deinit();
        allocator.destroy(self.fields);
        self.project.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn run(self: *Fixture) ![]ui_validate.Diagnostic {
        return ui_validate.diagnose(allocator, &self.project, &self.fields.registry, &self.world, &self.table);
    }

    fn free(_: *Fixture, list: []ui_validate.Diagnostic) void {
        for (list) |diagnostic| {
            allocator.free(diagnostic.message);
            if (diagnostic.path) |path| allocator.free(path);
        }
        allocator.free(list);
    }
};

fn mentions(list: []const ui_validate.Diagnostic, needle: []const u8) bool {
    for (list) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, needle) != null) return true;
    }
    return false;
}

fn errorCount(list: []const ui_validate.Diagnostic) usize {
    var found: usize = 0;
    for (list) |diagnostic| {
        if (diagnostic.severity == .err) found += 1;
    }
    return found;
}

test "the template's own screens are clean" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const list = try fixture.run();
    defer fixture.free(list);
    for (list) |diagnostic| std.debug.print("unexpected: {s}\n", .{diagnostic.message});
    try expectEqual(@as(usize, 0), list.len);
}

test "a screen file the list names but the project does not have is an error" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const owner = components.screens_mod.find(&fixture.world).?;
    const table = fixture.world.getComponentMut(
        blk: {
            for (fixture.world.entitiesWith(components.Screens)) |entity| break :blk entity;
            return error.NoScreens;
        },
        components.Screens,
    ).?;
    _ = owner;
    table.screens[0].setPath("ui/nope.json");

    const list = try fixture.run();
    defer fixture.free(list);
    try expect(mentions(list, "ui/nope.json"));
    try expect(errorCount(list) >= 1);
}

test "a @key nothing answers is an error, and one the table has is not" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Point the title's Play button at a key.
    const title = try fixture.project.readFile(allocator, "ui/title.json", 1 << 20);
    defer allocator.free(title);
    const keyed = try std.mem.replaceOwned(u8, allocator, title, "\"label\": \"Play\"", "\"label\": \"@play\"");
    defer allocator.free(keyed);
    try fixture.project.writeFile("ui/title.json", keyed);

    {
        const list = try fixture.run();
        defer fixture.free(list);
        try expect(mentions(list, "@play"));
        try expect(errorCount(list) >= 1);
    }

    // …and with the key in the table there is nothing to say.
    try fixture.table.set("play", "Play");
    const list = try fixture.run();
    defer fixture.free(list);
    try expect(!mentions(list, "@play"));
}

test "an {action:...} nothing answers is an error on a screen and behind a @key, with the closest action" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const title = try fixture.project.readFile(allocator, "ui/title.json", 1 << 20);
    defer allocator.free(title);
    const asking = try std.mem.replaceOwned(u8, allocator, title, "\"label\": \"Play\"", "\"label\": \"{action:ui_acept} Play\"");
    defer allocator.free(asking);
    try fixture.project.writeFile("ui/title.json", asking);
    {
        const list = try fixture.run();
        defer fixture.free(list);
        try expect(mentions(list, "shows {action:ui_acept}, and project.json's input has no action called \"ui_acept\" (did you mean \"ui_accept\"?)"));
    }

    const right = try std.mem.replaceOwned(u8, allocator, title, "\"label\": \"Play\"", "\"label\": \"@play\"");
    defer allocator.free(right);
    try fixture.project.writeFile("ui/title.json", right);
    try fixture.table.set("play", "Play {action:nowhere}");
    {
        const list = try fixture.run();
        defer fixture.free(list);
        try expect(mentions(list, "{action:nowhere}"));
    }
    try fixture.table.set("play", "Play {action:ui_accept}");
    const list = try fixture.run();
    defer fixture.free(list);
    try expect(!mentions(list, "{action:"));
}

test "a Bar source that names nothing real is an error, in every shape" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const hud = try fixture.project.readFile(allocator, "ui/hud.json", 1 << 20);
    defer allocator.free(hud);

    const cases = [_]struct { source: []const u8, needle: []const u8 }{
        .{ .source = "Player/Healthz.current", .needle = "no component called" },
        .{ .source = "Player/Health.nope", .needle = "has no field" },
        .{ .source = "{nothing}", .needle = "declares no variable" },
        .{ .source = "", .needle = "shows nothing" },
        .{ .source = "Player/Health", .needle = "not a Component.field" },
        .{ .source = "Tag.value", .needle = "not a number" },
    };
    for (cases) |case| {
        const replacement = try std.fmt.allocPrint(allocator, "\"source\": \"{s}\"", .{case.source});
        defer allocator.free(replacement);
        const broken = try std.mem.replaceOwned(u8, allocator, hud, "\"source\": \"{coins}\"", replacement);
        defer allocator.free(broken);
        try fixture.project.writeFile("ui/hud.json", broken);
        const list = try fixture.run();
        defer fixture.free(list);
        if (!mentions(list, case.needle)) {
            std.debug.print("source \"{s}\": nothing said \"{s}\"; got:\n", .{ case.source, case.needle });
            for (list) |diagnostic| std.debug.print("  {s}\n", .{diagnostic.message});
            return error.NotDiagnosed;
        }
    }
}

/// The findings with `old` in a screen's file changed for `"key": "value"`, and
/// the file put back; the caller frees them.
fn runWith(fixture: *Fixture, file: []const u8, old: []const u8, key: []const u8, value: []const u8) ![]ui_validate.Diagnostic {
    const screen = try fixture.project.readFile(allocator, file, 1 << 20);
    defer allocator.free(screen);
    const new = try std.fmt.allocPrint(allocator, "\"{s}\": \"{s}\"", .{ key, value });
    defer allocator.free(new);
    const changed = try std.mem.replaceOwned(u8, allocator, screen, old, new);
    defer allocator.free(changed);
    try expect(!std.mem.eql(u8, screen, changed));
    try fixture.project.writeFile(file, changed);
    defer fixture.project.writeFile(file, screen) catch {};
    return fixture.run();
}

test "a bar may show what the running game answers: how far a quest is, and the player's options" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.project.writeFile("quests/lamp.quest.json", "{ \"title\": \"The lamp\", \"steps\": [ { \"text\": \"Buy oil\" } ] }");
    for ([_]struct { source: []const u8, finding: ?[]const u8 }{
        .{ .source = "{quest.progress}", .finding = null },
        .{ .source = "{quest.step}", .finding = null },
        .{ .source = "{quest.lamp.steps.2.count}", .finding = null },
        .{ .source = "{setting.volume.music}", .finding = null },
        .{ .source = "{setting.fullscreen}", .finding = null },
        .{ .source = "{quest.title}", .finding = "reads \"{quest.title}\", which is words, not a number" },
        .{ .source = "{quest.progres}", .finding = "reads \"{quest.progres}\", and a quest has no such name (title, text, state, progress, step or steps.1, and of a step state, count, to or progress)" },
        .{ .source = "{quest.lantern.progress}", .finding = "reads \"{quest.lantern.progress}\", and there is no quests/lantern.quest.json" },
        .{ .source = "{setting.brightness}", .finding = "declares no variable" },
    }) |case| {
        const list = try runWith(&fixture, "ui/hud.json", "\"source\": \"{coins}\"", "source", case.source);
        defer fixture.free(list);
        try expectOnly(list, case.source, case.finding);
    }
}

test "a text that names a quest nobody has, or a word a quest does not have, says so" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.project.writeFile("quests/lamp.quest.json", "{ \"title\": \"The lamp\", \"steps\": [ { \"text\": \"Buy oil\" } ] }");
    try fixture.table.set("goal", "Now: {quest.lantern.step}");
    for ([_]struct { words: []const u8, finding: ?[]const u8 }{
        .{ .words = "{quest.title}: {quest.step} ({quest.step.progress})", .finding = null },
        .{ .words = "{quest.lamp.title}, {coins} coins", .finding = null },
        .{ .words = "{{quest.nothing}", .finding = null },
        .{ .words = "Now {quest.steps}", .finding = "reads \"{quest.steps}\", and a quest has no such name" },
        .{ .words = "@goal", .finding = "reads \"{quest.lantern.step}\", and there is no quests/lantern.quest.json" },
    }) |case| {
        const list = try runWith(&fixture, "ui/title.json", "\"label\": \"Play\"", "label", case.words);
        defer fixture.free(list);
        try expectOnly(list, case.words, case.finding);
    }
}

test "a variable the game has may be called like something of a quest: it is the game's, and no mistake" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const owner = for (fixture.world.entitiesWith(components.Variables)) |entity| break entity else return error.NoVariables;
    const table = fixture.world.getComponentMut(owner, components.Variables).?;
    for ([_][]const u8{ "quest.gold", "quest.title" }) |name| _ = table.declare(name).?;
    for ([_]struct { words: []const u8, finding: ?[]const u8 }{
        .{ .words = "{quest.gold} {quest.title} {quest.progress}", .finding = null },
        .{ .words = "{quest.silver}", .finding = "reads \"{quest.silver}\", and a quest has no such name" },
    }) |case| {
        const list = try runWith(&fixture, "ui/title.json", "\"label\": \"Play\"", "label", case.words);
        defer fixture.free(list);
        try expectOnly(list, case.words, case.finding);
    }
    for ([_][]const u8{ "{quest.gold}", "{quest.title}" }) |source| {
        const list = try runWith(&fixture, "ui/hud.json", "\"source\": \"{coins}\"", "source", source);
        defer fixture.free(list);
        try expectOnly(list, source, null);
    }
}

/// One finding that holds `needle`, or none at all.
fn expectOnly(list: []const ui_validate.Diagnostic, about: []const u8, needle: ?[]const u8) !void {
    const is_right = if (needle) |words| list.len == 1 and mentions(list, words) else list.len == 0;
    if (is_right) return;
    std.debug.print("\"{s}\": expected {s}; got {d}:\n", .{ about, needle orelse "nothing", list.len });
    for (list) |diagnostic| std.debug.print("  {s}\n", .{diagnostic.message});
    return error.WrongFindings;
}

test "a screen file with no Screen root cannot be shown, and check says so" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.project.writeFile("ui/pause.json",
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    { "id": 0, "name": "Lonely", "parent": null, "components": { "Text": { "text": "hi" } } }
        \\  ]
        \\}
        \\
    );
    const list = try fixture.run();
    defer fixture.free(list);
    try expect(mentions(list, "carries a Screen"));
}

test "a settings page that names a page there is not is an error, and one with real pages is not" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const screen =
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    { "id": 0, "name": "Pause", "parent": null, "components": { "Screen": {} } },
        \\    { "id": 1, "name": "Options", "parent": 0, "components": { "SettingsPage": { "pages": "PAGES" } } }
        \\  ]
        \\}
        \\
    ;
    const wrong = try std.mem.replaceOwned(u8, allocator, screen, "PAGES", "keyboard, colours");
    defer allocator.free(wrong);
    try fixture.project.writeFile("ui/pause.json", wrong);
    {
        const list = try fixture.run();
        defer fixture.free(list);
        try expect(mentions(list, "Options has a page called \"colours\""));
        try expectEqual(@as(usize, 1), errorCount(list));
    }
    const right = try std.mem.replaceOwned(u8, allocator, screen, "PAGES", "keyboard, seeing");
    defer allocator.free(right);
    try fixture.project.writeFile("ui/pause.json", right);
    const list = try fixture.run();
    defer fixture.free(list);
    try expectEqual(@as(usize, 0), errorCount(list));
}

test "a ui file nobody lists is a screen by its name, and what is wrong in it is a warning" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Nothing wrong: nothing said. It is shown as `bag`.
    try fixture.project.writeFile("ui/bag.json",
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Root","components":{"Screen":{"name":"bag","layer":"window"}}}]}
    );
    const clean = try fixture.run();
    defer fixture.free(clean);
    for (clean) |diagnostic| std.debug.print("unexpected: {s}\n", .{diagnostic.message});
    try expectEqual(@as(usize, 0), clean.len);

    // Two that could not be shown: a project still builds with them in it.
    try fixture.project.writeFile("ui/orphan.json", "{ \"zigame_scene\": 1, \"entities\": [] }\n");
    try fixture.project.writeFile("ui/half.json", "{ \"zigame_scene\": 1, \"entities\": [ }\n");
    const list = try fixture.run();
    defer fixture.free(list);
    try expect(mentions(list, "carries a Screen"));
    try expectEqual(@as(usize, 2), list.len);
    try expectEqualStrings("ui/half.json", list[0].path.?);
    try expectEqualStrings("ui/orphan.json", list[1].path.?);
    try expectEqual(@as(usize, 0), errorCount(list));
}

test "a theme with more styles than it holds, or a name no widget can say, is a warning" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.project.writeFile("project.json",
        \\{"name":"Styles","theme":{"styles":{"a_name_that_is_far_too_long_to_keep":{"glow":1}}}}
    );
    const list = try fixture.run();
    defer fixture.free(list);
    try expect(mentions(list, "1 style(s) it cannot keep"));
    try expectEqual(@as(usize, 0), errorCount(list));
}

test "a game made with 1.0 is told of its theme's tenth style, and one made today keeps it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.project.setManifestKey(std.testing.allocator, "theme",
        \\{"styles":{"a":{"size":1},"b":{"size":2},"c":{"size":3},"d":{"size":4},"e":{"size":5},"f":{"size":6},"g":{"size":7},"h":{"size":8},"i":{"size":9},"j":{"size":10}}}
    );
    for ([_]bool{ false, true }) |is_old| {
        if (is_old) try fixture.project.setManifestKey(std.testing.allocator, "engine", "\"1.0.0\"");
        const list = try fixture.run();
        defer fixture.free(list);
        try expectEqual(is_old, mentions(list, "names 1 style(s) it cannot keep: a theme holds 12 with screens_draw_as_written off"));
        try expectEqual(@as(usize, 0), errorCount(list));
    }
}

test "a theme that is not an object is an error" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const manifest = try fixture.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest);
    const broken = try std.mem.replaceOwned(
        u8,
        allocator,
        manifest,
        "{",
        "{\n  \"theme\": 3,",
    );
    defer allocator.free(broken);
    try fixture.project.writeFile("project.json", broken);
    const list = try fixture.run();
    defer fixture.free(list);
    try expect(mentions(list, "theme"));
}

test "a style the theme does not have is a warning, and a panel's picture or a style's that is not there is an error" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const title = try fixture.project.readFile(allocator, "ui/title.json", 1 << 20);
    defer allocator.free(title);
    // The screen leaves a style and a picture unwritten (they are newer than
    // 1.0.0 and at their defaults), so they go in beside keys it has.
    const styled = try std.mem.replaceOwned(u8, allocator, title, "\"font\": \"\",", "\"font\": \"\", \"style\": \"neno\",");
    defer allocator.free(styled);
    try expect(styled.len > title.len);
    const pictured = try std.mem.replaceOwned(u8, allocator, styled, "\"gap\": 32,", "\"gap\": 32, \"image\": \"assets/textures/frame.png\",");
    defer allocator.free(pictured);
    try expect(pictured.len > styled.len);
    try fixture.project.writeFile("ui/title.json", pictured);

    {
        const list = try fixture.run();
        defer fixture.free(list);
        try expect(mentions(list, "names style \"neno\""));
        try expect(mentions(list, "assets/textures/frame.png"));
        for (list) |diagnostic| {
            if (std.mem.indexOf(u8, diagnostic.message, "neno") != null) try expectEqual(.warn, diagnostic.severity);
            if (std.mem.indexOf(u8, diagnostic.message, "frame.png") != null) try expectEqual(.err, diagnostic.severity);
        }
    }

    // The theme gains the style (its own picture missing) and the panel's picture lands.
    const manifest = try fixture.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest);
    // Once, at the top: every nested object opens with "{\n" too.
    try expect(std.mem.startsWith(u8, manifest, "{\n"));
    const themed = try std.mem.concat(allocator, u8, &.{ "{\n  \"theme\": { \"styles\": { \"neno\": { \"glow\": 4, \"image\": \"assets/textures/card.png\" } } },\n", manifest[2..] });
    defer allocator.free(themed);
    try fixture.project.writeFile("project.json", themed);
    try fixture.project.writeFile("assets/textures/frame.png", "not checked here");

    const list = try fixture.run();
    defer fixture.free(list);
    try expect(!mentions(list, "names style \"neno\""));
    try expect(!mentions(list, "frame.png"));
    try expect(mentions(list, "assets/textures/card.png"));
    try expect(errorCount(list) >= 1);
}

test "a font nothing draws is a warning that names what zigame bundles, and a bundled one says how to bring it in" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // The theme names a bundled face the project has no copy of, a style a
    // near miss of one, and a screen's Text a face nobody has.
    const manifest = try fixture.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest);
    try expect(std.mem.startsWith(u8, manifest, "{\n"));
    const themed = try std.mem.concat(allocator, u8, &.{ "{\n  \"theme\": { \"font\": \"Monoton\", \"styles\": { \"title\": { \"font\": \"press-start-2p\" } } },\n", manifest[2..] });
    defer allocator.free(themed);
    try fixture.project.writeFile("project.json", themed);
    const title = try fixture.project.readFile(allocator, "ui/title.json", 1 << 20);
    defer allocator.free(title);
    try expect(std.mem.indexOf(u8, title, "\"font\": \"\"") != null);
    const lettered = try std.mem.replaceOwned(u8, allocator, title, "\"font\": \"\"", "\"font\": \"Papyrus\"");
    defer allocator.free(lettered);
    try fixture.project.writeFile("ui/title.json", lettered);

    {
        const list = try fixture.run();
        defer fixture.free(list);
        try expect(mentions(list, "the theme names font \"Monoton\", which zigame bundles"));
        try expect(mentions(list, "zigame theme <dir> fonts add Monoton"));
        try expect(mentions(list, "style \"title\" names font \"press-start-2p\""));
        try expect(mentions(list, "did you mean \"Press Start 2P\""));
        try expect(mentions(list, "names font \"Papyrus\""));
        try expect(mentions(list, "Bebas Neue"));
        for (list) |diagnostic| {
            if (std.mem.indexOf(u8, diagnostic.message, "names font") != null) try expectEqual(.warn, diagnostic.severity);
        }
    }

    // The project has the faces: Monoton as a fonts entry, the style's name
    // spelled right, the Text's face the engine's own. Nothing is said.
    try fixture.project.writeFile("assets/fonts/Monoton/Monoton-Regular.ttf", "not read by check");
    try fixture.project.setFont(allocator, "Monoton", "assets/fonts/Monoton/Monoton-Regular.ttf");
    const fixed_manifest = try fixture.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(fixed_manifest);
    const spelled = try std.mem.replaceOwned(u8, allocator, fixed_manifest, "press-start-2p", "Monoton");
    defer allocator.free(spelled);
    try fixture.project.writeFile("project.json", spelled);
    const plain = try std.mem.replaceOwned(u8, allocator, lettered, "\"font\": \"Papyrus\"", "\"font\": \"mono\"");
    defer allocator.free(plain);
    try fixture.project.writeFile("ui/title.json", plain);
    const list = try fixture.run();
    defer fixture.free(list);
    try expect(!mentions(list, "names font"));
}

test "a Label in the open scene naming a bundled font is told the same" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const entity = try fixture.world.createEntity();
    var label: components.Label = .{};
    label.setFont("Creepster");
    try fixture.world.setComponent(entity, components.Label, label);
    const list = try fixture.run();
    defer fixture.free(list);
    try expect(mentions(list, "names font \"Creepster\", which zigame bundles"));
}

test "a @key in a time line, a conversation or a quest that strings.json does not have is told by its place" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // One of its times is two hundred digits long, and is told like any other.
    try fixture.project.writeFile("timelines/intro.timeline.json",
        \\{ "lines": [ { "at": 1e-200, "text": "@hlat" }, { "at": 1.5, "who": "@guard", "text": "@halt" }, { "at": 1.75, "text": "@hlat" } ] }
    );
    try fixture.project.writeFile("talks/guard.talk.json",
        \\{ "speakers": [ { "id": "guard", "name": "@gaurd" } ],
        \\  "lines": [ { "who": "guard", "say": "@halt" }, { "say": "@long", "choices": [ { "say": "@bye" } ] } ] }
    );
    try fixture.project.writeFile("quests/lamp.quest.json", "{ \"title\": \"@lamp\", \"text\": \"To light @ dusk\", \"steps\": [ { \"text\": \"Buy oil\" }, { \"text\": \"@light\" } ] }");
    try fixture.table.set("guard", "Guard");
    try fixture.table.set("halt", "Halt!");
    try fixture.table.set("light", "Light it");
    const long: [192]u8 = @splat('x');
    try fixture.table.set("long", &long);

    const list = try fixture.run();
    defer fixture.free(list);
    const expected = [_][2][]const u8{
        .{ "timelines/intro.timeline.json", "a line is \"@hlat\", and strings.json has no \"hlat\" (did you mean \"@halt\"?)" },
        .{ "timelines/intro.timeline.json", "the line at 1.75 s is \"@hlat\", and strings.json has no \"hlat\" (did you mean \"@halt\"?)" },
        .{ "talks/guard.talk.json", "speakers[0].name is \"@gaurd\", and strings.json has no \"gaurd\" (did you mean \"@guard\"?)" },
        .{ "talks/guard.talk.json", "lines[1].say is \"@long\", which is 192 bytes long in strings.json; at most 191 are shown at once" },
        .{ "talks/guard.talk.json", "lines[1].choices[0].say is \"@bye\", and strings.json has no \"bye\"" },
        .{ "quests/lamp.quest.json", "title is \"@lamp\", and strings.json has no \"lamp\"" },
    };
    try expectEqual(expected.len, list.len);
    for (expected, list) |wanted, diagnostic| {
        try std.testing.expectEqualStrings(wanted[0], diagnostic.path.?);
        try std.testing.expectEqualStrings(wanted[1], diagnostic.message);
        try expect(diagnostic.severity == .err);
    }
}

test "a button that plays a time line, starts a conversation or a quest nobody has says so" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.project.writeFile("timelines/intro.timeline.json", "{ \"length\": 2 }");
    const title = try fixture.project.readFile(allocator, "ui/title.json", 1 << 20);
    defer allocator.free(title);
    for ([_]struct { do: []const u8, target: []const u8, finding: ?[]const u8 }{
        .{ .do = "play_timeline", .target = "intro", .finding = null },
        .{ .do = "play_timeline", .target = "outro", .finding = "PlayButton: Button reaction 1 names the time line \"outro\": no entity with a Timeline is called that, and there is no timelines/outro.timeline.json" },
        .{ .do = "start_talk", .target = "guard", .finding = "PlayButton: Button reaction 1 names the conversation \"guard\": no entity with a Talk is called that, and there is no talks/guard.talk.json" },
        .{ .do = "start_quest", .target = "lamp", .finding = "PlayButton: Button reaction 1 names the quest \"lamp\": there is no quests/lamp.quest.json" },
    }) |case| {
        const new = try std.fmt.allocPrint(allocator, "\"reactions\": [{{\"on\": \"click\", \"do\": \"{s}\", \"target\": \"{s}\"}}, {{", .{ case.do, case.target });
        defer allocator.free(new);
        const at = std.mem.indexOf(u8, title, "\"PlayButton\"") orelse return error.NoPlayButton;
        const rows = std.mem.indexOfPos(u8, title, at, "\"reactions\"") orelse return error.NoRows;
        const first = std.mem.indexOfPos(u8, title, rows, "{") orelse return error.NoRows;
        const changed = try std.mem.concat(allocator, u8, &.{ title[0..rows], new, title[first + 1 ..] });
        defer allocator.free(changed);
        try fixture.project.writeFile("ui/title.json", changed);
        const list = try fixture.run();
        defer fixture.free(list);
        try expectOnly(list, case.target, case.finding);
    }
}
