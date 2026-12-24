//! The languages of a game: `languages.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const data = @import("data.zig");
const layout = @import("layout.zig");
const languages = @import("languages.zig");
const strings_mod = @import("strings.zig");
const theme_mod = @import("theme.zig");
const World = @import("../ecs/world.zig").World;
const set = components.ui_common.setString;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Languages = languages.Languages;
const Tag = languages.Tag;

fn speaking(own: []const u8, tags: []const []const u8) !Languages {
    var out = Languages{};
    out.own.tag = Tag.of(own).?;
    for (tags) |tag| try expect(out.add(.{ .tag = Tag.of(tag).? }));
    return out;
}

fn answer(known: *const Languages, wished: []const u8) []const u8 {
    var tags: [8]Tag = undefined;
    return known.answerTo(languages.wishesOf(wished, &tags)).tag.get();
}

test "ui.languages: a file is a language's by its name, and no other file is" {
    try expectEqualStrings("de", (languages.tagOfFile("strings.de.json").?).get());
    try expectEqualStrings("zh-Hans", (languages.tagOfFile("strings.zh-Hans.json").?).get());
    for ([_][]const u8{ "strings.json", "strings..json", "strings.d.json", "strings.old.copy.json", "strings.de.json.bak", "strings.12.json", "notes.de.json", "strings.a-very-long-one-indeed.json", "strings.de-.json" }) |file| {
        try expectEqual(null, languages.tagOfFile(file));
    }
    var buffer: [languages.max_file_len]u8 = undefined;
    try expectEqualStrings("strings.pt-BR.json", languages.fileOf(&Tag.of("pt-BR").?, &buffer));
}

test "ui.languages: somebody who has not chosen gets the first language they read that the game speaks" {
    const known = try speaking("en", &.{ "fr", "de", "pt-BR", "zh-Hant", "zh-Hans", "no" });
    try expectEqualStrings("de", answer(&known, "de-AT,en"));
    try expectEqualStrings("en", answer(&known, "en-US,de"));
    try expectEqualStrings("fr", answer(&known, "ja, fr-CA;q=0.9, en;q=0.8"));
    try expectEqualStrings("pt-BR", answer(&known, "pt_PT.UTF-8"));
    try expectEqualStrings("no", answer(&known, "nb-NO"));
    // Chinese goes by its letters.
    try expectEqualStrings("zh-Hans", answer(&known, "zh-CN"));
    try expectEqualStrings("zh-Hant", answer(&known, "zh-TW"));
    // Nothing they read, or nothing said: the game's own.
    try expectEqualStrings("en", answer(&known, "ja,ko"));
    try expectEqualStrings("en", answer(&known, ""));
    try expectEqualStrings("en", answer(&known, "C.UTF-8 !!, -, *"));
    // A game made in Japanese is for who reads it, and not told that it is English.
    const own = try speaking("ja", &.{"en"});
    try expectEqualStrings("ja", answer(&own, "ja-JP,en"));
    try expectEqualStrings("en", answer(&own, "en-GB,ja"));
}

test "ui.languages: they are listed the game's own first and the others by their tags, each by its own name" {
    var known = try speaking("en", &.{ "fr", "de" });
    known.own.setName("British");
    known.others[0].setName("Hochdeutsch");
    try expectEqual(@as(usize, 3), known.total());
    try expectEqualStrings("British", known.at(0).label());
    try expectEqualStrings("Hochdeutsch", known.at(1).label());
    // One that does not say it is called as everybody calls it, or by its tag.
    try expectEqualStrings("Fran\u{E7}ais", known.at(2).label());
    try expectEqualStrings("eo", (languages.Language{ .tag = Tag.of("eo").? }).label());
    try expectEqualStrings("Hochdeutsch", known.find("DE").?.label());
    try expectEqual(null, known.find("it"));
    // A name that is too long ends between two letters.
    known.own.setName("\u{65E5}");
    var long: [120]u8 = undefined;
    for (0..40) |index| @memcpy(long[index * 3 ..][0..3], "\u{65E5}");
    known.own.setName(&long);
    try expect(std.unicode.utf8ValidateSlice(known.own.label()));
    try expectEqual(@as(usize, 45), known.own.label().len);
    // There is an end to them.
    var full = Languages{};
    for (0..languages.max_count) |index| {
        try expect(full.add(.{ .tag = Tag.of(&.{ 'a' + @as(u8, @intCast(index / 26)), 'a' + @as(u8, @intCast(index % 26)) }).? }));
    }
    try expect(!full.add(.{ .tag = Tag.of("zz").? }));
}

test "ui.languages: a long line has longer words, and its values and styles stay as they are" {
    var long = languages.Long.init(std.testing.allocator);
    defer long.deinit();
    try expectEqualStrings("Playpla", long.of("Play"));
    try expectEqualStrings("{count:,} swordsswo [b]ini[/b] theth bagba", long.of("{count:,} swords [b]in[/b] the bag"));
    // A long line grows by less than a short one, and a second look finds the same bytes.
    const said = "The harbour is closed until the ice is gone, so nobody sails before spring comes.";
    const longer = long.of(said);
    try expect(longer.len > said.len * 5 / 4 and longer.len < said.len * 3 / 2);
    try expectEqual(longer.ptr, long.of(said).ptr);
    try expectEqual(longer.ptr, long.of(longer).ptr);
    // Letters of several bytes stay whole; what has no letters is not made longer.
    try expect(std.unicode.utf8ValidateSlice(long.of("\u{421}\u{43F}\u{43E}\u{440}\u{442} \u{65E5}\u{672C}")));
    try expectEqualStrings("12 / 40 {", long.of("12 / 40 {"));
    try expectEqualStrings("", long.of(""));
}

test "ui.languages: made longer are the words of a screen, and no style, colour, picture or value of it" {
    const allocator = std.testing.allocator;
    var world = World.init(allocator);
    defer world.deinit();
    const root = try world.createEntity();
    try world.setComponent(root, components.Screen, .{});
    var heading = components.Text{};
    heading.setText("The market place");
    set(&heading.style, &heading.style_len, "heading");
    set(&heading.color, &heading.color_len, "danger");
    try add(&world, root, heading);
    var buy = components.Button{};
    buy.setLabel("Buy this");
    set(&buy.style, &buy.style_len, "danger");
    set(&buy.text_color, &buy.text_color_len, "#c0ffee");
    try add(&world, root, buy);
    var picture = components.Image{};
    picture.setTexture("ui/market place.png");
    try add(&world, root, picture);
    var box = components.Panel{};
    box.setColor("accent");
    set(&box.border_color, &box.border_color_len, "danger");
    try add(&world, root, box);
    var pages = components.Tabs{};
    set(&pages.value, &pages.value_len, "sold");
    try expect(pages.add(.of("For sale", "open")) and pages.add(.of("Sold", "sold")));
    try add(&world, root, pages);

    var table = try strings_mod.fromJson(allocator, "{}");
    defer table.deinit();
    var long = languages.Long.init(allocator);
    defer long.deinit();
    const theme = theme_mod.default();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Somebody who answers for names, as whoever shows a screen to a player does.
    var options = layout.Options{ .width = 1920, .height = 1080, .theme = &theme, .strings = &table, .arena = arena, .outside = .{ .ctx = undefined, .lookup = nothing } };
    var own: std.ArrayList(layout.Node) = .empty;
    try layout.layout(arena, &world, options, &own);
    table.speak(null, &long);
    options.environment = 1;
    var made: std.ArrayList(layout.Node) = .empty;
    try layout.layout(arena, &world, options, &made);

    try expectEqual(own.items.len, made.items.len);
    var longer: usize = 0;
    for (own.items, made.items) |*before, *after| {
        errdefer std.debug.print("{s} {t}: \"{s}\"\n", .{ before.name, before.part, before.text });
        if (before.text.len != 0) try expect(after.text.len > before.text.len);
        longer += @intFromBool(before.text.len != 0);
        try expectEqual(before.color, after.color);
        try expectEqual(before.border_color, after.border_color);
        try expectEqual(before.text_color, after.text_color);
        try expectEqual(before.text_size, after.text_size);
        try expectEqual(before.selected, after.selected);
        try expectEqualStrings(before.texture, after.texture);
    }
    try expectEqual(4, longer);
}

fn nothing(_: *anyopaque, _: []const u8, _: []u8) ?data.Value {
    return null;
}

fn add(world: *World, parent: u32, widget: anytype) !void {
    const entity = try world.createEntity();
    try world.setName(entity, @typeName(@TypeOf(widget)));
    try world.setParent(entity, parent);
    try world.setComponent(entity, @TypeOf(widget), widget);
}
