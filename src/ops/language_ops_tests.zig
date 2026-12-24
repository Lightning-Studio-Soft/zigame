//! A game that speaks several languages, played: `language_ops.zig`.
const std = @import("std");
const Dir = std.Io.Dir;
const api = @import("api.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const harness = @import("../harness/harness.zig");
const kit_mod = @import("screen_test_kit.zig");
const language_ops = @import("language_ops.zig");
const layout = @import("../ui/layout.zig");
const Session = @import("ops.zig").Session;
const window_ops = @import("window_ops.zig");

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scene = kit_mod.gameScene("\"Screens\":{\"screens\":[]},\"Script\":{\"path\":\"scripts/game.lua\"},\"Variables\":{\"vars\":[{\"name\":\"gold\",\"number\":1200},{\"name\":\"bought\"}]}");
/// A row whose first line is longer in German, so the button after it stands elsewhere.
const shop =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Shop","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"focus"}}},
    \\{"id":1,"name":"Column","parent":0,"components":{"Panel":{"layout":"column","gap":10,"padding":0,"size":[1200,900],"width_mode":"pixels","height_mode":"pixels","anchor":"top_left","pivot":"top_left"}}},
    \\{"id":2,"name":"Row","parent":1,"components":{"Panel":{"layout":"row","justify":"start","gap":10,"padding":0,"size":[100,80],"height_mode":"pixels"}}},
    \\{"id":3,"name":"Greeting","parent":2,"components":{"Text":{"text":"@greeting","width_mode":"fit","height_mode":"fit"}}},
    \\{"id":4,"name":"Buy","parent":2,"components":{"Button":{"label":"@buy","size":[200,60],"reactions":[{"on":"click","do":"add_to_variable","target":"bought","value":"1"}]}}},
    \\{"id":5,"name":"Only","parent":1,"components":{"Text":{"text":"@only","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":6,"name":"Spoken","parent":1,"components":{"Text":{"text":"{setting.language} {setting.language.name}","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":7,"name":"Language","parent":1,"components":{"Dropdown":{"items":"setting.languages","bind":"setting.language"}}}]}
;
const game_lua =
    \\function on_start()
    \\  zigame.ui.set_items("goods", { { id = "rope", name = "rope" } })
    \\end
;
const english = "{\"buy\":\"Buy\",\"greeting\":\"You have {gold:,}\",\"only\":\"Only here\",\"price\":\"{name} for {price:,} of your {gold:,}\",\"rope\":\"a rope\"}";
const german = "{\"buy\":\"Kaufen\",\"greeting\":\"Du besitzt im Augenblick {gold:,} Taler\",\"only\":\"\",\"price\":\"{price:,} von {gold:,} f\u{FC}r {name}\",\"rope\":\"ein Seil\"}";
const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/game.lua", .text = game_lua },
    .{ .path = "ui/shop.json", .text = shop },
    .{ .path = "strings.json", .text = english },
    .{ .path = "strings.de.json", .text = german },
    .{ .path = "strings.pt-BR.json", .text = "{\"language.name\":\"Brasileiro\",\"buy\":\"Comprar\"}" },
};

fn open() !Kit {
    var kit = try Kit.init(&files);
    errdefer kit.deinit();
    try kit.show("shop");
    try kit.step(2);
    return kit;
}

/// The player quits, and starts the game again the next day.
fn comeBack(kit: *Kit) !void {
    kit.session.deinit();
    kit.session = try Session.open(allocator, std.testing.io, kit.root);
    try kit.session.loadDefaultScene();
    kit.session.ui_width = 1920;
    kit.session.ui_height = 1080;
    try kit.session.ops().setPlayState(.playing);
    try kit.show("shop");
    try kit.step(2);
}

fn nodeOf(kit: *Kit, name: []const u8, nodes: *std.ArrayList(layout.Node)) !layout.Node {
    nodes.clearRetainingCapacity();
    try kit.session.presentationNodes(1920, 1080, nodes);
    for (nodes.items) |node| if (node.part == .none and std.mem.eql(u8, node.name, name)) return node;
    return error.NoSuchWidget;
}

fn expectSays(kit: *Kit, name: []const u8, expected: []const u8) !void {
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    try expectEqualStrings(expected, (try nodeOf(kit, name, &nodes)).text);
}

fn placeOf(kit: *Kit, name: []const u8) !layout.Rect {
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    return (try nodeOf(kit, name, &nodes)).rect;
}

test "ops.language: a player's choice is said at once and the next day, and a line it lacks in the game's own" {
    var kit = try open();
    defer kit.deinit();
    try expectSays(&kit, "Greeting", "You have 1,200");
    try expectSays(&kit, "Spoken", "en English");
    // The list of them is the game's own first, then the others by their tags.
    const box = try placeOf(&kit, "Language");
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = box.x + 20, .y = box.y + 20 }, 2);
    try kit.tap(.{ .kind = .key, .name = "Down" }, 2);
    try kit.tap(.{ .kind = .key, .name = "Return" }, 2);
    try expectSays(&kit, "Greeting", "Du besitzt im Augenblick 1,200 Taler");
    try expectSays(&kit, "Buy", "Kaufen");
    try expectSays(&kit, "Only", "Only here");
    try expectSays(&kit, "Spoken", "de Deutsch");
    try expectSays(&kit, "Language", "Deutsch");

    try comeBack(&kit);
    try expectSays(&kit, "Buy", "Kaufen");
    try expect(language_ops.choose(kit.session, "pt-br"));
    try expectSays(&kit, "Buy", "Comprar");
    try expectSays(&kit, "Spoken", "pt-BR Brasileiro");
    try expect(!language_ops.choose(kit.session, "fr"));
    try expectSays(&kit, "Buy", "Comprar");
    // Back to the game's own is a choice too.
    try expect(language_ops.choose(kit.session, "en"));
    try comeBack(&kit);
    language_ops.setWished(kit.session, "de");
    try expectSays(&kit, "Buy", "Buy");
}

test "ops.language: a game made with 1.0 speaks a file it has beside its lines only when somebody asks for it" {
    var kit = try open();
    defer kit.deinit();
    try kit.session.project.setManifestKey(std.testing.allocator, "engine", "\"1.0.0\"");
    language_ops.setWished(kit.session, "de-AT,de;q=0.8");
    try expectSays(&kit, "Buy", "Buy");
    try expect(language_ops.choose(kit.session, "de"));
    try expectSays(&kit, "Buy", "Kaufen");
    // Made anew with 1.1, it answers the machine.
    try expect(language_ops.choose(kit.session, ""));
    try expectSays(&kit, "Buy", "Buy");
    try kit.session.project.setManifestKey(std.testing.allocator, "engine", "\"1.1.0\"");
    language_ops.setWished(kit.session, "de");
    try expectSays(&kit, "Buy", "Kaufen");
}

test "ops.language: who has not chosen reads the first language their machine asks for that the game speaks" {
    var kit = try open();
    defer kit.deinit();
    language_ops.setWished(kit.session, "fr-FR,de-AT;q=0.8,en;q=0.5");
    try expectSays(&kit, "Buy", "Kaufen");
    language_ops.setWished(kit.session, "pt_PT.UTF-8");
    try expectSays(&kit, "Buy", "Comprar");
    language_ops.setWished(kit.session, "ja,ko");
    try expectSays(&kit, "Buy", "Buy");
    language_ops.setWished(kit.session, "en-GB,de");
    try expectSays(&kit, "Buy", "Buy");
    // Their own word counts for more, and taking it back asks the machine again.
    language_ops.setWished(kit.session, "de");
    try expect(language_ops.choose(kit.session, "pt-BR"));
    try expectSays(&kit, "Buy", "Comprar");
    try expect(language_ops.choose(kit.session, ""));
    try expectSays(&kit, "Buy", "Kaufen");
}

test "ops.language: a file saved by hand is heard on the screen that is up, a new one is one more language" {
    var kit = try open();
    defer kit.deinit();
    try expect(language_ops.choose(kit.session, "de"));
    try kit.save("strings.de.json", "{\"buy\":\"Her damit\"}");
    try expectSays(&kit, "Buy", "Her damit");
    try expectSays(&kit, "Greeting", "You have 1,200");
    // One that is no table keeps what was said, and says so.
    try kit.save("strings.de.json", "{\"buy\":");
    try expectSays(&kit, "Buy", "Her damit");
    try expect(std.mem.indexOf(u8, kit.session.hot_reload.lastProblem(), "strings.de.json: error: a flat JSON object") != null);
    // So does one a newer zigame wrote, with both numbers.
    try kit.save("strings.de.json", "{\"zigame_strings\":99,\"buy\":\"Da\"}");
    try expectSays(&kit, "Buy", "Her damit");
    try expect(std.mem.indexOf(u8, kit.session.hot_reload.lastProblem(), "zigame_strings is 99, and this one reads up to ") != null);

    try expect(!language_ops.choose(kit.session, "it"));
    try kit.save("strings.it.json", "{\"buy\":\"Compra\"}");
    try kit.step(1);
    const table = kit.session.screen_state.tables.find("setting.languages").?;
    try expectEqual(@as(usize, 4), table.rows.items.len);
    try expect(language_ops.choose(kit.session, "it"));
    try expectSays(&kit, "Buy", "Compra");

    // The own table is another: what the chosen one lacks is said in that.
    try kit.save("strings.json", "{\"buy\":\"Buy it\",\"greeting\":\"Welcome\",\"only\":\"Here\"}");
    try expectSays(&kit, "Buy", "Compra");
    try expectSays(&kit, "Greeting", "Welcome");

    // It is gone, and so is what was said in it.
    const path = try std.fs.path.join(allocator, &.{ kit.root, "strings.it.json" });
    defer allocator.free(path);
    try Dir.cwd().deleteFile(std.testing.io, path);
    kit.session.watcher.?.scanOnce();
    kit.session.watcher.?.scanOnce();
    _ = kit.session.pump();
    try expectSays(&kit, "Buy", "Buy it");

    // Another file for the game's own language is none more to choose, and nobody reads it.
    try kit.save("strings.en.json", "{\"buy\":\"Take it\"}");
    try kit.step(1);
    try expectEqual(@as(usize, 3), kit.session.screen_state.tables.find("setting.languages").?.rows.items.len);
    try expectSays(&kit, "Buy", "Buy it");
}

/// Rows that are made once for a screen, out of the lines there were then.
const journey =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Journey","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"focus"}}},
    \\{"id":1,"name":"Kept","parent":0,"components":{"SaveSlots":{"row_text":"@saved","anchor":"top_left","pivot":"top_left","size":[600,300]}}},
    \\{"id":2,"name":"Places","parent":0,"components":{"LevelSelect":{"row_text":"@level","anchor":"top_right","pivot":"top_right","size":[600,300]}}}]}
;

test "ops.language: the rows of saved games and of levels are said again in another language, and when its file is saved" {
    const spoken = files ++ [_]kit_mod.File{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[]},\"Levels\":{\"levels\":[{\"name\":\"Meadow\",\"scene\":\"scenes/main.json\"}]}") },
        .{ .path = "ui/journey.json", .text = journey },
        .{ .path = "strings.json", .text = "{\"saved\":\"{slot} saved\",\"level\":\"Level {number}: {name}\"}" },
        .{ .path = "strings.de.json", .text = "{\"saved\":\"{slot} gespeichert\",\"level\":\"Stufe {number}: {name}\"}" },
    };
    var kit = try Kit.init(&spoken);
    defer kit.deinit();
    try kit.session.ops().saveGame(.{ .slot = "one" });
    try kit.show("journey");
    try kit.step(2);
    try expectSays(&kit, "one", "one saved");
    try expectSays(&kit, "Level 1", "Level 1: Meadow");
    try expect(language_ops.choose(kit.session, "de"));
    try expectSays(&kit, "one", "one gespeichert");
    try expectSays(&kit, "Level 1", "Stufe 1: Meadow");
    try kit.save("strings.de.json", "{\"saved\":\"{slot} liegt bereit\",\"level\":\"Ort {number}: {name}\"}");
    try expectSays(&kit, "one", "one liegt bereit");
    try expectSays(&kit, "Level 1", "Ort 1: Meadow");
}

test "ops.language: a recording is pressed where its language had the button, on whichever machine" {
    var kit = try open();
    defer kit.deinit();
    const here = try placeOf(&kit, "Buy");
    try expect(language_ops.choose(kit.session, "de"));
    const there = try placeOf(&kit, "Buy");
    errdefer std.debug.print("the button is at {d} to {d}, and in German at {d}\n", .{ here.x, here.right(), there.x });
    try expect(there.x > here.right());

    var recording = try harness.Replay.init(allocator, .{ .project = "Languages", .scene = "scenes/main.json" });
    defer recording.deinit();
    window_ops.record(kit.session, &recording);
    var names: [harness.replay.max_initial_screens][]const u8 = @splat("");
    names[0] = "shop";
    try recording.setInitialScreens(names);
    recording.header.viewport = .{ 1920, 1080 };
    try recording.addInput(5, .{ .kind = .mouse_button, .name = "left", .phase = .press, .frames = 2, .x = there.x + there.w / 2, .y = there.y + there.h / 2 });
    const written = try recording.toOwnedText(allocator);
    defer allocator.free(written);
    try expect(std.mem.indexOf(u8, written, "\"language\":\"de\"") != null);
    try kit.save("replays/german.replay", written);

    // The player reads their own again; the recording says what it was made in.
    try expect(language_ops.choose(kit.session, "en"));
    const pressed = try endOf(&kit, "replays/german.replay");
    errdefer std.debug.print("the recording: {s}\nends in {x}\n", .{ written, pressed });
    const plain = try std.mem.replaceOwned(u8, allocator, written, ",\"language\":\"de\"", "");
    defer allocator.free(plain);
    try expect(plain.len < written.len);
    try kit.save("replays/plain.replay", plain);
    try expect(pressed != try endOf(&kit, "replays/plain.replay"));

    // One that is watched begins in its language, and theirs comes back with the end of it.
    window_ops.playAgain(kit.session, &recording);
    try expectSays(&kit, "Buy", "Kaufen");
    window_ops.endAgain(kit.session);
    try expectSays(&kit, "Buy", "Buy");
    // Whoever plays in it may have chosen another on the way.
    window_ops.playAgain(kit.session, &recording);
    try expect(language_ops.choose(kit.session, "pt-BR"));
    try expectSays(&kit, "Buy", "Comprar");
    window_ops.endAgain(kit.session);
}

fn endOf(kit: *Kit, path: []const u8) !u64 {
    const result = try kit.session.ops().replay(allocator, .{ .path = path, .until = 20 });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(@as(u32, 0), result.skipped_inputs);
    return result.final_digest;
}

test "ops.language: a screen is measured in any language, and in lines as long as a translation's, without the player seeing it" {
    var kit = try open();
    defer kit.deinit();
    const digest = kit.session.stateDigest();
    try expectEqualStrings("Kaufen", (try measured(&kit, "de", "Buy")).text[0..6]);
    const own = try measured(&kit, "", "Buy");
    const long = try measured(&kit, "long", "Buy");
    try expect(long.x > own.x + 40);
    try expect(long.len > own.len);
    try std.testing.expectError(error.NotFound, kit.session.ops().screenLayout(allocator, .{ .screen = "shop", .language = "fr" }));
    // What is up says what it said.
    try expectSays(&kit, "Buy", "Buy");
    try expectSays(&kit, "Greeting", "You have 1,200");
    try expectEqual(digest, kit.session.stateDigest());
    // Also while another is the player's.
    try expect(language_ops.choose(kit.session, "de"));
    _ = try measured(&kit, "long", "Buy");
    try expectSays(&kit, "Buy", "Kaufen");
}

const Measured = struct { text: [32]u8, len: usize, x: f32 };

fn measured(kit: *Kit, language: []const u8, name: []const u8) !Measured {
    const laid = try kit.session.ops().screenLayout(allocator, .{ .screen = "shop", .width = 1920, .height = 1080, .language = language });
    defer Session.freeScreenLayout(allocator, laid);
    for (laid.widgets) |widget| if (std.mem.eql(u8, widget.name, name)) {
        var out = Measured{ .text = @splat(0), .len = @min(widget.text.len, 32), .x = widget.x };
        @memcpy(out.text[0..out.len], widget.text[0..out.len]);
        return out;
    };
    return error.NoSuchWidget;
}

test "ops.language: a script reads the language, changes it, and has a line said with values of its own" {
    var kit = try open();
    defer kit.deinit();
    try kit.expectLua("return table.concat({ zigame.ui.language() }, ' ')", "\"en English\"");
    try kit.expectLua("return zigame.ui.words('price', { name = 'Rope', price = 1500 })", "\"Rope for 1,500 of your 1,200\"");
    try kit.expectLua("return zigame.ui.set_language('fr')", "false");
    try kit.expectLua("return zigame.ui.set_language('de')", "true");
    try kit.expectLua("return table.concat({ zigame.ui.language() }, ' ')", "\"de Deutsch\"");
    try kit.expectLua("return zigame.ui.words('price', { name = zigame.ui.words('rope'), price = 1500 })", "\"1,500 von 1,200 f\u{FC}r ein Seil\"");
    // A value is said as it is, and a key nothing answers as it is on a screen.
    try kit.expectLua("return zigame.ui.words('price', { name = '{gold}', price = 1 })", "\"1 von 1,200 f\u{FC}r {gold}\"");
    try kit.expectLua("return zigame.ui.words('nothing')", "\"@nothing\"");
    try expectSays(&kit, "Buy", "Kaufen");
}

/// Goods whose rows say what was taken, in a label and in a question.
const till =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Till","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"focus"}}},
    \\{"id":1,"name":"Goods","parent":0,"components":{"List":{"items":"goods","select":"none","anchor":"top_left","pivot":"top_left","size":[400,100],
    \\ "reactions":[{"on":"activate","do":"set_field","target":"Said/Text.text","value":"@took"},{"on":"activate","do":"ask","target":"sell","value":"@{item.asks}"}]}}},
    \\{"id":2,"name":"Thing","parent":1,"components":{"Text":{"text":"{item.name:@}","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":3,"name":"Said","parent":0,"components":{"Text":{"text":"-","anchor":"top","pivot":"top","size":[900,60],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":4,"name":"Hush","parent":0,"components":{"Button":{"label":"Hush","anchor":"top_right","pivot":"top_right","size":[200,60],
    \\ "reactions":[{"on":"click","do":"set_field","target":"Said/Text.text","value":"@buy"}]}}}]}
;

test "ops.language: what a row says has the row's values in it in any language, and a line without them is said again in the next" {
    const spoken = files ++ [_]kit_mod.File{
        .{ .path = "ui/till.json", .text = till },
        .{ .path = "scripts/game.lua", .text = "function on_start() zigame.ui.set_items(\"goods\", { { name = \"rope\", price = 1500, asks = \"sure\" } }) end" },
        .{ .path = "strings.json", .text = "{\"buy\":\"Buy\",\"rope\":\"a rope\",\"took\":\"You take {item.name:@} and have {gold:,}\",\"sure\":\"Sell {item.name:@} for {item.price:,}?\"}" },
        .{ .path = "strings.de.json", .text = "{\"buy\":\"Kaufen\",\"rope\":\"ein Seil\",\"took\":\"{item.name:@} genommen, {gold:,} sind da\",\"sure\":\"Um {item.price:,} {item.name:@} verkaufen?\"}" },
    };
    var kit = try Kit.init(&spoken);
    defer kit.deinit();
    try kit.show("till");
    try kit.step(2);
    try pressOn(&kit, "Thing");
    try expectSays(&kit, "Said", "You take a rope and have 1,200");
    try expectSays(&kit, "Question", "Sell a rope for 1,500?");
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try expect(language_ops.choose(kit.session, "de"));
    try pressOn(&kit, "Thing");
    try expectSays(&kit, "Said", "ein Seil genommen, 1,200 sind da");
    try expectSays(&kit, "Question", "Um 1,500 ein Seil verkaufen?");
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    // This one has nothing of a row in it: the label says it, whatever language comes next.
    try pressOn(&kit, "Hush");
    try expectSays(&kit, "Said", "Kaufen");
    try expect(language_ops.choose(kit.session, "en"));
    try expectSays(&kit, "Said", "Buy");
}

fn pressOn(kit: *Kit, name: []const u8) !void {
    const place = try placeOf(kit, name);
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = place.x + place.w / 2, .y = place.y + place.h / 2 }, 2);
}

test "ops.language: a rollback chooses nothing a second time" {
    var kit = try open();
    defer kit.deinit();
    try expect(language_ops.choose(kit.session, "de"));
    kit.session.resimulating = true;
    try expect(language_ops.choose(kit.session, "en"));
    try expect(!language_ops.choose(kit.session, "fr"));
    kit.session.resimulating = false;
    try expectSays(&kit, "Buy", "Kaufen");
    try expect(gameflow_ops.progressOf(kit.session).language.?.is("de"));
}

test "ops.language: get_strings and set_string read and write another language's file, and begin one" {
    var kit = try open();
    defer kit.deinit();
    const ops = kit.session.ops();
    {
        const rows = try ops.getStrings(allocator, "de");
        defer Session.freeStrings(allocator, rows);
        for (rows) |row| if (std.mem.eql(u8, row.key, "buy")) try expectEqualStrings("Kaufen", row.value);
    }
    try expect(language_ops.choose(kit.session, "de"));
    try ops.setString(.{ .key = "only", .value = "Nur hier", .language = "de" });
    try expectSays(&kit, "Only", "Nur hier");
    try ops.setString(.{ .key = "buy", .value = "Acheter", .language = "fr" });
    try expect(language_ops.choose(kit.session, "fr"));
    try expectSays(&kit, "Buy", "Acheter");
    const written = try kit.session.project.readFile(allocator, "strings.fr.json", 1 << 16);
    defer allocator.free(written);
    try expect(std.mem.indexOf(u8, written, "\"buy\": \"Acheter\"") != null);
    // The game's own is still what it was, and is written under its tag as well.
    try ops.setString(.{ .key = "buy", .value = "Buy now", .language = "en" });
    try expectEqualStrings("Buy now", kit.session.strings.own().find("buy").?);
    try std.testing.expectError(error.InvalidField, ops.setString(.{ .key = "buy", .value = "x", .language = "../de" }));
}

test "ops.language: a game of one language never asks what the player chose" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[]}") },
        .{ .path = "ui/shop.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Shop\",\"components\":{\"Screen\":{}}},{\"id\":1,\"name\":\"Buy\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"@buy\"}}}]}" },
        .{ .path = "strings.json", .text = "{\"buy\":\"Buy\"}" },
    });
    defer kit.deinit();
    try kit.show("shop");
    try kit.step(5);
    language_ops.setWished(kit.session, "de");
    try expectSays(&kit, "Buy", "Buy");
    try expect(!kit.session.gameflow.loaded);
}
