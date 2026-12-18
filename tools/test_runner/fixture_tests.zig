//! A small test binary built with `runner.zig` as its runner, for the
//! runner's own tests (`runner_tests.zig`) to run in shards. No build step runs
//! it by itself: one of its tests fails on purpose.
//!
//! Its tests are in three files, this one and the two it names below, as a
//! shard deals whole files: three shards each get one.

comptime {
    _ = @import("fixture_outcomes_tests.zig");
    _ = @import("fixture_world_tests.zig");
}

test "fixture one" {}
test "fixture two" {}
test "fixture three" {}
test "fixture four" {}
