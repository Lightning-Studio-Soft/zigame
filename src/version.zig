//! **The engine's version — the one place it is written**.
//!
//! `engine` is the version of the zigame ENGINE: not a game's (a game's is
//! `project.json` → `version`, moved by `zigame publish`). Everything
//! that names the engine's version reads it from here:
//!
//!   * `zigame --version` (`cli/commands.zig`) and the editor's F1 sheet;
//!   * the `engine` a new `project.json` is stamped with, a `.replay`
//!     header's `engine`, and the agent guide's stamp (`project/manifest.zig`
//!     re-exports it as `engine_version`);
//!   * the MCP server's `serverInfo.version`;
//!   * a packaged game's `zigame-launch.json` → `engine`;
//!   * the runtime pin's file name, `package/runtimes/<engine>.json` — a new
//!     version is a compile error until its pin exists;
//!   * the release tag, `v<engine>` (`.github/workflows/release.yml` reads this
//!     file and refuses a tag that disagrees);
//!   * `build.zig.zon`'s `.version`, which `build.zig` holds equal to this one
//!     at configure time (ZON cannot import a Zig file, so the package manifest
//!     keeps its own copy and the build refuses to run when the two differ).
//!
//! It
//! changes only in a release commit, so between releases a build reports the
//! last release it descends from.
//!
//! This file is imported by `build.zig` as well as by the engine, so it must
//! stay free of imports beyond `std`.
const std = @import("std");

/// The engine version, `MAJOR.MINOR.PATCH` with an optional pre-release
/// (`0.2.0-rc.1`), and never build metadata (`+…`): it names a pin file and a
/// git tag, so it must be a plain file-name-safe string.
pub const engine = "1.1.0-rc.2";

/// `engine`, parsed. A string that is not a semantic version is a compile
/// error here, before any reader sees it.
pub const semantic: std.SemanticVersion = parse: {
    const parsed = std.SemanticVersion.parse(engine) catch
        @compileError("src/version.zig: \"" ++ engine ++ "\" is not a semantic version (MAJOR.MINOR.PATCH)");
    if (parsed.build != null) @compileError("src/version.zig: the engine version carries no build metadata (+…): it names a file and a tag");
    break :parse parsed;
};

/// The git tag an engine release is cut on: `v1.0.0`. `release.yml` builds on
/// `v*` tags, and a game's own release tags live in the GAME's repository,
/// so the two never meet.
pub const tag = "v" ++ engine;

/// What `zigame --version` prints and the F1 sheet shows: `zigame 1.0.0`.
pub const caption = "zigame " ++ engine;

/// True before 1.0.0 (semver's "initial development"), where D29's pre-1.0 rule applies: a MINOR bump may break
/// a project, a script or a tool contract, and a PATCH never does.
pub const initial_development = semantic.major == 0;
