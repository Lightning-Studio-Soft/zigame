//! The `zigame` subcommands for packaging and publishing: `zigame build` (every artefact, the web
//! build, the runtimes it needs), `runtimes`, `publish-workflow`, `publish` with its upload and
//! itch.io connection. Split out of `commands.zig`, whose `execute` dispatches here; each command
//! opens a `Session`, calls an op or two, prints the result and exits.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const package = @import("../package/package.zig");
const native_compiler = @import("../native/compiler.zig");
const history_keys_check = @import("../project/history_keys_check.zig");
const manifest_mod = @import("../project/manifest.zig");
const zigame_startup = @import("../runtime/startup.zig");
const shell_word = @import("../util/shell_word.zig");

const Session = ops_mod.Session;
const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;
const openSession = command_session.openSession;
const explainManifest = command_session.explainManifest;
const describeOpsError = command_session.describeOpsError;
const printDiagnostic = command_session.printDiagnostic;
const shortSha = command_session.shortSha;

/// `zigame build <dir>`: package the project into a folder someone can
/// double-click (`package/bundle.zig`, docs/PACKAGING.md). The work is one
/// call; everything here is the report. `--new-update-key` is a different
/// action entirely (`runNewUpdateKey`) and takes over before anything is built.
pub fn runBuild(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const dir = invocation.dir.?;
    if (invocation.new_update_key) return runNewUpdateKey(init, dir, out);
    if (invocation.web) return runBuildWeb(init, invocation, out);
    // The project's own Zig builds only for a folder this user trusts, asked
    // before any runtime is fetched.
    const native = (try nativeCode(init, dir, out)) orelse return exit_failure;

    // `--target` for a platform this machine is not ships that platform's
    // pinned runtime, fetched on demand and verified; this machine's own
    // target ships the running executable, as it always did.
    var runtime: ?package.runtimes.Resolved = null;
    defer if (runtime) |*resolved| resolved.deinit();
    if (invocation.target) |target| {
        if (target != package.runtimes.Target.host()) {
            runtime = (try resolveRuntime(init, target, out)) orelse return exit_failure;
        }
    }

    var report = package.bundle.Report{};
    defer report.deinit(init.gpa);
    var result = package.bundle.build(.{
        .allocator = init.gpa,
        .io = init.io,
        .project_dir = dir,
        .out_dir = invocation.out,
        .name = invocation.name,
        .single_file = invocation.single_file,
        .update_url = invocation.update_url,
        .target = invocation.target,
        .executable = if (runtime) |resolved| resolved.path else null,
        // The person's own signing setup, if any: signed after the
        // payload is appended, before anything is published.
        .signing = .{ .source = .user },
        .native = native,
    }, &report) catch |err| return describeBuildError(init, err, dir, &report, out);
    defer result.deinit();

    // Warnings do not stop a build, but the developer should see them.
    for (report.diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) continue;
        try printDiagnostic(out, diagnostic);
    }

    var executable_size: [32]u8 = undefined;
    var game_size: [32]u8 = undefined;
    var total_size: [32]u8 = undefined;
    try out.print("packaged {s} into {s}\n", .{ result.name, result.root });
    try out.print("  {s}  {s}\n", .{ result.executable_name, package.bundle.humanSize(&executable_size, result.executable_bytes) });
    try printDebugInfo(out, result.debug_info);
    try out.print("  {s}/  {d} files, {s}\n", .{ package.bundle.game_dir, result.game_files, package.bundle.humanSize(&game_size, result.game_bytes) });
    if (result.cooked_bytes > 0) {
        var cooked_size: [32]u8 = undefined;
        try out.print("    {s} of that is models' detail levels and textures compressed for the graphics card\n", .{package.bundle.humanSize(&cooked_size, result.cooked_bytes)});
    }
    try out.print("  {s}  {d}x{d}{s}\n", .{
        package.launch.file_name,
        result.width,
        result.height,
        if (result.fullscreen) " fullscreen" else "",
    });
    try out.print("  {d} files, {s} in total\n", .{ result.total_files, package.bundle.humanSize(&total_size, result.total_bytes) });
    // The launcher is this very executable unless --target shipped a pinned
    // (ReleaseFast) runtime: a Debug zigame packages a Debug game.
    if (runtime == null) {
        if (zigame_startup.modeNote(@import("builtin").mode)) |note| try out.print("note: {s}\n", .{note});
    }

    if (result.single_file) |single| {
        var single_size: [32]u8 = undefined;
        var payload_size: [32]u8 = undefined;
        try out.print("single file: {s}  {s}\n", .{ single.path, package.bundle.humanSize(&single_size, single.total_bytes) });
        try out.print("  payload: {d} files, {s}, id {s}\n", .{
            single.files,
            package.bundle.humanSize(&payload_size, single.payload_bytes),
            single.id,
        });
        try out.print("next: hand over that ONE file; it unpacks itself into {s} the first time it runs\n", .{
            if (@import("builtin").os.tag == .windows) "%LOCALAPPDATA%\\zigame\\games" else "$XDG_DATA_HOME/zigame/games",
        });
    } else {
        try out.print("next: run {s} from that folder, or zip the folder to hand it to someone\n", .{result.executable_name});
    }
    try printSigning(out, result.root, &result.signing);
    if (result.update) |published| try printUpdatePublished(out, &published);
    try writePlatformArtefacts(init, invocation, &result, native, out);
    return exit_ok;
}

/// `zigame build <dir> --web` (docs/PACKAGING.md -> "Web"): the page, the
/// web game module and game.tar in `<out>/<Name>-web/`, and the zip itch.io's
/// HTML5 upload takes. On its own: the browser build shares nothing with a
/// folder bundle but the project.
fn runBuildWeb(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const dir = invocation.dir.?;
    if (invocation.single_file or invocation.mac_app or invocation.targz or invocation.installer or invocation.deb or invocation.update_url != null or invocation.target != null) {
        try out.writeAll("zigame: --web builds the browser page on its own; build the other targets with a second `zigame build`\n");
        return exit_usage;
    }
    var exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe_path: ?[]const u8 = if (std.process.executablePath(init.io, &exe_buffer)) |length| exe_buffer[0..length] else |_| null;
    const env_module = init.environ_map.get(package.web.module_env);
    const found = package.web.findModule(init.gpa, init.io, .{ .explicit = invocation.wasm, .env = env_module, .exe_path = exe_path }) catch |err| switch (err) {
        error.ModuleNotFound => {
            try out.print("zigame: there is no web game module at {s}\n", .{invocation.wasm orelse env_module orelse ""});
            return exit_failure;
        },
        else => |other| return other,
    };
    // Nothing named and none beside zigame (a downloaded editor): the browser
    // module this engine pins, downloaded once and checked like a runtime.
    const module = found orelse (try resolvePinnedWeb(init, .module, "", out)) orelse return exit_failure;
    defer init.gpa.free(module);
    const native = (try nativeCode(init, dir, out)) orelse return exit_failure;
    // D30 (9): a trusted project's own Zig is linked with the engine archive
    // beside the module (`zig build web` makes both), else with the one this
    // engine pins, downloaded once and checked like the module.
    const archive: ?[]u8 = if (native == .build and native_compiler.hasSource(init.io, dir)) blk: {
        if (try package.web.findArchive(init.gpa, init.io, module)) |beside| break :blk beside;
        const beside = try package.web.archivePath(init.gpa, module);
        defer init.gpa.free(beside);
        break :blk (try resolvePinnedWeb(init, .archive, beside, out)) orelse return exit_failure;
    } else null;
    defer if (archive) |path| init.gpa.free(path);

    var report = package.bundle.Report{};
    defer report.deinit(init.gpa);
    var result = package.web.build(.{
        .allocator = init.gpa,
        .io = init.io,
        .project_dir = dir,
        .out_dir = invocation.out,
        .name = invocation.name,
        .module_path = module,
        .native = native,
        .archive_path = archive,
    }, &report) catch |err| switch (err) {
        error.NotAWebModule => {
            try out.print("zigame: {s} is not the web game module (why is above); build it with `zig build web`\n", .{module});
            return exit_failure;
        },
        error.ModuleNotFound => {
            try out.print("zigame: there is no web game module at {s}\n", .{module});
            return exit_failure;
        },
        error.OutputNotEmpty => {
            try out.writeAll("zigame: the web folder already holds something that is not a zigame web build; it was left alone (pick another --out)\n");
            return exit_failure;
        },
        else => return describeBuildError(init, err, dir, &report, out),
    };
    defer result.deinit();
    for (report.diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) continue;
        try printDiagnostic(out, diagnostic);
    }

    var page_size: [32]u8 = undefined;
    var module_size: [32]u8 = undefined;
    var archive_size: [32]u8 = undefined;
    try out.print("built {s} for the browser into {s}\n", .{ result.name, result.root });
    try out.print("  the page: index.html, {d} scripts, {d} faces  {s}\n", .{ package.web.page_files.len - 1, result.fonts, package.bundle.humanSize(&page_size, result.page_bytes) });
    if (result.native_linked) {
        // D30 (9): src/root.zig linked with the engine archive.
        try out.print("  {s}  {s}  (src/root.zig linked with the engine archive {s}{s})\n", .{
            package.web.module_file,
            package.bundle.humanSize(&module_size, result.module_bytes),
            archive orelse "",
            if (result.native_compiled) "" else "; unchanged since the last link, so not compiled again",
        });
    } else {
        try out.print("  {s}  {s}  (from {s})\n", .{ package.web.module_file, package.bundle.humanSize(&module_size, result.module_bytes), module });
    }
    try out.print("  {s}  {d} files, {s}\n", .{ package.web_archive.file_name, result.archive.files, package.bundle.humanSize(&archive_size, result.archive.archive_bytes) });
    if (result.pictures.count() > 0) {
        // What a browser's engine leaves to the game (docs/EFFECTS.md -> "In a browser").
        try out.writeAll("    of it the pictures its effects need: ");
        try package.web_pictures.describe(result.pictures, out);
        try out.writeByte('\n');
    }
    if (result.zip_path) |zip| {
        var zip_size: [32]u8 = undefined;
        try out.print("zip: {s}  {s}  (index.html at its root: itch.io's HTML5 upload)\n", .{ zip, package.bundle.humanSize(&zip_size, result.zip_bytes) });
    }
    try out.writeAll("next: serve that folder over http (a page opened from a file cannot fetch its game), or upload the zip to itch.io as an HTML5 game\n");
    return exit_ok;
}

/// Whether a build compiles the project's own Zig (D30 (9), docs/PACKAGING.md ->
/// "Native code"; the desktop library or the browser link): only for a folder
/// this user trusts, settled as every command that could run a project's code
/// settles it (`--trust`, the terminal's question, or untrusted with one line
/// saying how). A project with no `src/root.zig` has nothing to settle. Null
/// after printing why the folder cannot open.
fn nativeCode(init: std.process.Init, dir: []const u8, out: *Writer) !?package.bundle.NativeCode {
    if (!native_compiler.hasSource(init.io, dir)) return .build;
    const session = (try command_session.openSessionWith(init, dir, out, .{})) orelse return null;
    defer session.deinit();
    return if (session.trusted) .build else .untrusted;
}

/// The pinned runtime for `target` (`runtimes.ensurePinned`), saying where it
/// came from; null after printing why there is none.
fn resolveRuntime(init: std.process.Init, target: package.runtimes.Target, out: *Writer) !?package.runtimes.Resolved {
    try announceDownload(init, target, out);
    const resolved = package.runtimes.ensurePinned(init.gpa, init.io, target) catch |err| {
        try out.print("zigame: the {s} runtime: {s}\n", .{ target.key(), package.runtimes.describe(err) });
        return null;
    };
    try out.print("runtime {s}: {s} ({s}, sha256 verified)\n", .{ target.key(), resolved.path, @tagName(resolved.source) });
    return resolved;
}

/// The browser module, or the engine archive, this engine pins
/// (`runtimes.ensurePinnedWebFile`), owned; null after printing why there is
/// none. `beside` is where the archive was looked for first (unused for the module).
fn resolvePinnedWeb(init: std.process.Init, file: package.runtimes.WebFile, beside: []const u8, out: *Writer) !?[]u8 {
    const runtimes = package.runtimes;
    var manifest = runtimes.pinned(init.gpa) catch |err| {
        try out.print("zigame: {s}\n", .{runtimes.describe(err)});
        return null;
    };
    defer manifest.deinit();
    const label = switch (file) {
        .module => "web module",
        .archive => "engine archive",
    };
    const entry = manifest.webFile(file) orelse {
        switch (file) {
            .module => try out.print("zigame: no web game module (zigame.wasm) was found beside this zigame and this engine pins none: build it with `zig build web` (zig-out/web/zigame.wasm), or name it with --wasm <path> or {s}\n", .{package.web.module_env}),
            .archive => {
                const message = try package.web.unpinnedArchive(init.gpa, beside);
                defer init.gpa.free(message);
                try out.print("zigame: {s}\n", .{message});
            },
        }
        return null;
    };
    const cache = runtimes.cacheDir(init.gpa);
    defer if (cache) |path| init.gpa.free(path);
    if (cache) |path| if (runtimes.webFileStatus(init.io, init.gpa, &manifest, path, file) == .missing) {
        var size: [32]u8 = undefined;
        try out.print("{s}: downloading {s} from {s}\n", .{ label, package.bundle.humanSize(&size, entry.size), entry.url });
        try out.flush();
    };
    const resolved = runtimes.ensurePinnedWebFile(init.gpa, init.io, file) catch |err| {
        try out.print("zigame: the {s}: {s}\n", .{ file.noun(), runtimes.describe(err) });
        return null;
    };
    try out.print("{s}: {s} ({s}, sha256 verified)\n", .{ label, resolved.path, @tagName(resolved.source) });
    return resolved.path;
}

/// "downloading 48.2 MB from ..." before a runtime that is not cached yet is
/// fetched, so a long download never looks like a hang. Silent otherwise.
fn announceDownload(init: std.process.Init, target: package.runtimes.Target, out: *Writer) !void {
    var manifest = package.runtimes.pinned(init.gpa) catch return;
    defer manifest.deinit();
    const entry = manifest.entry(target) orelse return;
    const cache = package.runtimes.cacheDir(init.gpa);
    defer if (cache) |path| init.gpa.free(path);
    if (runtimeStatus(init, &manifest, target, cache) != .missing) return;
    var size: [32]u8 = undefined;
    try out.print("runtime {s}: downloading {s} from {s}\n", .{ target.key(), package.bundle.humanSize(&size, entry.size), entry.url });
    try out.flush();
}

/// The status of one target for `zigame runtimes ls`, with or without a cache.
fn runtimeStatus(init: std.process.Init, manifest: *const package.runtimes.Manifest, target: package.runtimes.Target, cache: ?[]const u8) package.runtimes.Status {
    const host = package.runtimes.Target.host();
    if (cache) |path| return package.runtimes.status(init.io, init.gpa, manifest, target, path, host);
    if (host == target) return .host;
    return if (manifest.entry(target) == null) .not_pinned else .missing;
}

/// `zigame runtimes [ls|fetch <target|all>]` (docs/PACKAGING.md ->
/// "Cross-packaging"): what this engine pins, what this user has cached, and a
/// verified download on demand.
pub fn runRuntimes(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const runtimes = package.runtimes;
    // The editor's own downloads need no pin: the executable is this one.
    if (invocation.runtimes_action.? == .bundle) return runRuntimesBundle(init, invocation, out);
    var manifest = runtimes.pinned(init.gpa) catch |err| {
        try out.print("zigame: {s}\n", .{runtimes.describe(err)});
        return exit_failure;
    };
    defer manifest.deinit();
    const cache = runtimes.cacheDir(init.gpa);
    defer if (cache) |path| init.gpa.free(path);

    switch (invocation.runtimes_action.?) {
        .ls => {
            if (invocation.json) {
                var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
                try json.beginObject();
                try json.objectField("engine");
                try json.write(manifest.engine());
                try json.objectField("release");
                try json.write(manifest.release());
                try json.objectField("cache");
                try json.write(cache);
                try json.objectField("targets");
                try json.beginArray();
                for (std.enums.values(runtimes.Target)) |target| {
                    try json.beginObject();
                    try json.objectField("target");
                    try json.write(target.key());
                    try json.objectField("status");
                    try json.write(@tagName(runtimeStatus(init, &manifest, target, cache)));
                    if (manifest.entry(target)) |entry| {
                        try json.objectField("url");
                        try json.write(entry.url);
                        try json.objectField("size");
                        try json.write(entry.size);
                        try json.objectField("sha256");
                        try json.write(entry.sha256);
                    }
                    try json.endObject();
                }
                try json.endArray();
                for (std.enums.values(runtimes.WebFile)) |file| {
                    const entry = manifest.webFile(file) orelse continue;
                    try json.objectField(file.key());
                    try json.beginObject();
                    try json.objectField("status");
                    try json.write(@tagName(if (cache) |path| runtimes.webFileStatus(init.io, init.gpa, &manifest, path, file) else runtimes.Status.missing));
                    try json.objectField("url");
                    try json.write(entry.url);
                    try json.objectField("size");
                    try json.write(entry.size);
                    try json.objectField("sha256");
                    try json.write(entry.sha256);
                    try json.endObject();
                }
                try json.endObject();
                try out.writeAll("\n");
                return exit_ok;
            }
            try out.print("runtimes for engine {s} ({s})\n", .{ manifest.engine(), manifest.release() });
            try out.print("cache: {s}\n", .{cache orelse "(this machine names no per-user cache directory)"});
            for (std.enums.values(runtimes.Target)) |target| {
                var size: [32]u8 = undefined;
                const size_text = if (manifest.entry(target)) |entry| package.bundle.humanSize(&size, entry.size) else "";
                try out.print("  {s: <16}{s: <10}{s}\n", .{ target.key(), size_text, runtimeStatus(init, &manifest, target, cache).text() });
            }
            for (std.enums.values(runtimes.WebFile)) |file| {
                const entry = manifest.webFile(file) orelse continue;
                var size: [32]u8 = undefined;
                const web_status = if (cache) |path| runtimes.webFileStatus(init.io, init.gpa, &manifest, path, file) else runtimes.Status.missing;
                const what = switch (file) {
                    .module => "the browser module, `zigame build --web`",
                    .archive => "the engine archive a project's own Zig is linked with, `zigame build --web`",
                };
                try out.print("  {s: <16}{s: <10}{s} ({s})\n", .{ file.key(), package.bundle.humanSize(&size, entry.size), web_status.text(), what });
            }
            if (manifest.pinnedCount() == 0) {
                try out.writeAll("no runtime is published for this engine version yet: package on each platform, or let GitHub build every one (`zigame publish-workflow`) once a release pins them (docs/PACKAGING.md)\n");
            }
            return exit_ok;
        },
        .fetch => {
            const wanted = invocation.rest()[0];
            const all = std.mem.eql(u8, wanted, "all");
            const only: ?runtimes.Target = if (all) null else runtimes.Target.parse(wanted) orelse {
                try out.print("zigame: unknown target {s} (windows-x86_64, linux-x86_64, macos-aarch64 or all)\n", .{wanted});
                return exit_usage;
            };
            var failed = false;
            for (std.enums.values(runtimes.Target)) |target| {
                if (only) |one| if (one != target) continue;
                if (target == runtimes.Target.host()) {
                    try out.print("runtime {s}: this machine (the running executable)\n", .{target.key()});
                    continue;
                }
                if (all and manifest.entry(target) == null) {
                    try out.print("runtime {s}: {s}\n", .{ target.key(), runtimes.Status.not_pinned.text() });
                    continue;
                }
                var resolved = (try resolveRuntime(init, target, out)) orelse {
                    failed = true;
                    continue;
                };
                resolved.deinit();
            }
            return if (failed) exit_failure else exit_ok;
        },
        .pin => return runRuntimesPin(init, invocation, out),
        .bundle => unreachable, // answered above
    }
}

/// `zigame runtimes bundle [--out <dir>] [--signed <folder>]` — the release workflow's step on each
/// platform: the running zigame wrapped in the download a person installs
/// (`package/editor_downloads.zig`). Nothing is
/// fetched and no platform tool runs; the workflow and `tools/mac/` finish the
/// `.dmg` and the AppImage. With `--signed`, the Windows zip again, around the
/// folder of the first one with its program signed since.
fn runRuntimesBundle(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const downloads = package.editor_downloads;
    if (invocation.signed) |folder| {
        const zip_path = downloads.zipSigned(init.gpa, init.io, folder, invocation.out orelse "downloads") catch |err| {
            try out.print("zigame: {s} was not zipped: {s}\n", .{ folder, switch (err) {
                error.NotSigned => "its zigame.exe carries no signature",
                error.FileNotFound => "it is not the zigame/ folder of a Windows download (zigame.exe, LICENSE, THIRD_PARTY_NOTICES.md)",
                else => @errorName(err),
            } });
            return exit_failure;
        };
        defer init.gpa.free(zip_path);
        try out.print("wrote {s}\n", .{zip_path});
        return exit_ok;
    }
    const target = package.runtimes.Target.host() orelse {
        try out.writeAll("zigame: no zigame download is made for this platform (Windows x86_64, Linux x86_64 and macOS arm64 are)\n");
        return exit_failure;
    };
    var exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe_len = std.process.executablePath(init.io, &exe_buffer) catch |err| {
        try out.print("zigame: cannot find this executable ({s})\n", .{@errorName(err)});
        return exit_failure;
    };
    const out_dir = invocation.out orelse "downloads";
    var result = downloads.write(init.gpa, init.io, exe_buffer[0..exe_len], out_dir, .{ .target = target }) catch |err| {
        try out.print("zigame: no download written to {s}: {s}\n", .{ out_dir, @errorName(err) });
        return exit_failure;
    };
    defer result.deinit();
    if (result.stripped_bytes > 0) {
        var size: [32]u8 = undefined;
        try out.print("left out {s} of debug information, as a packaged game does\n", .{package.bundle.humanSize(&size, result.stripped_bytes)});
    }
    if (result.app_path) |path| try out.print("wrote {s}; tools/mac/make_dmg.sh puts it in {s}\n", .{ path, downloads.assetName(target, .dmg) });
    if (result.archive_path) |path| try out.print("wrote {s}\n", .{path});
    if (result.appdir_path) |path| try out.print("wrote {s}; appimagetool makes {s} from it\n", .{ path, downloads.assetName(target, .appimage) });
    return exit_ok;
}

/// `zigame runtimes pin <tag|url> [--out <file>]` — the maintainer's step after
/// the release workflow ran: every runtime the release names is downloaded into
/// a scratch folder and checked exactly as a build would check it, and only
/// then is the pin written (docs/PACKAGING.md).
fn runRuntimesPin(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const runtimes = package.runtimes;
    var url_buffer: [1024]u8 = undefined;
    const url = runtimes.releaseManifestUrl(&url_buffer, invocation.rest()[0]) catch {
        try out.writeAll("zigame: that tag is too long for a release URL\n");
        return exit_usage;
    };
    const cache = runtimes.cacheDir(init.gpa) orelse {
        try out.print("zigame: {s}\n", .{runtimes.describe(error.NoCacheDirectory)});
        return exit_failure;
    };
    defer init.gpa.free(cache);
    var nonce: [8]u8 = undefined;
    init.io.random(&nonce);
    const work = try std.fmt.allocPrint(init.gpa, "{s}{c}pin-{x}", .{ cache, std.fs.path.sep, nonce });
    defer init.gpa.free(work);
    defer std.Io.Dir.cwd().deleteTree(init.io, work) catch {};

    try out.print("pinning {s} (every runtime is downloaded and checked)\n", .{url});
    try out.flush();
    var http = package.update.HttpFetcher{ .allocator = init.gpa, .io = init.io, .budget_ms = runtimes.download_budget_ms };
    const text = runtimes.pinFromRelease(.{
        .allocator = init.gpa,
        .io = init.io,
        .fetcher = http.fetcher(),
        .url = url,
        .work_dir = work,
    }) catch |err| {
        const why = if (err == error.NotARuntimeManifest) "that is not a runtimes.json the release workflow wrote" else runtimes.describe(err);
        try out.print("zigame: not pinned: {s}\n", .{why});
        return exit_failure;
    };
    defer init.gpa.free(text);
    if (invocation.out) |path| {
        std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = text }) catch |err| {
            try out.print("zigame: could not write {s}: {s}\n", .{ path, @errorName(err) });
            return exit_failure;
        };
        try out.print("wrote {s}; commit it, then `tools/zig build test` (runtimes_tests parses the pin)\n", .{path});
    } else {
        try out.writeAll(text);
    }
    return exit_ok;
}

/// `zigame publish-workflow <dir>` — "Publish from GitHub", the
/// `write_publish_workflow` op (docs/PACKAGING.md). The op writes the
/// file and makes the checkpoint; this is the report.
pub fn runPublishWorkflow(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    var keys: [3][]const u8 = undefined;
    var count: usize = 0;
    if (invocation.targets) |list| {
        var split = std.mem.splitScalar(u8, list, ',');
        while (split.next()) |key| {
            if (count == keys.len) break;
            keys[count] = std.mem.trim(u8, key, " ");
            count += 1;
        }
    }
    const result = session.ops().writePublishWorkflow(init.gpa, .{ .targets = keys[0..count], .force = invocation.force, .sign = invocation.sign }) catch |err| {
        const why: []const u8 = switch (err) {
            error.NotSupported => "no job could be written: this engine pins no zigame runtime for that platform (or, today, for any) -- see `zigame runtimes`",
            error.InvalidField => "not written (see the log line above): a workflow you wrote is kept unless --force",
            error.PlayInProgress => "stop the preview first",
            else => @errorName(err),
        };
        try out.print("zigame: {s}\n", .{why});
        return exit_failure;
    };
    defer Session.freePublishWorkflow(init.gpa, result);

    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try json.beginObject();
        try json.objectField("path");
        try json.write(result.path);
        try json.objectField("created");
        try json.write(result.created);
        try json.objectField("targets");
        try json.write(result.targets);
        try json.objectField("skipped");
        try json.write(result.skipped);
        try json.objectField("commit");
        try json.write(result.commit);
        try json.objectField("secrets");
        try json.write(result.secrets);
        try json.endObject();
        try out.writeAll("\n");
        return exit_ok;
    }
    try out.print("{s} {s}\n", .{ if (result.created) "wrote" else "rewrote", result.path });
    for (result.targets) |key| try out.print("  {s}: built and attached on every v* tag\n", .{key});
    for (result.skipped) |key| try out.print("  {s}: not built (this engine pins no runtime for it)\n", .{key});
    if (result.commit.len > 0) {
        try out.print("checkpoint {s}\n", .{result.commit[0..@min(result.commit.len, 7)]});
    } else if (result.checkpoint_error) |failure| {
        try out.print("not checkpointed: {s}\n", .{@errorName(failure)});
    } else {
        try out.writeAll("unchanged\n");
    }
    if (result.secrets.len > 0) {
        // Named, never read: the person sets each one (docs/PACKAGING.md ->
        // "Signing on GitHub" has the base64 line for the certificate files).
        try out.writeAll("signing: set these repository secrets yourself, once (the file only names them):\n");
        for (result.secrets) |name| try out.print("  gh secret set {s}\n", .{name});
    }
    try out.writeAll("next: push the project to GitHub, then `git tag v1.0.0 && git push origin v1.0.0`\n");
    return exit_ok;
}

/// What happened to the launcher's debug information (`package/strip.zig`);
/// nothing when there was none to remove (Windows, macOS).
pub fn printDebugInfo(out: *Writer, outcome: package.strip.Outcome) !void {
    var size: [32]u8 = undefined;
    switch (outcome) {
        .stripped => |done| try out.print("  debug information removed: {s} (\"publish\": {{\"keep_debug_symbols\": true}} in project.json keeps it)\n", .{package.bundle.humanSize(&size, done.removed())}),
        .kept => try out.writeAll("  debug information kept (\"keep_debug_symbols\": true)\n"),
        .unchanged => |reason| try out.print("  debug information kept: {s}\n", .{reason}),
        .none => {},
    }
}

/// One line per executable signing looked at: signed, or why not
/// (`package/signing.zig`). Paths are shown from the bundle's parent folder.
fn printSigning(out: *Writer, bundle_root: []const u8, report: *const package.signing.Report) !void {
    if (report.entries.items.len == 0) return;
    const parent = std.fs.path.dirname(bundle_root) orelse "";
    try out.writeAll("signing:\n");
    for (report.entries.items) |entry| {
        const shown = if (parent.len > 0 and std.mem.startsWith(u8, entry.path, parent) and entry.path.len > parent.len + 1) entry.path[parent.len + 1 ..] else entry.path;
        try out.print("  {s}: {s}\n", .{ shown, entry.note });
    }
}

/// The `--update` summary: the manifest, the artefact it names, and whether it
/// is signed (`update.zig`, `manifest_sign.zig`).
fn printUpdatePublished(out: *Writer, published: *const package.update.Emitted) !void {
    var size_buffer: [32]u8 = undefined;
    try out.print("update: {s}\n", .{published.manifest_path});
    try out.print("  manifest: {s}\n  artefact: {s}  {s}\n", .{
        published.manifest_url,
        published.artefact_url,
        package.bundle.humanSize(&size_buffer, published.size),
    });
    // `bundle.build` refuses `--update` without a signing key, so this is
    // always the signed branch; the other stays as the honest report.
    if (published.signed) {
        try out.print("  signed with {s} (matches the launch file's own copy)\n", .{&published.public_key.?});
    } else {
        try out.writeAll("  NOT SIGNED: a game with a public key configured will ignore this manifest\n");
    }
    var others_buffer: [256]u8 = undefined;
    if (published.others(&others_buffer)) |text| try out.print("  {s}\n", .{text});
    if (published.warning()) |text| try out.print("note: {s}\n", .{text});
}

/// `zigame build <dir> --new-update-key`: a new Ed25519 key pair, its secret
/// half written to `<dir>/.zigame/update-key.secret` (git-ignored) and its
/// public half printed for pasting wherever it is needed. Refuses to overwrite
/// an existing key — a second one would silently orphan every installed copy
/// of the game, which is why `manifest_sign.writeSecret` never overwrites
/// (`manifest_sign.zig`). Nothing is built; run `--update <base-url>` next.
fn runNewUpdateKey(init: std.process.Init, dir: []const u8, out: *Writer) !u8 {
    const pair = package.manifest_sign.generate(init.io);
    package.manifest_sign.writeSecret(init.gpa, init.io, dir, pair) catch |err| switch (err) {
        error.PathAlreadyExists => {
            try out.print(
                "zigame: {s}/{s} already holds a key; delete it first if you really mean to replace it (every installed copy of the game would stop accepting updates from it)\n",
                .{ dir, package.manifest_sign.secret_path },
            );
            return exit_failure;
        },
        error.FileNotFound, error.NotDir => {
            try out.print("zigame: no such directory: {s}\n", .{dir});
            return exit_failure;
        },
        else => return err,
    };
    const public = package.manifest_sign.publicText(pair);
    try out.print("wrote {s}/{s} (git-ignored; never publish it)\npublic key: {s}\nnext: zigame build {f} --update <base-url>\n", .{
        dir,
        package.manifest_sign.secret_path,
        &public,
        shell_word.of(dir),
    });
    return exit_ok;
}

/// The optional per-platform artefacts (docs/PACKAGING.md -> "Platform
/// artefacts" and "Platform tools"): the `.app`, the Linux tarball and the
/// Inno Setup script, each from a bundle for ITS platform (a runtime for one
/// this machine is not), each finished by its tool when that is here
/// (`package/platform_tools.zig`). The work is one call; this is the report.
fn writePlatformArtefacts(init: std.process.Init, invocation: Invocation, result: *const package.bundle.Result, native: package.bundle.NativeCode, out: *Writer) !void {
    const platform_tools = package.platform_tools;
    var wanted_buffer: [3]platform_tools.Artefact = undefined;
    var count: usize = 0;
    inline for (.{ .{ invocation.mac_app, platform_tools.Artefact.mac_app }, .{ invocation.targz, platform_tools.Artefact.targz }, .{ invocation.installer, platform_tools.Artefact.installer } }) |pair| {
        if (pair[0]) {
            wanted_buffer[count] = pair[1];
            count += 1;
        }
    }
    if (invocation.deb) try writeDeb(init, result, out);
    if (count == 0) return;
    const bundle_target = invocation.target orelse package.runtimes.Target.host();
    for (wanted_buffer[0..count]) |artefact| {
        if (artefact.target() != bundle_target) try announceDownload(init, artefact.target(), out);
    }

    var tools = try platform_tools.processEnv(init.gpa);
    defer tools.deinit();
    // codesign + notarytool on the .app, signtool on ISCC's setup exe, with
    // the person's own setup (`package/signing.zig`).
    var signer = try package.signing.Signer.init(init.gpa, init.io, .{ .source = .user }, invocation.dir);
    defer signer.deinit();
    var report = try platform_tools.buildArtefacts(.{
        .allocator = init.gpa,
        .io = init.io,
        .build = .{
            .allocator = init.gpa,
            .io = init.io,
            .project_dir = invocation.dir.?,
            .out_dir = invocation.out,
            .name = invocation.name,
            .native = native,
        },
        .bundle_root = result.root,
        .bundle_target = bundle_target,
        .wanted = wanted_buffer[0..count],
        .env = tools.env,
        .signer = &signer,
    });
    defer report.deinit();
    for (report.items) |*item| try printArtefact(out, item, invocation.update_url != null);
    try printSigning(out, result.root, &signer.report);
}

/// `--deb`: `<package>_<version>_<arch>.deb` from the bundle just built,
/// which must have a Linux launcher — built on Linux, or with `--target
/// linux-x86_64` around the pinned Linux runtime.
fn writeDeb(init: std.process.Init, result: *const package.bundle.Result, out: *Writer) !void {
    const out_parent = std.fs.path.dirname(result.root) orelse return;
    var debian = package.deb.write(init.gpa, init.io, result.root, out_parent, .{ .name = result.name }) catch |err| {
        switch (err) {
            error.NotALinuxLauncher => try out.writeAll("zigame: --deb needs a Linux launcher, and this bundle's is not a Linux program: add --target linux-x86_64 (the pinned Linux runtime), or build on Linux\n"),
            else => try out.print("zigame: --deb failed: {s}\n", .{@errorName(err)}),
        }
        return;
    };
    defer debian.deinit();
    var deb_size: [32]u8 = undefined;
    try out.print("deb: {s}  {s} ({s} {s} {s}); install with `sudo apt install ./{s}`\n", .{
        debian.path,
        package.bundle.humanSize(&deb_size, debian.bytes),
        debian.package,
        debian.version,
        debian.arch,
        std.fs.path.basename(debian.path),
    });
}

/// One artefact's lines: what was written (and from which runtime), what the
/// tool made, and the sentence that says what is missing. `updates` is whether
/// the build was given `--update`.
pub fn printArtefact(out: *Writer, item: *const package.platform_tools.Item, updates: bool) !void {
    const label = switch (item.artefact) {
        .installer => "installer",
        .mac_app => "mac app",
        .targz => "linux",
    };
    if (item.written) |written| {
        try out.print("{s}: {s}", .{ label, written });
        if (item.runtime) |source| try out.print(" (the {s} runtime, {s})", .{ item.target.key(), @tagName(source) });
        try out.writeAll("\n");
        // `mac_app.write` leaves the updater out.
        if (updates and item.artefact == .mac_app) try out.writeAll("  this app does not update itself: macOS may refuse to open an app that an update wrote into. Put each new version where players download it\n");
    } else {
        try out.print("{s}: not written\n", .{label});
    }
    switch (item.state) {
        .finished => try out.print("  {s}: {s}\n", .{ item.artefact.tool().displayName(), item.finished.? }),
        .tools_off => try out.print("  {s} is at {s}; not run\n", .{ item.artefact.tool().displayName(), item.tool_path.? }),
        .tool_missing, .tool_failed, .refused => {},
    }
    if (item.note.len > 0) try out.print("  {s}\n", .{item.note});
    if (item.state != .finished) {
        if (item.script) |script| try out.print("  by hand: {s}\n", .{script});
    }
}

/// Explain a refused build in the words the developer needs to act on.
fn describeBuildError(init: std.process.Init, err: anyerror, dir: []const u8, report: *const package.bundle.Report, out: *Writer) !u8 {
    switch (err) {
        error.ProjectInvalid => {
            for (report.diagnostics) |diagnostic| try printDiagnostic(out, diagnostic);
            try out.print("zigame: {s} does not check out; fix the errors above and build again\n", .{dir});
        },
        error.NotAProject => try out.print("zigame: not a zigame project: {s} (no {s})\n", .{ dir, manifest_mod.file_name }),
        error.InvalidManifest => try explainManifest(init, dir, out),
        error.EmptyName => try out.writeAll("zigame: that name has no characters a file system accepts; pass --name\n"),
        error.ReservedName => try out.writeAll("zigame: that name is one Windows reserves for a device (CON, NUL, COM1 ...); pass --name\n"),
        error.NameOfGameDir => try out.print("zigame: {s}; pass --name, or give the project another name\n", .{package.bundle.name_of_game_dir_words}),
        error.OutputNotEmpty => try out.writeAll("zigame: the output folder already holds something that is not a zigame bundle; it was left alone (pick another --out)\n"),
        error.OutputContainsProject => try out.writeAll("zigame: the output folder would contain the project itself; pick another --out\n"),
        error.TooDeep => try out.writeAll("zigame: the project tree is too deeply nested to copy (a directory symlink loop?)\n"),
        error.PathTooLong => try out.writeAll("zigame: a file in the project has a path too long for a single-file bundle (named in the error above); shorten it, or build without --single-file\n"),
        error.ExePathUnavailable => try out.writeAll("zigame: this system does not let a program find its own path, so there is nothing to copy\n"),
        error.SigningFailed => try out.print("zigame: signing failed, so the build stops here and nothing is published:\n{s}\n(`zigame signing ls` shows your setup)\n", .{report.signing_failure orelse "(no detail)"}),
        // `--update`'s own key load (`manifest_sign.loadSecret`): a key file
        // that is THERE but unreadable is refused rather than silently
        // publishing unsigned (`manifest_sign.zig`).
        error.NoSigningKey => try out.print(
            "zigame: --update needs a signing key: {s}/{s} is missing. {s} (an unsigned manifest is ignored by a game that HAS the key, and accepted from anybody by a game that does not).\n",
            .{ dir, package.manifest_sign.secret_path, try history_keys_check.howToGetAKey(init.arena.allocator(), dir, dir) },
        ),
        error.InsecureUpdateUrl => try out.writeAll("zigame: --update needs an https:// base URL (an update served over plain http can be watched and reshaped in transit)\n"),
        error.LauncherNotForTarget => try out.writeAll("zigame: the launcher is not an executable for that --target (a Windows .exe never ships as a Linux or macOS game)\n"),
        // A player's Windows executable is made a GUI program (no console
        // window beside the game); one that cannot be is not shipped.
        error.NotAWindowsProgram, error.HeaderTruncated, error.UnsupportedSubsystem => {
            const refusal: package.pe_subsystem.Error = @errorCast(err);
            try out.print("zigame: {s}\n", .{package.pe_subsystem.describe(refusal)});
        },
        // A signed zigame whose signature does not end it was changed since.
        error.SignatureDamaged => try out.print("zigame: {s}\n", .{package.pe_signature.describe(error.SignatureDamaged)}),
        error.CrossTargetUpdate => try out.writeAll("zigame: --update publishes this machine's own platform; publish another platform's update from that platform, or from the GitHub workflow (`zigame publish-workflow`)\n"),
        error.NotAKeyFile, error.MalformedKey => try out.print(
            "zigame: {s}/{s} is not a valid signing key ({s}); delete it and `zigame build {f} --new-update-key` a fresh one\n",
            .{ dir, package.manifest_sign.secret_path, @errorName(err), shell_word.of(dir) },
        ),
        error.FileNotFound, error.NotDir => try out.print("zigame: no such directory: {s}\n", .{dir}),
        else => return err,
    }
    return exit_failure;
}

// ─── zigame publish (docs/PACKAGING.md → "Publishing from the editor") ──

/// `zigame publish <dir> [--bump …] [--upload]`, and `ls` / `set` / `plan` /
/// `upload`. Every word is one of the publish ops; the upload runs only when
/// it is asked for by name (`--upload` or `upload`), because it puts the game
/// in front of players.
pub fn runPublish(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const ops = session.ops();
    const publish_json = @import("../ops/publish_json.zig");
    if (invocation.publish_action) |action| switch (action) {
        .ls => {
            const json = ops.getPublishSettings(arena) catch |err| return describeOpsError(err, out);
            try out.print("{s}\n", .{json});
            return exit_ok;
        },
        .set => {
            ops.setPublishSettings(invocation.rest()[0]) catch |err| return describeOpsError(err, out);
            try out.writeAll("Publish settings saved to project.json.\n");
            return exit_ok;
        },
        .plan => {
            var plan = ops.planPublish(arena, .{ .bump = invocation.bump, .version = invocation.release_version }) catch |err| return describePublishError(err, out);
            defer plan.deinit();
            if (invocation.json) {
                var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
                try publish_json.writePlan(&json, &plan);
                try out.writeAll("\n");
                return exit_ok;
            }
            try printPlan(out, &plan);
            return exit_ok;
        },
        .upload => {
            const release: ?[]const u8 = if (invocation.rest().len > 0) invocation.rest()[0] else null;
            return runUpload(ops, arena, invocation, release, out);
        },
        .connect => return runConnect(ops, arena, invocation, out),
    };

    var report = ops.publish(init.gpa, .{ .bump = invocation.bump, .version = invocation.release_version }) catch |err| return describePublishError(err, out);
    defer report.deinit();
    if (invocation.json and !invocation.upload) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try publish_json.writeReport(&json, &report);
        try out.writeAll("\n");
        return exit_ok;
    }
    try printRelease(out, &report);
    if (!invocation.upload) {
        try out.print("next: `zigame publish {f} upload` pushes it to itch.io (publish.itch), or hand over the files above\n", .{shell_word.of(invocation.dir.?)});
        return exit_ok;
    }
    return runUpload(ops, arena, invocation, report.version, out);
}

fn runUpload(ops: api.Ops, arena: std.mem.Allocator, invocation: Invocation, release: ?[]const u8, out: *Writer) !u8 {
    var uploaded = ops.uploadRelease(arena, .{ .version = release, .butler = invocation.butler }) catch |err| return describePublishError(err, out);
    defer uploaded.deinit();
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try @import("../ops/publish_json.zig").writeUpload(&json, &uploaded);
        try out.writeAll("\n");
    } else for (uploaded.pushes) |push| {
        try out.print("{s} {s}:{s}  {s}", .{ if (push.ok) "uploaded" else "FAILED", uploaded.itch, push.channel, push.file });
        if (push.build_id) |build| try out.print("  build {d}", .{build});
        try out.writeAll("\n");
        if (!push.ok and push.output.len > 0) try out.print("  butler: {s}\n", .{push.output});
    }
    return if (uploaded.ok()) exit_ok else exit_failure;
}

/// `zigame publish <dir> connect`: butler installed when none is found, then
/// `butler login` in this terminal (its link, its browser) — `connect_itch`.
fn runConnect(ops: api.Ops, arena: std.mem.Allocator, invocation: Invocation, out: *Writer) !u8 {
    if (!invocation.json) {
        try out.writeAll("Connecting itch.io: butler is installed from itch.io if it is missing, then logged in (your browser opens)…\n");
        try out.flush();
    }
    var report = ops.connectItch(arena, .{ .butler = invocation.butler, .terminal = !invocation.json }) catch |err| return describePublishError(err, out);
    defer report.deinit();
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try @import("../ops/publish_json.zig").writeConnect(&json, &report);
        try out.writeAll("\n");
        return if (report.ok()) exit_ok else exit_failure;
    }
    if (report.installed) try out.print("installed butler {s}: {s}\n  {s} (not on PATH; zigame finds it there)\n", .{ report.version, report.proof, report.butler_path });
    if (report.problem.len > 0) {
        try out.print("zigame: {s}\n", .{report.problem});
        return exit_failure;
    }
    if (!report.installed) try out.print("butler: {s}\n", .{report.butler_path});
    try out.writeAll(if (report.logged_in) "connected: butler is logged in; `zigame publish <dir> upload` pushes a release\n" else "butler is not logged in\n");
    return if (report.ok()) exit_ok else exit_failure;
}

fn printRelease(out: *Writer, report: *const api.PublishReport) !void {
    try out.print("released {s} {s}", .{ report.name, report.version });
    if (report.previous_version.len > 0) try out.print(" (after {s})", .{report.previous_version});
    try out.print(" into {s}\n", .{report.folder});
    if (report.tag.len > 0) try out.print("  tag {s} on {s}\n", .{ report.tag, shortSha(report.checkpoint) });
    try out.print("  launcher: {s} ({s})\n", .{ report.launcher, report.launcher_mode });
    for (report.artefacts) |artefact| {
        var size: [32]u8 = undefined;
        try out.print("  {s}{s}{s}  {s}  {s}", .{
            @tagName(artefact.kind),
            if (artefact.target != null) " " else "",
            if (artefact.target) |target| target.text() else "",
            artefact.path,
            package.bundle.humanSize(&size, artefact.size),
        });
        if (artefact.sha256.len >= 16) try out.print("  sha256 {s}", .{artefact.sha256[0..16]});
        try out.writeAll(if (artefact.uploads) "  (uploads)\n" else "\n");
    }
    for (report.skipped) |skip| try out.print("  skipped {s}: {s}\n", .{ skip.target.text(), skip.reason });
    try out.writeAll("changelog:\n");
    if (report.changelog.len == 0) try out.writeAll("  - No recorded changes.\n");
    for (report.changelog) |line| try out.print("  - {s}\n", .{line});
    for (report.warnings) |warning| try out.print("note: {s}\n", .{warning});
}

fn printPlan(out: *Writer, plan: *const api.PublishPlan) !void {
    try out.print("{s}: {s} -> {s}", .{ plan.name, plan.current_version, plan.version });
    if (plan.last_release.len > 0) try out.print(" (last release {s})", .{plan.last_release}) else try out.writeAll(" (first release)");
    try out.print("\n  next: patch {s}, minor {s}, major {s} (suggested: --bump {s})\n", .{ plan.next_patch, plan.next_minor, plan.next_major, @tagName(plan.suggested_bump) });
    for (plan.targets) |target| {
        if (target.reason.len > 0) {
            try out.print("  {s}: {s}\n", .{ target.target.text(), target.reason });
        } else try out.print("  {s}: builds with {s} (itch.io channel {s})\n", .{ target.target.text(), target.launcher, target.channel });
    }
    try out.print("  icon: {s}{s}{s}\n", .{ if (plan.icon.len > 0) plan.icon else "none (the engine's)", if (plan.icon_problem.len > 0) " -- " else "", plan.icon_problem });
    try out.print("  updates: {s}{s}\n", .{ if (plan.update_url.len > 0) plan.update_url else "none", if (plan.update_url.len > 0 and !plan.has_update_key) " (no update key!)" else "" });
    try out.print("  itch.io: {s}; butler {s}{s}{s}\n", .{ if (plan.itch.len > 0) plan.itch else "not set", @tagName(plan.butler), if (plan.butler_message.len > 0) " -- " else "", plan.butler_message });
    try out.writeAll("changelog:\n");
    if (plan.changelog.len == 0) try out.writeAll("  - No recorded changes.\n");
    for (plan.changelog) |line| try out.print("  - {s}\n", .{line});
    for (plan.problems) |problem| try out.print("refused: {s}\n", .{problem});
}

fn describePublishError(err: api.PublishError, out: *Writer) !u8 {
    try out.print("zigame: {s}\n", .{@import("../ops/publish_json.zig").describeError(err)});
    return exit_failure;
}

test {
    _ = @import("build_commands_tests.zig");
}
