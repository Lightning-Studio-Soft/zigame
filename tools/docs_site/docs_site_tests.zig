//! The docs site's test root (`build.zig` → `releaseTools`): the renderer and
//! the site, each in its own `_tests.zig`.
test {
    _ = @import("markdown_tests.zig");
    _ = @import("site_tests.zig");
}
