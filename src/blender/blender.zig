//! **Blender, driven by the engine** (docs/ASSETS.md → "The art pipeline"). Core tier: nothing here needs
//! a GPU, and everything that runs Blender does so through a seam a test
//! replaces with a fake (`src/ops/gate23/fixture.zig`).
//!
//! - `discover` — where Blender is on this machine, and which version.
//! - `install` — the pinned LTS from blender.org into the per-user tools
//!   folder, its SHA-256 checked against the pin, never onto PATH.
//! - `addon` — zigame's add-on written into Blender's user scripts and enabled.
//! - `scripts` — every Python the engine ships, embedded.
//! - `stage_box` — how big what a stage makes will about be.
//! - `bridge` — running a job: headless (`--background`) or in the connected
//!   window (the add-on's loopback socket).
//! - `seats` — how many Blenders run at once, in every zigame of this user's.
//! - `report` — the JSON a job answers, found and read.
//! - `art` — `art/*.blend` and their `assets/` twins.
//!
//! The ops over these are `src/ops/blender_ops.zig` and `src/ops/art_ops.zig`.
pub const discover = @import("discover.zig");
pub const install = @import("install.zig");
pub const addon = @import("addon.zig");
pub const scripts = @import("scripts.zig");
pub const stage_box = @import("stage_box.zig");
pub const bridge = @import("bridge.zig");
pub const seats = @import("seats.zig");
pub const report = @import("report.zig");
pub const art = @import("art.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
