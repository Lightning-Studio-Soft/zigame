//! **The fighting kit** (roadmap Phase 24, docs/FIGHTING.md): motion inputs
//! and the input buffer, frame data as a file, and the two-fighter match —
//! pure, integer and deterministic, in the core tier — and `system`,
//! which runs a `FightStage`'s match inside a World.
pub const motion = @import("motion.zig");
pub const frame_data = @import("frame_data.zig");
pub const moves_format = @import("moves_format.zig");
pub const match = @import("match.zig");
pub const training = @import("training.zig");
pub const system = @import("system.zig");
pub const camera = @import("camera.zig");
pub const animation = @import("animation.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("motion.zig");
    _ = @import("frame_data.zig");
    _ = @import("moves_format.zig");
    _ = @import("match.zig");
    _ = @import("training.zig");
    _ = @import("system.zig");
    _ = @import("camera.zig");
    _ = @import("animation.zig");
    _ = @import("upgrades_tests.zig");
    // Both open a copy of the Afterimage example in a temporary folder, which
    // `zig build web-test`'s WASI runner cannot make ("unable to make tmp dir
    // for testing"): they run natively. What the browser must reproduce — the
    // golden digest, the poses — is in the tests above.
    if (!@import("builtin").target.cpu.arch.isWasm()) {
        // The Phase 24 gate: Afterimage over two rollback peers, and its frame data.
        _ = @import("gate24_tests.zig");
        // Its fighters are the art pipeline's, posed by the fight.
        _ = @import("afterimage_tests.zig");
    }
}
