//! **Files and pictures in the chat**,
//! on the live chat pane at 1.0 and 1.75. Fox run 5's chat
//! (2026-10-18): the agent asked a question the card cut to one line, wrote
//! `DESIGN.md` and `CREDITS.md` the person could only read as escaped JSON,
//! and took screenshots that reached the chat as the word "[image]". Now a
//! question wraps, a path in a tool card or a reply opens the document sheet
//! (Markdown rendered, text with line numbers, pictures fitted), a path
//! outside the project never opens, and a picture a tool returned is a
//! thumbnail that enlarges on a click. Every event is folded in by hand: no
//! CLI runs.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const png = @import("../image/png.zig");
const chat_pane = @import("chat_pane.zig");
const document_sheet = @import("document_sheet.zig");
const chat_documents = @import("chat_documents.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const ui_lint = @import("ui_lint.zig");
const ui_dump = @import("ui_dump.zig");

const ChatPane = chat_pane.ChatPane;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;

/// A git project, a Claude session with no CLI running behind it, and the
/// live chat pane over both.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    pub fn create() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        // "n…": a Windows path to it holds a backslash and an n, which is no escape.
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "new-fox" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Fox", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = if (provider == .claude) try allocator.dupe(u8, "C:/fake/zigame-viewers-test.exe") else null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try session_mod.AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();
        self.* = .{ .tmp = tmp, .session = session, .agent = agent, .pane = ChatPane.initLive(allocator, session, agent) };
        return self;
    }

    pub fn destroy(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Fixture) void {
        self.ctx.text_input_active = false;
        self.pane.draw(&self.ctx);
    }

    pub fn fold(self: *Fixture, event: agent_mod.api.Event) !void {
        try self.pane.foldEventForTest(event);
    }

    /// The agent wrote `rel` with `content` through Claude Code's Write tool
    /// (an absolute `file_path`, as the CLI sends it): the card, the file on
    /// disk, the result.
    fn write(self: *Fixture, id: []const u8, rel: []const u8, content: []const u8) !void {
        try self.session.project.writeFile(rel, content);
        const absolute = try self.session.project.resolve(allocator, rel);
        defer allocator.free(absolute);
        var input: std.Io.Writer.Allocating = .init(allocator);
        defer input.deinit();
        try std.json.Stringify.value(.{ .file_path = absolute, .content = content }, .{}, &input.writer);
        try self.fold(.{ .tool_use = .{ .id = id, .name = "Write", .input_json = input.written() } });
        try self.fold(.{ .tool_result = .{ .tool_use_id = id, .content = "File created successfully", .is_error = false } });
    }

    fn lastSystem(self: *Fixture) []const u8 {
        var index = self.pane.convo.entries.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.pane.convo.entries.items[index]) {
                .system => |system| return system.text,
                else => {},
            }
        }
        return "";
    }
};

/// The `occurrence`-th visible widget whose text contains `needle`.
pub fn findText(harness: *harness_mod.Harness, fixture: *Fixture, needle: []const u8, occurrence: usize) !?ui_lint.Rect {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    var seen: usize = 0;
    for (lint.dump.frame.widgets) |widget| {
        if (!widget.visible or std.mem.indexOf(u8, widget.text, needle) == null) continue;
        if (seen == occurrence) return widget.physical;
        seen += 1;
    }
    return null;
}

/// The document sheet's line number showing exactly `text`.
fn findNumber(harness: *harness_mod.Harness, fixture: *Fixture, text: []const u8) !?ui_lint.Rect {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |widget| {
        if (!widget.visible or !std.mem.endsWith(u8, widget.src_file, "document_sheet.zig")) continue;
        if (std.mem.eql(u8, widget.text, text)) return widget.physical;
    }
    return null;
}

/// The visible widget tagged `tag`.
pub fn findTag(harness: *harness_mod.Harness, fixture: *Fixture, tag: []const u8) !?ui_lint.Rect {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |widget| {
        if (widget.visible and std.mem.eql(u8, widget.tag, tag)) return widget.physical;
    }
    return null;
}

pub fn clickRect(harness: *harness_mod.Harness, fixture: *Fixture, rect: ui_lint.Rect) !void {
    try harness.clickAt(fixture, rect.x + rect.w / 2, rect.y + rect.h / 2);
    try harness.settle(fixture, 3);
}

/// Click the visible widget showing exactly `text`.
fn clickExact(harness: *harness_mod.Harness, fixture: *Fixture, text: []const u8) !void {
    try harness.settle(fixture, 3);
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |widget| {
        if (!widget.visible or !std.mem.eql(u8, widget.text, text)) continue;
        const rect = widget.physical;
        try harness.clickAt(fixture, rect.x + rect.w / 2, rect.y + rect.h / 2);
        try harness.settle(fixture, 3);
        return;
    }
    std.debug.print("@{d}: nothing shows \"{s}\"\n", .{ harness.scale, text });
    return error.NoSuchText;
}

/// No layout finding anywhere in the pane.
pub fn expectLintClean(harness: *harness_mod.Harness, fixture: *Fixture, what: []const u8) !void {
    try harness.settle(fixture, 3);
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| {
        std.debug.print("{s} @{d}: {s}:{d} {s}: {s}\n", .{ what, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
}

pub fn writeReview(harness: *harness_mod.Harness, name: []const u8) !void {
    const pixels = try harness.readback(allocator);
    defer allocator.free(pixels);
    var path: [96]u8 = undefined;
    try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, try std.fmt.bufPrint(&path, ".zig-cache/ui-review/{s}", .{name}));
}

const scales = [_]f32{ 1, 1.75 };

test "a long question wraps on the live chat's card, and the card grows to hold it" {
    const long_question = "Before I build anything: which of these looks should the whole game share — the characters, the island, the menus and the effects — so that every piece I make afterwards fits the one you picked?";
    const questions =
        \\[{"question":"Before I build anything: which of these looks should the whole game share — the characters, the island, the menus and the effects — so that every piece I make afterwards fits the one you picked?","header":"Look","multiSelect":false,"options":[
        \\ {"label":"Cel anime","description":"Flat bands of colour, inked outlines, and a soft rim light — the look you described in your first message"},
        \\ {"label":"Low-poly","description":"Flat-shaded facets"}]},
        \\ {"question":"Which camera?","header":"Camera","multiSelect":false,"options":[
        \\ {"label":"Third person","description":"Behind the fox"},
        \\ {"label":"Side on","description":"A platformer's view"}]}]
    ;
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1400);
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;
        const fixture = try Fixture.create();
        defer fixture.destroy();
        try fixture.fold(.{ .question = .{ .id = "q1", .questions_json = questions } });
        try harness.settle(fixture, 6);
        const long = (try findText(&harness, fixture, long_question[0..40], 0)) orelse return error.QuestionNotShown;
        const short = (try findText(&harness, fixture, "Which camera?", 0)) orelse return error.QuestionNotShown;
        // Two lines or more of the long question, at both scales — never
        // one line cut with an ellipsis.
        if (long.h < short.h * 1.5) {
            std.debug.print("@{d}: the long question is {d:.1} px tall, a one-line question {d:.1} — cut short\n", .{ scale, long.h, short.h });
            return error.QuestionCut;
        }
        try expectLintClean(&harness, fixture, "long question");
        try writeReview(&harness, if (scale == 1) "viewers-question-100.png" else "viewers-question-175.png");
    }
}

test "clicking a Write card's path opens the document sheet with the file's text, and Esc closes it" {
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;
        const fixture = try Fixture.create();
        defer fixture.destroy();
        try fixture.write("w1", "scripts/fox.lua", "local speed = 6\n\tif speed > 4 then\n\t\tprint(\"fast fox\")\nend\n");
        try harness.settle(fixture, 4);
        // The card's summary is the link, project-relative.
        try clickExact(&harness, fixture, "scripts/fox.lua");
        const sheet = if (fixture.pane.document) |*value| value else return error.SheetNotOpened;
        try std.testing.expectEqual(document_sheet.Kind.text, sheet.kind);
        try std.testing.expectEqualStrings("scripts/fox.lua", sheet.path);
        try harness.settle(fixture, 4);
        // The file's own text, not its JSON-escaped form, with numbers.
        const line = (try findText(&harness, fixture, "print(\"fast fox\")", 0)) orelse return error.TextNotShown;
        // Its number in a gutter on the LEFT, on the line's own row.
        const number = (try findNumber(&harness, fixture, "3")) orelse return error.NumberNotShown;
        if (number.x + number.w > line.x + 0.5 or number.y + number.h <= line.y or number.y >= line.y + line.h) {
            std.debug.print("@{d}: line 3's number is at x {d:.1}..{d:.1}, y {d:.1}; its text starts at x {d:.1}, y {d:.1}\n", .{ scale, number.x, number.x + number.w, number.y, line.x, line.y });
            return error.NumberMisplaced;
        }
        if (try findTag(&harness, fixture, document_sheet.viewport_tag) == null) return error.SheetNotDrawn;
        try expectLintClean(&harness, fixture, "text sheet");
        try writeReview(&harness, if (scale == 1) "viewers-text-sheet-100.png" else "viewers-text-sheet-175.png");
        try harness.pressKey(.escape);
        try harness.settle(fixture, 3);
        try expect(fixture.pane.document == null);
    }
}

test "a Write card's details show the file's text, not escaped JSON" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    try fixture.write("w1", "DESIGN.md", "# Fox\n\nA \"cel\" look.\n");
    const tool = fixture.pane.convo.entries.items[fixture.pane.convo.entries.items.len - 1].tool;
    try expect(std.mem.indexOf(u8, tool.details, "# Fox\n\nA \"cel\" look.") != null);
    try expect(std.mem.indexOf(u8, tool.details, "Fox\\n") == null);
    try std.testing.expectEqualStrings("DESIGN.md", tool.path);
}

test "a Markdown file the reply names renders its heading, table and list in the sheet" {
    const design =
        \\# Fox and the Beetle
        \\
        \\| Piece | Source |
        \\|---|---|
        \\| Fox | the art pipeline |
        \\| Island | a kit |
        \\
        \\- a cel-shaded fox
        \\- synthesised sound
        \\
    ;
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 640, 1000);
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;
        const fixture = try Fixture.create();
        defer fixture.destroy();
        try fixture.session.project.writeFile("DESIGN.md", design);
        try fixture.fold(.{ .assistant_text = "DESIGN.md holds the plan." });
        try harness.settle(fixture, 4);
        // The reply's first word is the link: click it where it is drawn.
        const reply = (try findText(&harness, fixture, "DESIGN.md holds the plan.", 0)) orelse return error.ReplyNotShown;
        try harness.clickAt(fixture, reply.x + 6 * scale, reply.y + reply.h / 2);
        try harness.settle(fixture, 4);
        const sheet = if (fixture.pane.document) |*value| value else return error.SheetNotOpened;
        try std.testing.expectEqual(document_sheet.Kind.markdown, sheet.kind);
        for ([_][]const u8{ "Fox and the Beetle", "Piece", "Source", "the art pipeline", "a kit", "a cel-shaded fox", "synthesised sound" }) |shown| {
            if (try findText(&harness, fixture, shown, 0) == null) {
                std.debug.print("@{d}: the sheet does not show \"{s}\"\n", .{ scale, shown });
                return error.MarkdownNotRendered;
            }
        }
        // A table, not its source.
        if (try findText(&harness, fixture, "|---|", 0) != null) return error.TableShownAsSource;
        try expectLintClean(&harness, fixture, "markdown sheet");
        try writeReview(&harness, if (scale == 1) "viewers-markdown-sheet-100.png" else "viewers-markdown-sheet-175.png");
        try harness.pressKey(.escape);
        try harness.settle(fixture, 3);
        try expect(fixture.pane.document == null);
    }
}

test "a link by a file's address opens the file: Antigravity CLI writes every link that way" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    try fixture.session.project.writeFile("DESIGN.md", "# Fox\n");
    const root = fixture.session.project.root;
    // On Windows it begins with a drive.
    const address = try std.fmt.allocPrint(allocator, "file://{s}{s}/DESIGN.md#L1-L2", .{ if (root[0] == '/') "" else "/", root });
    defer allocator.free(address);
    fixture.pane.openDocument(address);
    const sheet = if (fixture.pane.document) |*value| value else return error.SheetNotOpened;
    try std.testing.expectEqualStrings("DESIGN.md", sheet.path);
}

test "a path outside the project is never a link and never opens" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const outside = try std.fs.path.join(allocator, &.{ fixture.session.project.root, "..", "secret.md" });
    defer allocator.free(outside);
    var input: std.Io.Writer.Allocating = .init(allocator);
    defer input.deinit();
    try std.json.Stringify.value(.{ .file_path = outside, .content = "secret" }, .{}, &input.writer);
    try fixture.fold(.{ .tool_use = .{ .id = "w9", .name = "Write", .input_json = input.written() } });
    const tool = fixture.pane.convo.entries.items[fixture.pane.convo.entries.items.len - 1].tool;
    try std.testing.expectEqualStrings("", tool.path);

    fixture.pane.openDocument("../secret.md");
    try expect(fixture.pane.document == null);
    try expect(std.mem.indexOf(u8, fixture.lastSystem(), chat_documents.outside_note) != null);
    fixture.pane.openDocument(outside);
    try expect(fixture.pane.document == null);
}

/// A 1280 x 720 picture, a gradient so scaling shows.
fn screenshotPng() ![]u8 {
    const width = 1280;
    const height = 720;
    const rgba = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(rgba);
    for (0..height) |row| for (0..width) |column| {
        const at = (row * width + column) * 4;
        rgba[at..][0..4].* = .{ @intCast(column * 255 / width), @intCast(row * 255 / height), 160, 255 };
    };
    return png.encodeRgba(allocator, width, height, rgba);
}

test "a screenshot the agent took is a thumbnail at its natural size, and a click enlarges it" {
    const picture = try screenshotPng();
    defer allocator.free(picture);
    for (scales) |scale| {
        // A chat column as wide as a maximised editor's at 1.75: wide enough
        // that the card's cap, not the column, sizes the thumbnail, and the
        // sheet has room to show more of the picture than the card.
        var harness = try harness_mod.openShared(allocator, 1400, 1000);
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;
        const fixture = try Fixture.create();
        defer fixture.destroy();
        try fixture.fold(.{ .tool_use = .{ .id = "s1", .name = "mcp__zigame__screenshot", .input_json = "{}" } });
        try fixture.fold(.{ .tool_result = .{ .tool_use_id = "s1", .content = "{\"path\":\".zigame/screenshots/one.png\",\"width\":1280,\"height\":720}", .is_error = false, .image = picture } });
        const count = fixture.pane.convo.entries.items.len;
        if (fixture.pane.convo.entries.items[count - 1] != .screenshot) return error.NoPictureCard;
        try harness.settle(fixture, 4);
        const found = (try findPicture(&harness, fixture, "screenshot_card.zig")) orelse return error.ThumbnailNotDrawn;
        const thumb = found.rect;
        // Never past one image pixel per physical pixel: the thumbnail is
        // 640 pixels wide, and the card never wider than the column.
        if (found.drawn_width > 640.5 or thumb.w > @as(f32, @floatFromInt(harness.width))) {
            std.debug.print("@{d}: the thumbnail is drawn {d:.1} px wide\n", .{ scale, found.drawn_width });
            return error.ThumbnailUpscaled;
        }
        try expectLintClean(&harness, fixture, "screenshot card");
        try writeReview(&harness, if (scale == 1) "viewers-thumbnail-100.png" else "viewers-thumbnail-175.png");
        try clickRect(&harness, fixture, thumb);
        const sheet = if (fixture.pane.document) |*value| value else return error.SheetNotOpened;
        try std.testing.expectEqual(document_sheet.Kind.picture, sheet.kind);
        try std.testing.expectEqual(@as(u32, 1280), sheet.picture.?.width);
        try harness.settle(fixture, 4);
        const enlarged = (try findTag(&harness, fixture, document_sheet.picture_tag)) orelse return error.PictureNotDrawn;
        if (enlarged.w <= thumb.w or enlarged.w > 1280.5) {
            std.debug.print("@{d}: enlarged {d:.1} px wide, the thumbnail {d:.1}\n", .{ scale, enlarged.w, thumb.w });
            return error.NotEnlarged;
        }
        // The picture itself is there, not only its place: `screenshotPng`'s colours, a quarter, a
        // half and three quarters of the way down its diagonal.
        const pixels = try harness.readback(allocator);
        defer allocator.free(pixels);
        for ([_]f32{ 0.25, 0.5, 0.75 }) |part| {
            const x: usize = @intFromFloat(enlarged.x + enlarged.w * part);
            const y: usize = @intFromFloat(enlarged.y + enlarged.h * part);
            const pixel = pixels[(y * harness.width + x) * 4 ..][0..3];
            for ([_]f32{ 255 * part, 255 * part, 160 }, pixel) |wanted, got| {
                if (@abs(wanted - @as(f32, @floatFromInt(got))) <= 4) continue;
                std.debug.print("@{d}: {d:.2} of the way across, the sheet shows {any}\n", .{ scale, part, pixel.* });
                return error.PictureNotDrawn;
            }
        }
        try expectLintClean(&harness, fixture, "picture sheet");
        try writeReview(&harness, if (scale == 1) "viewers-picture-sheet-100.png" else "viewers-picture-sheet-175.png");
        try harness.pressKey(.escape);
        try harness.settle(fixture, 3);
        try expect(fixture.pane.document == null);
    }
}

/// The largest visible image a widget of `src_file` draws.
/// A picture as drawn: its border rect (physical, for clicking) and how many
/// physical pixels wide the picture itself is, inside its border.
const DrawnPicture = struct {
    rect: ui_lint.Rect,
    drawn_width: f32,
};

fn findPicture(harness: *harness_mod.Harness, fixture: *Fixture, src_file: []const u8) !?DrawnPicture {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    var best: ?DrawnPicture = null;
    for (lint.dump.frame.widgets) |widget| {
        if (!widget.visible or !std.mem.endsWith(u8, widget.src_file, src_file)) continue;
        if (!std.mem.eql(u8, widget.name, "image")) continue;
        if (widget.border.w <= 0) continue;
        if (best != null and widget.physical.w * widget.physical.h <= best.?.rect.w * best.?.rect.h) continue;
        best = .{ .rect = widget.physical, .drawn_width = widget.physical.w * widget.content.w / widget.border.w };
    }
    return best;
}

test "a screenshot result that only names its file (Codex) still shows the picture" {
    const picture = try screenshotPng();
    defer allocator.free(picture);
    const fixture = try Fixture.create();
    defer fixture.destroy();
    try fixture.session.project.writeFile(".zigame/screenshots/two.png", picture);
    try fixture.fold(.{ .tool_use = .{ .id = "s2", .name = "mcp__zigame__screenshot", .input_json = "{}" } });
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "s2", .content = "{\"path\":\".zigame/screenshots/two.png\"}", .is_error = false } });
    const entries = fixture.pane.convo.entries.items;
    const card = switch (entries[entries.len - 1]) {
        .screenshot => |value| value,
        else => return error.NoPictureCard,
    };
    try std.testing.expectEqualStrings(".zigame/screenshots/two.png", card.caption);
}

fn solidPng(red: u8, green: u8, blue: u8) ![]u8 {
    const side = 64;
    const rgba = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(rgba);
    var offset: usize = 0;
    while (offset < rgba.len) : (offset += 4) {
        rgba[offset..][0..4].* = .{ red, green, blue, 255 };
    }
    return png.encodeRgba(allocator, side, side, rgba);
}

test "adversarial-gpu: clearing a conversation invalidates dvui cached screenshot textures before arena reuse" {
    const red_png = try solidPng(230, 30, 30);
    defer allocator.free(red_png);
    const blue_png = try solidPng(30, 60, 230);
    defer allocator.free(blue_png);

    var harness = try harness_mod.openShared(allocator, 640, 480);
    defer harness.deinit();
    harness.drawn = true;
    harness.scale = 1;
    const fixture = try Fixture.create();
    defer fixture.destroy();

    // Warm the conversation arena once so reset(.retain_capacity) keeps one
    // backing chunk big enough for the next screenshot at the exact same offset.
    try fixture.fold(.{ .tool_use = .{ .id = "p0", .name = "mcp__zigame__screenshot", .input_json = "{}" } });
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "p0", .content = "{\"path\":\".zigame/screenshots/pic0.png\"}", .is_error = false, .image = red_png } });
    fixture.pane.convo.clear();

    try fixture.fold(.{ .tool_use = .{ .id = "p1", .name = "mcp__zigame__screenshot", .input_json = "{}" } });
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "p1", .content = "{\"path\":\".zigame/screenshots/pic1.png\"}", .is_error = false, .image = red_png } });
    try harness.settle(fixture, 3);
    const first_pic = (try findPicture(&harness, fixture, "screenshot_card.zig")) orelse return error.ThumbnailNotDrawn;
    const first_pixels = try harness.readback(allocator);
    defer allocator.free(first_pixels);
    const sample_x: usize = @intFromFloat(first_pic.rect.x + first_pic.rect.w * 0.5);
    const sample_y: usize = @intFromFloat(first_pic.rect.y + first_pic.rect.h * 0.5);
    const first_at = (sample_y * harness.width + sample_x) * 4;
    try expect(first_pixels[first_at] > 170 and first_pixels[first_at + 2] < 80);

    // Clear the conversation (retaining arena capacity so the next screenshot
    // thumbnail lands at the exact same rgba address), then show a blue picture.
    const first_ptr = @intFromPtr(fixture.pane.convo.entries.items[fixture.pane.convo.entries.items.len - 1].screenshot.image.kind.image.pixels.rgba.ptr);
    fixture.pane.convo.clear();
    try fixture.fold(.{ .tool_use = .{ .id = "p2", .name = "mcp__zigame__screenshot", .input_json = "{}" } });
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "p2", .content = "{\"path\":\".zigame/screenshots/pic2.png\"}", .is_error = false, .image = blue_png } });
    const second_ptr = @intFromPtr(fixture.pane.convo.entries.items[fixture.pane.convo.entries.items.len - 1].screenshot.image.kind.image.pixels.rgba.ptr);
    try std.testing.expectEqual(first_ptr, second_ptr);
    try harness.settle(fixture, 3);
    const second_pic = (try findPicture(&harness, fixture, "screenshot_card.zig")) orelse return error.ThumbnailNotDrawn;
    const second_pixels = try harness.readback(allocator);
    defer allocator.free(second_pixels);
    const second_x: usize = @intFromFloat(second_pic.rect.x + second_pic.rect.w * 0.5);
    const second_y: usize = @intFromFloat(second_pic.rect.y + second_pic.rect.h * 0.5);
    const second_at = (second_y * harness.width + second_x) * 4;
    try expect(second_pixels[second_at + 2] > 170 and second_pixels[second_at] < 80);
}

test "a newcomer reads a question's headers on its tool row, not its JSON" {
    // The first-hour walk (2026-12-05): the row above the question card read
    // `ask_person {"questions":[{"header":"Plan","question":"The plan is in…`.
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const input = "{\"questions\":[{\"header\":\"Plan\",\"question\":\"Start with Look?\",\"options\":[{\"label\":\"Yes\"}]},{\"header\":\"The fox\",\"question\":\"May I repaint the raccoon?\",\"options\":[{\"label\":\"Yes\"}]}]}";
    for ([_][]const u8{ "mcp__zigame__ask_person", "AskUserQuestion" }, [_][]const u8{ "q1", "q2" }) |name, id| {
        try fixture.fold(.{ .tool_use = .{ .id = id, .name = name, .input_json = input } });
        const tool = fixture.pane.convo.entries.items[fixture.pane.convo.entries.items.len - 1].tool;
        try std.testing.expectEqualStrings("Plan · The fox", tool.summary);
    }
}

test "a newcomer reads a play_look's moments by name on its tool row, or how many there are, not its JSON" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const cases = [_][3][]const u8{
        .{ "p1", "{\"moments\":[{\"name\":\"the start\",\"frames\":1},{\"name\":\"mid-jump\",\"input\":\"jump\",\"frames\":20}]}", "the start · mid-jump" },
        .{ "p2", "{\"moments\":[{\"frames\":60},{\"input\":\"jump\",\"frames\":20}]}", "2 moments" },
    };
    for (cases) |case| {
        try fixture.fold(.{ .tool_use = .{ .id = case[0], .name = "mcp__zigame__play_look", .input_json = case[1] } });
        const tool = fixture.pane.convo.entries.items[fixture.pane.convo.entries.items.len - 1].tool;
        try std.testing.expectEqualStrings(case[2], tool.summary);
    }
}

test "a newcomer reads a list of names on a tool row, not its JSON" {
    // The same walk: `get_schema {"components":["PostProcess.tonemap",…`.
    const fixture = try Fixture.create();
    defer fixture.destroy();
    try fixture.fold(.{ .tool_use = .{ .id = "s1", .name = "mcp__zigame__get_schema", .input_json = "{\"components\":[\"PostProcess.tonemap\",\"PostProcess.exposure\"]}" } });
    const tool = fixture.pane.convo.entries.items[fixture.pane.convo.entries.items.len - 1].tool;
    try std.testing.expectEqualStrings("PostProcess.tonemap, PostProcess.exposure", tool.summary);
}
