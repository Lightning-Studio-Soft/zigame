//! **Tripo, on the person's own account** (within D37; docs/ASSETS.md →
//! "Tripo"): the per-user key, the presets, the v3 client, the free checks of
//! the pictures, the job record under `art/tripo/<job>/` and the clean-up
//! script Blender runs on a download. The ops over them are
//! `ops/tripo_ops.zig` and `ops/tripo_clean.zig`; nothing here reaches the
//! network except through the `update.Fetcher` it is handed.
pub const key = @import("key.zig");
pub const presets = @import("presets.zig");
pub const client = @import("client.zig");
pub const check = @import("check.zig");
pub const job = @import("job.zig");
/// The free clean-up Blender runs on a download (`ops/tripo_clean.zig`):
/// FBX or GLB in, a GLB in metres with its feet at the origin out.
pub const clean_script = if (@import("builtin").cpu.arch.isWasm()) "" else @embedFile("clean.py");

test {
    _ = @import("http_send_tests.zig");
    _ = @import("key.zig");
    _ = @import("client.zig");
    _ = @import("check.zig");
    _ = @import("job.zig");
}
