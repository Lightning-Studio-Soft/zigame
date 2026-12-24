//! The agent and model picker (`chat_model_picker.zig`): what it lists, what a
//! pick keeps, and the title bar's agent caption that opens it.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const picker = @import("chat_model_picker.zig");
const models = @import("../agent/models.zig");
const title_bar = @import("title_bar.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const opus: models.Model = .{ .value = "opus", .display_name = "Opus", .description = "Most capable", .efforts = &.{ "low", "medium", "high", "max" } };
const haiku: models.Model = .{ .value = "haiku", .display_name = "Haiku", .description = "Fastest" };
const old: models.Model = .{ .value = "sonnet-3", .display_name = "Sonnet 3", .hidden = true };

fn listOf(entries: []const models.Model) models.ModelList {
    return .{ .models = entries, .source = .session };
}

test "the list is the CLI's default first, then its models, the choice checked" {
    var storage: [picker.max_rows]picker.Row = undefined;
    var names: picker.Names = undefined;
    const rows = picker.rows(&storage, &names, listOf(&.{ opus, haiku, old }), &.{}, "haiku");
    try expectEqual(@as(usize, 4), rows.len);
    try expectEqualStrings("Default", rows[0].label);
    try expect(rows[0].value == null and !rows[0].checked);
    try expectEqualStrings("Opus", rows[1].label);
    try expectEqualStrings("Most capable", rows[1].detail);
    try expect(rows[2].checked);
    try expectEqualStrings("haiku", rows[2].value.?);
    // A model the CLI hides is listed as hidden ("Show more").
    try expect(rows[3].hidden);

    // No choice: the default is checked.
    const plain = picker.rows(&storage, &names, listOf(&.{ opus, haiku }), &.{}, null);
    try expect(plain[0].checked);
    try expect(!plain[1].checked and !plain[2].checked);
}

test "a saved choice the CLI no longer lists is shown and checked, never swapped" {
    var storage: [picker.max_rows]picker.Row = undefined;
    var names: picker.Names = undefined;
    const rows = picker.rows(&storage, &names, listOf(&.{ opus, haiku }), &.{}, "claude-legacy-1");
    try expectEqual(@as(usize, 4), rows.len);
    try expectEqualStrings("claude-legacy-1", rows[3].label);
    try expect(rows[3].checked);
    for (rows[0..3]) |row| try expect(!row.checked);
}

test "a model pick keeps the effort when the new model takes it, else clears it" {
    const list = listOf(&.{ opus, haiku });
    try expectEqualStrings("high", picker.effortAfter(list, "opus", "high"));
    // Haiku takes no effort: back to the CLI's own.
    try expectEqualStrings("default", picker.effortAfter(list, "haiku", "high"));
    // No effort chosen: nothing to keep.
    try expectEqualStrings("default", picker.effortAfter(list, "opus", null));
}

test "an effort reads as a word, and an unknown one as itself" {
    try expectEqualStrings("Extra high", picker.effortLabel("xhigh"));
    try expectEqualStrings("Low", picker.effortLabel("low"));
    try expectEqualStrings("turbo", picker.effortLabel("turbo"));
}

test "a pick is copied, so the list it came from can go" {
    var name = "opus".*;
    const choice = picker.Choice.init(&name, "default", "Opus");
    name[0] = 'x';
    try expectEqualStrings("opus", choice.model.get().?);
    try expectEqualStrings("default", choice.effort.get().?);
    // An effort-only pick leaves the model as it is.
    const effort_only = picker.Choice.init(null, "high", "High");
    try expect(effort_only.model.get() == null);
}

/// The title bar alone, with the agent caption pressable.
const Bar = struct {
    clicked: bool = false,

    pub fn draw(self: *Bar) void {
        var context: context_mod.Context = .{
            .window = undefined,
            .now = 1,
            .dt = 1.0 / 60.0,
            .settle_pass = true,
            .text_input_active = false,
            .fps = 60,
            .frame_ms = 16,
        };
        var page = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
        defer page.deinit();
        title_bar.draw(&context, "Sandbox", &.{
            .{ .text = "MCP :4141", .mono = true },
            .{ .text = "Claude Code · Opus", .tag = picker.caption_tag, .clicked = &self.clicked },
        });
    }
};

test "the title bar's agent caption is a button: a click reports, its rect is where the picker hangs, and the OS does not drag there" {
    var harness = try harness_mod.openShared(allocator, 1400, 200);
    defer harness.deinit();
    var bar: Bar = .{};
    title_bar.declared = .{};
    try harness.settle(&bar, 4);

    const caption = title_bar.pressable_caption orelse return error.NoCaption;
    try expect(caption.w > 0 and caption.h > 0);
    // A hole in the drag region, as the window buttons are: the window's
    // hit test answers "normal" over it, so the click reaches the widget.
    const regions = title_bar.declared.regions();
    var holed = false;
    for (regions.buttons) |hole| {
        if (hole.x == caption.x and hole.y == caption.y and hole.w == caption.w) holed = true;
    }
    try expect(holed);

    try expect(!bar.clicked);
    try harness.open();
    try harness.moveToTag(picker.caption_tag);
    try harness.press();
    bar.draw();
    try harness.close();
    try harness.open();
    try harness.release();
    bar.draw();
    try harness.close();
    try expect(bar.clicked);
    title_bar.declared = .{};
}

test "the readouts without a tag are not buttons and leave no hole" {
    var harness = try harness_mod.openShared(allocator, 1400, 200);
    defer harness.deinit();
    const Plain = struct {
        pub fn draw(_: *@This()) void {
            var context: context_mod.Context = .{ .window = undefined, .now = 1, .dt = 1.0 / 60.0, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 };
            title_bar.draw(&context, "Sandbox", &.{.{ .text = "MCP :4141", .mono = true }});
        }
    };
    var plain: Plain = .{};
    title_bar.declared = .{};
    try harness.settle(&plain, 3);
    try expect(title_bar.pressable_caption == null);
    // The window's buttons and the settings gear, and nothing else.
    try expectEqual(title_bar.declared.button_count + 1, title_bar.declared.regions().buttons.len);
    title_bar.declared = .{};
}

test "Ctrl+Shift+M is a window chord, so the picker opens from anywhere, a half-written message included" {
    const shortcuts = @import("shortcuts.zig");
    const ctrl_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(shortcuts.primary_mod) | @backingInt(dvui.enums.Mod.lshift)));
    try expectEqual(shortcuts.Action.agent_picker, shortcuts.lookupWindow(.m, ctrl_shift) orelse return error.NoChord);
    // Ctrl+M alone stays free for whatever has it.
    try expect(shortcuts.lookupWindow(.m, shortcuts.primary_mod) == null);
}

test "the Default row says what it chooses, not Default twice" {
    var storage: [picker.max_rows]picker.Row = undefined;
    var names: picker.Names = undefined;
    // Claude Code before a session: its default has a name and no words.
    const before = picker.rows(&storage, &names, models.claude_static, &.{}, null);
    try expectEqualStrings("Default", before[0].label);
    try expectEqualStrings("The CLI's own choice", before[0].detail);
    // A default the CLI describes keeps its own words.
    var described = listOf(&.{opus});
    described.default = .{ .value = "default", .display_name = "Default (recommended)", .description = "Opus for most of the plan" };
    try expectEqualStrings("Opus for most of the plan", picker.rows(&storage, &names, described, &.{}, null)[0].detail);
}
