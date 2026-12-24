//! **A reaction row on a SCREEN works the way it does on a game entity**
//! (docs/UI.md → "The events, and the reaction rows").
//!
//! A screen is a world of its own (`ui/stack.zig`), so its rows run in a
//! reaction context the stack builds — and that context used to carry only the
//! game's world and bus. Every action that reaches the host through a hook
//! (`play_sound`, `rumble`) did nothing from a Button, and every action that
//! names an entity (`destroy`, `set_field`, `enable`/`disable`, `show_text`)
//! looked only in the screen's own world, so a Button could not reach the game
//! entity it named — silently, with no log line for most of them.
//!
//! Written before the fix (2026-09-24): the first run failed every test here
//! for the reason its name gives.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const haptics = @import("../runtime/haptics.zig");
const audio = @import("../audio/audio.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A top-down project with one screen of our own, `ui/menu.json`: a root and
/// one Button whose rows the test writes.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "ScreenRows", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.setHaptics(null);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// Write `ui/menu.json` — a Screen root, one widget called `Hint`, and one
    /// Button called `Press` carrying `reactions_json` — list it in the
    /// scene's `Screens`, show it and play.
    fn showMenu(self: *Fixture, reactions_json: []const u8) !void {
        const text = try std.fmt.allocPrint(allocator,
            \\{{"zigame_scene":1,"entities":[
            \\ {{"id":0,"name":"Root","parent":null,"components":{{"Screen":{{"name":"menu","pauses_world":true,"captures_input":true,"order":100}}}}}},
            \\ {{"id":1,"name":"Hint","parent":0,"components":{{"Text":{{"text":"hint","anchor":"top","pivot":"top"}}}}}},
            \\ {{"id":2,"name":"Press","parent":0,"components":{{"Button":{{"label":"Press","anchor":"center","pivot":"center","size":[260,0],"reactions":{s}}}}}}}
            \\]}}
        , .{reactions_json});
        defer allocator.free(text);
        try self.session.project.writeFile("ui/menu.json", text);
        const holder = try self.holderOf();
        try self.ops().setComponent(.{ .entity = holder, .component = "Screens", .fields_json =
            \\{"screens":[{"name":"menu","path":"ui/menu.json","show_on_start":false}]}
        });
        try self.ops().setPlayState(.playing);
        try self.ops().showScreen(.{ .name = "menu" });
    }

    /// The entity carrying the scene's `Screens` list.
    fn holderOf(self: *Fixture) !Entity {
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            if (self.session.world.hasComponent(entity, components.Screens)) return entity;
        }
        return error.NoScreensList;
    }

    /// Press the focused button — `Press` is the only focusable widget — the
    /// way a person does: `ui_accept` for one frame, then let the rows run.
    fn press(self: *Fixture) !void {
        try self.ops().injectInput(.{ .kind = .action, .name = "ui_accept", .phase = .press, .frames = 1 });
        try self.ops().step(2);
    }

    fn eventsOf(self: *Fixture, kind: []const u8) ![]api.EventRecord {
        return self.ops().events(allocator, .{ .kind = kind, .max = 100 });
    }

    fn gameEntity(self: *Fixture, name: []const u8) ?Entity {
        return self.session.findEntityByName(name);
    }
};

fn writeClip(fixture: *Fixture, rel: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ fixture.root, rel });
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
    try audio.wav.writeBlip(allocator, path, .{ .sample_rate = 48_000, .channels = 1 }, 0.25, 440);
}

test "a Button's play_sound row on a screen reaches the mixer and the trace" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeClip(&fixture, "assets/click.wav");
    try fixture.showMenu(
        \\[{"on":"click","do":"play_sound","target":"assets/click.wav","value":"0.7"}]
    );
    const engine = fixture.session.audio orelse return error.NoAudio;
    const before = engine.oneShotCount();
    try fixture.press();

    try expectEqual(before + 1, engine.oneShotCount());
    const rows = try fixture.eventsOf("audio_play");
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, 1), rows.len);
    try expect(std.mem.indexOf(u8, rows[0].detail_json, "assets/click.wav") != null);
}

test "a Button's rumble row on a screen writes the rumble row, names the button, and reaches the pads" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var pads: haptics.RecordingDevice = .{};
    fixture.session.setHaptics(pads.device());
    try fixture.showMenu(
        \\[{"on":"click","do":"rumble","value":"0.8, 0.2, 0.3"}]
    );
    try fixture.press();

    const rows = try fixture.eventsOf("rumble");
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, 1), rows.len);
    const detail = haptics.parseDetail(rows[0].detail_json).?;
    try expectEqual(@as(f32, 0.8), detail.low);
    try expectEqual(@as(f32, 0.2), detail.high);
    try expectEqual(@as(f32, 0.3), detail.seconds);
    try expectEqual(haptics.Source.reaction, detail.from);
    // The row is about a SCREEN widget: no game entity id (a screen's ids are
    // its own, and the same number may be somebody else in the game), and the
    // widget's own name, read from the screen's world.
    try expectEqual(@as(?Entity, null), rows[0].entity);
    try expectEqualStrings("Press", rows[0].entity_name);
    try expectEqual(@as(usize, 2), pads.slice().len);
}

test "a screen row that names a game entity finds it in the game" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{}}" });
    const beacon = try fixture.ops().spawn(.{ .name = "Beacon", .components_json = "{\"Transform\":{},\"Spinner\":{\"enabled\":true}}" });
    const banner = try fixture.ops().spawn(.{ .name = "Banner", .components_json = "{\"Label\":{\"text\":\"before\"}}" });
    try fixture.showMenu(
        \\[{"on":"click","do":"destroy","target":"Crate"},
        \\ {"on":"click","do":"set_field","target":"Beacon/Transform.position","value":"1, 2, 3"},
        \\ {"on":"click","do":"disable","target":"Beacon/Spinner"},
        \\ {"on":"click","do":"show_text","target":"Banner","value":"after"}]
    );
    try fixture.press();

    try expect(fixture.gameEntity("Crate") == null);
    const transform = fixture.session.world.getComponent(beacon, components.Transform).?;
    try expectEqual(@as(f32, 2), transform.position[1]);
    try expect(!fixture.session.world.getComponent(beacon, components.Spinner).?.enabled);
    try expectEqualStrings("after", fixture.session.world.getComponent(banner, components.Label).?.getText());
}

test "a name the screen itself has is the screen's, before the game's" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A game entity called `Hint` — and the screen has a `Hint` of its own.
    _ = try fixture.ops().spawn(.{ .name = "Hint", .components_json = "{\"Transform\":{}}" });
    try fixture.showMenu(
        \\[{"on":"click","do":"destroy","target":"Hint"}]
    );
    try fixture.press();
    // The screen's widget went; the game's entity of the same name stayed.
    try expect(fixture.gameEntity("Hint") != null);
    const menu = fixture.session.screens.find("menu").?;
    try expect(@import("../components/reactions.zig").findByName(&menu.world, "Hint") == null);
}

test "a button starts the game from a script, with no row on it, behind the title that pauses the world" {
    const kit_mod = @import("screen_test_kit.zig");
    var kit = try kit_mod.Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene(
            "\"Screens\":{\"screens\":[]},\"Script\":{\"path\":\"scripts/game.lua\"},\"Variables\":{\"vars\":[{\"name\":\"running\",\"kind\":\"flag\"},{\"name\":\"told\",\"number\":0}]}",
        ) },
        .{ .path = "scripts/game.lua", .text =
        \\zigame.on("ui_click", function(event)
        \\  if event.widget == "Play" then
        \\    zigame.vars.set("running", true)
        \\    zigame.ui.hide(event.screen)
        \\  end
        \\end)
        \\zigame.on("game_start", function() zigame.vars.add("told", 1) end)
        },
        .{ .path = "ui/title.json", .text =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Title","components":{"Screen":{}}},
        \\{"id":1,"name":"Play","parent":0,"components":{"Button":{"label":"Play","reactions":[{"on":"click","do":"emit_event","target":"game_start"}]}}}]}
        },
    });
    defer kit.deinit();
    try kit.show("title");
    try kit.step(2);
    try kit.tap(.{ .kind = .action, .name = "ui_accept" }, 3);
    try kit.step(3);
    const table = components.variables_mod.tableConst(&kit.session.world).?;
    try expect(table.get("running").?.flag);
    try expect(!kit.shown("title"));
    // The row's own event stays on the screen: `check` says so, and says what to write.
    try expectEqual(@as(f64, 0), table.get("told").?.number);
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    for (result.diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "zigame.on(\"ui_click\", function(event) if event.widget == \"Play\" then") != null) break;
    } else return error.NothingSaid;
}
