//! **The core tier's tests that must also hold on the browser's target**
//! (docs/WEB.md), compiled for `wasm32-wasi` and run under Node's WASI by
//! `zig build web-test`. A test belongs here when the web build could break it
//! and a native run could not see it: Lua's `longjmp` through the wasm
//! exception-handling proposal, a digest that hashes a `usize`, a table the
//! page and the engine must agree on, Jolt's structs at 32-bit pointers, the web
//! build's module check at a 32-bit `usize`. The native `zig build test` runs every
//! one of these too.
test {
    _ = @import("web/lua_wasi_tests.zig");
    // zigame's Lua patch: the browser's Lua counts as stock Lua 5.4.8 does.
    _ = @import("scripting/lua_patch_tests.zig");
    // Filtered to the Jolt tests by build.zig when the build has Jolt.
    _ = @import("physics/physics_tests.zig");
    _ = @import("harness/digest_tests.zig");
    _ = @import("save/paths.zig");
    _ = @import("web/keys.zig");
    _ = @import("web/pads.zig");
    // The publish op reaches `package/web.zig` inside the web build: its module check must
    // compile where `usize` is 32 bits.
    _ = @import("package/web_wasm_tests.zig");
    // A chunk length read from a PNG or a GLB, near 4 GiB: at a 32-bit `usize` the old
    // `pos + len` checks wrapped and passed (docs/TESTING.md -> "Fuzzing").
    _ = @import("util/span_tests.zig");
    _ = @import("image/png_wasm32_tests.zig");
    _ = @import("image/jpeg_wasm32_tests.zig");
    _ = @import("assets/gltf_wasm32_tests.zig");
    // Native code's link-time route (D30 (9)): a module compiled INTO the
    // binary registers, ticks, faults and swaps as a loaded library does —
    // the route the browser build takes, with no library and no guard.
    _ = @import("native/native.zig");
    // The fighting kit (Phase 24): its golden-digest test pins a seeded match to
    // one number, and this run proves the browser lands on the same one.
    _ = @import("fighting/fighting.zig");
    // Procedural worlds (Phase 27): Seedworld's planet — chunks, scatter,
    // ruins — pinned to one number natively and held to it here.
    _ = @import("procgen/golden_tests.zig");
    // The job system's single-threaded path (docs/SCALE.md): the browser
    // build has no threads, and the crowd's rows must come out the same.
    _ = @import("util/jobs_tests.zig");
    // The crowd (Phase 25): a Swarmfall-shaped run — the marched field, the
    // steering, the waves, the attacks — pinned to one number natively and
    // held to it here.
    _ = @import("crowd/golden_tests.zig");
    // Navigation: the ground of a level, agents about their business on it and
    // the answers about it, pinned to one number natively and held to it here.
    _ = @import("nav/golden_tests.zig");
    // Cloth: two skirts through a turn, with the small steps it takes there, pinned to one
    // number natively and held to it here.
    _ = @import("cloth/layer_tests.zig");
    // Sounds and music made for the game: every preset and a track of every
    // mood pinned to one number natively and held to it here, so a recipe
    // makes the same file on every machine and in the browser.
    _ = @import("sound_design/golden_tests.zig");
    // What the editor writes into projects stays out of a player's download.
    _ = @import("web/download_tests.zig");
    // Memory that can be taken back, and the physics worlds that stand in it: a
    // rollback match in a page goes back as one on a desktop does.
    _ = @import("util/state_block.zig");
    _ = @import("physics/rewind_tests.zig");
}
