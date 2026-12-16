//! zmath's build options for the web tools' direct `zig build-exe` lines (tools/web/check.mjs):
//! the value build.zig gives vendor/zmath, so a web build's maths is the native build's.
pub const enable_cross_platform_determinism: bool = true;
