//! **The Phase 23 gate's stand-ins** (`src/ops/gate23_tests.zig`, the
//! `src/blender/*_tests.zig` and `src/editor/blender_card_tests.zig`).
//!
//! The gate reads: *from a text description, the pipeline makes a stylized
//! character in Blender, rigs it, animates two clips, exports it, and zigame
//! imports and renders it — every stage's check green.* Two things in that
//! sentence never happen in a test: a download from blender.org, and a real
//! Blender doing real work (a test that needs one skips when none is found).
//! Each has a stand-in here, and each says what it stands in for:
//!
//!   * **Blender** — `writeFakeBlender`: a script named `blender` that records
//!     every argument list it is started with (`blender-calls.txt` beside it),
//!     answers `--version` with the version the test names, and plays the
//!     part of the engine's own Python runner (`src/blender/scripts/bootstrap.py`)
//!     for each job kind zigame passes after `--`: `run` and `stage` echo the
//!     job's `params.json` between the result markers (or `answer.json`, when it
//!     is beside it), save the `.blend` when a `saved.blend` is beside it, and
//!     make the `.glb` the job folder asks for (`twin.json`); `render` and `check_rig`
//!     copy a stand-in PNG per named view or pose into `--out`, `export`
//!     copies a real GLB (the fixture cube) to `--out`, and each `check_*`
//!     prints the canned JSON the test wrote beside it. A file named `fail`
//!     beside it makes every job exit 1 with its words on stderr. The ARGV the
//!     engine passes is the contract with Blender (`--background
//!     --disable-autoexec --python-exit-code … --python <bootstrap> --`), so
//!     recording it is the whole check of that half.
//!   * **blender.org** — `FakeBlenderOrg`: an `update.Fetcher` answering one
//!     URL (the pin's) with `fakeArchive`, the release zip's shape
//!     (`blender-<version>-<platform>/blender…` at the top). Counts calls, so a
//!     test can say the network was (not) touched — no socket ever opens.
const std = @import("std");
const test_project = @import("../../project/test_project.zig");
const builtin = @import("builtin");
const update = @import("../../package/update.zig");
const publish_zip = @import("../../package/publish_zip.zig");
const install = @import("../../blender/install.zig");
const fixtures = @import("../../assets/fixtures.zig");
const png = @import("../../image/png.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const io = std.testing.io;

/// The version every fake Blender reports unless a test names another.
pub const default_version = "5.2.2";
/// The file the fake Blender appends its argument lists to.
pub const calls_file = "blender-calls.txt";
/// With this file beside it, every job the fake runs says what is in it on
/// stderr and exits 1.
pub const fail_file = "fail";
/// The exit code of a job that `fail_file` ends, where it is not 1.
pub const fail_code_file = "fail-code";
/// With this file beside it, every job the fake runs says what is in it on
/// stderr and is then killed (SIGKILL). Not on Windows, which has no signals.
pub const killed_file = "killed";
/// With this file beside it, a `run` or a `stage` answers it, not its own
/// parameters.
pub const answer_file = "answer.json";
/// The stand-in model `export` copies to `--out`: the fixture cube GLB.
pub const glb_file = "fake.glb";
/// The stand-in picture `render` and `check_rig` copy per view or pose.
pub const png_file = "fake.png";
/// With this file beside it, every job the fake runs waits for `release_file`,
/// with no time limit: a Blender that is still working for as long as the test
/// wants (`hold`, `release`). It also goes on once the hold file is gone, so a
/// test whose folder is deleted leaves nothing running.
pub const hold_file = "hold";
pub const release_file = "release";
/// With this file beside it, every job takes as many whole seconds as it says.
pub const seconds_file = "seconds";
/// With this file beside it, a `run` that saves writes it as its `.blend`, its
/// time kept (`saveAs`).
pub const saved_file = "saved.blend";
/// Which `.blend` the `.glb` of a `run` says it was made from
/// (`blender/bridge.zig` → `Job.twin`).
pub const twin_from_file = "twin-from.json";

/// The fake Blender's file name on this OS.
pub const fake_blender_name = if (builtin.os.tag == .windows) "blender.cmd" else "blender";

/// What a mesh check answers by default: a character within budget, closed,
/// one piece, symmetric to 2 mm.
pub const mesh_report =
    \\{"ok": true, "object": "Hero", "triangles": 4210, "budget": 20000, "quads": 2100, "ngons": 0,
    \\ "non_manifold_edges": 0, "loose_parts": 1,
    \\ "symmetry": {"axis": "x", "mean_error": 0.0004, "max_error": 0.0021, "tolerance": 0.005},
    \\ "has_uvs": true, "materials": 5,
    \\ "bounds": {"min": [-0.4, -0.2, 0.0], "max": [0.4, 0.2, 1.8], "height": 1.8},
    \\ "findings": []}
;

/// What a rig check answers by default: sixteen deform bones, at most four
/// influences, every vertex weighted and normalised, three poses rendered.
pub const rig_report =
    \\{"ok": true, "armature": "HeroRig", "mesh": "Hero", "bones": 16, "deform_bones": 16,
    \\ "max_influences": 4, "influence_limit": 4, "unweighted_vertices": 0, "unnormalized_vertices": 0,
    \\ "vertices": 2200, "test_poses": ["arms_up", "squat", "twist"],
    \\ "renders": ["arms_up.png", "squat.png", "twist.png"], "findings": []}
;

/// What an animation check answers by default: an idle and a walk, both
/// looping within tolerance, the walk's feet sliding 1.2 cm.
pub const animation_report =
    \\{"ok": true, "armature": "HeroRig", "fps": 30,
    \\ "clips": [{"name": "idle", "frames": 48, "seconds": 1.6, "loop_seam_error": 0.002, "foot_slide": 0.0, "root_motion": 0.0},
    \\           {"name": "walk", "frames": 24, "seconds": 0.8, "loop_seam_error": 0.004, "foot_slide": 0.012, "root_motion": 1.1}],
    \\ "tolerance": {"loop_seam": 0.02, "foot_slide": 0.03}, "findings": []}
;

/// What the fake's data files say.
pub const FakeOptions = struct {
    version: []const u8 = default_version,
    mesh_json: []const u8 = mesh_report,
    rig_json: []const u8 = rig_report,
    animation_json: []const u8 = animation_report,
};

/// **The fake `blender`'s program** for this OS and `version`. Written into
/// `buffer`; the result borrows it.
pub fn fakeScript(buffer: []u8, version: []const u8) ![]const u8 {
    if (builtin.os.tag == .windows) {
        return std.fmt.bufPrint(buffer, "@echo off\r\n" ++
            "set \"here=%~dp0\"\r\n" ++
            // Two at once: cmd cannot append while another does, and says so by `||`.
            "set tries=0\r\n" ++
            ":note\r\n" ++
            "set /a tries+=1\r\n" ++
            "2>nul (>>\"%here%" ++ calls_file ++ "\" echo %*) || if %tries% lss 2000 goto note\r\n" ++
            "if \"%~1\"==\"--version\" (\r\n" ++
            "  echo Blender {s}\r\n" ++
            "  echo \tbuild date: 2026-09-15\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "set \"code=1\"\r\n" ++
            "if exist \"%here%" ++ fail_code_file ++ "\" set /p code=<\"%here%" ++ fail_code_file ++ "\"\r\n" ++
            "if exist \"%here%" ++ fail_file ++ "\" (\r\n" ++
            "  type \"%here%" ++ fail_file ++ "\" 1>&2\r\n" ++
            "  exit /b %code%\r\n" ++
            ")\r\n" ++
            "if not exist \"%here%" ++ hold_file ++ "\" goto released\r\n" ++
            ":holding\r\n" ++
            "if exist \"%here%" ++ release_file ++ "\" goto released\r\n" ++
            "if not exist \"%here%" ++ hold_file ++ "\" goto released\r\n" ++
            "ping -n 2 127.0.0.1 >nul\r\n" ++
            "goto holding\r\n" ++
            ":released\r\n" ++
            "if not exist \"%here%" ++ seconds_file ++ "\" goto timed\r\n" ++
            "set /p seconds=<\"%here%" ++ seconds_file ++ "\"\r\n" ++
            "set /a pings=seconds+1\r\n" ++
            "ping -n %pings% 127.0.0.1 >nul\r\n" ++
            ":timed\r\n" ++
            "set \"kind=\"\r\n" ++
            "set \"out=\"\r\n" ++
            "set \"job=\"\r\n" ++
            "set \"views=\"\r\n" ++
            "set \"file=\"\r\n" ++
            "set \"save=\"\r\n" ++
            ":loop\r\n" ++
            "if \"%~1\"==\"\" goto run\r\n" ++
            "if \"%~1\"==\"--kind\" (set \"kind=%~2\" & shift & shift & goto loop)\r\n" ++
            "if \"%~1\"==\"--out\" (set \"out=%~2\" & shift & shift & goto loop)\r\n" ++
            "if \"%~1\"==\"--job\" (set \"job=%~2\" & shift & shift & goto loop)\r\n" ++
            "if \"%~1\"==\"--views\" (set \"views=%~2\" & shift & shift & goto loop)\r\n" ++
            "if \"%~1\"==\"--file\" (set \"file=%~2\" & shift & shift & goto loop)\r\n" ++
            "if \"%~1\"==\"--save\" (set \"save=%~2\" & shift & shift & goto loop)\r\n" ++
            "shift\r\n" ++
            "goto loop\r\n" ++
            ":run\r\n" ++
            "if \"%kind%\"==\"stage\" set \"kind=run\"\r\n" ++
            "if \"%kind%\"==\"run\" (\r\n" ++
            "  echo ZIGAME_RESULT_BEGIN\r\n" ++
            "  if exist \"%here%" ++ answer_file ++ "\" (type \"%here%" ++ answer_file ++ "\") else type \"%job%\\params.json\"\r\n" ++
            "  echo.\r\n" ++
            "  echo ZIGAME_RESULT_END\r\n" ++
            "  if \"%save%\"==\"1\" if exist \"%here%" ++ saved_file ++ "\" copy /y \"%here%" ++ saved_file ++ "\" \"%file%\" >nul\r\n" ++
            "  if exist \"%job%\\twin.json\" copy /y \"%here%" ++ glb_file ++ "\" \"%job%\\twin.glb\" >nul\r\n" ++
            "  if exist \"%job%\\twin.json\" copy /y \"%here%" ++ twin_from_file ++ "\" \"%job%\\" ++ twin_from_file ++ "\" >nul\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "if \"%kind%\"==\"render\" (\r\n" ++
            "  if not exist \"%out%\" mkdir \"%out%\"\r\n" ++
            "  for %%v in (%views%) do copy /y \"%here%" ++ png_file ++ "\" \"%out%\\%%v.png\" >nul\r\n" ++
            "  echo ZIGAME_RESULT_BEGIN\r\n" ++
            "  echo {{\"rendered\": \"%views%\"}}\r\n" ++
            "  echo ZIGAME_RESULT_END\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "if \"%kind%\"==\"export\" (\r\n" ++
            "  copy /y \"%here%" ++ glb_file ++ "\" \"%out%\" >nul\r\n" ++
            "  echo ZIGAME_RESULT_BEGIN\r\n" ++
            "  echo {{\"exported\": true, \"objects\": 2, \"actions\": 2}}\r\n" ++
            "  echo ZIGAME_RESULT_END\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "if \"%kind%\"==\"check_rig\" (\r\n" ++
            "  if not exist \"%out%\" mkdir \"%out%\"\r\n" ++
            "  for %%v in (arms_up,squat,twist) do copy /y \"%here%" ++ png_file ++ "\" \"%out%\\%%v.png\" >nul\r\n" ++
            ")\r\n" ++
            "if \"%kind:~0,6%\"==\"check_\" (\r\n" ++
            "  echo ZIGAME_RESULT_BEGIN\r\n" ++
            "  type \"%here%%kind%.json\"\r\n" ++
            "  echo.\r\n" ++
            "  echo ZIGAME_RESULT_END\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "echo fake blender: unknown job kind %kind% 1>&2\r\n" ++
            "exit /b 3\r\n", .{version});
    }
    return std.fmt.bufPrint(buffer, "#!/bin/sh\n" ++
        "here=\"$(dirname \"$0\")\"\n" ++
        "printf '%s\\n' \"$*\" >> \"$here/" ++ calls_file ++ "\"\n" ++
        "if [ \"$1\" = \"--version\" ]; then echo \"Blender {s}\"; printf '\\tbuild date: 2026-09-15\\n'; exit 0; fi\n" ++
        "if [ -f \"$here/" ++ killed_file ++ "\" ]; then cat \"$here/" ++ killed_file ++ "\" >&2; kill -9 $$; fi\n" ++
        "code=1; if [ -f \"$here/" ++ fail_code_file ++ "\" ]; then code=$(cat \"$here/" ++ fail_code_file ++ "\"); fi\n" ++
        "if [ -f \"$here/" ++ fail_file ++ "\" ]; then cat \"$here/" ++ fail_file ++ "\" >&2; exit \"$code\"; fi\n" ++
        "if [ -f \"$here/" ++ hold_file ++ "\" ]; then while [ -f \"$here/" ++ hold_file ++ "\" ] && [ ! -f \"$here/" ++ release_file ++ "\" ]; do sleep 0.025; done; fi\n" ++
        "if [ -f \"$here/" ++ seconds_file ++ "\" ]; then sleep \"$(cat \"$here/" ++ seconds_file ++ "\")\"; fi\n" ++
        "kind=; out=; job=; views=; file=; save=\n" ++
        "while [ $# -gt 0 ]; do\n" ++
        "  case \"$1\" in\n" ++
        "    --kind) kind=\"$2\"; shift; shift;;\n" ++
        "    --out) out=\"$2\"; shift; shift;;\n" ++
        "    --job) job=\"$2\"; shift; shift;;\n" ++
        "    --views) views=\"$2\"; shift; shift;;\n" ++
        "    --file) file=\"$2\"; shift; shift;;\n" ++
        "    --save) save=\"$2\"; shift; shift;;\n" ++
        "    *) shift;;\n" ++
        "  esac\n" ++
        "done\n" ++
        "case \"$kind\" in\n" ++
        "  run|stage) echo ZIGAME_RESULT_BEGIN; if [ -f \"$here/" ++ answer_file ++ "\" ]; then cat \"$here/" ++ answer_file ++ "\"; else cat \"$job/params.json\"; fi; echo; echo ZIGAME_RESULT_END\n" ++
        "    if [ \"$save\" = 1 ] && [ -f \"$here/" ++ saved_file ++ "\" ]; then cp -p \"$here/" ++ saved_file ++ "\" \"$file\"; fi\n" ++
        "    if [ -f \"$job/twin.json\" ]; then cp \"$here/" ++ glb_file ++ "\" \"$job/twin.glb\"; cp \"$here/" ++ twin_from_file ++ "\" \"$job/" ++ twin_from_file ++ "\"; fi;;\n" ++
        "  render) mkdir -p \"$out\"; IFS=,; for v in $views; do cp \"$here/" ++ png_file ++ "\" \"$out/$v.png\"; done; unset IFS; echo ZIGAME_RESULT_BEGIN; echo \"{{\\\"rendered\\\": \\\"$views\\\"}}\"; echo ZIGAME_RESULT_END;;\n" ++
        "  export) cp \"$here/" ++ glb_file ++ "\" \"$out\"; echo ZIGAME_RESULT_BEGIN; echo '{{\"exported\": true, \"objects\": 2, \"actions\": 2}}'; echo ZIGAME_RESULT_END;;\n" ++
        "  check_rig) mkdir -p \"$out\"; for v in arms_up squat twist; do cp \"$here/" ++ png_file ++ "\" \"$out/$v.png\"; done; echo ZIGAME_RESULT_BEGIN; cat \"$here/$kind.json\"; echo; echo ZIGAME_RESULT_END;;\n" ++
        "  check_mesh|check_animation) echo ZIGAME_RESULT_BEGIN; cat \"$here/$kind.json\"; echo; echo ZIGAME_RESULT_END;;\n" ++
        "  *) echo \"fake blender: unknown job kind $kind\" >&2; exit 3;;\n" ++
        "esac\n" ++
        "exit 0\n", .{version});
}

/// **A fake `blender`** in `dir` (made if needed), with its data files: the
/// stand-in GLB and PNG it copies, and the three canned check reports.
/// Returns its absolute path; caller frees.
pub fn writeFakeBlender(allocator: Allocator, dir: []const u8, options: FakeOptions) ![]u8 {
    try Dir.cwd().createDirPath(io, dir);
    var directory = try Dir.cwd().openDir(io, dir, .{});
    defer directory.close(io);
    var script_buffer: [8192]u8 = undefined;
    const script = try fakeScript(&script_buffer, options.version);
    try directory.writeFile(io, .{ .sub_path = fake_blender_name, .data = script });
    if (builtin.os.tag != .windows) {
        try directory.setFilePermissions(io, fake_blender_name, @fromBackingInt(@intCast(0o755)), .{});
    }
    const glb = try fixtures.cubeGlb(allocator);
    defer allocator.free(glb);
    try directory.writeFile(io, .{ .sub_path = glb_file, .data = glb });
    const picture = try standInPng(allocator);
    defer allocator.free(picture);
    try directory.writeFile(io, .{ .sub_path = png_file, .data = picture });
    try directory.writeFile(io, .{ .sub_path = twin_from_file, .data = "{\"size\": 0, \"mtime_ns\": 0}" });
    try directory.writeFile(io, .{ .sub_path = "check_mesh.json", .data = options.mesh_json });
    try directory.writeFile(io, .{ .sub_path = "check_rig.json", .data = options.rig_json });
    try directory.writeFile(io, .{ .sub_path = "check_animation.json", .data = options.animation_json });
    return std.fs.path.join(allocator, &.{ dir, fake_blender_name });
}

/// A 4 x 4 orange PNG: what the fake "renders".
pub fn standInPng(allocator: Allocator) ![]u8 {
    var pixels: [4 * 4 * 4]u8 = undefined;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        pixels[index + 0] = 240;
        pixels[index + 1] = 140;
        pixels[index + 2] = 40;
        pixels[index + 3] = 255;
    }
    return png.encodeRgba(allocator, 4, 4, &pixels);
}

/// Make every job the fake in `dir` runs fail (`fail_file`).
pub fn makeFail(allocator: Allocator, dir: []const u8) !void {
    return makeFailWith(allocator, dir, "fake blender failed: the file named fail is beside it\n");
}

/// Make every job the fake in `dir` runs fail, saying `words` on stderr.
pub fn makeFailWith(allocator: Allocator, dir: []const u8, words: []const u8) !void {
    return writeBeside(allocator, dir, fail_file, words);
}

/// `makeFailWith`, the fake ending with `code` in the place of 1.
pub fn makeFailCode(allocator: Allocator, dir: []const u8, code: u8, words: []const u8) !void {
    var text: [8]u8 = undefined;
    try writeBeside(allocator, dir, fail_code_file, try std.fmt.bufPrint(&text, "{d}\n", .{code}));
    return makeFailWith(allocator, dir, words);
}

/// Make every job the fake in `dir` runs say `words` on stderr and be killed
/// (`killed_file`; not on Windows).
pub fn killWith(allocator: Allocator, dir: []const u8, words: []const u8) !void {
    return writeBeside(allocator, dir, killed_file, words);
}

fn writeBeside(allocator: Allocator, dir: []const u8, name: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

/// Make every `run` and `stage` of the fake in `dir` answer `json` (`answer_file`).
pub fn answerWith(allocator: Allocator, dir: []const u8, json: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ dir, answer_file });
    defer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json });
}

/// Make every job the fake in `dir` runs wait until `release` (`hold_file`).
pub fn hold(allocator: Allocator, dir: []const u8) !void {
    const released = try std.fs.path.join(allocator, &.{ dir, release_file });
    defer allocator.free(released);
    Dir.cwd().deleteFile(io, released) catch {};
    const path = try std.fs.path.join(allocator, &.{ dir, hold_file });
    defer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "hold\n" });
}

/// Let every job the fake in `dir` holds go on.
pub fn release(allocator: Allocator, dir: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ dir, release_file });
    defer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "release\n" });
}

/// Make every job the fake in `dir` runs take `seconds` whole seconds.
pub fn take(allocator: Allocator, dir: []const u8, seconds: u32) !void {
    const path = try std.fs.path.join(allocator, &.{ dir, seconds_file });
    defer allocator.free(path);
    var text: [16]u8 = undefined;
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.fmt.bufPrint(&text, "{d}\n", .{seconds}) });
}

/// Make every `run` of the fake in `dir` that saves write `data` as its
/// `.blend`, and say its `.glb` was made from that.
pub fn saveAs(allocator: Allocator, dir: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ dir, saved_file });
    defer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    const stat = try Dir.cwd().statFile(io, path, .{});
    const from = try std.fs.path.join(allocator, &.{ dir, twin_from_file });
    defer allocator.free(from);
    var text: [96]u8 = undefined;
    try Dir.cwd().writeFile(io, .{ .sub_path = from, .data = try std.fmt.bufPrint(&text, "{{\"size\": {d}, \"mtime_ns\": {d}}}", .{ stat.size, stat.mtime.nanoseconds }) });
}

/// Let the fake in `dir` succeed again.
pub fn clearFail(allocator: Allocator, dir: []const u8) !void {
    for ([_][]const u8{ fail_file, fail_code_file, killed_file }) |name| {
        const path = try std.fs.path.join(allocator, &.{ dir, name });
        defer allocator.free(path);
        Dir.cwd().deleteFile(io, path) catch {};
    }
}

/// What the fake Blender in `dir` recorded, with the quotes a shell may have
/// kept removed; "" when it never ran. Caller frees.
pub fn blenderCalls(allocator: Allocator, dir: []const u8) ![]u8 {
    const path = try std.fs.path.join(allocator, &.{ dir, calls_file });
    defer allocator.free(path);
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return allocator.dupe(u8, ""),
        else => return err,
    };
    defer allocator.free(bytes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (bytes) |byte| {
        if (byte == '"' or byte == '\r') continue;
        try out.append(allocator, byte);
    }
    return out.toOwnedSlice(allocator);
}

// ─── blender.org ─────────────────────────────────────────────────────────────

/// The top folder of the fake release archive, the shape blender.org's has.
pub fn topFolder(buffer: []u8, version: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "blender-{s}-{s}", .{ version, if (builtin.os.tag == .windows) "windows-x64" else "linux-x64" });
}

/// **blender.org's release zip, faked**: `blender-<version>-<platform>/` holding
/// the fake Blender and its data files. Made in `work_dir`. Caller frees.
pub fn fakeArchive(allocator: Allocator, work_dir: []const u8, options: FakeOptions) ![]u8 {
    const source = try std.fs.path.join(allocator, &.{ work_dir, "blender-org-files" });
    defer allocator.free(source);
    Dir.cwd().deleteTree(io, source) catch {};
    var top_buffer: [128]u8 = undefined;
    const top = try topFolder(&top_buffer, options.version);
    const inner = try std.fs.path.join(allocator, &.{ source, top });
    defer allocator.free(inner);
    const fake = try writeFakeBlender(allocator, inner, options);
    allocator.free(fake);
    const zip_path = try std.fs.path.join(allocator, &.{ work_dir, "blender-org-archive.zip" });
    defer allocator.free(zip_path);
    // The executable's path INSIDE the archive (forward slashes), the way
    // `publish_zip` names entries.
    var executable_buffer: [160]u8 = undefined;
    const executable = try std.fmt.bufPrint(&executable_buffer, "{s}/blender", .{top});
    _ = try publish_zip.write(allocator, io, source, zip_path, .{ .executable_name = if (builtin.os.tag == .windows) null else executable });
    defer Dir.cwd().deleteFile(io, zip_path) catch {};
    return Dir.cwd().readFileAlloc(io, zip_path, allocator, .limited(4 << 20));
}

/// The pin an install of `archive` needs: its real SHA-256, this OS's layout,
/// the fake executable's name (a `.cmd` on Windows, where only a test would
/// accept a script as Blender).
pub fn pinOf(archive: []const u8, version: []const u8, url: []const u8, hex: *[64]u8, top: *[128]u8) !install.Pin {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive, &digest, .{});
    hex.* = std.fmt.bytesToHex(digest, .lower);
    const folder = try topFolder(top, version);
    return .{
        .version = version,
        .url = url,
        .sha256 = hex,
        .layout = .zip,
        .top_folder = folder,
        .executable = fake_blender_name,
        .size = archive.len,
    };
}

/// The URL the fake blender.org answers (the real pin's shape).
pub const fake_url = "https://download.blender.org/release/Blender5.2/blender-5.2.2-fake.zip";

/// **A fake blender.org**: `update.Fetcher` answering `url` with `archive`;
/// every other URL fails. Counts what it was asked.
pub const FakeBlenderOrg = struct {
    url: []const u8 = fake_url,
    archive: []const u8,
    calls: usize = 0,

    pub fn fetcher(self: *FakeBlenderOrg) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetchImpl } };
    }

    fn fetchImpl(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *FakeBlenderOrg = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (!std.mem.eql(u8, url, self.url)) return update.FetchError.FetchFailed;
        sink.writeAll(self.archive) catch return update.FetchError.WriteFailed;
    }
};

/// `git` is on `PATH` here (a checkpoint needs it).
pub fn hasGit() bool {
    return test_project.hasGit();
}
