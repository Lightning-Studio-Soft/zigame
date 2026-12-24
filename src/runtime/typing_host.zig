//! **The window's side of typing** (docs/UI.md -> "Typing"): while a field of a
//! screen is typed in, the system makes text of the keys and shows its input
//! method's list at the caret, and copying and pasting go through its clipboard.
//!
//! The rest of the time the system makes no text, so a game's keys are keys: a held
//! letter brings up no accent list, and no phone keyboard covers the picture.
const std = @import("std");
const sdl3 = @import("sdl3");
const ui = @import("../ui/mod.zig");
const ops = @import("../ops/ops.zig");
const input_map = @import("input_map.zig");
const sdl_keys = @import("sdl_keys.zig");
const log = @import("../util/log.zig").scoped(.window);

const Session = ops.Session;

pub const TypingHost = struct {
    allocator: std.mem.Allocator,
    window: sdl3.video.Window,
    is_on: bool = false,
    /// Where the system was last told the caret is.
    place: ?[4]i32 = null,

    pub fn init(allocator: std.mem.Allocator, window: sdl3.video.Window) TypingHost {
        return .{ .allocator = allocator, .window = window };
    }

    /// What is copied out of a field goes to the system's clipboard from here on.
    /// `self` must stay where it is until `deinit`.
    pub fn connect(self: *TypingHost, session: *Session) void {
        session.useClipboard(.{ .ctx = self, .write = copy });
    }

    pub fn deinit(self: *TypingHost, session: *Session) void {
        session.useClipboard(null);
        if (self.is_on) sdl3.keyboard.stopTextInput(self.window) catch {};
        self.* = undefined;
    }

    /// One event of the window: letters, what an input method has so far, or the keys
    /// that paste.
    pub fn take(self: *TypingHost, session: *Session, event: sdl3.events.Event) void {
        switch (event) {
            .text_input => |typed| session.typeText(typed.text),
            .text_editing => |editing| session.composeText(editing.text, editing.start orelse 0, editing.length orelse 0),
            .key_down => |key| if (session.isTyping() and !key.repeat) {
                if (isPaste(key)) return paste(session);
                if (key.scancode) |code| if (sdl_keys.nameFor(code)) |name| session.keyTyped(name);
            },
            else => {},
        }
        _ = self;
    }

    /// Once a frame, before the steps: the system types while a field is typed in,
    /// and knows where the caret is.
    pub fn follow(self: *TypingHost, session: *Session, logical: [2]usize) void {
        const wants = session.isTyping();
        if (wants != self.is_on) {
            self.is_on = wants;
            self.place = null;
            // A pad types with the game's own keyboard: the system's stays away.
            sdl3.hints.set(.enable_screen_keyboard, if (session.isPadTyping()) "0" else "auto") catch {};
            const turned = if (wants) sdl3.keyboard.startTextInput(self.window) else sdl3.keyboard.stopTextInput(self.window);
            turned catch |err| log.warn("text input: {s}", .{@errorName(err)});
        }
        if (!wants) return;
        const place = inWindow(session.caretRect() orelse return, .{ session.ui_width, session.ui_height }, logical);
        if (self.place) |last| if (std.meta.eql(last, place)) return;
        self.place = place;
        sdl3.keyboard.setTextInputArea(self.window, .{ .x = place[0], .y = place[1], .w = place[2], .h = place[3] }, 0) catch {};
    }

    fn copy(ctx: *anyopaque, text: []const u8) void {
        const self: *TypingHost = @ptrCast(@alignCast(ctx));
        const ended = self.allocator.dupeSentinel(u8, text, 0) catch return;
        defer self.allocator.free(ended);
        sdl3.clipboard.setText(ended) catch |err| log.warn("the clipboard took nothing: {s}", .{@errorName(err)});
    }

    fn paste(session: *Session) void {
        // An empty clipboard is an error of the system's, and no news.
        const text = sdl3.clipboard.getText() catch return;
        defer sdl3.free(text);
        session.typeText(text);
    }
};

/// **Which letter a key is, while Ctrl or Cmd is down in a field**: the one that is
/// written on it, not the one an English keyboard has at its place. A game's keys are
/// places (W A S D is one hand's reach everywhere); Ctrl+A is a letter.
pub fn spell(held: *input_map.HostInput, letterOf: *const fn (name: []const u8) ?u8) void {
    const is_shortcut = held.contains("Left Ctrl") or held.contains("Right Ctrl") or held.contains("Left GUI") or held.contains("Right GUI");
    if (!is_shortcut) return;
    for (0..held.count) |index| {
        if (held.lens[index] != 1) continue;
        held.names[index][0] = letterOf(held.get(index)) orelse continue;
    }
}

/// The letter A to Z written on the key that SDL calls `name`, as the system's
/// keyboard is set; null when it has none.
pub fn written(name: []const u8) ?u8 {
    var ended: [8:0]u8 = @splat(0);
    if (name.len == 0 or name.len > ended.len) return null;
    @memcpy(ended[0..name.len], name);
    const place = sdl3.keyboard.getScancodeFromName(ended[0..name.len :0]) catch return null;
    const key = sdl3.keyboard.getKeyFromScancode(place, .none, true) orelse return null;
    const value = key.toSdl();
    return if (value >= 'a' and value <= 'z') std.ascii.toUpper(@intCast(value)) else null;
}

/// Ctrl+V, Cmd+V on a Mac, and Shift+Insert.
pub fn isPaste(key: sdl3.events.Keyboard) bool {
    const pressed = key.key orelse return false;
    // The right Alt of many keyboards says Ctrl too, and types a letter with V.
    if (pressed == .v) return (key.mod.controlDown() and !key.mod.right_alt) or key.mod.guiDown();
    return pressed == .insert and key.mod.shiftDown();
}

/// A rectangle of the picture, whose pixels a scaled desktop has more of, where the
/// window's own units have it.
pub fn inWindow(rect: ui.layout.Rect, picture: [2]u32, logical: [2]usize) [4]i32 {
    const across = unitsFor(logical[0], picture[0]);
    const down = unitsFor(logical[1], picture[1]);
    return .{ whole(rect.x * across), whole(rect.y * down), @max(whole(rect.w * across), 1), @max(whole(rect.h * down), 1) };
}

fn unitsFor(logical: usize, picture: u32) f32 {
    if (picture == 0 or logical == 0) return 1;
    return @as(f32, @floatFromInt(logical)) / @as(f32, @floatFromInt(picture));
}

fn whole(value: f32) i32 {
    return @intFromFloat(@round(std.math.clamp(value, -1e6, 1e6)));
}

test {
    _ = @import("typing_host_tests.zig");
}
