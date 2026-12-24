//! What `zigame check` says about a game's languages (`ui_validate_languages.zig`), word for word.
const std = @import("std");
const kit_mod = @import("../ops/screen_test_kit.zig");
const languages_check = @import("ui_validate_languages.zig");
const Session = @import("../ops/ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;

const scene = kit_mod.gameScene("\"Screens\":{\"screens\":[]},\"Levels\":{\"levels\":[{\"name\":\"One\",\"scene\":\"scenes/main.json\"}]},\"Variables\":{\"vars\":[{\"name\":\"gold\"}]},\"Label\":{\"text\":\"@find\"}");
const own = "{\"buy\":\"Buy {item.name} for {item.price:,} gold\",\"find\":\"Find the {gold} [b]coins[/b]\",\"hint\":\"\",\"quit\":\"Quit\"}";
const screen = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Root\",\"components\":{\"Screen\":{}}},";
const plain = screen ++ "{\"id\":1,\"name\":\"Leave\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"@quit\"}}}]}";

/// What `check` says of a game with `files` beside its own lines, a line each: where, and what.
fn expectSaid(files: []const kit_mod.File, expected: []const u8) !void {
    var all: std.ArrayList(kit_mod.File) = .empty;
    defer all.deinit(allocator);
    try all.appendSlice(allocator, &.{ .{ .path = "scenes/main.json", .text = scene }, .{ .path = "strings.json", .text = own }, .{ .path = "ui/page.json", .text = plain } });
    try all.appendSlice(allocator, files);
    var kit = try Kit.init(all.items);
    defer kit.deinit();
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (result.diagnostics) |diagnostic| {
        // The template's own screens and scene are not what these tests are about.
        const path = diagnostic.path orelse "the scene";
        if (std.mem.startsWith(u8, path, "scenes/") or (std.mem.startsWith(u8, path, "ui/") and !std.mem.eql(u8, path, "ui/page.json"))) continue;
        try out.print(allocator, "{s}{s}: {s}\n", .{ if (diagnostic.severity == .err) "error in " else "", path, diagnostic.message });
    }
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, out.items, "\n"));
}

test "project.ui_validate: a game of one language, and one whose translation is whole, are told nothing" {
    try expectSaid(&.{.{ .path = "ui/page.json", .text = screen ++ "{\"id\":1,\"name\":\"Leave\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"Leave the shop\"}}}]}" }}, "");
    try expectSaid(&.{
        .{ .path = "strings.de.json", .text = "{\"language.name\":\"Deutsch\",\"buy\":\"{item.name} f\u{FC}r {item.price:.2} Gold kaufen\",\"find\":\"Finde die [b]{gold}[/b] M\u{FC}nzen\",\"quit\":\"Ende\"}" },
        .{ .path = "ui/page.json", .text = screen ++
            "{\"id\":1,\"name\":\"Leave\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"@quit\"}}}," ++
            "{\"id\":2,\"name\":\"Gold\",\"parent\":0,\"components\":{\"Text\":{\"text\":\"\u{2605} {gold:,} x2\"}}}," ++
            "{\"id\":3,\"name\":\"Language\",\"parent\":0,\"components\":{\"Dropdown\":{\"items\":\"setting.languages\",\"bind\":\"setting.language\"}}}]}" },
    }, "");
}

test "project.ui_validate: what a translation leaves out, makes up and shows otherwise is named by its key" {
    try expectSaid(&.{
        .{ .path = "strings.de.json", .text = "{\"buy\":\"{item.name} kaufen\",\"find\":\"Finde die {gold} M\u{FC}nzen\",\"sell\":\"Verkaufen\"}" },
        .{ .path = "strings.fr.json", .text = "{\"buy\":\"Acheter {item.name} pour {item.price} {gold}\",\"find\":\"Trouve les {gold} [b]pi\u{E8}ces[/b]\",\"quit\":\"\"}" },
    },
        \\strings.de.json: "buy" leaves out {item.price:,}, which the game's own line has
        \\strings.de.json: "find" leaves out [b], which the game's own line has
        \\strings.de.json: it lacks 1 of the 3 lines of strings.json, which are said in the game's own language: quit
        \\strings.de.json: it has keys that strings.json does not have, so nothing says their lines: sell
        \\strings.fr.json: "buy" has {gold}, which the game's own line does not
        \\strings.fr.json: it lacks 1 of the 3 lines of strings.json, which are said in the game's own language: quit
    );
}

test "project.ui_validate: a file no player ever reads says what it would have to be called" {
    try expectSaid(&.{
        .{ .path = "strings.json", .text = "{\"language.tag\":\"german\",\"find\":\"Find\",\"quit\":\"Quit\"}" },
        .{ .path = "strings.deutsch.json", .text = "{}" },
        .{ .path = "strings.en.json", .text = "{}" },
        .{ .path = "strings.fr.json", .text = "[\"find\"]" },
    },
        \\strings.json: "language.tag" is "german", which is no language's tag: they are like de, pt-BR or zh-Hans
        \\strings.deutsch.json: this file is never read: between strings. and .json goes a language's tag, like strings.de.json or strings.pt-BR.json
        \\strings.en.json: this file is never read: en is the game's own language, and its lines are in strings.json (when those are in another, say so there: "language.tag": "de")
        \\error in strings.fr.json: this is no flat JSON object of key and line, so the game says none of it
    );
}

test "project.ui_validate: the game's own lines that do not load are named, like a translation's" {
    try expectSaid(&.{.{ .path = "strings.json", .text = "{\"quit\":\"Quit\",}" }},
        \\error in strings.json: this is no flat JSON object of key and line, so the game says none of it
        \\error in the scene: Game shows "@find", and strings.json has no "find"
        \\ui/page.json: Leave shows "@quit", and strings.json has no "quit"
    );
}

test "project.ui_validate: a line of a thousand values is compared by its beginning, and one no player could read not at all" {
    // Each value of one line looked for in the whole of the other is a check that never comes back.
    try std.testing.expect(try comparedOf(1_000, "{{v{d}}}") <= 2 * 100 * 1_000);
    try std.testing.expectEqual(0, try comparedOf(40_000, "{{v{d}}}"));
    try std.testing.expectEqual(0, try comparedOf(100_000, "{{ "));
}

/// How often two values were looked at in a game whose only line is `part` so many times, and
/// the other way round in German. Nobody is told that one leaves something out.
fn comparedOf(count: usize, comptime part: []const u8) !usize {
    var texts: [2]std.ArrayList(u8) = @splat(.empty);
    defer for (&texts) |*text| text.deinit(allocator);
    for (&texts, 0..) |*text, side| {
        try text.appendSlice(allocator, "{\"quit\":\"");
        for (0..count) |index| {
            const value = if (side == 0) index else count - 1 - index;
            try text.print(allocator, part, if (comptime std.mem.indexOf(u8, part, "{d}") != null) .{value} else .{});
        }
        try text.appendSlice(allocator, "\"}");
    }
    const before = languages_check.compared;
    try expectSaidOf(&.{ .{ .path = "strings.json", .text = texts[0].items }, .{ .path = "strings.de.json", .text = texts[1].items } });
    return languages_check.compared - before;
}

fn expectSaidOf(files: []const kit_mod.File) !void {
    var project = try kit_mod.Kit.init(files);
    defer project.deinit();
    const result = try project.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    for (result.diagnostics) |diagnostic| {
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "leaves out") == null);
    }
}

test "project.ui_validate: once a game has another language, the words written in its screens are named" {
    try expectSaid(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[]},\"Levels\":{\"levels\":[{\"name\":\"One\",\"scene\":\"scenes/main.json\"}]},\"Variables\":{\"vars\":[{\"name\":\"gold\"}]},\"Label\":{\"text\":\"Find {gold} coins\"}") },
        .{ .path = "strings.de.json", .text = "{\"buy\":\"{item.name} f\u{FC}r {item.price}\",\"find\":\"[b]Finde[/b] {gold}\",\"quit\":\"Ende\"}" },
        .{ .path = "ui/page.json", .text = screen ++
            "{\"id\":1,\"name\":\"Leave\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"Leave the shop\"}}}," ++
            "{\"id\":2,\"name\":\"Again\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"Leave the shop\"}}}," ++
            "{\"id\":3,\"name\":\"Greeting\",\"parent\":0,\"components\":{\"Text\":{\"text\":\"Welcome to the shop, wanderer. What may I show you?\"}}}," ++
            "{\"id\":4,\"name\":\"Pages\",\"parent\":0,\"components\":{\"Tabs\":{\"tabs\":[{\"label\":\"@quit\"},{\"label\":\"Swords\"}]}}}]}" },
    },
        \\the scene: words are written in the open scene's Labels, where no translation reaches them: "Find {gold} coins". Put each line in strings.json and write its key in its place, like "@quest.find"
        \\ui/page.json: words are written in the screen itself, where no translation reaches them: "Welcome to the shop, wanderer. What may ...", "Leave the shop", "Swords". Put each line in strings.json and write its key in its place, like "@shop.buy"
    );
}

test "project.ui_validate: once a game has another language, the words written in its conversations, films and quests are named" {
    const story = [_]kit_mod.File{
        // Somebody plays each of them.
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Variables\":{\"vars\":[{\"name\":\"gold\"}]},\"Label\":{\"text\":\"@find\"},\"Timeline\":{\"file\":\"timelines/dawn.timeline.json\"}," ++
            "\"Talk\":{\"file\":\"talks/gate.talk.json\"},\"Quests\":{\"quests\":[{\"name\":\"harbour\",\"state\":\"on\"}]}") },
        .{ .path = "talks/gate.talk.json", .text = "{\"speakers\":[{\"id\":\"guard\",\"name\":\"Mira\"}],\"lines\":[{\"who\":\"guard\",\"say\":\"Nobody goes through.\"},{\"who\":\"guard\",\"say\":\"@quit\",\"choices\":[{\"say\":\"Why?\",\"go\":\"end\"},{\"say\":\"@quit\",\"go\":\"end\"}]}]}" },
        .{ .path = "timelines/dawn.timeline.json", .text = "{\"length\":3,\"lines\":[{\"at\":0,\"text\":\"Morning.\"},{\"at\":1,\"text\":\"@quit\"}]}" },
        .{ .path = "quests/harbour.quest.json", .text = "{\"title\":\"To the harbour\",\"steps\":[{\"text\":\"@quit\",\"on\":\"gate_open\"}]}" },
    };
    try expectSaid(&story, "");
    try expectSaid(&(story ++ .{
        kit_mod.File{ .path = "strings.de.json", .text = "{\"buy\":\"{item.name} f\u{FC}r {item.price:,} Gold kaufen\",\"find\":\"Finde die {gold} [b]M\u{FC}nzen[/b]\",\"quit\":\"Ende\",\"talk.go_on\":\"{keys}: weiter\",\"quest.done\":\"Geschafft\",\"touch.skip\":\"Weiter\"}" },
    }),
        \\timelines/dawn.timeline.json: words are written in the file itself, where no translation reaches them: "Morning.". Put each line in strings.json and write its key in its place, like "@guard.halt"
        \\talks/gate.talk.json: words are written in the file itself, where no translation reaches them: "Nobody goes through.", "Why?". Put each line in strings.json and write its key in its place, like "@guard.halt"
        \\quests/harbour.quest.json: words are written in the file itself, where no translation reaches them: "To the harbour". Put each line in strings.json and write its key in its place, like "@guard.halt"
    );
}

test "project.ui_validate: a choice of language that offers none, or one there is not" {
    const de = kit_mod.File{ .path = "strings.de.json", .text = "{\"buy\":\"{item.name} f\u{FC}r {item.price}\",\"find\":\"[b]Finde[/b] {gold}\",\"quit\":\"Ende\"}" };
    try expectSaid(&.{ de, .{ .path = "ui/page.json", .text = screen ++
        "{\"id\":1,\"name\":\"Empty\",\"parent\":0,\"components\":{\"Dropdown\":{\"bind\":\"setting.language\"}}}," ++
        "{\"id\":2,\"name\":\"Fixed\",\"parent\":0,\"components\":{\"Dropdown\":{\"bind\":\"setting.language\",\"options\":[{\"label\":\"@quit\",\"value\":\"de\"},{\"label\":\"@quit\",\"value\":\"it\"}]}}}," ++
        "{\"id\":3,\"name\":\"Loud\",\"parent\":0,\"components\":{\"Slider\":{\"bind\":\"setting.language\"}}}," ++
        "{\"id\":4,\"name\":\"Typo\",\"parent\":0,\"components\":{\"List\":{\"items\":\"setting.languages\"}}}," ++
        "{\"id\":5,\"name\":\"Row\",\"parent\":4,\"components\":{\"Text\":{\"text\":\"{item.tag}\"}}}]}" } },
        \\ui/page.json: Row asks for "tag" of a row, and no row of setting.languages has one (they have: id, name)
        \\ui/page.json: Loud is bound to "setting.language", which is a language's tag: that is for a Dropdown with "items": "setting.languages"
        \\ui/page.json: Empty has nothing to choose from: "items": "setting.languages" is the game's languages
        \\ui/page.json: Fixed offers the language "it", and there is no strings.it.json
    );
    try expectSaid(&.{.{ .path = "ui/page.json", .text = screen ++ "{\"id\":1,\"name\":\"Language\",\"parent\":0,\"components\":{\"Dropdown\":{\"items\":\"setting.languages\",\"bind\":\"setting.language\"}}}]}" }},
        \\ui/page.json: Language is for choosing a language, and this game speaks one: another is a file beside strings.json, like strings.de.json
    );
}

test "project.ui_validate: which lines are words, in any writing" {
    for ([_][]const u8{ "OK", "Buy {n}", "{n} left", "[b]Buy[/b]", "\u{8CB7}", "\u{5D0}\u{5D1}", "\u{C9}t\u{E9}", "[Press E]" }) |line| {
        std.testing.expect(languages_check.hasWords(line)) catch |err| {
            std.debug.print("\"{s}\" is words\n", .{line});
            return err;
        };
    }
    for ([_][]const u8{ "", "@buy", "{item.name}", "x2", "{gold:,} / {most}", "\u{2665}\u{2665}\u{2665}", "\u{2192}", "[b]{gold}[/b]", "3 : 2", "[icon=art/gold.png] {gold}" }) |line| {
        std.testing.expect(!languages_check.hasWords(line)) catch |err| {
            std.debug.print("\"{s}\" is no words\n", .{line});
            return err;
        };
    }
}
