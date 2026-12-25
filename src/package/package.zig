//! Packaging: `zigame build` turns a project into a folder someone can
//! double-click, and the same executable, finding a `zigame-launch.json` next
//! to itself, plays that folder instead of opening the editor.
//!
//! * `bundle.zig` — the build: validate, copy, write the launch file.
//! * `launch.zig` — the launch file: format, parsing, finding it next to the exe.
//! * `name.zig`   — a display name made safe for a folder and an executable.
//! * `console_log.zig` — the binary's log function; a packaged game is quiet.
//! * `single_file.zig` — `--single-file`: the bundle appended to the launcher
//!   with a 32-byte trailer, and the first-run extraction that reverses it.
//! * `archive.zig` — the ustar container the payload is written in.
//! * `update.zig` — the updater: the signed `latest.json`, the staged download
//!   and the swap on the next start.
//! * `manifest_sign.zig` — Ed25519 over the canonical manifest.
//! * `prune.zig` — a single-file game's old unpacked versions go; the one in
//!   use and the newest stay.
//! * `signing.zig` — signtool / codesign + notarytool with the person's own
//!   setup (never the project's), the SmartScreen/Gatekeeper text.
//! * `signing_check.zig` — the Test: a scratch program signed and verified.
//! * `pe_subsystem.zig` — a packaged Windows launcher is a GUI program: the
//!   copy's PE subsystem goes from console (3) to GUI (2), so a double-clicked
//!   game opens no console window beside it.
//! * `pe_signature.zig` — the engine's own Windows signature taken off the
//!   copy a game's launcher is made from, before anything voids it.
//! * `strip.zig` — the launcher's debug sections removed from the copy (an
//!   ELF's DWARF; `publish.keep_debug_symbols` keeps them).
//! * `launcher.zig` — a packaged game's start: the single file unpacked or the
//!   launch file found, and a failure told to the player (stdout, and a
//!   message box unless headless — a GUI launcher has no console).
//!
//! The platform packagers, each turning a finished folder bundle into what one
//! platform expects (`docs/PACKAGING.md` → "Platform artefacts"):
//!
//! * `mac_app.zig` — `<Name>.app` + an emitted `make_dmg.sh`.
//! * `targz.zig`   — the ustar writer plus gzip: a `.tar.gz`.
//! * `linux.zig`   — the Linux tarball plus the AppImage recipe.
//! * `inno.zig`    — an Inno Setup 6 `.iss` plus `build-installer.cmd`.
//! * `deb.zig`     — a Debian package, `ar` + two gzipped tars, pure Zig.
//! * `tree.zig`    — the copy/measure helpers all three share.
//!
//! None of them runs a platform tool: `hdiutil`, `appimagetool` and `ISCC` exist
//! on one platform each, so each writes the artefact it can make plus the script
//! that finishes the job where it belongs. Two more:
//!
//! * `runtimes.zig`       — the other platforms' `zigame` launchers, pinned by
//!   size and SHA-256 and fetched on demand into the per-user cache.
//! * `platform_tools.zig` — finds and runs `ISCC`, `hdiutil` and `appimagetool`
//!   when they are there, and builds each artefact from a bundle for its own
//!   platform.
//!
//! The reference is docs/PACKAGING.md. This layer has no C dependencies, so its
//! tests run in the fast `zig build test` (reached from `core.zig` through
//! `cli/args.zig`).
pub const bundle = @import("bundle.zig");
pub const launch = @import("launch.zig");
pub const name = @import("name.zig");
pub const console_log = @import("console_log.zig");
pub const single_file = @import("single_file.zig");
pub const archive = @import("archive.zig");
pub const update = @import("update.zig");
pub const manifest_sign = @import("manifest_sign.zig");
pub const prune = @import("prune.zig");
pub const signing = @import("signing.zig");
/// The Test button: a scratch program signed with the person's setup and verified.
pub const signing_check = @import("signing_check.zig");
/// A packaged Windows launcher is a GUI program: the PE subsystem patch.
pub const pe_signature = @import("pe_signature.zig");
pub const pe_subsystem = @import("pe_subsystem.zig");
/// A packaged game ships without the launcher's debug information (ELF only).
pub const strip = @import("strip.zig");
/// A packaged game's start, and the message box its failures show.
pub const launcher = @import("launcher.zig");
pub const deb = @import("deb.zig");
pub const tree = @import("tree.zig");
pub const mac_app = @import("mac_app.zig");
pub const targz = @import("targz.zig");
pub const linux = @import("linux.zig");
pub const inno = @import("inno.zig");
pub const runtimes = @import("runtimes.zig");
pub const editor_downloads = @import("editor_downloads.zig");
pub const engine_release = @import("engine_release.zig");
/// zigame updating itself: the installs, staging, the signed list's checks (docs/PACKAGING.md → "zigame updates itself").
pub const update_engine = @import("update_engine.zig");
/// The engines a project's `engine` names, kept side by side.
pub const engine_store = @import("engine_store.zig");
/// The swap, going back, and the trial after an update.
pub const update_engine_swap = @import("update_engine_swap.zig");
/// The release side: the key and the signed `zigame-update.json`.
pub const update_engine_publish = @import("update_engine_publish.zig");
/// The release side of the list of every release, `zigame-engines.json`.
pub const engine_list_publish = @import("engine_list_publish.zig");
/// An MSI install's update: the helper that runs Windows Installer.
pub const update_engine_msi = @import("update_engine_msi.zig");
/// The edges of an editor session, and `zigame update apply|rollback`.
pub const update_engine_run = @import("update_engine_run.zig");
/// The updater window's door: what the swap and the handover ask of it.
pub const update_engine_window = @import("update_engine_window.zig");
/// The updater window stays until the editor it started shows a frame.
pub const update_engine_handover = @import("update_engine_handover.zig");
pub const platform_tools = @import("platform_tools.zig");
pub const workflow = @import("workflow.zig");
/// `game.tar`: the web build's copy of the game, in the single-file payload's layout.
pub const web_archive = @import("web_archive.zig");
/// The engine's pictures a browser game takes along for its effects.
pub const web_pictures = @import("web_pictures.zig");
/// `zigame build --web`: the page, the web game module and game.tar, zipped for itch.io.
pub const web = @import("web.zig");

pub const Options = bundle.Options;
pub const Result = bundle.Result;
pub const Report = bundle.Report;
pub const build = bundle.build;

test {
    _ = @import("package_tests.zig");
    _ = @import("cook_assets_tests.zig");
    _ = @import("notices.zig");
    _ = @import("platform_tests.zig");
    _ = @import("icon_formats_tests.zig");
    _ = @import("windows_resources_tests.zig");
    _ = @import("update_tests.zig");
    _ = @import("http_fetcher_tests.zig");
    _ = @import("runtimes_tests.zig");
    _ = @import("editor_downloads_tests.zig");
    _ = @import("engine_release_tests.zig");
    _ = @import("update_engine_tests.zig");
    _ = @import("update_engine_safety_tests.zig");
    _ = @import("update_engine_swap_tests.zig");
    _ = @import("update_engine_publish_tests.zig");
    _ = @import("engine_list_publish.zig");
    _ = @import("update_engine_msi_tests.zig");
    _ = @import("update_engine_run_tests.zig");
    _ = @import("update_engine_handover.zig");
    _ = @import("update_engine_window_tests.zig");
    _ = @import("engine_store.zig");
    _ = @import("platform_tools_tests.zig");
    _ = @import("workflow_tests.zig");
    _ = @import("single_file_tests.zig");
    _ = @import("prune_tests.zig");
    _ = @import("signing_tests.zig");
    _ = @import("signing_ops_tests.zig");
    _ = @import("signing_check.zig");
    _ = @import("pe_signature_tests.zig");
    _ = @import("pe_subsystem_tests.zig");
    _ = @import("strip_tests.zig");
    _ = @import("launcher_tests.zig");
    _ = @import("console_log_tests.zig");
    _ = @import("deb_tests.zig");
    _ = @import("web_archive_tests.zig");
    _ = @import("web_pictures_tests.zig");
    _ = @import("web_tests.zig");
    _ = @import("web_wasm_tests.zig");
    // Native code in a bundle (D30 (9)).
    _ = @import("native_package_tests.zig");
}
