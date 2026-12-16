/// zigame-platform: Windowing and OS integration.
/// Depends on SDL3.
pub const window = @import("platform/window_sdl3.zig");
pub const Window = window.Window;

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
}
