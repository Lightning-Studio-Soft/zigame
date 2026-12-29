//! `shader_build` for the web tools' direct `zig build-exe` lines (tools/web/check.mjs), as build.zig gives it to a build
//! without `-Dshader-files`: no shader is read from a folder (`gpu/shader_files.zig`).
pub const names: []const []const u8 = &.{};
