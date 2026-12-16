//! **Shared behaviours** — `packages/` of Lua behaviours and prefabs pulled by
//! git URL and pinned by content hash (docs/PROJECT_FORMAT.md → "Packages"). No store and no accounts: a package is
//! a folder of plain files that a git URL and a revision address, copied into
//! the project and committed with it, so a project still opens offline and on a
//! machine that never saw the URL.
//!
//! ```
//! packages/<name>/
//!   package.json        {"name", "version", "description"}
//!   scripts/*.lua       behaviours a Script component names
//!   prefabs/*.json      prefabs an instance entry names
//!   assets/             anything they read
//! ```
//!
//! A package's files are named by their ordinary project-relative path —
//! `packages/coins/scripts/coin.lua` in a `Script.path`,
//! `packages/crates/prefabs/crate.json` in an instance's `prefab` — so the
//! script loader, the prefab passes, hot reload, `check` and the bundle need no
//! second path scheme. Core tier: no C dependencies. The ops over it are
//! `ops/package_ops.zig`.
const std = @import("std");

/// `package.json`: name, version, description.
pub const package_json = @import("package_json.zig");
/// The content hash every load checks a package's files against.
pub const content_hash = @import("content_hash.zig");
/// `project.json` → `packages`: name, url, rev, hash per package.
pub const entries = @import("entries.zig");
/// One git revision of one repository, into a scratch folder.
pub const fetch = @import("fetch.zig");
/// Laying a package's files down under `packages/<name>/`, and removing them.
pub const install = @import("install.zig");
/// Every package against what `project.json` pins it to.
pub const verify = @import("verify.zig");
/// The packages this engine carries (the templates' behaviours).
pub const builtin = @import("builtin.zig");
/// Every behaviour a Script can name: the project's own, then each package's.
pub const behaviours = @import("behaviours.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("package_json_tests.zig");
    _ = @import("content_hash_tests.zig");
    _ = @import("entries_tests.zig");
    _ = @import("fetch_tests.zig");
    _ = @import("install_tests.zig");
    _ = @import("verify_tests.zig");
    _ = @import("builtin_tests.zig");
    _ = @import("behaviours_tests.zig");
}
