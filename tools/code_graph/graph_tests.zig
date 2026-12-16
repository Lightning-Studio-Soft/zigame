//! The tests of `tools/graph` (`tools/zig build test:tools`): a fixture tree
//! for each query, and checks against this checkout that stay true.
test {
    _ = @import("fixture_tests.zig");
    _ = @import("plan_tests.zig");
    _ = @import("show_tests.zig");
    _ = @import("call_tests.zig");
    _ = @import("c_extract.zig");
    _ = @import("example_tests.zig");
    _ = @import("hook.zig");
    _ = @import("shared.zig");
    _ = @import("real_tree_tests.zig");
}
