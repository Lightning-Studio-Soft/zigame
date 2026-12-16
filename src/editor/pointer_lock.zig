//! **Pointer lock in the editor's preview**, the way a browser does it.
//!
//! A game asks for the mouse with `zigame.input.set_cursor_locked(true)`
//! (`Session.cursor_locked`). The standalone runner takes it at once: the
//! whole window is the game's. In the editor the window is shared with the
//! chat, so the lock waits for the person: a click on the playing picture
//! takes the pointer (hidden, relative motion to the game's `mousedx` /
//! `mousedy`), and it comes back when
//!
//! - the person presses Esc (that press goes nowhere else: it does not
//!   also pause or stop the game),
//! - the editor window loses focus,
//! - play stops or pauses, or a game screen that captures input is up,
//! - the game lets go (`set_cursor_locked(false)`).
//!
//! The editor never locks a pointer while its window is not focused. Pure
//! state: the preview reads what happened this frame, asks `step` what to
//! do, and is the one that talks to the OS window.

/// What the preview saw this frame.
pub const Frame = struct {
    /// The game asks for the lock, is playing, and no capturing screen is up.
    wanted: bool,
    /// The editor's window has the OS keyboard focus.
    window_focused: bool,
    /// The person pressed a mouse button on the picture this frame.
    clicked_picture: bool = false,
    /// The person pressed Esc this frame.
    escape: bool = false,
};

/// What the preview does about it.
pub const Change = enum {
    none,
    /// Hide the pointer and report relative motion.
    lock,
    /// Give the pointer back.
    release,
    /// Give the pointer back because of Esc: the press is used up.
    release_on_escape,
};

pub const Lock = struct {
    locked: bool = false,

    pub fn step(self: *Lock, frame: Frame) Change {
        if (self.locked) {
            if (!frame.wanted or !frame.window_focused) {
                self.locked = false;
                return .release;
            }
            if (frame.escape) {
                self.locked = false;
                return .release_on_escape;
            }
            return .none;
        }
        if (frame.wanted and frame.window_focused and frame.clicked_picture) {
            self.locked = true;
            return .lock;
        }
        return .none;
    }

    /// Let go whatever the frame says (play stopped, the pane went away).
    pub fn reset(self: *Lock) Change {
        if (!self.locked) return .none;
        self.locked = false;
        return .release;
    }
};

const std = @import("std");
const expectEqual = std.testing.expectEqual;

test "a click on the picture locks only while the game wants it and the window is focused" {
    var lock: Lock = .{};
    try expectEqual(Change.none, lock.step(.{ .wanted = false, .window_focused = true, .clicked_picture = true }));
    try expectEqual(Change.none, lock.step(.{ .wanted = true, .window_focused = false, .clicked_picture = true }));
    try expectEqual(Change.none, lock.step(.{ .wanted = true, .window_focused = true }));
    try expectEqual(Change.lock, lock.step(.{ .wanted = true, .window_focused = true, .clicked_picture = true }));
    try expectEqual(true, lock.locked);
    // Held: nothing changes while nothing happens.
    try expectEqual(Change.none, lock.step(.{ .wanted = true, .window_focused = true }));
}

test "Esc, focus loss, the game letting go and a stop each release it" {
    var lock: Lock = .{ .locked = true };
    try expectEqual(Change.release_on_escape, lock.step(.{ .wanted = true, .window_focused = true, .escape = true }));
    try expectEqual(false, lock.locked);
    // An Esc with nothing locked is not the lock's.
    try expectEqual(Change.none, lock.step(.{ .wanted = true, .window_focused = true, .escape = true }));

    lock.locked = true;
    try expectEqual(Change.release, lock.step(.{ .wanted = true, .window_focused = false }));
    lock.locked = true;
    try expectEqual(Change.release, lock.step(.{ .wanted = false, .window_focused = true }));
    lock.locked = true;
    try expectEqual(Change.release, lock.reset());
    try expectEqual(Change.none, lock.reset());
}

/// A test's stand-in for the OS window: whether it has the keyboard focus,
/// and whether the pointer is in relative mode. A headless frame has no
/// window to ask (`PreviewPane.lock_probe`).
pub const Probe = struct {
    window_focused: bool = true,
    relative: bool = false,
    /// Relative motion the mouse reports next frame, in window units, as
    /// `sdl3.mouse.getRelativeState` would; read once, then zero.
    motion: [2]f32 = .{ 0, 0 },
};
