//! **Settings on the welcome screen**: the same sheet the editor has
//! (`settings_sheet.zig`), over the first screen, with the pages that need no
//! project. The gear in the title bar and `Ctrl+,` open and close it.
//! And "What zigame can do" (`features_sheet.zig`) in the same place, to read:
//! its buttons need a project. One of the two is up at a time.
//!
//! The first screen is drawn between `begin` and `end` while the sheet is up,
//! so it is what the sheet and its scrim blur.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const child_run = @import("../util/child_run.zig");
const motion = @import("motion.zig");
const settings = @import("settings.zig");
const shortcuts = @import("shortcuts.zig");
const theme_dvui = @import("theme_dvui.zig");
const glass_capture = @import("glass_capture.zig");
const update_notice = @import("update_notice.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const settings_sheet = @import("settings_sheet.zig");
const features_sheet = @import("features_sheet.zig");
const preview_sheets = @import("preview_sheets.zig");
const sheetRect = @import("preview_pane.zig").sheetRect;

/// The welcome screen's Settings.
pub const Settings = struct {
    sheet: settings_sheet.SettingsSheet = .{},
    features: features_sheet.FeaturesSheet = .{},
    /// The person's `editor.json`, the frame loop's until a project opens.
    /// Null in a test or a dump: the controls move a copy nothing saves.
    store: ?*settings.Store = null,
    /// Moves when a preference changes what the first screen looks like.
    revision: u64 = 0,

    /// One frame's bracket around the first screen.
    pub const Frame = struct {
        glass: glass_capture.Scene,
        area: dvui.Rect,
    };

    pub fn deinit(self: *Settings, allocator: std.mem.Allocator) void {
        self.sheet.deinit(allocator);
    }

    pub fn toggle(self: *Settings, allocator: std.mem.Allocator) void {
        if (self.sheet.open) return self.close();
        self.close();
        self.sheet.show(null, allocator);
    }

    /// Open "What zigame can do".
    pub fn showFeatures(self: *Settings) void {
        self.close();
        self.features.show("", null);
    }

    /// **The first screen goes**, for a project or with the window: a program that is still
    /// asked how an account stands is ended with what it started, and nobody waits for it.
    /// Nothing else is asked until `child_run.open`, which a project does first.
    pub fn endQuestions(self: *Settings) void {
        child_run.endAll();
        self.sheet.agent_page.accounts.deinit();
    }

    /// Whether one of the two is up.
    pub fn isOpen(self: *const Settings) bool {
        return self.sheet.open or self.features.open;
    }

    fn close(self: *Settings) void {
        self.sheet.closed();
        self.sheet.open = false;
        self.features.open = false;
    }

    /// The `Ctrl+,` of this frame, taken before a widget draws: a focused
    /// field would type the comma.
    pub fn takeKeys(self: *Settings, allocator: std.mem.Allocator) void {
        keyboard_focus.recover();
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            const key = event.evt.key;
            if (key.action != .down) continue;
            if (shortcuts.lookupWindow(key.code, key.mod) != .toggle_settings) continue;
            event.handled = true;
            self.toggle(allocator);
        }
    }

    /// Before the first screen draws in `area`. `witness` says what it shows:
    /// a change captures the blur again.
    pub fn begin(self: *Settings, area: dvui.Rect, witness: u64) Frame {
        const settings_shown = motion.present("welcome_settings", self.sheet.open, .sheet) != null;
        const shown = motion.present("welcome_features", self.features.open, .sheet) != null or settings_shown;
        var plan = ds.glassScene(@src()).witness(witness +% self.revision);
        if (shown and theme_dvui.backdropCapture()) plan = plan.rect(area);
        return .{ .glass = glass_capture.begin(plan), .area = area };
    }

    /// After it: the scrim, the sheet, and what the sheet asked for.
    pub fn end(self: *Settings, frame: Frame, allocator: std.mem.Allocator, io: std.Io) void {
        defer frame.glass.end();
        // What another zigame's writing kept out of the file goes in on a later frame.
        if (self.store) |store| store.save();
        const scene = frame.glass.handle;
        _ = ds.scrim(@src()).rect(frame.area).scene(scene).open(self.isOpen()).tag(preview_sheets.scrim_tag).draw();
        if (motion.present("welcome_features", self.features.open, .sheet)) |presence| {
            const fade = ds.appear(presence);
            defer fade.end();
            const rect = sheetRect(fade.lift(frame.area), features_sheet.sheet_width, features_sheet.sheet_height);
            if (self.features.draw(.{ .has_project = false, .scene = scene, .rect = rect }) == .close) self.close();
        }
        const presence = motion.present("welcome_settings", self.sheet.open, .sheet) orelse return;
        const fade = ds.appear(presence);
        defer fade.end();
        // Check for updates runs off the frame: this keeps what it found.
        if (self.store) |store| if (update_notice.shared.poll(&store.current.update_check, io)) store.save();
        const rect = sheetRect(fade.lift(frame.area), settings_sheet.sheet_width, settings_sheet.sheet_height);
        switch (self.sheet.draw(.{
            .session = null,
            .allocator = allocator,
            .store = self.store,
            .scene = scene,
            .rect = rect,
        })) {
            .close => self.close(),
            .preference => self.revision +%= 1,
            // The rest is a project's or its chat's, on pages not offered here.
            else => {},
        }
    }
};

test {
    _ = @import("welcome_settings_tests.zig");
}
