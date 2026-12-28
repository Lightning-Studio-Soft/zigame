//! **No setting is missing in Settings**: every key of `project.json` and of the
//! person's own `editor.json` has a row, or a word on where a person sets it, and
//! every row that is a key has its line in `settings_key_cases.zig`. A key added
//! anywhere can break these two, so every change under `src/` runs them
//! (`tools/ci/plan.sh --tables`); they draw nothing and take no time.
const std = @import("std");
const cases = @import("settings_key_cases.zig").cases;
const catalog = @import("settings_catalog.zig");
const editor_settings = @import("settings.zig");
const Manifest = @import("../project/manifest.zig").Manifest;

const Page = catalog.Page;
const Setting = catalog.Setting;
const expectEqual = std.testing.expectEqual;

test "settings_table: every row that is a key has its line here, and every button of it" {
    var missing: usize = 0;
    for (std.enums.values(Setting)) |setting| {
        const key = setting.info().key orelse continue;
        const values: []const catalog.Choice = switch (key.control) {
            .choices => |choices| choices,
            .toggle => &.{ .{ .value = "true", .label = "" }, .{ .value = "false", .label = "" } },
            // One typed value stands for the others.
            .number, .variable => &.{.{ .value = "", .label = "" }},
        };
        for (values) |value| {
            const there = for (cases) |case| {
                if (case.setting == setting and (key.control == .number or key.control == .variable or std.mem.eql(u8, case.value, value.value))) break true;
            } else false;
            if (there) continue;
            std.debug.print("{t} \"{s}\" has no line in `cases` (settings_key_cases.zig): what is its tool told for it?\n", .{ setting, value.value });
            missing += 1;
        }
    }
    try expectEqual(@as(usize, 0), missing);
}

/// Where a person sets what no row's `key` does: a page that draws it itself, or
/// why Settings has nothing for it.
const Place = union(enum) { page: Page, elsewhere: []const u8 };
const Placed = struct { key: []const u8, place: Place };

/// **What of `project.json` has no row that is its key.** An object that is named
/// here is named with all that is in it.
const placed_in_project = [_]Placed{
    .{ .key = "name", .place = .{ .elsewhere = "given to a new game, and the first line of its project.json" } },
    .{ .key = "version", .place = .{ .page = .metadata } },
    .{ .key = "author", .place = .{ .page = .metadata } },
    .{ .key = "icon", .place = .{ .page = .metadata } },
    .{ .key = "engine", .place = .{ .elsewhere = "an upgrade writes it" } },
    .{ .key = "default_scene", .place = .{ .elsewhere = "the list of scenes" } },
    .{ .key = "window.title", .place = .{ .page = .window } },
    .{ .key = "window.width", .place = .{ .page = .window } },
    .{ .key = "window.height", .place = .{ .page = .window } },
    .{ .key = "window.fullscreen", .place = .{ .page = .window } },
    .{ .key = "window.vsync", .place = .{ .page = .window } },
    .{ .key = "agent", .place = .{ .elsewhere = "the button under the message box" } },
    .{ .key = "physics", .place = .{ .page = .physics } },
    .{ .key = "gravity", .place = .{ .page = .physics } },
    .{ .key = "collision", .place = .{ .page = .physics } },
    .{ .key = "audio", .place = .{ .page = .audio } },
    .{ .key = "rendering.post_process", .place = .{ .page = .rendering } },
    .{ .key = "publish", .place = .{ .elsewhere = "the Publish sheet" } },
    .{ .key = "editor", .place = .{ .page = .snap } },
    .{ .key = "packages", .place = .{ .elsewhere = "adding a package writes it" } },
    .{ .key = "art_style", .place = .{ .elsewhere = "the sheet of art styles" } },
    .{ .key = "behaviour", .place = .{ .page = .metadata } },
    .{ .key = "seed", .place = .{ .elsewhere = "another one makes every recorded run another run: for a test, by hand" } },
    .{ .key = "fonts", .place = .{ .elsewhere = "bringing a font in writes it" } },
};

/// And of the person's own `editor.json`.
const placed_in_editor = [_]Placed{
    .{ .key = "split_ratio", .place = .{ .elsewhere = "the line between the two panes is dragged" } },
    .{ .key = "drawer_width", .place = .{ .elsewhere = "its edge is dragged" } },
    .{ .key = "reduced_transparency", .place = .{ .page = .appearance } },
    .{ .key = "reduced_motion", .place = .{ .page = .appearance } },
    .{ .key = "ui_scale_percent", .place = .{ .page = .appearance } },
    .{ .key = "theme", .place = .{ .page = .appearance } },
    .{ .key = "tips", .place = .{ .page = .appearance } },
    .{ .key = "crash_reports", .place = .{ .page = .privacy } },
    .{ .key = "agent_compact_tokens", .place = .{ .page = .agent } },
    .{ .key = "update_check", .place = .{ .page = .updates } },
    .{ .key = "tour_done", .place = .{ .elsewhere = "remembered, not chosen" } },
    .{ .key = "git_offered", .place = .{ .elsewhere = "remembered, not chosen" } },
    .{ .key = "news_seen", .place = .{ .elsewhere = "remembered, not chosen" } },
    .{ .key = "accounts_that_answer", .place = .{ .elsewhere = "remembered, not chosen" } },
};

fn placeFor(comptime placed: []const Placed, comptime key: []const u8) bool {
    for (placed) |line| {
        if (std.mem.eql(u8, line.key, key)) return true;
    }
    return false;
}

/// Whether a row sets `key` of `project.json`, its block's name first.
fn hasRow(key: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, key, '.') orelse return false;
    for (std.enums.values(Setting)) |setting| {
        const sets = setting.info().key orelse continue;
        if (std.mem.eql(u8, @tagName(sets.block), key[0..dot]) and std.mem.eql(u8, sets.path, key[dot + 1 ..])) return true;
    }
    return false;
}

fn Bare(comptime Value: type) type {
    return if (@typeInfo(Value) == .optional) @typeInfo(Value).optional.child else Value;
}

/// How many keys of `Container` have neither a row nor a line in `placed`.
fn keysWithoutPlace(comptime Container: type, comptime before: []const u8, comptime placed: []const Placed) usize {
    @setEvalBranchQuota(200_000);
    var missing: usize = 0;
    inline for (@typeInfo(Container).@"struct".field_names) |name| {
        const key = before ++ name;
        const Value = Bare(@FieldType(Container, name));
        if (comptime !placeFor(placed, key)) {
            if (@typeInfo(Value) == .@"struct") {
                missing += keysWithoutPlace(Value, key ++ ".", placed);
            } else if (!hasRow(key)) {
                std.debug.print("\"{s}\" has no row in Settings: give it one (the steps are at the top of settings_catalog.zig), or say in settings_table_tests.zig where a person sets it\n", .{key});
                missing += 1;
            }
        }
    }
    return missing;
}

/// Whether `Container` still has `key`.
fn isThere(comptime Container: type, comptime key: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, key, '.') orelse return @hasField(Container, key);
    return @hasField(Container, key[0..dot]) and isThere(Bare(@FieldType(Container, key[0..dot])), key[dot + 1 ..]);
}

test "settings_table: every setting there is has a row, or a word on where a person sets it" {
    var missing = keysWithoutPlace(Manifest, "", &placed_in_project) + keysWithoutPlace(editor_settings.Settings, "", &placed_in_editor);
    inline for (.{ Manifest, editor_settings.Settings }, .{ &placed_in_project, &placed_in_editor }) |Container, placed| {
        inline for (placed) |line| {
            if (comptime isThere(Container, line.key)) continue;
            std.debug.print("\"{s}\" is no setting any more\n", .{line.key});
            missing += 1;
        }
    }
    // Two lines for one key.
    for (std.enums.values(Setting), 0..) |setting, index| {
        const key = setting.info().key orelse continue;
        for (std.enums.values(Setting)[0..index]) |other| {
            const others = other.info().key orelse continue;
            if (key.block != others.block or !std.mem.eql(u8, key.path, others.path)) continue;
            std.debug.print("{t} and {t} are the same key\n", .{ setting, other });
            missing += 1;
        }
    }
    try expectEqual(@as(usize, 0), missing);
}
