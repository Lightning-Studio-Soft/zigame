//! **The Mac's own window buttons on a window whose bar the app draws**.
//!
//! On Windows and Linux the editor's window is borderless and its title bar
//! draws minimise, maximise and close itself. A Mac user expects the three
//! lights at the top LEFT, with their hover glyphs, their greying when the
//! window is not the key one, and the zoom button's own menu — and only AppKit
//! draws those. So on macOS the window is given AppKit's title bar and AppKit
//! is asked to make it invisible: the content view runs under it
//! (`NSWindowStyleMaskFullSizeContentView`), the bar is transparent and
//! untitled, and what is left of the OS decoration is the three buttons, drawn
//! over the app's own bar, which leaves them room (`title_bar.zig`).
//!
//! **SDL still makes the window borderless, as on every platform**, and the
//! title bar's style bits are added here, on top. SDL keeps a window's size as
//! its CONTENT rect; to SDL a titled window's content is its frame less a
//! 32 pt bar, which a full-size content view is not, and the first live look
//! paid for the difference: each trip through full screen brought the window
//! back 32 pt shorter (720 -> 688, 2026-11-12). A borderless window's content
//! IS its frame, which is exactly what this window's is.
//!
//! That was half of it. SDL also resets the style to its own (borderless) when
//! the window leaves full screen, and AppKit, taking the title bar away, takes
//! its height off the frame; putting the style back does not put the height
//! back (still 720 -> 688 -> 656 over two trips, measured). So `Keeper`
//! remembers the frame the window last stood still at and `keepTitleBar` gives
//! it back when it finds the style reset.
//!
//! An empty toolbar in the compact unified style makes that title bar 40 pt
//! tall (macOS 26, measured: the buttons at x 12..72, y 13..27), and the app's
//! bar is 40 pt on a Mac to match (`title_bar.height`), so the buttons sit on
//! the bar's centre line and the whole bar is AppKit's drag strip.
//!
//! AppKit is reached through the Objective-C runtime's C entry points, so there
//! is no Objective-C to compile. Every call is on the main thread, where SDL
//! made the window.
const std = @import("std");
const builtin = @import("builtin");

/// Whether this build's windows have AppKit behind them.
pub const available = builtin.os.tag == .macos;

/// `convertRect:toView:` and `frame` return an `NSRect`; on arm64 that comes
/// back in registers through plain `objc_msgSend`. x86_64 would need
/// `objc_msgSend_stret`, which this file does not bind: there the buttons are
/// adopted but never measured, and the bar leaves its default room.
const can_measure = available and builtin.cpu.arch == .aarch64;

const Id = ?*anyopaque;
const Sel = ?*anyopaque;

const NSRect = extern struct {
    origin: extern struct { x: f64 = 0, y: f64 = 0 } = .{},
    size: extern struct { width: f64 = 0, height: f64 = 0 } = .{},
};

const runtime = struct {
    extern "c" fn objc_msgSend() void;
    extern "c" fn sel_registerName(name: [*:0]const u8) Sel;
    extern "c" fn objc_getClass(name: [*:0]const u8) Id;
};

/// `objc_msgSend` as the C function the message's signature says it is.
fn message(comptime Signature: type) *const Signature {
    return @ptrCast(&runtime.objc_msgSend);
}

fn selector(name: [*:0]const u8) Sel {
    return runtime.sel_registerName(name);
}

const titled: usize = 1 << 0; // NSWindowStyleMaskTitled
const closable: usize = 1 << 1; // NSWindowStyleMaskClosable
const miniaturizable: usize = 1 << 2; // NSWindowStyleMaskMiniaturizable
const resizable: usize = 1 << 3; // NSWindowStyleMaskResizable
const full_size_content_view: usize = 1 << 15; // NSWindowStyleMaskFullSizeContentView
/// What the window's style must hold for AppKit to draw its three buttons over
/// a content view that fills the frame.
const wanted_style = titled | closable | miniaturizable | resizable | full_size_content_view;
const full_screen: usize = 1 << 14; // NSWindowStyleMaskFullScreen
const title_hidden: isize = 1; // NSWindowTitleHidden
const toolbar_unified_compact: isize = 4; // NSWindowToolbarStyleUnifiedCompact
const separator_none: isize = 1; // NSTitlebarSeparatorStyleNone

/// The three `NSWindowButton`s, in the order they stand: close, miniaturise, zoom.
const button_kinds = [_]usize{ 0, 1, 2 };

/// Make `ns_window`'s title bar invisible but for its three buttons. Safe to
/// call again: it only sets what is not already set, which is what
/// `keepTitleBar` relies on.
pub fn adoptTitleBar(ns_window: *anyopaque) void {
    if (!available) return;
    const window: Id = ns_window;
    const mask = message(fn (Id, Sel) callconv(.c) usize)(window, selector("styleMask"));
    if (mask & wanted_style != wanted_style) {
        message(fn (Id, Sel, usize) callconv(.c) void)(window, selector("setStyleMask:"), mask | wanted_style);
    }
    message(fn (Id, Sel, bool) callconv(.c) void)(window, selector("setTitlebarAppearsTransparent:"), true);
    message(fn (Id, Sel, isize) callconv(.c) void)(window, selector("setTitleVisibility:"), title_hidden);
    if (message(fn (Id, Sel) callconv(.c) Id)(window, selector("toolbar")) == null) {
        const class = runtime.objc_getClass("NSToolbar");
        const allocated = message(fn (Id, Sel) callconv(.c) Id)(class, selector("alloc"));
        const toolbar = message(fn (Id, Sel) callconv(.c) Id)(allocated, selector("init"));
        if (toolbar != null) {
            // The window retains its toolbar; ours goes with this release.
            message(fn (Id, Sel, Id) callconv(.c) void)(window, selector("setToolbar:"), toolbar);
            message(fn (Id, Sel) callconv(.c) void)(toolbar, selector("release"));
        }
    }
    message(fn (Id, Sel, isize) callconv(.c) void)(window, selector("setToolbarStyle:"), toolbar_unified_compact);
    message(fn (Id, Sel, isize) callconv(.c) void)(window, selector("setTitlebarSeparatorStyle:"), separator_none);
}

/// Keep the title bar as `adoptTitleBar` left it, every frame; two messages
/// when nothing has changed.
///
/// SDL rebuilds the window's style mask from its own flags whenever one of
/// them changes (leaving full screen, a change of resizability), which takes
/// the title bar and its buttons away again.
///
/// **In full screen the toolbar goes.** AppKit keeps a window's toolbar up in
/// full screen as an OPAQUE strip, which covered the app's whole bar — the
/// mark, the name, the readouts — and left only the three buttons (seen on
/// the first live look, 2026-11-12). Without it full screen is what a Mac
/// user expects: the app's bar is all there, and the buttons come down with
/// the menu bar when the pointer reaches the top of the screen. It is put back
/// on the way out.
///
/// **And the frame is given back.** When the style is found reset (SDL, on the
/// way out of full screen) the window is put back at the frame `keeper` last
/// saw it stand still at, because the reset cost it the title bar's height.
pub fn keepTitleBar(ns_window: *anyopaque, keeper: *Keeper) void {
    if (!available) return;
    const window: Id = ns_window;
    const mask = message(fn (Id, Sel) callconv(.c) usize)(window, selector("styleMask"));
    const toolbar = message(fn (Id, Sel) callconv(.c) Id)(window, selector("toolbar"));
    if (mask & full_screen != 0) {
        if (toolbar != null) message(fn (Id, Sel, Id) callconv(.c) void)(window, selector("setToolbar:"), null);
        return;
    }
    if (mask & wanted_style != wanted_style or toolbar == null) {
        adoptTitleBar(ns_window);
        if (can_measure and mask & wanted_style != wanted_style) {
            if (keeper.remembered) |frame| {
                message(fn (Id, Sel, NSRect, bool) callconv(.c) void)(window, selector("setFrame:display:"), toNSRect(frame), true);
            }
        }
        keeper.steady = 0;
        return;
    }
    if (can_measure) keeper.note(fromNSRect(message(fn (Id, Sel) callconv(.c) NSRect)(window, selector("frame"))));
}

/// Whether the request to quit AppKit is handing over comes from the session
/// ending (log out, restart, shut down): the Apple event then says why. Cmd+Q
/// has no such event, and the Dock's Quit gives no reason.
pub fn sessionIsEnding() bool {
    if (!available) return false;
    const quit_reason: u32 = std.mem.readInt(u32, "why?", .big); // kAEQuitReason
    const manager = message(fn (Id, Sel) callconv(.c) Id)(runtime.objc_getClass("NSAppleEventManager"), selector("sharedAppleEventManager"));
    const event = message(fn (Id, Sel) callconv(.c) Id)(manager, selector("currentAppleEvent"));
    if (event == null) return false;
    return message(fn (Id, Sel, u32) callconv(.c) Id)(event, selector("attributeDescriptorForKeyword:"), quit_reason) != null;
}

/// A window's frame in screen points, AppKit's way round (the origin at the
/// bottom left).
pub const Frame = struct {
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,

    fn eql(self: Frame, other: Frame) bool {
        return self.x == other.x and self.y == other.y and self.width == other.width and self.height == other.height;
    }
};

fn fromNSRect(rect: NSRect) Frame {
    return .{ .x = rect.origin.x, .y = rect.origin.y, .width = rect.size.width, .height = rect.size.height };
}

fn toNSRect(frame: Frame) NSRect {
    return .{ .origin = .{ .x = frame.x, .y = frame.y }, .size = .{ .width = frame.width, .height = frame.height } };
}

/// **The frame the window last stood still at**, which is the one to give
/// back after SDL's style reset.
///
/// "Stood still" is the whole point: a window going into or out of full screen
/// passes through frames that are nobody's — the animation's — and the frame
/// right after the reset is the shrunken one. Only a frame that has been the
/// same for `steady_frames` calls in a row (half a second at 60 Hz) is one a
/// person left the window at.
pub const Keeper = struct {
    remembered: ?Frame = null,
    candidate: Frame = .{},
    steady: u32 = 0,

    /// How many calls in a row a frame must be seen unchanged to be kept.
    pub const steady_frames: u32 = 30;

    /// This call's frame, while the window is windowed with its style intact.
    pub fn note(self: *Keeper, frame: Frame) void {
        if (!frame.eql(self.candidate)) {
            self.candidate = frame;
            self.steady = 1;
            return;
        }
        if (self.steady < steady_frames) self.steady += 1;
        if (self.steady >= steady_frames) self.remembered = frame;
    }
};

/// Whether the window is in the Mac's own full screen (the green button).
pub fn isFullScreen(ns_window: *anyopaque) bool {
    if (!available) return false;
    const mask = message(fn (Id, Sel) callconv(.c) usize)(@as(Id, ns_window), selector("styleMask"));
    return mask & full_screen != 0;
}

/// Where the three buttons are, in points from the window's top-left corner,
/// and whether AppKit is showing them.
pub const Buttons = struct {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,
    hidden: bool,
    /// How tall AppKit's (invisible) title bar is: the part of the window its
    /// content layout leaves out.
    title_bar_height: f32 = 0,

    /// The vertical middle of the row.
    pub fn centreY(self: Buttons) f32 {
        return (self.top + self.bottom) / 2;
    }
};

/// The buttons' bounding box as AppKit laid them out, or null when it cannot
/// be asked (not a Mac, not arm64, a window without them) or they are not on
/// the window (full screen moves them to the strip that comes down with the
/// menu bar).
pub fn buttons(ns_window: *anyopaque) ?Buttons {
    if (!can_measure) return null;
    if (isFullScreen(ns_window)) return null;
    const window: Id = ns_window;
    const frame = message(fn (Id, Sel) callconv(.c) NSRect)(window, selector("frame"));
    const content = message(fn (Id, Sel) callconv(.c) NSRect)(window, selector("contentLayoutRect"));
    const title_bar_height: f32 = @floatCast(frame.size.height - content.size.height);
    var found: ?Buttons = null;
    for (button_kinds) |kind| {
        const button = message(fn (Id, Sel, usize) callconv(.c) Id)(window, selector("standardWindowButton:"), kind) orelse continue;
        const bounds = message(fn (Id, Sel) callconv(.c) NSRect)(button, selector("bounds"));
        // To the window's base coordinates: points, the origin at its BOTTOM left.
        const placed = message(fn (Id, Sel, NSRect, Id) callconv(.c) NSRect)(button, selector("convertRect:toView:"), bounds, null);
        const left: f32 = @floatCast(placed.origin.x);
        const right: f32 = @floatCast(placed.origin.x + placed.size.width);
        const top: f32 = @floatCast(frame.size.height - (placed.origin.y + placed.size.height));
        const bottom: f32 = @floatCast(frame.size.height - placed.origin.y);
        const hidden = message(fn (Id, Sel) callconv(.c) bool)(button, selector("isHidden"));
        if (found) |*box| {
            box.left = @min(box.left, left);
            box.top = @min(box.top, top);
            box.right = @max(box.right, right);
            box.bottom = @max(box.bottom, bottom);
            box.hidden = box.hidden and hidden;
        } else {
            found = .{ .left = left, .top = top, .right = right, .bottom = bottom, .hidden = hidden, .title_bar_height = title_bar_height };
        }
    }
    return found;
}

/// Show or hide the three buttons: hidden while the app's own bar is (photo
/// mode), or they would float over the picture.
pub fn setButtonsHidden(ns_window: *anyopaque, hidden: bool) void {
    if (!available) return;
    for (button_kinds) |kind| {
        const button = message(fn (Id, Sel, usize) callconv(.c) Id)(@as(Id, ns_window), selector("standardWindowButton:"), kind) orelse continue;
        if (message(fn (Id, Sel) callconv(.c) bool)(button, selector("isHidden")) == hidden) continue;
        message(fn (Id, Sel, bool) callconv(.c) void)(button, selector("setHidden:"), hidden);
    }
}

test {
    _ = @import("macos_window_tests.zig");
}
