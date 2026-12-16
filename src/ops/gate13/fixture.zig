//! **The Phase 13 gate's game, as files** (docs/TESTING.md): what `src/ops/gate13_tests.zig`, `src/editor/gate13_tests.zig` and
//! the CI job (`project.sh`) all build the same platformer from — a walkway
//! scaled ×3 whose collider was not, and a guard standing on it.

/// `scripts/enemy.lua`: the guard that walks at the player.
pub const enemy_script = @embedFile("enemy.lua");
/// `tests/enemy.lua`: the Phase 8 play test that guards the bug.
pub const enemy_test = @embedFile("enemy_test.lua");
/// The walkway, as the person left it: scaled ×3, collider not.
pub const walkway_json = @embedFile("walkway.json");
/// The guard.
pub const enemy_json = @embedFile("enemy.json");
/// The partial `Collider` update that is the fix.
pub const fix_json = @embedFile("fix.json");
/// What CI runs to build the same game through the CLI.
pub const ci_script = @embedFile("project.sh");
