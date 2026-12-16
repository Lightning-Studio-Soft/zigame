//! **The chords that work from anywhere in the window** — `Ctrl+P`,
//! `Ctrl+Shift+P`, `Ctrl+K` and ``Ctrl+` `` (`window_keys.zig`,
//! `shortcuts.zig` rule 3) — driven with real synthetic keys through both
//! panes, laid out the way `Shell.draw` lays them out.
//!
//! The condition every test here sets up is the one the preview's own handler
//! can never serve: **the pointer over the chat, and the composer focused**.
//! Written before `window_keys.claim` did anything (2026-09-24): every chord
//! test failed on its first assertion, `Ctrl+P` leaving the session stopped.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const window_keys = @import("window_keys.zig");
const shell = @import("shell.zig");
const shortcuts = @import("shortcuts.zig");
const chat_pane = @import("chat_pane.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const mentions = @import("mentions.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const ChatPane = chat_pane.ChatPane;
const PreviewPane = preview_pane_mod.PreviewPane;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The platform's primary modifier (Cmd on macOS, Ctrl elsewhere), which the
/// editor's chords take, and Ctrl itself, which the chords on ` and F5 keep on
/// a Mac (`shortcuts.keepsControl`).
const ctrl: dvui.enums.Mod = @import("shortcuts.zig").primary_mod;
const ctrl_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(ctrl) | @backingInt(dvui.enums.Mod.lshift)));
const control: dvui.enums.Mod = .lcontrol;
const control_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(dvui.enums.Mod.lcontrol) | @backingInt(dvui.enums.Mod.lshift)));

/// Logical size of the window every test opens (physical = this × scale).
const logical_width: f32 = 1400;
const logical_height: f32 = 860;

/// Both panes over a sandbox project, drawn the way `Shell.draw` draws them —
/// including the one line this file is about, `window_keys.claim`, right after
/// the window frame opens and before either pane.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    preview: PreviewPane,
    chat: ChatPane,
    ctx: context_mod.Context,
    harness: *Harness,
    ratio: f32 = 0.30,

    pub fn init(harness: *Harness) !Fixture {
        return initTemplate(harness, "sandbox3d");
    }

    pub fn initTemplate(harness: *Harness, template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "Keys", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var chat = try ChatPane.initDemo(allocator, session);
        errdefer chat.deinit();
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .preview = PreviewPane.init(
                allocator,
                harness.device.device,
                harness.device.queue,
                harness.device.instance,
                &harness.overlay.renderer,
                session,
            ),
            .chat = chat,
            .ctx = .{
                .window = undefined,
                .now = 1.0,
                .dt = Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
            .harness = harness,
        };
    }

    pub fn deinit(self: *Fixture) void {
        self.preview.deinit();
        self.chat.deinit();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.free(self.root);
    }

    pub fn draw(self: *Fixture) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        window_keys.claim(&self.ctx, &self.chat, &self.preview, root.data());
        var panes = dvui.paned(@src(), .{
            .direction = .horizontal,
            .collapsed_size = 0,
            .split_ratio = &self.ratio,
            .handle_size = shell.Shell.handle_size,
        }, .{ .expand = .both, .background = false });
        self.ctx.composer_empty = self.chat.composerIsEmpty();
        if (panes.showFirst()) self.chat.draw(&self.ctx);
        if (panes.showSecond()) self.preview.draw(&self.ctx);
        panes.deinit();
        root.deinit();
        // `game.runEditor` between two frames: the focus flag it reads off
        // dvui, and the fixed step.
        self.ctx.text_input_active = self.harness.window().textInputRequested() != null;
        self.session.tick(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
    }

    pub fn settle(self: *Fixture, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    /// One chord in one frame, then two to let everything it asked for land.
    pub fn chord(self: *Fixture, code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.pressKeyMod(code, mod);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    /// Park the pointer somewhere (a motion event, no button).
    pub fn pointAt(self: *Fixture, x: f32, y: f32) !void {
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.moveTo(x, y);
        self.draw();
        try self.harness.close();
        try self.settle(1);
    }

    /// A physical point over the chat's message list (not a widget).
    pub fn overChat(self: *Fixture) dvui.Point.Physical {
        const scale = self.harness.scale;
        return .{ .x = 60 * scale, .y = 120 * scale };
    }

    /// A physical point in the middle of the picture.
    pub fn overPicture(self: *Fixture) dvui.Point.Physical {
        const rect = self.preview.content_rect.?;
        return .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
    }

    /// Click the composer and type into it, leaving it focused.
    pub fn typeInComposer(self: *Fixture, text: []const u8) !void {
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.moveToTag(chat_pane.composer_tag);
        try self.harness.press();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(1);
        try self.harness.open();
        try self.harness.typeText(text);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    pub fn composerText(self: *const Fixture) []const u8 {
        return std.mem.sliceTo(&self.chat.composer_buffer, 0);
    }

    /// Does the composer's entry hold the keyboard right now?
    pub fn composerFocused(self: *Fixture) bool {
        const tagged = self.harness.window().tags.get(chat_pane.composer_tag) orelse return false;
        const focused = self.harness.window().subwindows.focused() orelse return false;
        const id = focused.focused_widget_id orelse return false;
        return id == tagged.id;
    }
};

fn openAt(scale: f32) !Harness {
    var harness = try harness_mod.openShared(
        allocator,
        @intFromFloat(logical_width * scale),
        @intFromFloat(logical_height * scale),
    );
    harness.scale = scale;
    return harness;
}

test "Ctrl+P plays and pauses, Ctrl+Shift+P stops, with the pointer over the chat and the composer focused" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);

        try fixture.typeInComposer("make the ball red");
        const over_chat = fixture.overChat();
        try fixture.pointAt(over_chat.x, over_chat.y);
        // The condition the preview's own handler never serves.
        try expect(fixture.ctx.text_input_active);
        try expect(fixture.composerFocused());
        try expectEqual(.stopped, fixture.session.play_state);

        try fixture.chord(.p, ctrl);
        try expectEqual(.playing, fixture.session.play_state);
        try fixture.chord(.p, ctrl);
        try expectEqual(.paused, fixture.session.play_state);
        try fixture.chord(.p, ctrl);
        try expectEqual(.playing, fixture.session.play_state);
        try fixture.chord(.p, ctrl_shift);
        try expectEqual(.stopped, fixture.session.play_state);

        // The field lost nothing: the message is still being written, and the
        // keyboard is still in it.
        try expectEqualStrings("make the ball red", fixture.composerText());
        try expect(fixture.composerFocused());
    }
}

test "Ctrl+K puts the keyboard in the composer with / typed and the command list open" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);

        // From the picture, with nothing focused.
        const over_picture = fixture.overPicture();
        try fixture.pointAt(over_picture.x, over_picture.y);
        try expect(!fixture.composerFocused());

        try fixture.chord(.k, ctrl);
        try expectEqualStrings("/", fixture.composerText());
        try expect(fixture.composerFocused());
        const popup = fixture.chat.mention orelse return error.CommandListNotOpen;
        try expectEqual(mentions.TriggerKind.command, popup.kind);
        try expect(popup.count > 0);

        // The caret is AFTER the slash: what is typed next completes the
        // command rather than landing in front of it.
        try harness.open();
        try harness.typeText("sett");
        fixture.draw();
        try harness.close();
        try fixture.settle(2);
        try expectEqualStrings("/sett", fixture.composerText());
        const narrowed = fixture.chat.mention orelse return error.CommandListNotOpen;
        try expectEqual(@as(usize, 1), narrowed.count);
    }
}

test "Ctrl+K from over the chat never rewrites a half-written message" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);

    try fixture.typeInComposer("make it red");
    // Take the keyboard away (a click on the picture), then come back to it
    // with the chord from over the chat.
    const over_picture = fixture.overPicture();
    try harness.open();
    try harness.moveTo(over_picture.x, over_picture.y);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try fixture.settle(2);
    const over_chat = fixture.overChat();
    try fixture.pointAt(over_chat.x, over_chat.y);

    try fixture.chord(.k, ctrl);
    try expectEqualStrings("make it red", fixture.composerText());
    try expect(fixture.composerFocused());
}

test "Ctrl+` opens and closes the log drawer from anywhere" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);

        // Over the chat, the composer focused.
        try fixture.typeInComposer("hello");
        const over_chat = fixture.overChat();
        try fixture.pointAt(over_chat.x, over_chat.y);
        try expect(!fixture.preview.show_logs);
        try fixture.chord(.grave, control);
        try expect(fixture.preview.show_logs);
        try fixture.chord(.grave, control);
        try expect(!fixture.preview.show_logs);
        try expectEqualStrings("hello", fixture.composerText());

        // Over the picture, nothing focused.
        const over_picture = fixture.overPicture();
        try harness.open();
        try harness.moveTo(over_picture.x, over_picture.y);
        try harness.press();
        try harness.release();
        fixture.draw();
        try harness.close();
        try fixture.settle(2);
        try fixture.chord(.grave, control);
        try expect(fixture.preview.show_logs);
    }
}

test "a window chord waits while /input is listening for a key to bind" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);

    fixture.preview.openInput("");
    try fixture.settle(3);
    // "Press the thing" — a rebind in progress has asked for the next key,
    // and Ctrl+P is a key a person may well bind.
    fixture.preview.input.listening = .{ .row = 0, .which = .keys, .index = 0 };
    try fixture.chord(.p, ctrl);
    try expectEqual(.stopped, fixture.session.play_state);
}

test "no window chord is one of dvui's text-entry keybinds" {
    // The other half of rule 3, checked against the LIVE table dvui builds for
    // this platform (`Window.keybinds`: cut, copy, paste, select_all, the word
    // and line moves, the deletes …) rather than a list written down here that
    // could drift from it.
    var harness = try openAt(1);
    defer harness.deinit();
    const window = harness.window();
    var checked: usize = 0;
    for (shortcuts.table) |entry| {
        if (entry.scope != .window) continue;
        var chords: [shortcuts.digit_keys.len]shortcuts.Chord = undefined;
        for (shortcuts.chordsOf(entry.binding, &chords)) |bound| {
            var mod: dvui.enums.Mod = .none;
            if (bound.ctrl) mod.combine(if (shortcuts.keepsControl(bound.key, bound.shift)) .lcontrol else ctrl);
            if (bound.shift) mod.combine(.lshift);
            if (bound.alt) mod.combine(.lalt);
            const event: dvui.Event.Key = .{ .code = bound.key, .mod = mod, .action = .down };
            var binds = window.keybinds.iterator();
            while (binds.next()) |bind| {
                if (event.matchKeyBind(bind.value_ptr.*)) {
                    std.debug.print("{s} is dvui's \"{s}\" keybind\n", .{ entry.description, bind.key_ptr.* });
                    return error.WindowChordIsATextKey;
                }
            }
            checked += 1;
        }
    }
    // Six single chords (F6 and Shift+F6 among them) and the two rows of
    // eighteen digit chords.
    try expect(checked >= 6 + 2 * shortcuts.digit_keys.len);
}

test "F3, F1, Ctrl+S and Ctrl+Shift+R work with the pointer over the chat and the composer focused" {
    // The editor-wide keys a person reaches for wherever the pointer is: the
    // frame-time overlay, the shortcut list, save and record. None is a key a
    // text field uses, so the composer keeps its text, and the keyboard stays
    // in it.
    var harness = try openAt(1.75);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);

    try fixture.typeInComposer("hello");
    const over_chat = fixture.overChat();
    try fixture.pointAt(over_chat.x, over_chat.y);
    try expect(fixture.ctx.text_input_active);

    try expect(!fixture.preview.perf_overlay.open);
    try fixture.chord(.f3, .none);
    try expect(fixture.preview.perf_overlay.open);
    try fixture.chord(.f3, .none);
    try expect(!fixture.preview.perf_overlay.open);

    try expect(!fixture.preview.show_shortcuts);
    try fixture.chord(.f1, .none);
    try expect(fixture.preview.show_shortcuts);
    try fixture.chord(.f1, .none);
    try expect(!fixture.preview.show_shortcuts);

    fixture.preview.notice_len = 0;
    try fixture.chord(.s, ctrl);
    try expect(std.mem.startsWith(u8, fixture.preview.notice[0..fixture.preview.notice_len], "Saved"));

    try expect(!fixture.preview.recorder.isRecording());
    try fixture.chord(.r, ctrl_shift);
    try expect(fixture.preview.recorder.isRecording());
    try fixture.chord(.r, ctrl_shift);
    try expect(!fixture.preview.recorder.isRecording());
    try fixture.chord(.p, ctrl_shift);

    try expectEqualStrings("hello", fixture.composerText());
    try expect(fixture.composerFocused());
}
