//! **The web game** (docs/WEB.md -> "The web game"): the core-tier
//! half of the `wasm32-wasi` host. `src/web/host.zig` is the module root the
//! page loads — the ABI exports and nothing else — and everything it does is
//! here, where the native `zig build test` covers it too.
const std = @import("std");

/// The ABI's version, the page's handshake (`zigame_web_version`). Bumped when
/// an export changes meaning; adding one does not bump it.
pub const abi_version: u32 = 1;

pub const game_host = @import("game_host.zig");
/// One project playing, driven a frame at a time by the page.
pub const Host = game_host.Host;
/// The browser's `KeyboardEvent.code`s in the engine's key names.
pub const keys = @import("keys.zig");
/// A browser gamepad (Standard Gamepad mapping) in the engine's names.
pub const pads = @import("pads.zig");
/// What the page is to say aloud, for a player who has the menus read to them.
pub const spoken = @import("spoken.zig");
/// This frame's HUD labels and screen widgets, as the JSON a page paints.
pub const ui_frame = @import("ui_frame.zig");
/// The page's touch controls (`web.touch` and the input map), as the JSON a page draws.
pub const touch = @import("touch.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("game_host.zig");
    _ = @import("keys.zig");
    _ = @import("pads.zig");
    _ = @import("spoken.zig");
    _ = @import("ui_frame.zig");
    _ = @import("touch.zig");
    // Natively these pass trivially; `zig build web-test` runs them as wasm.
    _ = @import("lua_wasi_tests.zig");
}
