//! **The page files a web build ships** (docs/WEB.md -> "The page"), embedded in the zigame
//! binary so `zigame build --web` needs nothing beside it but the game module. `build.zig` hands
//! this file to the engine as the module `web_page` (it lives here, beside the files it embeds:
//! a module can only embed what is under its own folder).
//!
//! The order is the order they are written; `index.html` first.

/// One file of the page: its name in the web folder and its bytes.
pub const File = struct {
    name: []const u8,
    bytes: []const u8,
};

/// Every file of the page (the module `zigame.wasm`, the game's `game.tar` and the faces under
/// `fonts/` come from the build, not from here).
pub const files = if (@import("builtin").cpu.arch.isWasm()) [_]File{} else [_]File{
    .{ .name = "index.html", .bytes = @embedFile("index.html") },
    .{ .name = "zigame.js", .bytes = @embedFile("zigame.js") },
    .{ .name = "zigame-ui.js", .bytes = @embedFile("zigame-ui.js") },
    // Typing into the game's text fields (docs/WEB.md -> "Typing").
    .{ .name = "zigame-typing.js", .bytes = @embedFile("zigame-typing.js") },
    // The touch controls: a stick and the game's buttons on a phone (docs/WEB.md -> "Touch controls").
    .{ .name = "zigame-touch.js", .bytes = @embedFile("zigame-touch.js") },
    // The AudioWorklet processor zigame.js loads by this name, from beside itself.
    .{ .name = "zigame-audio.js", .bytes = @embedFile("zigame-audio.js") },
    // Joining a match over the page's WebSocket (`?join=ws://<host>:<port>`).
    .{ .name = "zigame-net.js", .bytes = @embedFile("zigame-net.js") },
    .{ .name = "zigame-webgpu.js", .bytes = @embedFile("zigame-webgpu.js") },
    .{ .name = "wgpu-layout.js", .bytes = @embedFile("wgpu-layout.js") },
};

/// The faces `zigame-ui.js` paints the screens and the HUD with (its `builtinFaces`), by the
/// path it loads each from. The bytes are the design system's (dvui_ds embeds them); the
/// zigame binary hands them over at start (`package/web.zig` `setDefaultFonts`).
pub const font_files = [_][]const u8{ "fonts/Geist-Regular.ttf", "fonts/Geist-Bold.ttf", "fonts/GeistMono-Regular.ttf" };
